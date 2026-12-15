use raptor_core::models::{PlaybackSource, PlayerState, PlayerEvent};
use crate::decoder::AudioDecoder;
use crate::eq::{Equalizer, Normalizer};
use raptor_core::models::AudioTuning;
use crate::ringbuf::{make_spsc, push_frames, pop_frames};
use crate::resample::LinearResampler;
use crate::channel::convert_channels;
use crossbeam_channel::{unbounded, Receiver, Sender, TryRecvError};
use std::sync::{Arc, Mutex};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, AtomicUsize, Ordering};
use std::path::PathBuf;
use std::thread;
use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use cpal::FromSample;
use uuid::Uuid;

#[derive(Debug)]
pub enum PlayerCommand {
    Play { source: PlaybackSource, track_id: Uuid, queue_entry_id: Uuid, session_token: Uuid },
    /// Restart the active track from `secs` seconds in. Implemented by
    /// re-opening the decoder and discarding the first `secs` of output.
    Seek { session_token: Uuid, secs: u64 },
    Pause { session_token: Uuid },
    Resume { session_token: Uuid },
    Stop { session_token: Uuid },
}

pub struct AudioPlayer {
    command_tx: Sender<PlayerCommand>,
    event_rx: Receiver<PlayerEvent>,
    state: Arc<Mutex<PlayerState>>,
    position_secs: Arc<Mutex<u64>>,
    /// Tracks the total duration of the currently loaded session so the UI can
    /// show a real "1:23 / 3:45" instead of "--:--" forever.
    duration_secs: Arc<Mutex<Option<u64>>>,
    /// Rings a flag when the queue has more tracks so the caller can advance.
    session_generation: Arc<AtomicU64>,
    tuning: Arc<Mutex<AudioTuning>>,
    /// Playback volume as an integer 0..=1000 (1000 = unity). Shared with the
    /// audio thread so the UI slider can change it without a queued command.
    volume: Arc<AtomicU32>,
    /// Set by `seek` and consumed by the next `play` to discard that many
    /// output frames before audio is heard (seek-by-discard).
    pending_skip: Arc<Mutex<Option<u64>>>,
}

impl AudioPlayer {
    pub fn new() -> Self {
        let (command_tx, command_rx) = unbounded();
        let (event_tx, event_rx) = unbounded();
        let command_tx_for_worker = command_tx.clone();
        let state = Arc::new(Mutex::new(PlayerState::Idle));
        let position_secs = Arc::new(Mutex::new(0));
        let duration_secs = Arc::new(Mutex::new(None));
        let session_generation = Arc::new(AtomicU64::new(0));
        let tuning = Arc::new(Mutex::new(AudioTuning::default()));
        let tuning_for_thread = Arc::clone(&tuning);
        let volume = Arc::new(AtomicU32::new(800));
        let volume_for_thread = Arc::clone(&volume);
        let pending_skip = Arc::new(Mutex::new(None));
        let pending_skip_for_thread = Arc::clone(&pending_skip);

        let state_clone = Arc::clone(&state);
        let pos_clone = Arc::clone(&position_secs);
        let dur_clone = Arc::clone(&duration_secs);
        let gen_clone = Arc::clone(&session_generation);

        thread::spawn(move || {
            Self::audio_worker_loop(
                command_rx,
                command_tx_for_worker,
                event_tx,
                state_clone,
                pos_clone,
                dur_clone,
                gen_clone,
                tuning_for_thread,
                volume_for_thread,
                pending_skip_for_thread,
            );
        });

        Self { command_tx, event_rx, state, position_secs, duration_secs, session_generation, tuning, volume, pending_skip }
    }

    pub fn play(&self, source: PlaybackSource, track_id: Uuid, queue_entry_id: Uuid, session_token: Uuid) -> Result<(), String> {
        self.command_tx
            .send(PlayerCommand::Play { source, track_id, queue_entry_id, session_token })
            .map_err(|e| e.to_string())?;
        Ok(())
    }

    pub fn pause(&self, session_token: Uuid) {
        let _ = self.command_tx.send(PlayerCommand::Pause { session_token });
    }

    pub fn resume(&self, session_token: Uuid) {
        let _ = self.command_tx.send(PlayerCommand::Resume { session_token });
    }

    pub fn stop(&self, session_token: Uuid) {
        let _ = self.command_tx.send(PlayerCommand::Stop { session_token });
    }

    /// Seek the active track to `secs` seconds in. Restarts the session and
    /// discards the initial output, so the first moment heard is the target.
    /// Returns immediately; the actual restart happens on the audio worker.
    pub fn seek(&self, session_token: Uuid, secs: u64) {
        let _ = self.command_tx.send(PlayerCommand::Seek { session_token, secs });
    }

