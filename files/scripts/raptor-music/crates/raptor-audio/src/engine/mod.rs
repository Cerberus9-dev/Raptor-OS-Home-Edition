//! Playback engine: decoding, output, buffering, seeking, volume, and
//! playback state.
//!
//! The engine owns a controller thread and a bounded pipeline:
//!
//! ```text
//! decoder worker (resolve, download, decode) -> bounded chunk channel
//!     -> controller -> bounded lock-free ring -> output callback
//! ```
//!
//! The controller never blocks on network I/O or on the output callback, so
//! Stop, Pause, Seek and a replacement Play are handled immediately even
//! while a remote source is resolving or the ring is full. The output ring
//! and the chunk channel bound memory to well under a second of audio; the
//! decoder only produces more when the controller has room for it.

pub mod channel;
pub mod decoder;
pub mod output;
pub mod processor;
pub mod resample;
pub mod ringbuf;

mod worker;

pub use decoder::AudioDecoder;

use crate::cancel::CancelToken;
use crate::engine::output::OutputFactory;
use crate::engine::processor::AudioSettings;
use crate::engine::ringbuf::push_frames;
use crate::engine::worker::{GenerationEvent, WorkerEvent, WorkerJob};
use crate::source::ResolvedAudio;
use crossbeam_channel::{bounded, unbounded, Receiver, RecvTimeoutError, Sender};
use raptor_core::models::{PlaybackSource, PlayerEvent, PlayerState};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use uuid::Uuid;

/// Upper bound on how long a track may stay Loading before the engine ends
/// the attempt with a visible error. This covers the slowest load chain:
/// yt-dlp URL lookup (60 s) + direct stream probe (30 s) + complete fallback
/// download (180 s), plus margin. The desktop fail-safe is derived from this
/// constant, so the two never disagree.
pub const LOAD_TIMEOUT: Duration = Duration::from_secs(300);

const TICK_INTERVAL: Duration = Duration::from_millis(8);
const PENDING_WAIT_INTERVAL: Duration = Duration::from_millis(5);

/// Commands sent from the desktop integration layer to the engine.
#[derive(Debug)]
pub enum EngineCommand {
    Play {
        source: PlaybackSource,
        track_id: Uuid,
        queue_entry_id: Uuid,
        session_token: Uuid,
    },
    Pause {
        session_token: Uuid,
    },
    Resume {
        session_token: Uuid,
    },
    Seek {
        position_secs: f64,
        session_token: Uuid,
    },
    Stop {
        session_token: Uuid,
    },
    Shutdown,
}

/// Shared handles created with the engine. The facade keeps these to answer
/// UI queries without locking the engine thread.
pub struct EngineChannels {
    pub command_tx: Sender<EngineCommand>,
    pub event_rx: Receiver<PlayerEvent>,
    pub state: Arc<Mutex<PlayerState>>,
    pub position_secs: Arc<AtomicU64>,
    /// Playback position in milliseconds, for relative skips that must not
    /// drop the fractional second of the current position.
    pub position_millis: Arc<AtomicU64>,
    pub duration_secs: Arc<Mutex<Option<u64>>>,
    pub settings: AudioSettings,
}

/// Starts the playback engine thread and returns the handles the facade uses.
pub fn spawn_engine(factory: Arc<dyn OutputFactory>) -> EngineChannels {
    let (command_tx, command_rx) = unbounded();
    let (event_tx, event_rx) = unbounded();
    let (worker_tx, worker_rx) = bounded(worker::CHUNK_CHANNEL_CAPACITY);
    let state = Arc::new(Mutex::new(PlayerState::Idle));
    let position_secs = Arc::new(AtomicU64::new(0));
    let position_millis = Arc::new(AtomicU64::new(0));
    let duration_secs = Arc::new(Mutex::new(None));
    let settings = AudioSettings::default();
    let engine = Engine {
        factory,
        cmd_rx: command_rx,
        event_tx,
        worker_tx,
        worker_rx,
        state: Arc::clone(&state),
        position_secs: Arc::clone(&position_secs),
        position_millis: Arc::clone(&position_millis),
        duration_secs: Arc::clone(&duration_secs),
        settings: settings.clone(),
        session: None,
        generation_counter: 0,
    };
    let _ = std::thread::Builder::new()
        .name("raptor-playback-engine".into())
        .spawn(move || engine.run());
    EngineChannels {
        command_tx,
        event_rx,
        state,
        position_secs,
        position_millis,
        duration_secs,
        settings,
    }
}

