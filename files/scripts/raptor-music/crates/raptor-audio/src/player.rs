//! Public player facade used by the desktop integration.
//!
//! `AudioPlayer` keeps the method signatures the desktop already calls and
//! forwards everything to the playback engine. It contains no decoding,
//! output, or source logic.

use crate::cancel::CancelToken;
use crate::engine::output::{CpalOutputFactory, OutputFactory};
use crate::engine::processor::AudioSettings;
use crate::engine::{spawn_engine, EngineChannels, EngineCommand};
use crate::source::prefetch::{
    cached_prefetch_path, is_streamable_provider, prefetch_to_cache, remote_source_key,
};
use crossbeam_channel::{Receiver, Sender};
use raptor_core::models::{PlaybackSource, PlayerEvent, PlayerState};
use std::collections::HashSet;
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex};
use std::thread;
use uuid::Uuid;

pub use crate::engine::LOAD_TIMEOUT;

pub struct AudioPlayer {
    command_tx: Sender<EngineCommand>,
    event_rx: Receiver<PlayerEvent>,
    state: Arc<Mutex<PlayerState>>,
    position_secs: Arc<std::sync::atomic::AtomicU64>,
    duration_secs: Arc<Mutex<Option<u64>>>,
    settings: AudioSettings,
    prefetch_inflight: Arc<Mutex<HashSet<String>>>,
}

impl AudioPlayer {
    pub fn new() -> Self {
        Self::with_output_factory(Arc::new(CpalOutputFactory))
    }

    /// Build a player around a custom output factory. Tests use this to
    /// observe real playback pacing without depending on a sound card.
    pub(crate) fn with_output_factory(factory: Arc<dyn OutputFactory>) -> Self {
        let EngineChannels {
            command_tx,
            event_rx,
            state,
            position_secs,
            duration_secs,
            settings,
        } = spawn_engine(factory);
        Self {
            command_tx,
            event_rx,
            state,
            position_secs,
            duration_secs,
            settings,
            prefetch_inflight: Arc::new(Mutex::new(HashSet::new())),
        }
    }

    /// Set output gain. 1.0 is unity; values above it are a deliberate boost
    /// and are clamped again when samples are written to the output.
    pub fn set_volume(&self, volume: f32) {
        self.settings.set_volume(volume);
    }

    /// Set stereo balance from -1.0 (left only) through 0.0 (centre) to
    /// 1.0 (right only).
    pub fn set_balance(&self, balance: f32) {
        self.settings.set_balance(balance);
    }

    /// Set one tone band in decibels. 0.0 is bypass and the range is -12 to
    /// +12 dB; the decoder worker keeps its filter state while the value moves.
    pub fn set_tone_band(&self, band: &str, gain_db: f32) {
        self.settings.set_tone_band(band, gain_db);
    }

    /// Warm the next queue track in the background while the current one is
    /// still playing. Completed downloads live in a bounded on-disk cache, so
    /// the next transition is a local file open instead of a network round
    /// trip. Podcasts are skipped because episodes are much larger than songs.
    pub fn prefetch(&self, source: PlaybackSource) {
        let PlaybackSource::RemoteStream { provider_id, .. } = &source else {
            return;
        };
        if !is_streamable_provider(provider_id) || provider_id == "podcast" {
            return;
        }
        let Some(key) = remote_source_key(&source) else {
            return;
        };
        if cached_prefetch_path(&source).is_some() {
            return;
        }
        {
            let Ok(mut inflight) = self.prefetch_inflight.lock() else {
                return;
            };
            if !inflight.insert(key.clone()) {
                return;
            }
        }
        let inflight = Arc::clone(&self.prefetch_inflight);
        let _ = thread::Builder::new()
            .name("raptor-prefetch".into())
            .spawn(move || {
                let cancel = CancelToken::new();
                let _ = prefetch_to_cache(&source, &cancel);
                if let Ok(mut guard) = inflight.lock() {
                    guard.remove(&key);
                }
            });
    }

    pub fn play(
        &self,
        source: PlaybackSource,
        track_id: Uuid,
        queue_entry_id: Uuid,
        session_token: Uuid,
    ) -> Result<(), String> {
        self.command_tx
            .send(EngineCommand::Play {
                source,
                track_id,
                queue_entry_id,
                session_token,
            })
            .map_err(|error| error.to_string())
    }