    pub fn get_state(&self) -> PlayerState {
        *self.state.lock().unwrap()
    }

    pub fn get_position_secs(&self) -> u64 {
        *self.position_secs.lock().unwrap()
    }

    pub fn set_tuning(&self, tuning: AudioTuning) {
        *self.tuning.lock().unwrap() = tuning;
    }

    /// Set playback volume as a percentage 0..=100 (clamped). 100 = unity.
    pub fn set_volume(&self, percent: u32) {
        let clamped = percent.min(100);
        self.volume.store(clamped * 10, Ordering::Release);
    }

    /// Current volume percentage 0..=100.
    pub fn get_volume(&self) -> u32 {
        self.volume.load(Ordering::Acquire) / 10
    }

    pub fn get_duration_secs(&self) -> Option<u64> {
        *self.duration_secs.lock().unwrap()
    }

    pub fn current_session_generation(&self) -> u64 {
        self.session_generation.load(Ordering::SeqCst)
    }

    pub fn poll_events(&self) -> Vec<PlayerEvent> {
        let mut events = Vec::new();
        while let Ok(ev) = self.event_rx.try_recv() {
            events.push(ev);
        }
        events
    }

    /// Resolve a PlaybackSource to a local path that can be handed to
    /// `AudioDecoder`. Local files pass through; a `RemoteStream` tagged with
    /// provider_id "url" carries the stream URL in `provider_track_id` and is
    /// downloaded to a temp file first. Returns the temp path (caller must not
    /// delete it while playback runs).
    pub fn resolve_playable_path(source: &PlaybackSource) -> Result<PathBuf, String> {
        match source {
            PlaybackSource::LocalFile { path } => Ok(path.clone()),
            PlaybackSource::RemoteStream {
                provider_id,
                provider_track_id,
            } if provider_id == "url" => Self::download_to_temp(provider_track_id),
            PlaybackSource::RemoteStream { provider_id, .. } => Err(format!(
                "remote provider '{}' is not configured",
                provider_id
            )),
            PlaybackSource::Unknown { raw_type } => Err(format!("unknown source type '{raw_type}'")),
        }
    }

    /// Download `url` to a temp file and return its path. Requires network
    /// access; a non-2xx response or IO failure is returned as an error string.
    fn download_to_temp(url: &str) -> Result<PathBuf, String> {
        let resp = reqwest::blocking::get(url)
            .map_err(|e| format!("request failed: {e}"))?;
        if !resp.status().is_success() {
            return Err(format!("download returned {}", resp.status()));
        }
        let bytes = resp
            .bytes()
            .map_err(|e| format!("reading body failed: {e}"))?;
        let ext = url
            .rsplit_once('.')
            .and_then(|(_, e)| e.split('?').next())
            .filter(|e| e.len() <= 5 && e.chars().all(|c| c.is_ascii_alphanumeric()))
            .map(|e| e.to_string())
            .unwrap_or_else(|| "bin".to_string());
        let id = uuid::Uuid::new_v4();
        let mut path = std::env::temp_dir();
        path.push(format!("raptor_remote_{id}.{ext}"));
        std::fs::write(&path, &bytes).map_err(|e| format!("writing temp file failed: {e}"))?;
        Ok(path)
    }

