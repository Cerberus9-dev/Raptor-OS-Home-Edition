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
use std::collections::hash_map::DefaultHasher;
use std::collections::HashSet;
use std::hash::{Hash, Hasher};
use std::path::PathBuf;
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex};
use std::thread;
use uuid::Uuid;

pub use crate::engine::LOAD_TIMEOUT;

/// The default skip interval in seconds. Forward and backward skip by this
/// amount. The value is configurable at runtime through `set_skip_interval`.
pub const DEFAULT_SKIP_INTERVAL_SECS: f64 = 15.0;

/// Target of a relative skip: keeps the fractional current position and
/// clamps to `[0, duration]` when the duration is known.
fn skip_target_secs(current: f64, delta: f64, duration: Option<u64>) -> f64 {
    let target = (current + delta).max(0.0);
    duration
        .map(|value| target.min(value as f64))
        .unwrap_or(target)
}

/// Per-user offline library: downloaded music that stays on disk and can be
/// played instantly without downloading again. Kept apart from the bounded
/// prefetch cache so a saved track survives a reboot.
fn offline_library_dir() -> PathBuf {
    let data_root = std::env::var_os("XDG_DATA_HOME")
        .map(PathBuf::from)
        .filter(|path| path.is_absolute())
        .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".local").join("share")))
        .unwrap_or_else(std::env::temp_dir);
    data_root.join("raptor-music").join("offline")
}

fn prefetch_hash(key: &str) -> String {
    let mut hasher = DefaultHasher::new();
    key.hash(&mut hasher);
    format!("{:016x}", hasher.finish())
}

/// Download a remote track into the persistent offline library and return the
/// path of the finished file. Repeated downloads of the same provider track
/// reuse the existing file. Unsafe URLs are refused by the same resolver the
/// player uses.
pub fn download_track_to_offline(source: &PlaybackSource) -> Result<PathBuf, String> {
    let key = remote_source_key(source)
        .ok_or_else(|| "Only online streams can be downloaded for offline".to_string())?;
    let dir = offline_library_dir();
    std::fs::create_dir_all(&dir)
        .map_err(|error| format!("Could not create the offline library: {error}"))?;
    let path = dir.join(format!("{}.bin", prefetch_hash(&key)));
    if path.is_file() && std::fs::metadata(&path).map(|info| info.len() > 0).unwrap_or(false) {
        return Ok(path);
    }
    let cancel = CancelToken::new();
    let file = crate::source::download_to_temp(source, &cancel)?;
    let size = std::fs::metadata(file.path()).map(|info| info.len()).unwrap_or(0);
    if size == 0 {
        return Err("The download produced an empty file".into());
    }
    // Persist atomically: write to a sibling temporary file, then rename, so
    // an interrupted download never looks complete on the next start.
    let tmp = dir.join(format!(".{}.part", prefetch_hash(&key)));
    file.persist(&tmp)
        .map_err(|error| format!("Could not keep the offline download: {}", error.error))?;
    if path.exists() {
        let _ = std::fs::remove_file(&path);
    }
    std::fs::rename(&tmp, &path)
        .map_err(|error| format!("Could not finalize the offline download: {error}"))?;
    Ok(path)
}

/// Wrap an offline-library path as a local source when a finished download
/// exists. Returns None when the track has not been downloaded offline.
pub fn offline_local_source(source: &PlaybackSource) -> Option<PlaybackSource> {
    let key = remote_source_key(source)?;
    let path = offline_library_dir().join(format!("{}.bin", prefetch_hash(&key)));
    (path.is_file() && std::fs::metadata(&path).map(|info| info.len() > 0).unwrap_or(false))
        .then_some(PlaybackSource::LocalFile { path })
}

pub struct AudioPlayer {
    command_tx: Sender<EngineCommand>,
    event_rx: Receiver<PlayerEvent>,
    state: Arc<Mutex<PlayerState>>,
    position_secs: Arc<std::sync::atomic::AtomicU64>,
    position_millis: Arc<std::sync::atomic::AtomicU64>,
    duration_secs: Arc<Mutex<Option<u64>>>,
    settings: AudioSettings,
    skip_interval: Arc<Mutex<f64>>,
    prefetch_inflight: Arc<Mutex<HashSet<String>>>,
}

impl AudioPlayer {
    pub fn new() -> Self {
        Self::with_output_factory(Arc::new(CpalOutputFactory))
    }

    /// Build a player around a custom output factory so playback pacing can be
    /// observed without depending on a sound card.
    pub(crate) fn with_output_factory(factory: Arc<dyn OutputFactory>) -> Self {
        let EngineChannels {
            command_tx,
            event_rx,
            state,
            position_secs,
            position_millis,
            duration_secs,
            settings,
        } = spawn_engine(factory);
        Self {
            command_tx,
            event_rx,
            state,
            position_secs,
            position_millis,
            duration_secs,
            settings,
            skip_interval: Arc::new(Mutex::new(DEFAULT_SKIP_INTERVAL_SECS)),
            prefetch_inflight: Arc::new(Mutex::new(HashSet::new())),
        }
    }

    /// Set the forward and backward skip interval in seconds (default 15).
    /// The current track keeps playing; the new value applies on the next skip.
    pub fn set_skip_interval(&self, seconds: f64) {
        if seconds.is_finite() && seconds > 0.0 {
            if let Ok(mut interval) = self.skip_interval.lock() {
                *interval = seconds.clamp(1.0, 600.0);
            }
        }
    }

    /// Current configured skip interval in seconds.
    pub fn skip_interval_secs(&self) -> f64 {
        self.skip_interval.lock().map(|value| *value).unwrap_or(DEFAULT_SKIP_INTERVAL_SECS)
    }

    /// Seek relative to the current position. Clamps to the track duration
    /// when it is known, so a skip past the end lands on the last frame.
    /// Repeated calls accumulate and can run continuously.
    pub fn skip_by(&self, delta_secs: f64, session_token: Uuid) {
        if !delta_secs.is_finite() {
            return;
        }
        // Use milliseconds so a skip keeps the fractional part of the current
        // position instead of dropping up to a second on every click.
        let current = self.position_millis.load(Ordering::Relaxed) as f64 / 1000.0;
        let duration = self.get_duration_secs();
        let target = skip_target_secs(current, delta_secs, duration);
        self.seek(target, session_token);
    }

    /// Skip forward by the configured interval.
    pub fn skip(&self, session_token: Uuid) {
        self.skip_by(self.skip_interval_secs(), session_token);
    }

    /// Skip backward by the configured interval.
    pub fn skip_back(&self, session_token: Uuid) {
        self.skip_by(-self.skip_interval_secs(), session_token);
    }

    /// Download an online track into the persistent offline library.
    pub fn download_for_offline(&self, source: &PlaybackSource) -> Result<PathBuf, String> {
        download_track_to_offline(source)
    }

    /// Return a local source for a track that is already in the offline library.
    pub fn offline_source(&self, source: &PlaybackSource) -> Option<PlaybackSource> {
        offline_local_source(source)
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

    /// Playback position in milliseconds. Relative skips use this to avoid
    /// losing the fractional second of the current position.
    pub fn get_position_millis(&self) -> u64 {
        self.position_millis.load(Ordering::Relaxed)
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