    pub fn pause(&self, session_token: Uuid) {
        let _ = self.command_tx.send(EngineCommand::Pause { session_token });
    }

    pub fn resume(&self, session_token: Uuid) {
        let _ = self
            .command_tx
            .send(EngineCommand::Resume { session_token });
    }

    pub fn seek(&self, position_secs: f64, session_token: Uuid) {
        if position_secs.is_finite() && position_secs >= 0.0 {
            let _ = self.command_tx.send(EngineCommand::Seek {
                position_secs,
                session_token,
            });
        }
    }

    pub fn stop(&self, session_token: Uuid) {
        let _ = self.command_tx.send(EngineCommand::Stop { session_token });
    }

    pub fn get_state(&self) -> PlayerState {
        self.state
            .lock()
            .map(|state| *state)
            .unwrap_or(PlayerState::Error)
    }

    pub fn get_position_secs(&self) -> u64 {
        self.position_secs.load(Ordering::Relaxed)
    }

    pub fn get_duration_secs(&self) -> Option<u64> {
        self.duration_secs.lock().ok().and_then(|duration| *duration)
    }

    pub fn poll_events(&self) -> Vec<PlayerEvent> {
        let mut events = Vec::new();
        while let Ok(event) = self.event_rx.try_recv() {
            events.push(event);
        }
        events
    }
}

impl Default for AudioPlayer {
    fn default() -> Self {
        Self::new()
    }
}

impl Drop for AudioPlayer {
    fn drop(&mut self) {
        let _ = self.command_tx.send(EngineCommand::Shutdown);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::output::{AudioOutput, OpenedOutput, OutputFormat};
    use crate::engine::ringbuf::{make_spsc, pop_frames, HeapConsumer};
    use std::io::Write;
    use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize};
    use std::time::{Duration, Instant};

    /// Test output device. The test plays the part of the real-time callback:
    /// frames only reach the device and advance the played counter when the
    /// test calls `drain`.
    #[derive(Clone)]
    struct ManualFactory {
        inner: Arc<ManualInner>,
    }

    struct ManualInner {
        sink: Mutex<Option<ManualSink>>,
        opens: AtomicUsize,
        fail_next_open: AtomicBool,
        capacity_samples: AtomicUsize,
        format: OutputFormat,
    }

    struct ManualSink {
        consumer: HeapConsumer<f32>,
        paused: Arc<AtomicBool>,
        played: Arc<AtomicU64>,
        error: Arc<Mutex<Option<String>>>,
        channels: usize,
    }

    struct ManualOutput {
        error: Arc<Mutex<Option<String>>>,
    }

    impl AudioOutput for ManualOutput {
        fn error(&self) -> Option<String> {
            self.error.lock().ok().and_then(|slot| slot.clone())
        }
    }

    impl OutputFactory for ManualFactory {
        fn open(
            &self,
            paused: Arc<AtomicBool>,
            played_frames: Arc<AtomicU64>,
        ) -> Result<OpenedOutput, String> {
            if self.inner.fail_next_open.swap(false, Ordering::SeqCst) {
                return Err("simulated output failure".into());
            }
            let format = self.inner.format;
            let capacity = self
                .inner
                .capacity_samples
                .load(Ordering::SeqCst)
                .max(format.channels);
            let (producer, consumer) = make_spsc(capacity);
            let error = Arc::new(Mutex::new(None));
            *self
                .inner
                .sink
                .lock()
                .map_err(|_| "test sink poisoned".to_string())? = Some(ManualSink {
                consumer,
                paused,
                played: played_frames,
                error: Arc::clone(&error),
                channels: format.channels,
            });
            self.inner.opens.fetch_add(1, Ordering::SeqCst);
            Ok(OpenedOutput {
                output: Box::new(ManualOutput { error }),
                format,
                producer,
            })
        }
    }

    impl ManualFactory {
        fn new(capacity_samples: usize) -> Self {
            Self {
                inner: Arc::new(ManualInner {
                    sink: Mutex::new(None),
                    opens: AtomicUsize::new(0),
                    fail_next_open: AtomicBool::new(false),
                    capacity_samples: AtomicUsize::new(capacity_samples),
                    format: OutputFormat {
                        sample_rate: 48_000,
                        channels: 2,
                    },
                }),
            }
        }

        fn opens(&self) -> usize {
            self.inner.opens.load(Ordering::SeqCst)
        }