    #[allow(clippy::too_many_arguments)]
    fn audio_worker_loop(
        rx: Receiver<PlayerCommand>,
        command_tx: Sender<PlayerCommand>,
        event_tx: Sender<PlayerEvent>,
        state: Arc<Mutex<PlayerState>>,
        position_secs: Arc<Mutex<u64>>,
        duration_secs: Arc<Mutex<Option<u64>>>,
        _session_generation: Arc<AtomicU64>,
        tuning: Arc<Mutex<AudioTuning>>,
        volume: Arc<AtomicU32>,
        pending_skip: Arc<Mutex<Option<u64>>>,
    ) {
        let host = cpal::default_host();
        let is_paused_shared = Arc::new(AtomicBool::new(false));
        let mut active_session_token: Option<Uuid> = None;
        // The most recently played source/entry, so seek can restart it.
        let mut last_play: Option<(PlaybackSource, Uuid, Uuid)> = None;

        while let Ok(cmd) = rx.recv() {
            // Seek: restart the active track from the target by recording the
            // skip and re-issuing a Play with a fresh session token.
            if let PlayerCommand::Seek { session_token, secs } = &cmd {
                if active_session_token == Some(*session_token) {
                    *pending_skip.lock().unwrap() = Some(*secs);
                    if let Some((source, track_id, entry)) = last_play.clone() {
                        let new_token = Uuid::new_v4();
                        let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token: *session_token });
                        // Re-queue a Play of the same source with the skip set.
                        let _ = command_tx.send(PlayerCommand::Play {
                            source,
                            track_id,
                            queue_entry_id: entry,
                            session_token: new_token,
                        });
                        active_session_token = Some(new_token);
                    }
                    continue;
                }
            }
            let (mut active_source, mut active_track_id, mut active_queue_entry_id, session_token) = match cmd {
                PlayerCommand::Seek { .. } => {
                    // Handled by the pre-match block above; defensive no-op.
                    continue;
                }
                    PlayerCommand::Seek { .. } => {
                        // Handled by the pre-match block above; defensive no-op.
                        continue;
                    }
                    PlayerCommand::Play { source, track_id, queue_entry_id, session_token } => {
                    last_play = Some((source.clone(), track_id, queue_entry_id));
                    active_session_token = Some(session_token);
                    (source, track_id, queue_entry_id, session_token)
                }
                PlayerCommand::Stop { session_token } => {
                    if Some(session_token) == active_session_token {
                        *state.lock().unwrap() = PlayerState::Idle;
                        let _ = event_tx.send(PlayerEvent::Stopped { session_token });
                        let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token });
                        active_session_token = None;
                    }
                    continue;
                }
                PlayerCommand::Pause { session_token } => {
                    if Some(session_token) == active_session_token {
                        is_paused_shared.store(true, Ordering::Release);
                        *state.lock().unwrap() = PlayerState::Paused;
                        let _ = event_tx.send(PlayerEvent::Paused { session_token });
                    }
                    continue;
                }
                PlayerCommand::Resume { session_token } => {
                    if Some(session_token) == active_session_token {
                        is_paused_shared.store(false, Ordering::Release);
                        *state.lock().unwrap() = PlayerState::Playing;
                        let _ = event_tx.send(PlayerEvent::Resumed { session_token });
                    }
                    continue;
                }
            };

            'play_session: loop {
                *state.lock().unwrap() = PlayerState::Loading;
                is_paused_shared.store(false, Ordering::Release);
                *position_secs.lock().unwrap() = 0;
                *duration_secs.lock().unwrap() = None;

                let device = match host.default_output_device() {
                    Some(d) => d,
                    None => {
                        *state.lock().unwrap() = PlayerState::Error;
                        let _ = event_tx.send(PlayerEvent::PlaybackFailed {
                            session_token,
                            error_message: "No default audio output device available".into(),
                        });
                        let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token });
                        active_session_token = None;
                        break 'play_session;
                    }
                };

                // Resolve the source to a playable local path: local files pass
                // through, remote provider streams with provider_id "url" are
                // downloaded to a temp file first.
                let path = match Self::resolve_playable_path(&active_source) {
                    Ok(p) => p,
                    Err(e) => {
                        *state.lock().unwrap() = PlayerState::Error;
                        let _ = event_tx.send(PlayerEvent::PlaybackFailed {
                            session_token,
                            error_message: e,
                        });
                        let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token });
                        active_session_token = None;
                        break 'play_session;
                    }
                };

                let mut decoder = match AudioDecoder::new(&path) {
                    Ok(mut dec) => {
                        let known = dec.duration_secs();
                        if let Some(d) = known {
                            *duration_secs.lock().unwrap() = Some(d);
                        }
                        dec
                    }
                    Err(e) => {
                        *state.lock().unwrap() = PlayerState::Error;
                        let _ = event_tx.send(PlayerEvent::PlaybackFailed { session_token, error_message: e });
                        let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token });
                        active_session_token = None;
                        break 'play_session;
                    }
                };

                let config = match device.default_output_config() {
                    Ok(c) => c,
                    Err(e) => {
                        *state.lock().unwrap() = PlayerState::Error;
                        let _ = event_tx.send(PlayerEvent::PlaybackFailed { session_token, error_message: e.to_string() });
                        let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token });
                        active_session_token = None;
                        break 'play_session;
                    }
                };

                let target_channels = config.channels() as usize;
                let target_sample_rate = config.sample_rate().0;
                // Seek target for this session (0 = play from the start).
                let skip_frames = {
                    let secs = pending_skip.lock().unwrap().take().unwrap_or(0);
                    secs.saturating_mul(target_sample_rate as u64)
                };
                let produced_frames = Arc::new(AtomicU64::new(0));
                let decoder_sample_rate = decoder.sample_rate();
                let decoder_channels = decoder.channels();

                let tuning_now = {
                    let t = tuning.lock().unwrap();
                    t.clone()
                };
                let mut equalizer = Equalizer::new(target_sample_rate, tuning_now.eq_db);
                // Loudness normalisation uses a running estimate: the first chunk
                // sets the gain, later chunks refine it, so short tracks still get
                // a sensible level. When normalisation is off the gain stays 1.0.
                let normalize_gain: Arc<Mutex<Option<f32>>> =
                    Arc::new(Mutex::new(if tuning_now.normalize_rms_db.is_some() { None } else { None }));
                let normalize_target = tuning_now.normalize_rms_db;
                let normalize_ceiling = tuning_now.normalize_ceiling_db;
                let preamp = 10f32.powf(tuning_now.preamp_db / 20.0);

                let mut resampler = match LinearResampler::new(decoder_channels, decoder_sample_rate, target_sample_rate) {
                    Ok(r) => r,
                    Err(e) => {
                        *state.lock().unwrap() = PlayerState::Error;
                        let _ = event_tx.send(PlayerEvent::PlaybackFailed { session_token, error_message: e });
                        let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token });
                        active_session_token = None;
                        break 'play_session;
                    }
                };

                let (mut producer, mut consumer) = make_spsc(65536);
                let (err_tx, err_rx) = unbounded::<cpal::StreamError>();
                let err_tx_cb = err_tx.clone();
                let err_fn = move |err| {
                    let _ = err_tx_cb.send(err);
                };

                let consumed_fractional_accumulator = Arc::new(AtomicU64::new(0));
                let samples_written = Arc::new(AtomicUsize::new(0));
                let samples_read = Arc::new(AtomicUsize::new(0));

                let acc_cb = Arc::clone(&consumed_fractional_accumulator);
                let is_paused_cb = Arc::clone(&is_paused_shared);
                let written_cb = Arc::clone(&samples_written);
                let read_cb = Arc::clone(&samples_read);
                let volume_cb = Arc::clone(&volume);

                let frame_chunk_frames = 1024;
                let sample_chunk_size = frame_chunk_frames * target_channels;

                let sample_format = config.sample_format();
                let stream_result = match sample_format {
                    cpal::SampleFormat::F32 => {
                        let cfg: cpal::StreamConfig = config.into();
                        device.build_output_stream(
                            &cfg,
                            move |data: &mut [f32], _: &cpal::OutputCallbackInfo| {
                                if is_paused_cb.load(Ordering::Acquire) {
                                    data.fill(0.0);
                                } else {
                                    let read_count = pop_frames(&mut consumer, data, target_channels);
                                    let gain = volume_cb.load(Ordering::Acquire) as f32 / 1000.0;
                                    if gain != 1.0 {
                                        for s in data.iter_mut().take(read_count) {
                                            *s *= gain;
                                        }
                                    }
                                    data[read_count..].fill(0.0);
                                    if read_count > 0 {
                                        read_cb.fetch_add(read_count, Ordering::Relaxed);
                                        let frames_played = read_count / target_channels;
                                        acc_cb.fetch_add(frames_played as u64, Ordering::Relaxed);
                                    }
                                }
                            },
                            err_fn,
                            None,
                        )
                    }
                    cpal::SampleFormat::I16 => {
                        let cfg: cpal::StreamConfig = config.into();
                        let acc_cb_i16 = Arc::clone(&consumed_fractional_accumulator);
                        let is_paused_i16 = Arc::clone(&is_paused_shared);
                        let read_cb_i16 = Arc::clone(&samples_read);
                        let volume_cb_i16 = Arc::clone(&volume);
                        let mut temp_buf = vec![0.0f32; sample_chunk_size];
                        device.build_output_stream(
                            &cfg,
                            move |data: &mut [i16], _: &cpal::OutputCallbackInfo| {
                                if is_paused_i16.load(Ordering::Acquire) {
                                    data.fill(0);
                                } else {
                                    let mut offset = 0;
                                    let mut total_read = 0;
                                    while offset < data.len() {
                                        let chunk = std::cmp::min(data.len() - offset, temp_buf.len());
                                        let n = pop_frames(&mut consumer, &mut temp_buf[..chunk], target_channels);
                                        if n == 0 {
                                            data[offset..].fill(0);
                                            break;
                                        }
                                        let gain = volume_cb_i16.load(Ordering::Acquire) as f32 / 1000.0;
                                        if gain != 1.0 {
                                            for s in temp_buf.iter_mut().take(n) {
                                                *s *= gain;
                                            }
                                        }
                                        for i in 0..n {
                                            data[offset + i] = <i16 as cpal::FromSample<f32>>::from_sample_(temp_buf[i]);
                                        }
                                        offset += n;
                                        total_read += n;
                                    }
                                    if total_read > 0 {
                                        read_cb_i16.fetch_add(total_read, Ordering::Relaxed);
                                        let frames_played = total_read / target_channels;
                                        acc_cb_i16.fetch_add(frames_played as u64, Ordering::Relaxed);
                                    }
                                }
                            },
                            err_fn,
                            None,
                        )
                    }
                    cpal::SampleFormat::U16 => {
                        let cfg: cpal::StreamConfig = config.into();
                        let acc_cb_u16 = Arc::clone(&consumed_fractional_accumulator);
                        let is_paused_u16 = Arc::clone(&is_paused_shared);
                        let read_cb_u16 = Arc::clone(&samples_read);
                        let volume_cb_u16 = Arc::clone(&volume);
                        let mut temp_buf = vec![0.0f32; sample_chunk_size];
                        device.build_output_stream(
                            &cfg,
                            move |data: &mut [u16], _: &cpal::OutputCallbackInfo| {
                                if is_paused_u16.load(Ordering::Acquire) {
                                    data.fill(0);
                                } else {
                                    let mut offset = 0;
                                    let mut total_read = 0;
                                    while offset < data.len() {
                                        let chunk = std::cmp::min(data.len() - offset, temp_buf.len());
                                        let n = pop_frames(&mut consumer, &mut temp_buf[..chunk], target_channels);
                                        if n == 0 {
                                            data[offset..].fill(0);
                                            break;
                                        }
                                        let gain = volume_cb_u16.load(Ordering::Acquire) as f32 / 1000.0;
                                        if gain != 1.0 {
                                            for s in temp_buf.iter_mut().take(n) {
                                                *s *= gain;
                                            }
                                        }
                                        for i in 0..n {
                                            data[offset + i] = <u16 as cpal::FromSample<f32>>::from_sample_(temp_buf[i]);
                                        }
                                        offset += n;
                                        total_read += n;
                                    }
                                    if total_read > 0 {
                                        read_cb_u16.fetch_add(total_read, Ordering::Relaxed);
                                        let frames_played = total_read / target_channels;
                                        acc_cb_u16.fetch_add(frames_played as u64, Ordering::Relaxed);
                                    }
                                }
                            },
                            err_fn,
                            None,
                        )
                    }
                    _ => {
                        *state.lock().unwrap() = PlayerState::Error;
                        let _ = event_tx.send(PlayerEvent::PlaybackFailed { session_token, error_message: "Unsupported sample format".into() });
                        let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token });
                        active_session_token = None;
                        break 'play_session;
                    }
                };

                let stream = match stream_result {
                    Ok(s) => s,
                    Err(e) => {
                        *state.lock().unwrap() = PlayerState::Error;
                        let _ = event_tx.send(PlayerEvent::PlaybackFailed { session_token, error_message: e.to_string() });
                        let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token });
                        active_session_token = None;
                        break 'play_session;
                    }
                };

                if stream.play().is_err() {
                    *state.lock().unwrap() = PlayerState::Error;
                    let _ = event_tx.send(PlayerEvent::PlaybackFailed { session_token, error_message: "Failed to start audio stream".into() });
                    let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token });
                    active_session_token = None;
                    break 'play_session;
                }

                *state.lock().unwrap() = PlayerState::Playing;
                let _ = event_tx.send(PlayerEvent::SessionStarted {
                    session_token,
                    track_id: active_track_id,
                    queue_entry_id: active_queue_entry_id,
                });

                let mut eof_reached = false;

                'decode_loop: loop {
                    if let Ok(_err) = err_rx.try_recv() {
                        drop(stream);
                        *state.lock().unwrap() = PlayerState::Error;
                        let _ = event_tx.send(PlayerEvent::PlaybackFailed { session_token, error_message: "Output stream error".into() });
                        let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token });
                        active_session_token = None;
                        break 'play_session;
                    }

                    match rx.try_recv() {
                        Ok(PlayerCommand::Stop { session_token: cmd_token }) => {
                            if cmd_token == session_token {
                                drop(stream);
                                *state.lock().unwrap() = PlayerState::Idle;
                                let _ = event_tx.send(PlayerEvent::Stopped { session_token });
                                let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token });
                                active_session_token = None;
                                break 'play_session;
                            }
                        }
                        Ok(PlayerCommand::Pause { session_token: cmd_token }) => {
                            if cmd_token == session_token {
                                is_paused_shared.store(true, Ordering::Release);
                                *state.lock().unwrap() = PlayerState::Paused;
                                let _ = event_tx.send(PlayerEvent::Paused { session_token });
                            }
                        }
                        Ok(PlayerCommand::Resume { session_token: cmd_token }) => {
                            if cmd_token == session_token {
                                is_paused_shared.store(false, Ordering::Release);
                                *state.lock().unwrap() = PlayerState::Playing;
                                let _ = event_tx.send(PlayerEvent::Resumed { session_token });
                            }
                        }
                        Ok(PlayerCommand::Play { source, track_id, queue_entry_id, session_token: new_token }) => {
                            drop(stream);
                            let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token });
                            active_source = source;
                            active_track_id = track_id;
                            active_queue_entry_id = queue_entry_id;
                            active_session_token = Some(new_token);
                            break 'play_session;
                        }
                        Ok(PlayerCommand::Seek { .. }) => {
                            // The outer loop already handled the seek by
                            // re-queueing a Play; ignore any duplicate here.
                        }
                        Err(TryRecvError::Empty) => {}
                        Err(TryRecvError::Disconnected) => {
                            drop(stream);
                            return;
                        }
                    }

                    let total_frames = consumed_fractional_accumulator.load(Ordering::Relaxed);
                    if target_sample_rate > 0 {
                        *position_secs.lock().unwrap() = total_frames / target_sample_rate as u64;
                    }

                    if is_paused_shared.load(Ordering::Acquire) {
                        thread::sleep(std::time::Duration::from_millis(50));
                        continue;
                    }

                    if !eof_reached {
                        match decoder.next_packet_samples() {
                            Ok(Some(raw_samples)) => {
                                let mut resampled = Vec::new();
                                if let Err(e) = resampler.process(&raw_samples, &mut resampled) {
                                    *state.lock().unwrap() = PlayerState::Error;
                                    let _ = event_tx.send(PlayerEvent::PlaybackFailed { session_token, error_message: e });
                                    let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token });
                                    active_session_token = None;
                                    break 'play_session;
                                }

                                let mut mapped = Vec::new();
                                if let Err(e) = convert_channels(&resampled, decoder_channels, target_channels, &mut mapped) {
                                    *state.lock().unwrap() = PlayerState::Error;
                                    let _ = event_tx.send(PlayerEvent::PlaybackFailed { session_token, error_message: e });
                                    let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token });
                                    active_session_token = None;
                                    break 'play_session;
                                }

                                let frame_size = target_channels;
                                let aligned_len = (mapped.len() / frame_size) * frame_size;
                                let mut final_chunk: Vec<f32> = mapped[..aligned_len].to_vec();
                                // EQ per sample.
                                for sample in final_chunk.iter_mut() {
                                    *sample = equalizer.process(*sample);
                                }
                                // Loudness gain: estimate from this chunk, update the
                                // running gain, then apply preamp + gain.
                                if let Some(target_db) = normalize_target {
                                    let rms = {
                                        let n = final_chunk.len().max(1) as f32;
                                        (final_chunk.iter().map(|s| s * s).sum::<f32>() / n).sqrt()
                                    };
                                    let peak = final_chunk.iter().map(|s| s.abs()).fold(0f32, f32::max);
                                    let target = 10f32.powf(target_db / 20.0);
                                    let ceiling = 10f32.powf(normalize_ceiling / 20.0);
                                    let mut gain = if rms > 1e-6 { (target / rms).ln() } else { 0.0 };
                                    if peak > 1e-6 {
                                        gain = gain.min((ceiling / peak).ln());
                                    }
                                    let mut g = normalize_gain.lock().unwrap();
                                    // Smooth toward the measured gain to avoid jumps.
                                    let measured = gain.exp();
                                    *g = Some(match *g {
                                        Some(prev) => (prev * 0.7 + measured * 0.3).clamp(0.25, 4.0),
                                        None => measured.clamp(0.25, 4.0),
                                    });
                                }
                                let gain = normalize_gain.lock().unwrap().unwrap_or(1.0);
                                for sample in final_chunk.iter_mut() {
                                    *sample *= gain * preamp;
                                }