struct PendingChunk {
    samples: Vec<f32>,
    offset: usize,
}

/// One playback session: the loaded track, its output stream, and the
/// worker generation currently allowed to send events.
struct Session {
    token: Uuid,
    track_id: Uuid,
    queue_entry_id: Uuid,
    source: PlaybackSource,
    generation: u64,
    cancel: CancelToken,
    resolved: Option<ResolvedAudio>,
    output: Option<crate::engine::output::OpenedOutput>,
    paused: Arc<AtomicBool>,
    played: Arc<AtomicU64>,
    pushed_frames: u64,
    pending: Option<PendingChunk>,
    eof: bool,
    ready: bool,
    started_emitted: bool,
    base_secs: f64,
    duration: Option<u64>,
    loading_since: Instant,
    recovering: bool,
    resume_wait: Option<u64>,
}

struct Engine {
    factory: Arc<dyn OutputFactory>,
    cmd_rx: Receiver<EngineCommand>,
    event_tx: Sender<PlayerEvent>,
    worker_tx: Sender<GenerationEvent>,
    worker_rx: Receiver<GenerationEvent>,
    state: Arc<Mutex<PlayerState>>,
    position_secs: Arc<AtomicU64>,
    position_millis: Arc<AtomicU64>,
    duration_secs: Arc<Mutex<Option<u64>>>,
    settings: AudioSettings,
    session: Option<Session>,
    generation_counter: u64,
}

impl Engine {
    fn set_state(&self, state: PlayerState) {
        if let Ok(mut guard) = self.state.lock() {
            *guard = state;
        }
    }

    fn current_state(&self) -> PlayerState {
        self.state.lock().map(|guard| *guard).unwrap_or(PlayerState::Error)
    }

    fn emit(&self, event: PlayerEvent) {
        let _ = self.event_tx.send(event);
    }

    fn run(mut self) {
        loop {
            self.flush_pending();
            self.tick();
            while let Ok(command) = self.cmd_rx.try_recv() {
                if !self.handle_command(command) {
                    return;
                }
            }
            self.flush_pending();

            let pending_full = self
                .session
                .as_ref()
                .and_then(|session| session.pending.as_ref())
                .is_some();
            if pending_full {
                // The ring is nearly full: keep only transport commands
                // flowing while the output callback drains. Worker events stay
                // in the bounded channel, which stops the decoder from reading
                // more of the track into memory.
                match self.cmd_rx.recv_timeout(PENDING_WAIT_INTERVAL) {
                    Ok(command) => {
                        if !self.handle_command(command) {
                            return;
                        }
                    }
                    Err(RecvTimeoutError::Timeout) => {}
                    Err(RecvTimeoutError::Disconnected) => return,
                }
            } else {
                crossbeam_channel::select_biased! {
                    recv(self.cmd_rx) -> message => match message {
                        Ok(command) => {
                            if !self.handle_command(command) {
                                return;
                            }
                        }
                        Err(_) => return,
                    },
                    recv(self.worker_rx) -> message => match message {
                        Ok(event) => self.handle_worker_event(event),
                        Err(_) => return,
                    },
                    default(TICK_INTERVAL) => {}
                }
            }
        }
    }