        fn fail_next_open(&self) {
            self.inner.fail_next_open.store(true, Ordering::SeqCst);
        }

        fn available(&self) -> usize {
            self.inner
                .sink
                .lock()
                .ok()
                .and_then(|guard| guard.as_ref().map(|sink| sink.consumer.len()))
                .unwrap_or(0)
        }

        fn wait_for_audio(&self, timeout: Duration) -> bool {
            wait_until(|| self.available() > 0, timeout)
        }

        /// Emulate one output callback: consume ready frames and count them as
        /// played. A paused stream consumes nothing, exactly like CPAL.
        fn drain(&self, max_frames: usize) -> Vec<f32> {
            let Ok(mut guard) = self.inner.sink.lock() else {
                return Vec::new();
            };
            let Some(sink) = guard.as_mut() else {
                return Vec::new();
            };
            if sink.paused.load(Ordering::Acquire) {
                return Vec::new();
            }
            let channels = sink.channels.max(1);
            let mut buffer = vec![0.0f32; max_frames * channels];
            let popped = pop_frames(&mut sink.consumer, &mut buffer, channels);
            let frames = (popped / channels) as u64;
            sink.played.fetch_add(frames, Ordering::Relaxed);
            buffer.truncate(popped);
            buffer
        }

        fn fail_output(&self, message: &str) {
            if let Ok(guard) = self.inner.sink.lock() {
                if let Some(sink) = guard.as_ref() {
                    if let Ok(mut error) = sink.error.lock() {
                        *error = Some(message.to_string());
                    }
                }
            }
        }
    }