let mut pushed = 0;
                // Seek-by-discard: don't feed the output until the decoded
                // output reaches the seek target, then play from there.
                let skip_target = skip_frames;
                let produced = produced_frames.clone();
                while pushed < final_chunk.len() {
                    let chunk_len = final_chunk.len() - pushed;
                    let already = produced.load(Ordering::Relaxed);
                    if already < skip_target {
                        // Count the whole chunk as produced but hold it back.
                        produced.store(already + chunk_len as u64, Ordering::Relaxed);
                        pushed += chunk_len;
                        continue;
                    }
                                    if let Ok(_err) = err_rx.try_recv() {
                                        drop(stream);
                                        *state.lock().unwrap() = PlayerState::Error;
                                        let _ = event_tx.send(PlayerEvent::PlaybackFailed { session_token, error_message: "Output stream error".into() });
                                        let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token });
                                        active_session_token = None;
                                        break 'play_session;
                                    }
                                    if let Ok(cmd) = rx.try_recv() {
                                        match cmd {
                                            PlayerCommand::Stop { session_token: cmd_token } => {
                                                if cmd_token == session_token {
                                                    drop(stream);
                                                    *state.lock().unwrap() = PlayerState::Idle;
                                                    let _ = event_tx.send(PlayerEvent::Stopped { session_token });
                                                    let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token });
                                                    active_session_token = None;
                                                    break 'play_session;
                                                }
                                            }
                                            PlayerCommand::Seek { .. } => {}
                                            PlayerCommand::Seek { .. } => {}
                                PlayerCommand::Pause { session_token: cmd_token } => {
                                                if cmd_token == session_token {
                                                    is_paused_shared.store(true, Ordering::Release);
                                                    *state.lock().unwrap() = PlayerState::Paused;
                                                    let _ = event_tx.send(PlayerEvent::Paused { session_token });
                                                }
                                            }
                                            PlayerCommand::Resume { session_token: cmd_token } => {
                                                if cmd_token == session_token {
                                                    is_paused_shared.store(false, Ordering::Release);
                                                    *state.lock().unwrap() = PlayerState::Playing;
                                                    let _ = event_tx.send(PlayerEvent::Resumed { session_token });
                                                }
                                            }
                                            PlayerCommand::Play { source, track_id, queue_entry_id, session_token: new_token } => {
                                                drop(stream);
                                                let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token });
                                                active_source = source;
                                                active_track_id = track_id;
                                                active_queue_entry_id = queue_entry_id;
                                                active_session_token = Some(new_token);
                                                break 'play_session;
                                            }
                                        }
                                    }

                                    let n = push_frames(&mut producer, &final_chunk[pushed..], target_channels);
                                    if n > 0 {
                                        written_cb.fetch_add(n, Ordering::Relaxed);
                                        pushed += n;
                                    } else {
                                        thread::sleep(std::time::Duration::from_millis(2));
                                    }
                                }
                            }
                            Ok(None) => {
                                let mut flushed = Vec::new();
                                resampler.flush(&mut flushed);
                                let mut mapped_flush = Vec::new();
                                match convert_channels(&flushed, decoder_channels, target_channels, &mut mapped_flush) {
                                    Ok(()) => {
                                        let frame_size = target_channels;
                                        let aligned_len = (mapped_flush.len() / frame_size) * frame_size;
                                        let final_flush_chunk = &mapped_flush[..aligned_len];

                                        let mut pushed = 0;
                                        while pushed < final_flush_chunk.len() {
                                            if let Ok(_err) = err_rx.try_recv() {
                                                drop(stream);
                                                *state.lock().unwrap() = PlayerState::Error;
                                                let _ = event_tx.send(PlayerEvent::PlaybackFailed { session_token, error_message: "Output stream error".into() });
                                                let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token });
                                                active_session_token = None;
                                                break 'play_session;
                                            }
                                            if let Ok(cmd) = rx.try_recv() {
                                                match cmd {
                                                    PlayerCommand::Stop { session_token: cmd_token } => {
                                                        if cmd_token == session_token {
                                                            drop(stream);
                                                            *state.lock().unwrap() = PlayerState::Idle;
                                                            let _ = event_tx.send(PlayerEvent::Stopped { session_token });
                                                            let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token });
                                                            active_session_token = None;
                                                            break 'play_session;
                                                        }
                                                    }
                                                    PlayerCommand::Play { source, track_id, queue_entry_id, session_token: new_token } => {
                                                        drop(stream);
                                                        let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token });
                                                        active_source = source;
                                                        active_track_id = track_id;
                                                        active_queue_entry_id = queue_entry_id;
                                                        active_session_token = Some(new_token);
                                                        break 'play_session;
                                                    }
                                                    _ => {}
                                                }
                                            }
                                            let n = push_frames(&mut producer, &final_flush_chunk[pushed..], target_channels);
                                            if n > 0 {
                                                written_cb.fetch_add(n, Ordering::Relaxed);
                                                pushed += n;
                                            } else {
                                                thread::sleep(std::time::Duration::from_millis(2));
                                            }
                                        }
                                    }
                                    Err(e) => {
                                        drop(stream);
                                        *state.lock().unwrap() = PlayerState::Error;
                                        let _ = event_tx.send(PlayerEvent::PlaybackFailed { session_token, error_message: e });
                                        let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token });
                                        active_session_token = None;
                                        break 'play_session;
                                    }
                                }
                                eof_reached = true;
                            }
                            Err(e) => {
                                drop(stream);
                                *state.lock().unwrap() = PlayerState::Error;
                                let _ = event_tx.send(PlayerEvent::PlaybackFailed { session_token, error_message: e });
                                let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token });
                                active_session_token = None;
                                break 'play_session;
                            }
                        }
                    } else {
                        if let Ok(_err) = err_rx.try_recv() {
                            drop(stream);
                            *state.lock().unwrap() = PlayerState::Error;
                            let _ = event_tx.send(PlayerEvent::PlaybackFailed { session_token, error_message: "Output stream error".into() });
                            let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token });
                            active_session_token = None;
                            break 'play_session;
                        }
                        if let Ok(cmd) = rx.try_recv() {
                            match cmd {
                                PlayerCommand::Stop { session_token: cmd_token } => {
                                    if cmd_token == session_token {
                                        drop(stream);
                                        *state.lock().unwrap() = PlayerState::Idle;
                                        let _ = event_tx.send(PlayerEvent::Stopped { session_token });
                                        let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token });
                                        active_session_token = None;
                                        break 'play_session;
                                    }
                                }
                                PlayerCommand::Play { source, track_id, queue_entry_id, session_token: new_token } => {
                                    drop(stream);
                                    let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token });
                                    active_source = source;
                                    active_track_id = track_id;
                                    active_queue_entry_id = queue_entry_id;
                                    active_session_token = Some(new_token);
                                    break 'play_session;
                                }
                                PlayerCommand::Seek { .. } => {}
                                PlayerCommand::Pause { session_token: cmd_token } => {
                                    if cmd_token == session_token {
                                        is_paused_shared.store(true, Ordering::Release);
                                        *state.lock().unwrap() = PlayerState::Paused;
                                        let _ = event_tx.send(PlayerEvent::Paused { session_token });
                                    }
                                }
                                PlayerCommand::Resume { session_token: cmd_token } => {
                                    if cmd_token == session_token {
                                        is_paused_shared.store(false, Ordering::Release);
                                        *state.lock().unwrap() = PlayerState::Playing;
                                        let _ = event_tx.send(PlayerEvent::Resumed { session_token });
                                    }
                                }
                            }
                        }

                        // The decoder produced its last packet. Only report EOF
                        // once the ring is fully drained, otherwise the tail is
                        // cut short and playback stops before the track ends.
                        if eof_reached && samples_read.load(Ordering::Relaxed) >= samples_written.load(Ordering::Relaxed) && samples_read.load(Ordering::Relaxed) > 0 {
                            thread::sleep(std::time::Duration::from_millis(60));
                            let _ = event_tx.send(PlayerEvent::NaturalEof { session_token, queue_entry_id: active_queue_entry_id });
                            let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token });
                            drop(stream);
                            *state.lock().unwrap() = PlayerState::Idle;
                            active_session_token = None;
                            break 'play_session;
                        }
                        thread::sleep(std::time::Duration::from_millis(15));
                    }
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use raptor_core::models::PlaybackSource;
    use std::path::PathBuf;

    #[test]
    fn test_player_lifecycle_and_session_validation() {
        let player = AudioPlayer::new();
        assert_eq!(player.get_state(), PlayerState::Idle);

        let token1 = Uuid::new_v4();
        let token2 = Uuid::new_v4();

        player.pause(token1);
        player.resume(token1);
        player.stop(token1);

        let fake_source = PlaybackSource::LocalFile { path: PathBuf::from("nonexistent.wav") };
        let track_id = Uuid::new_v4();
        let queue_entry_id = Uuid::new_v4();

        assert!(player.play(fake_source.clone(), track_id, queue_entry_id, token2).is_ok());
        std::thread::sleep(std::time::Duration::from_millis(50));

        let events = player.poll_events();
        assert!(!events.is_empty() || player.get_state() == PlayerState::Error);
    }

    #[test]
    fn seek_sends_command_without_panicking() {
        let player = AudioPlayer::new();
        let token = Uuid::new_v4();
        // seek on an idle session should be a no-op command, not a panic.
        player.seek(token, 12);
        player.stop(token);
        // Give the worker a moment to process; it must not crash.
        std::thread::sleep(std::time::Duration::from_millis(50));
        let _ = player.poll_events();
    }
}