    fn handle_command(&mut self, command: EngineCommand) -> bool {
        match command {
            EngineCommand::Play {
                source,
                track_id,
                queue_entry_id,
                session_token,
            } => self.handle_play(source, track_id, queue_entry_id, session_token),
            EngineCommand::Pause { session_token } => self.handle_pause(session_token),
            EngineCommand::Resume { session_token } => self.handle_resume(session_token),
            EngineCommand::Seek {
                position_secs,
                session_token,
            } => self.handle_seek(position_secs, session_token),
            EngineCommand::Stop { session_token } => self.handle_stop(session_token),
            EngineCommand::Shutdown => {
                if let Some(session) = self.session.take() {
                    session.cancel.cancel();
                    drop(session.output);
                }
                self.set_state(PlayerState::Idle);
                return false;
            }
        }
        true
    }

    fn handle_play(
        &mut self,
        source: PlaybackSource,
        track_id: Uuid,
        queue_entry_id: Uuid,
        session_token: Uuid,
    ) {
        if let Some(old) = self.session.take() {
            old.cancel.cancel();
            let _ = self
                .event_tx
                .send(PlayerEvent::SessionTerminated {
                    session_token: old.token,
                });
            drop(old);
        }

        let paused = Arc::new(AtomicBool::new(false));
        let played = Arc::new(AtomicU64::new(0));
        let opened = match self.factory.open(Arc::clone(&paused), Arc::clone(&played)) {
            Ok(opened) => opened,
            Err(error) => {
                self.set_state(PlayerState::Error);
                self.emit(PlayerEvent::PlaybackFailed {
                    session_token,
                    error_message: format!("Audio output unavailable: {error}"),
                });
                self.emit(PlayerEvent::SessionTerminated { session_token });
                return;
            }
        };
        let format = opened.format;

        self.generation_counter = self.generation_counter.wrapping_add(1);
        let generation = self.generation_counter;
        let cancel = CancelToken::new();
        let session = Session {
            token: session_token,
            track_id,
            queue_entry_id,
            source: source.clone(),
            generation,
            cancel: cancel.clone(),
            resolved: None,
            output: Some(opened),
            paused,
            played,
            pushed_frames: 0,
            pending: None,
            eof: false,
            ready: false,
            started_emitted: false,
            base_secs: 0.0,
            duration: None,
            loading_since: Instant::now(),
            recovering: false,
            resume_wait: None,
        };
        self.set_state(PlayerState::Loading);
        self.position_secs.store(0, Ordering::Relaxed);
        self.position_millis.store(0, Ordering::Relaxed);
        if let Ok(mut duration) = self.duration_secs.lock() {
            *duration = None;
        }
        self.session = Some(session);
        worker::spawn(WorkerJob {
            generation,
            tx: self.worker_tx.clone(),
            cancel,
            source: Some(source),
            resolved: None,
            start_secs: 0.0,
            force_download: false,
            format,
            settings: self.settings.clone(),
        });
    }

    fn handle_pause(&mut self, session_token: Uuid) {
        let Some(session) = self.session.as_mut() else {
            return;
        };
        if session.token != session_token {
            return;
        }
        session.paused.store(true, Ordering::Release);
        if self.current_state() != PlayerState::Paused {
            self.set_state(PlayerState::Paused);
            let _ = self.event_tx.send(PlayerEvent::Paused { session_token });
        }
    }

    fn handle_resume(&mut self, session_token: Uuid) {
        let Some(mut session) = self.session.take() else {
            return;
        };
        if session.token != session_token {
            self.session = Some(session);
            return;
        }
        session.paused.store(false, Ordering::Release);
        let state_now = self.current_state();
        if state_now == PlayerState::Paused {
            if session.started_emitted {
                // Wait for the output callback to consume a new frame before
                // reporting Playing/Resumed again.
                session.resume_wait = Some(session.played.load(Ordering::Relaxed));
                if !session.ready {
                    session.loading_since = Instant::now();
                    self.set_state(PlayerState::Loading);
                }
            } else {
                // Still preparing. Never report Playing before sound starts.
                session.resume_wait = None;
                if !session.ready {
                    session.loading_since = Instant::now();
                }
                self.set_state(PlayerState::Loading);
            }
        } else {
            session.resume_wait = None;
        }
        self.session = Some(session);
    }