    fn wait_until(mut condition: impl FnMut() -> bool, timeout: Duration) -> bool {
        let start = Instant::now();
        loop {
            if condition() {
                return true;
            }
            if start.elapsed() >= timeout {
                return false;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    fn wait_for_event(
        player: &AudioPlayer,
        collected: &mut Vec<PlayerEvent>,
        timeout: Duration,
        mut matched: impl FnMut(&[PlayerEvent]) -> bool,
    ) -> bool {
        let start = Instant::now();
        loop {
            collected.extend(player.poll_events());
            if matched(collected) {
                return true;
            }
            if start.elapsed() >= timeout {
                return false;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    /// Write a small uncompressed PCM WAV so the test decodes a real audio
    /// format through the same decoder and processor used in production.
    fn write_test_wav(
        sample_rate: u32,
        channels: u16,
        frames: usize,
        sample_value: i16,
    ) -> tempfile::NamedTempFile {
        let data_len = (frames * channels as usize * 2) as u32;
        let byte_rate = sample_rate * channels as u32 * 2;
        let block_align = channels * 2;
        let mut bytes = Vec::with_capacity(44 + data_len as usize);
        bytes.extend_from_slice(b"RIFF");
        bytes.extend_from_slice(&(36 + data_len).to_le_bytes());
        bytes.extend_from_slice(b"WAVEfmt ");
        bytes.extend_from_slice(&16u32.to_le_bytes());
        bytes.extend_from_slice(&1u16.to_le_bytes());
        bytes.extend_from_slice(&channels.to_le_bytes());
        bytes.extend_from_slice(&sample_rate.to_le_bytes());
        bytes.extend_from_slice(&byte_rate.to_le_bytes());
        bytes.extend_from_slice(&block_align.to_le_bytes());
        bytes.extend_from_slice(&16u16.to_le_bytes());
        bytes.extend_from_slice(b"data");
        bytes.extend_from_slice(&data_len.to_le_bytes());
        for _ in 0..frames * channels as usize {
            bytes.extend_from_slice(&sample_value.to_le_bytes());
        }
        let mut file = tempfile::Builder::new()
            .suffix(".wav")
            .tempfile()
            .unwrap();
        file.write_all(&bytes).unwrap();
        file.flush().unwrap();
        file
    }

    fn local_source(file: &tempfile::NamedTempFile) -> PlaybackSource {
        PlaybackSource::LocalFile {
            path: file.path().to_path_buf(),
        }
    }

    #[test]
    fn local_file_plays_pauses_resumes_seeks_and_finishes() {
        let factory = ManualFactory::new(48_000);
        let player = AudioPlayer::with_output_factory(Arc::new(factory.clone()));
        let wav = write_test_wav(48_000, 2, 48_000 * 3, 16_384);
        let track_id = Uuid::new_v4();
        let entry_id = Uuid::new_v4();
        let token = Uuid::new_v4();

        player
            .play(local_source(&wav), track_id, entry_id, token)
            .unwrap();
        assert!(wait_until(
            || player.get_state() == PlayerState::Loading,
            Duration::from_secs(2)
        ));
        std::thread::sleep(Duration::from_millis(120));
        let mut events = player.poll_events();
        assert_eq!(player.get_state(), PlayerState::Loading);
        assert!(!events.iter().any(|event| matches!(event, PlayerEvent::SessionStarted { .. })));

        // Draining the output ring is what makes audio actually start.
        assert!(factory.wait_for_audio(Duration::from_secs(2)));
        let start = Instant::now();
        while start.elapsed() < Duration::from_secs(3) {
            factory.drain(4096);
            events.extend(player.poll_events());
            if player.get_state() == PlayerState::Playing && player.get_position_secs() >= 1 {
                break;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        assert_eq!(player.get_state(), PlayerState::Playing);
        assert_eq!(player.get_duration_secs(), Some(3));
        assert!(player.get_position_secs() >= 1);
        let starts = events
            .iter()
            .filter(|event| {
                matches!(event, PlayerEvent::SessionStarted { session_token, track_id: started_track, queue_entry_id }
                    if *session_token == token && *started_track == track_id && *queue_entry_id == entry_id)
            })
            .count();
        assert_eq!(starts, 1);

        // Pause: output freezes and no frames are consumed.
        player.pause(token);
        assert!(wait_for_event(&player, &mut events, Duration::from_secs(2), |events| {
            events.iter().any(|event| matches!(event, PlayerEvent::Paused { session_token } if *session_token == token))
        }));
        assert!(wait_until(
            || player.get_state() == PlayerState::Paused,
            Duration::from_secs(1)
        ));
        let paused_position = player.get_position_secs();
        for _ in 0..10 {
            assert!(factory.drain(4096).is_empty());
            std::thread::sleep(Duration::from_millis(5));
        }
        assert_eq!(player.get_position_secs(), paused_position);
        assert_eq!(player.get_state(), PlayerState::Paused);

        // Resume: Resumed appears only once frames flow again.
        player.resume(token);
        let mut resumed = false;
        let start = Instant::now();
        while start.elapsed() < Duration::from_secs(2) {
            factory.drain(4096);
            events.extend(player.poll_events());
            if events.iter().any(|event| matches!(event, PlayerEvent::Resumed { session_token } if *session_token == token)) {
                resumed = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        assert!(resumed, "resume must report Resumed: {events:?}");
        assert!(wait_until(
            || player.get_state() == PlayerState::Playing,
            Duration::from_secs(1)
        ));

        // Seek: the engine rebuilds output at the new position without
        // emitting a second SessionStarted.
        let opens_before_seek = factory.opens();
        player.seek(2.2, token);
        assert!(wait_until(
            || factory.opens() > opens_before_seek,
            Duration::from_secs(2)
        ));
        assert!(factory.wait_for_audio(Duration::from_secs(2)));
        let mut reached_seek = false;
        let start = Instant::now();
        while start.elapsed() < Duration::from_secs(3) {
            factory.drain(4096);
            events.extend(player.poll_events());
            if player.get_state() == PlayerState::Playing && player.get_position_secs() >= 2 {
                reached_seek = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        assert!(
            reached_seek,
            "position {} state {:?}",
            player.get_position_secs(),
            player.get_state()
        );
        assert_eq!(
            events.iter().filter(|event| matches!(event, PlayerEvent::SessionStarted { .. })).count(),
            1
        );

        // Natural end of the remaining 0.8 s.
        let mut finished = false;
        let start = Instant::now();
        while start.elapsed() < Duration::from_secs(5) {
            factory.drain(4096);
            events.extend(player.poll_events());
            if player.get_state() == PlayerState::Idle
                && events.iter().any(|event| matches!(event, PlayerEvent::NaturalEof { session_token, queue_entry_id } if *session_token == token && *queue_entry_id == entry_id))
            {
                finished = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(2));
        }
        assert!(finished, "state {:?} events {events:?}", player.get_state());
        let eof_index = events.iter().position(|event| matches!(event, PlayerEvent::NaturalEof { session_token, .. } if *session_token == token)).unwrap();
        let terminated_index = events.iter().position(|event| matches!(event, PlayerEvent::SessionTerminated { session_token } if *session_token == token)).unwrap();
        assert!(eof_index < terminated_index);
        assert!(!events.iter().any(|event| matches!(event, PlayerEvent::PlaybackFailed { .. })));
    }

    #[test]
    fn paused_during_loading_does_not_start_until_resume_consumes_frames() {
        let factory = ManualFactory::new(48_000);
        let player = AudioPlayer::with_output_factory(Arc::new(factory.clone()));
        let wav = write_test_wav(48_000, 2, 48_000, 16_384);
        let track_id = Uuid::new_v4();
        let entry_id = Uuid::new_v4();
        let token = Uuid::new_v4();
        player
            .play(local_source(&wav), track_id, entry_id, token)
            .unwrap();
        // Wait until the track is decoded and buffered, but consume nothing.
        assert!(factory.wait_for_audio(Duration::from_secs(2)));
        assert!(wait_until(
            || player.get_state() == PlayerState::Loading,
            Duration::from_secs(2)
        ));
        player.pause(token);
        let mut events = Vec::new();
        assert!(wait_for_event(&player, &mut events, Duration::from_secs(2), |events| {
            events.iter().any(|event| matches!(event, PlayerEvent::Paused { session_token } if *session_token == token))
        }));
        assert!(wait_until(
            || player.get_state() == PlayerState::Paused,
            Duration::from_secs(2)
        ));
        // Even a ready decoder must not report a start while paused with zero
        // consumed frames.
        std::thread::sleep(Duration::from_millis(80));
        events.extend(player.poll_events());
        assert!(
            !events.iter().any(|event| matches!(event, PlayerEvent::SessionStarted { .. })),
            "paused loading must not emit SessionStarted: {events:?}"
        );
        assert!(factory.drain(4096).is_empty());

        player.resume(token);
        let mut started = false;
        let start = Instant::now();
        while start.elapsed() < Duration::from_secs(2) {
            factory.drain(4096);
            events.extend(player.poll_events());
            if events.iter().any(|event| matches!(event, PlayerEvent::SessionStarted { session_token, .. } if *session_token == token)) {
                started = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        assert!(started, "SessionStarted must arrive once audio flows: {events:?}");
        assert!(wait_until(
            || player.get_state() == PlayerState::Playing,
            Duration::from_secs(2)
        ));
        assert_eq!(
            events
                .iter()
                .filter(|event| matches!(event, PlayerEvent::SessionStarted { session_token, track_id: started_track, queue_entry_id }
                    if *session_token == token && *started_track == track_id && *queue_entry_id == entry_id))
                .count(),
            1
        );
        player.stop(token);
    }

    #[test]
    fn volume_scales_output_samples() {
        let factory = ManualFactory::new(48_000);
        let player = AudioPlayer::with_output_factory(Arc::new(factory.clone()));
        // Constant 0.5 amplitude at 48 kHz stereo.
        let wav = write_test_wav(48_000, 2, 48_000, 16_384);
        player.set_volume(0.5);
        let token = Uuid::new_v4();
        player
            .play(local_source(&wav), Uuid::new_v4(), Uuid::new_v4(), token)
            .unwrap();
        assert!(factory.wait_for_audio(Duration::from_secs(2)));
        let samples = factory.drain(4800);
        assert!(!samples.is_empty());
        for sample in &samples {
            assert!((*sample - 0.25).abs() < 0.01, "scaled sample was {sample}");
        }
        player.stop(token);
        assert!(wait_until(
            || player.get_state() == PlayerState::Idle,
            Duration::from_secs(1)
        ));
    }

    #[test]
    fn missing_file_fails_cleanly_and_engine_stays_usable() {
        let factory = ManualFactory::new(48_000);
        let player = AudioPlayer::with_output_factory(Arc::new(factory.clone()));
        let token = Uuid::new_v4();
        let missing = std::env::temp_dir().join(format!("raptor-missing-{}.wav", Uuid::new_v4()));
        player
            .play(PlaybackSource::LocalFile { path: missing }, Uuid::new_v4(), Uuid::new_v4(), token)
            .unwrap();
        let mut events = Vec::new();
        assert!(wait_for_event(&player, &mut events, Duration::from_secs(3), |events| {
            events.iter().any(|event| matches!(event, PlayerEvent::PlaybackFailed { session_token, .. } if *session_token == token))
        }));
        assert_eq!(player.get_state(), PlayerState::Error);
        assert!(events.iter().any(|event| matches!(event, PlayerEvent::SessionTerminated { session_token } if *session_token == token)));
        let message = events
            .iter()
            .find_map(|event| match event {
                PlayerEvent::PlaybackFailed { error_message, .. } => Some(error_message.clone()),
                _ => None,
            })
            .unwrap();
        assert!(!message.is_empty());

        // The same engine plays the next track.
        let wav = write_test_wav(48_000, 2, 48_000, 16_384);
        let token2 = Uuid::new_v4();
        player
            .play(local_source(&wav), Uuid::new_v4(), Uuid::new_v4(), token2)
            .unwrap();
        assert!(factory.wait_for_audio(Duration::from_secs(2)));
        factory.drain(4096);
        assert!(wait_until(
            || player.get_state() == PlayerState::Playing,
            Duration::from_secs(2)
        ));
        player.stop(token2);
    }

    #[test]
    fn output_device_failure_is_reported_without_killing_the_engine() {
        let factory = ManualFactory::new(48_000);
        factory.fail_next_open();
        let player = AudioPlayer::with_output_factory(Arc::new(factory.clone()));
        let wav = write_test_wav(48_000, 2, 48_000, 16_384);
        let token = Uuid::new_v4();
        player
            .play(local_source(&wav), Uuid::new_v4(), Uuid::new_v4(), token)
            .unwrap();
        let mut events = Vec::new();
        assert!(wait_for_event(&player, &mut events, Duration::from_secs(2), |events| {
            events.iter().any(|event| matches!(event, PlayerEvent::PlaybackFailed { session_token, .. } if *session_token == token))
        }));
        assert_eq!(player.get_state(), PlayerState::Error);
        assert!(events.iter().any(|event| matches!(event, PlayerEvent::PlaybackFailed { error_message, .. } if error_message.contains("Audio output unavailable"))));
        assert!(events.iter().any(|event| matches!(event, PlayerEvent::SessionTerminated { session_token } if *session_token == token)));

        let token2 = Uuid::new_v4();
        player
            .play(local_source(&wav), Uuid::new_v4(), Uuid::new_v4(), token2)
            .unwrap();
        assert!(factory.wait_for_audio(Duration::from_secs(2)));
        factory.drain(4096);
        assert!(wait_until(
            || player.get_state() == PlayerState::Playing,
            Duration::from_secs(2)
        ));
        player.stop(token2);
    }

    #[test]
    fn replacing_the_track_cancels_the_old_one_without_stale_events() {
        let factory = ManualFactory::new(48_000);
        let player = AudioPlayer::with_output_factory(Arc::new(factory.clone()));
        let wav_a = write_test_wav(48_000, 2, 48_000 * 2, 8_192);
        let wav_b = write_test_wav(48_000, 2, 48_000 * 2, 16_384);
        let token_a = Uuid::new_v4();
        let track_a = Uuid::new_v4();
        let entry_a = Uuid::new_v4();
        let token_b = Uuid::new_v4();
        let track_b = Uuid::new_v4();
        let entry_b = Uuid::new_v4();

        player
            .play(local_source(&wav_a), track_a, entry_a, token_a)
            .unwrap();
        assert!(factory.wait_for_audio(Duration::from_secs(2)));
        factory.drain(4096);
        assert!(wait_until(
            || player.get_state() == PlayerState::Playing,
            Duration::from_secs(2)
        ));
        let mut events = Vec::new();
        assert!(wait_for_event(&player, &mut events, Duration::from_secs(2), |events| {
            events.iter().any(|event| matches!(event, PlayerEvent::SessionStarted { session_token, .. } if *session_token == token_a))
        }));

        let opens_before = factory.opens();
        player
            .play(local_source(&wav_b), track_b, entry_b, token_b)
            .unwrap();
        assert!(wait_until(
            || factory.opens() > opens_before,
            Duration::from_secs(2)
        ));
        assert!(factory.wait_for_audio(Duration::from_secs(2)));
        factory.drain(4096);
        assert!(wait_until(
            || player.get_state() == PlayerState::Playing,
            Duration::from_secs(2)
        ));
        std::thread::sleep(Duration::from_millis(120));
        events.extend(player.poll_events());

        assert!(events.iter().any(|event| matches!(event, PlayerEvent::SessionTerminated { session_token } if *session_token == token_a)), "old session must end: {events:?}");
        assert_eq!(
            events.iter().filter(|event| matches!(event, PlayerEvent::SessionStarted { session_token, .. } if *session_token == token_a)).count(),
            1
        );
        assert!(events.iter().any(|event| matches!(event, PlayerEvent::SessionStarted { session_token, track_id, queue_entry_id } if *session_token == token_b && *track_id == track_b && *queue_entry_id == entry_b)));
        assert!(!events.iter().any(|event| matches!(event, PlayerEvent::PlaybackFailed { .. })), "cancelling is not an error: {events:?}");

        // Commands aimed at the replaced session are ignored.
        player.pause(token_a);
        std::thread::sleep(Duration::from_millis(40));
        assert_eq!(player.get_state(), PlayerState::Playing);
        let seen = player.poll_events();
        assert!(!seen.iter().any(|event| matches!(event, PlayerEvent::Paused { .. } | PlayerEvent::PlaybackFailed { .. })));
    }

    #[test]
    fn buffering_stays_bounded_and_recovers_when_output_stalls() {
        // 4800 samples = 2400 stereo frames = 50 ms at 48 kHz.
        let factory = ManualFactory::new(4800);
        let player = AudioPlayer::with_output_factory(Arc::new(factory.clone()));
        let wav = write_test_wav(48_000, 2, 48_000 * 2, 16_384);
        let token = Uuid::new_v4();
        player
            .play(local_source(&wav), Uuid::new_v4(), Uuid::new_v4(), token)
            .unwrap();
        assert!(factory.wait_for_audio(Duration::from_secs(2)));
        // The output device is stalled: let the decoder run as far as it can.
        std::thread::sleep(Duration::from_millis(250));
        let available = factory.available();
        assert!(available > 0 && available <= 4800, "ring held {available} samples");
        assert_eq!(player.get_state(), PlayerState::Loading, "nothing was played yet");

        let mut events = Vec::new();
        let mut finished = false;
        let start = Instant::now();
        while start.elapsed() < Duration::from_secs(8) {
            factory.drain(2400);
            events.extend(player.poll_events());
            if player.get_state() == PlayerState::Idle
                && events.iter().any(|event| matches!(event, PlayerEvent::NaturalEof { session_token, .. } if *session_token == token))
            {
                finished = true;
                break;
            }
            if factory.available() == 0 {
                std::thread::sleep(Duration::from_millis(1));
            }
        }
        assert!(finished, "state {:?} events {events:?}", player.get_state());
        assert!(!events.iter().any(|event| matches!(event, PlayerEvent::PlaybackFailed { .. })));
    }

    #[test]
    fn output_stream_error_ends_session_and_engine_recovers() {
        let factory = ManualFactory::new(48_000);
        let player = AudioPlayer::with_output_factory(Arc::new(factory.clone()));
        let wav = write_test_wav(48_000, 2, 48_000 * 2, 16_384);
        let token = Uuid::new_v4();
        player
            .play(local_source(&wav), Uuid::new_v4(), Uuid::new_v4(), token)
            .unwrap();
        assert!(factory.wait_for_audio(Duration::from_secs(2)));
        factory.drain(4096);
        assert!(wait_until(
            || player.get_state() == PlayerState::Playing,
            Duration::from_secs(2)
        ));
        let mut events = Vec::new();
        factory.fail_output("simulated device disconnect");
        assert!(wait_for_event(&player, &mut events, Duration::from_secs(2), |events| {
            events.iter().any(|event| matches!(event, PlayerEvent::PlaybackFailed { session_token, .. } if *session_token == token))
        }));
        assert_eq!(player.get_state(), PlayerState::Error);
        assert!(events.iter().any(|event| matches!(event, PlayerEvent::PlaybackFailed { error_message, .. } if error_message.contains("simulated device disconnect"))));
        assert!(events.iter().any(|event| matches!(event, PlayerEvent::SessionTerminated { session_token } if *session_token == token)));

        let token2 = Uuid::new_v4();
        let opens_before = factory.opens();
        player
            .play(local_source(&wav), Uuid::new_v4(), Uuid::new_v4(), token2)
            .unwrap();
        assert!(wait_until(
            || factory.opens() > opens_before,
            Duration::from_secs(2)
        ));
        assert!(factory.wait_for_audio(Duration::from_secs(2)));
        factory.drain(4096);
        assert!(wait_until(
            || player.get_state() == PlayerState::Playing,
            Duration::from_secs(2)
        ));
        player.stop(token2);
    }
}