    fn handle_seek(&mut self, position_secs: f64, session_token: Uuid) {
        if !position_secs.is_finite() || position_secs < 0.0 {
            return;
        }
        let Some(session) = self.session.take() else {
            return;
        };
        if session.token != session_token {
            self.session = Some(session);
            return;
        }
        let mut target = position_secs;
        if let Some(duration) = session.duration.filter(|duration| *duration > 0) {
            target = target.min(duration as f64);
        }
        let force_download = session.recovering;
        self.restart_session(session, target, force_download);
    }

    fn handle_stop(&mut self, session_token: Uuid) {
        let Some(mut session) = self.session.take() else {
            return;
        };
        if session.token != session_token {
            self.session = Some(session);
            return;
        }
        session.cancel.cancel();
        drop(session.output.take());
        self.set_state(PlayerState::Idle);
        self.position_secs.store(0, Ordering::Relaxed);
        self.position_millis.store(0, Ordering::Relaxed);
        if let Ok(mut duration) = self.duration_secs.lock() {
            *duration = None;
        }
        self.emit(PlayerEvent::Stopped { session_token });
        self.emit(PlayerEvent::SessionTerminated { session_token });
    }

    fn flush_pending(&mut self) {
        let Some(session) = self.session.as_mut() else {
            return;
        };
        let (Some(output), Some(pending)) = (session.output.as_mut(), session.pending.as_mut())
        else {
            return;
        };
        let channels = output.format.channels.max(1);
        if pending.offset >= pending.samples.len() {
            session.pending = None;
            return;
        }
        let pushed = push_frames(
            &mut output.producer,
            &pending.samples[pending.offset..],
            channels,
        );
        pending.offset += pushed;
        let done = pending.offset >= pending.samples.len();
        if pushed > 0 {
            session.pushed_frames += (pushed / channels) as u64;
        }
        if done {
            session.pending = None;
        }
    }

    fn tick(&mut self) {
        let Some(mut session) = self.session.take() else {
            return;
        };

        if let Some(error) = session.output.as_ref().and_then(|output| output.output.error()) {
            self.fail_with(session, format!("Audio output error: {error}"));
            return;
        }

        let paused = session.paused.load(Ordering::Acquire);
        let played = session.played.load(Ordering::Relaxed);
        let (rate, ring_empty) = match session.output.as_ref() {
            Some(output) => (
                output.format.sample_rate,
                output.producer.len() == 0,
            ),
            None => (0, true),
        };
        if rate > 0 {
            let position = (session.base_secs + played as f64 / rate as f64).max(0.0);
            self.position_secs
                .store(position.floor() as u64, Ordering::Relaxed);
            self.position_millis
                .store((position * 1000.0).floor() as u64, Ordering::Relaxed);
        }

        // Report Playing only after the output callback has consumed real
        // audio frames. A session paused while loading has not started yet:
        // it stays quiet until the listener resumes and frames really flow.
        if session.ready && !session.started_emitted {
            if played > 0 && !paused {
                session.started_emitted = true;
                eprintln!(
                    "Raptor Music [audio]: playback started gen={} played_frames={}",
                    session.generation, played
                );
                self.set_state(PlayerState::Playing);
                self.emit(PlayerEvent::SessionStarted {
                    session_token: session.token,
                    track_id: session.track_id,
                    queue_entry_id: session.queue_entry_id,
                });
            }
        } else if session.started_emitted && !paused {
            if let Some(resume_at) = session.resume_wait {
                if played > resume_at {
                    session.resume_wait = None;
                    self.set_state(PlayerState::Playing);
                    self.emit(PlayerEvent::Resumed {
                        session_token: session.token,
                    });
                }
            } else if played > 0 && self.current_state() != PlayerState::Playing {
                // Audio is flowing again after a seek or stream recovery.
                self.set_state(PlayerState::Playing);
            }
        }

        // Every loading operation terminates with success or a clear error.
        if !session.ready && !paused && session.loading_since.elapsed() > LOAD_TIMEOUT {
            eprintln!(
                "Raptor Music [audio]: LOAD TIMEOUT gen={} ready={} played={}",
                session.generation,
                session.ready,
                session.played.load(Ordering::Relaxed)
            );
            self.fail_with(
                session,
                "This track took too long to resolve. Check your connection or try another source."
                    .into(),
            );
            return;
        }

        // Natural end: decoder is done, every frame was consumed by the
        // output callback, and nothing is waiting in the ring or pending slot.
        if session.ready
            && session.eof
            && !paused
            && session.pending.is_none()
            && ring_empty
            && session.played.load(Ordering::Relaxed) >= session.pushed_frames
        {
            let token = session.token;
            let queue_entry_id = session.queue_entry_id;
            session.cancel.cancel();
            self.set_state(PlayerState::Idle);
            self.session = None;
            self.emit(PlayerEvent::NaturalEof {
                session_token: token,
                queue_entry_id,
            });
            self.emit(PlayerEvent::SessionTerminated {
                session_token: token,
            });
            return;
        }

        self.session = Some(session);
    }

    fn handle_worker_event(&mut self, event: GenerationEvent) {
        let Some(mut session) = self.session.take() else {
            return;
        };
        if event.generation != session.generation {
            self.session = Some(session);
            return;
        }
        match event.event {
            WorkerEvent::Ready {
                duration_secs,
                resolved,
            } => {
                session.ready = true;
                session.duration = duration_secs;
                session.resolved = Some(resolved);
                session.recovering = false;
                eprintln!(
                    "Raptor Music [audio]: worker Ready gen={} duration={:?}",
                    session.generation, duration_secs
                );
                if let Ok(mut duration) = self.duration_secs.lock() {
                    *duration = duration_secs;
                }
                self.session = Some(session);
            }
            WorkerEvent::Chunk(samples) => {
                if session.ready && !session.eof && !samples.is_empty() && session.pending.is_none()
                {
                    let sample_count = samples.len();
                    session.pending = Some(PendingChunk {
                        samples,
                        offset: 0,
                    });
                    if !session.started_emitted {
                        eprintln!(
                            "Raptor Music [audio]: chunk buffered gen={} samples={}",
                            session.generation, sample_count
                        );
                    }
                }
                self.session = Some(session);
            }
            WorkerEvent::Eof => {
                eprintln!(
                    "Raptor Music [audio]: worker Eof gen={} playing={}",
                    session.generation,
                    session.played.load(Ordering::Relaxed)
                );
                session.eof = true;
                self.session = Some(session);
            }
            WorkerEvent::StreamFailed { message } => {
                self.begin_recovery(session, message);
            }
            WorkerEvent::Failed { message } => {
                self.fail_with(session, message);
            }
            WorkerEvent::Exited => {
                if session.eof {
                    self.session = Some(session);
                } else {
                    self.fail_with(session, "The audio decoder stopped unexpectedly".into());
                }
            }
        }
    }

    /// A progressive stream failed mid-track. Rebuild the output from the
    /// current position and retry through a complete download so a flaky CDN
    /// connection does not end the song early.
    fn begin_recovery(&mut self, mut session: Session, reason: String) {
        if session.recovering {
            self.fail_with(session, format!("The audio stream failed: {reason}"));
            return;
        }
        let (played, rate) = match session.output.as_ref() {
            Some(output) => (
                session.played.load(Ordering::Relaxed),
                output.format.sample_rate.max(1),
            ),
            None => (0, 1),
        };
        let mut position = session.base_secs + played as f64 / rate as f64;
        if let Some(duration) = session.duration.filter(|duration| *duration > 0) {
            position = position.min(duration as f64);
        }
        let position = position.max(0.0);
        eprintln!(
            "Raptor Music: audio stream interrupted at {:.1}s ({reason}); retrying with a complete download",
            position
        );

        session.recovering = true;
        self.restart_session(session, position, true);
    }

    /// Rebuilds the output stream and decoder at `position`. A seek reuses a
    /// resolved source; a recovery retry forces a complete download. An
    /// output-open failure ends the session with a clear error.
    fn restart_session(&mut self, mut session: Session, position: f64, force_download: bool) {
        session.cancel.cancel();
        let was_paused = session.paused.load(Ordering::Acquire);
        drop(session.output.take());
        let paused = Arc::new(AtomicBool::new(was_paused));
        let played = Arc::new(AtomicU64::new(0));
        let opened = match self.factory.open(Arc::clone(&paused), Arc::clone(&played)) {
            Ok(opened) => opened,
            Err(error) => {
                self.fail_with(session, format!("Audio output unavailable: {error}"));
                return;
            }
        };
        let format = opened.format;
        session.output = Some(opened);
        session.paused = paused;
        session.played = played;
        session.pushed_frames = 0;
        session.pending = None;
        session.eof = false;
        session.ready = false;
        session.base_secs = position;
        session.resume_wait = None;
        session.loading_since = Instant::now();
        self.position_secs
            .store(position.max(0.0).floor() as u64, Ordering::Relaxed);
        self.position_millis
            .store((position.max(0.0) * 1000.0).floor() as u64, Ordering::Relaxed);
        self.set_state(if was_paused {
            PlayerState::Paused
        } else {
            PlayerState::Loading
        });

        self.generation_counter = self.generation_counter.wrapping_add(1);
        let generation = self.generation_counter;
        let cancel = CancelToken::new();
        session.generation = generation;
        session.cancel = cancel.clone();
        eprintln!(
            "Raptor Music [audio]: session start gen={} position={}s force_download={}",
            generation, position, force_download
        );
        let (resolved, source) = if force_download {
            (None, Some(session.source.clone()))
        } else if let Some(resolved) = session.resolved.clone() {
            (Some(resolved), None)
        } else {
            (None, Some(session.source.clone()))
        };
        self.session = Some(session);
        worker::spawn(WorkerJob {
            generation,
            tx: self.worker_tx.clone(),
            cancel,
            source,
            resolved,
            start_secs: position,
            force_download,
            format,
            settings: self.settings.clone(),
        });
    }

    /// Ends a session that has already been taken out of `self.session`.
    fn fail_with(&mut self, session: Session, message: String) {
        eprintln!("Raptor Music [audio]: session FAILED gen={} token={}: {}", session.generation, session.token, message);
        session.cancel.cancel();
        let token = session.token;
        drop(session.output);
        self.set_state(PlayerState::Error);
        self.emit(PlayerEvent::PlaybackFailed {
            session_token: token,
            error_message: message,
        });
        self.emit(PlayerEvent::SessionTerminated {
            session_token: token,
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::output::{AudioOutput, OpenedOutput, OutputFormat};
    use crate::engine::ringbuf::make_spsc;
    use std::sync::atomic::AtomicUsize;

    struct FakeOutput {
        active: Arc<AtomicUsize>,
    }

    impl Drop for FakeOutput {
        fn drop(&mut self) {
            self.active.fetch_sub(1, Ordering::SeqCst);
        }
    }

    impl AudioOutput for FakeOutput {
        fn error(&self) -> Option<String> {
            None
        }
    }

    struct FakeFactory {
        opens: AtomicUsize,
        active: Arc<AtomicUsize>,
    }

    impl OutputFactory for FakeFactory {
        fn open(
            &self,
            _paused: Arc<AtomicBool>,
            _played: Arc<AtomicU64>,
        ) -> Result<OpenedOutput, String> {
            self.opens.fetch_add(1, Ordering::SeqCst);
            self.active.fetch_add(1, Ordering::SeqCst);
            let (producer, _consumer) = make_spsc(4800);
            Ok(OpenedOutput {
                output: Box::new(FakeOutput {
                    active: Arc::clone(&self.active),
                }),
                format: OutputFormat {
                    sample_rate: 48_000,
                    channels: 2,
                },
                producer,
            })
        }
    }

    #[test]
    fn stream_failure_restarts_at_the_current_position_and_a_second_failure_ends_the_session() {
        let active = Arc::new(AtomicUsize::new(0));
        let factory = Arc::new(FakeFactory {
            opens: AtomicUsize::new(0),
            active: Arc::clone(&active),
        });
        let (_command_tx, cmd_rx) = unbounded();
        let (event_tx, event_rx) = unbounded();
        let (worker_tx, worker_rx) = bounded(worker::CHUNK_CHANNEL_CAPACITY);
        let token = Uuid::new_v4();
        let paused = Arc::new(AtomicBool::new(false));
        let played = Arc::new(AtomicU64::new(48_000 * 5));
        let opened = factory.open(Arc::clone(&paused), Arc::clone(&played)).unwrap();
        assert_eq!(factory.opens.load(Ordering::SeqCst), 1);
        let session = Session {
            token,
            track_id: Uuid::new_v4(),
            queue_entry_id: Uuid::new_v4(),
            // A removed provider makes the forced recovery download fail fast
            // without any network access; this test only observes the restart.
            source: PlaybackSource::RemoteStream {
                provider_id: "jamendo".into(),
                provider_track_id: "1".into(),
            },
            generation: 1,
            cancel: CancelToken::new(),
            resolved: None,
            output: Some(opened),
            paused,
            played,
            pushed_frames: 0,
            pending: None,
            eof: false,
            ready: true,
            started_emitted: true,
            base_secs: 10.0,
            duration: Some(100),
            loading_since: Instant::now(),
            recovering: false,
            resume_wait: None,
        };
        let mut engine = Engine {
            factory: Arc::clone(&factory) as Arc<dyn OutputFactory>,
            cmd_rx,
            event_tx,
            worker_tx,
            worker_rx,
            state: Arc::new(Mutex::new(PlayerState::Loading)),
            position_secs: Arc::new(AtomicU64::new(10)),
            position_millis: Arc::new(AtomicU64::new(10_000)),
            duration_secs: Arc::new(Mutex::new(Some(100))),
            settings: AudioSettings::default(),
            session: Some(session),
            generation_counter: 1,
        };

        engine.handle_worker_event(GenerationEvent {
            generation: 1,
            event: WorkerEvent::StreamFailed {
                message: "connection reset".into(),
            },
        });
        let session = engine.session.as_ref().expect("recovery keeps the session");
        assert_eq!(session.token, token);
        assert!(session.recovering);
        assert_eq!(session.generation, 2);
        assert_eq!(session.base_secs, 15.0);
        assert_eq!(engine.position_secs.load(Ordering::Relaxed), 15);
        assert_eq!(engine.position_millis.load(Ordering::Relaxed), 15_000);
        assert_eq!(engine.current_state(), PlayerState::Loading);
        assert!(!session.ready);
        assert!(session.started_emitted);
        assert_eq!(factory.opens.load(Ordering::SeqCst), 2);
        assert_eq!(active.load(Ordering::SeqCst), 1, "the old output is closed");

        engine.handle_worker_event(GenerationEvent {
            generation: 2,
            event: WorkerEvent::StreamFailed {
                message: "connection reset again".into(),
            },
        });
        assert!(engine.session.is_none());
        assert_eq!(engine.current_state(), PlayerState::Error);
        assert_eq!(active.load(Ordering::SeqCst), 0);
        let events: Vec<PlayerEvent> = event_rx.try_iter().collect();
        assert!(
            events.iter().any(|event| matches!(
                event,
                PlayerEvent::PlaybackFailed { session_token, error_message }
                    if *session_token == token && error_message.contains("connection reset again")
            )),
            "events: {events:?}"
        );
        assert!(events.iter().any(|event| matches!(
            event,
            PlayerEvent::SessionTerminated { session_token } if *session_token == token
        )));
    }
}
