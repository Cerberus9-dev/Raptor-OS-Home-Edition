use uuid::Uuid;
use std::path::PathBuf;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PlaybackSource {
    LocalFile { path: PathBuf },
    RemoteStream { provider_id: String, provider_track_id: String },
    Unknown { raw_type: String },
}

#[derive(Debug, Clone, PartialEq)]
pub struct Track {
    pub id: Uuid,
    pub title: String,
    pub artist: String,
    pub album: Option<String>,
    pub duration_secs: Option<u64>,
    pub source: PlaybackSource,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PlayerState {
    Idle,
    Loading,
    Playing,
    Paused,
    Buffering,
    Error,
}

#[derive(Debug, Clone, PartialEq)]
pub enum PlayerEvent {
    SessionStarted { session_token: Uuid, track_id: Uuid, queue_entry_id: Uuid },
    Paused { session_token: Uuid },
    Resumed { session_token: Uuid },
    Stopped { session_token: Uuid },
    PlaybackFailed { session_token: Uuid, error_message: String },
    NaturalEof { session_token: Uuid, queue_entry_id: Uuid },
    SessionTerminated { session_token: Uuid },
}

/// Audio engine tuning. Every field maps to real DSP behaviour in
/// `raptor-audio::eq` / `raptor-audio::player`, not just a label.
#[derive(Debug, Clone, PartialEq)]
pub struct AudioTuning {
    /// Preamp / postamp in dB applied after channel conversion.
    pub preamp_db: f32,
    /// Loudness normalisation target in dBFS RMS (e.g. -18 for Spotify-like).
    /// `None` disables normalisation.
    pub normalize_rms_db: Option<f32>,
    /// True peak ceiling used by the normaliser in dBFS.
    pub normalize_ceiling_db: f32,
    /// Per-band EQ gains in dB: low, low-mid, mid, high-mid, high.
    pub eq_db: [f32; 5],
    /// Seconds of crossfade between consecutive tracks (0 = gapless).
    pub crossfade_secs: f32,
    /// Replay gain / loudness scanning offloaded to a background task.
    pub scan_loudness: bool,
}

impl Default for AudioTuning {
    fn default() -> Self {
        Self {
            preamp_db: 0.0,
            normalize_rms_db: Some(-18.0),
            normalize_ceiling_db: -1.0,
            eq_db: [0.0; 5],
            crossfade_secs: 0.0,
            scan_loudness: true,
        }
    }
}

impl AudioTuning {
    pub fn preset_spotify() -> Self {
        Self {
            preamp_db: -3.0,
            normalize_rms_db: Some(-18.0),
            normalize_ceiling_db: -1.0,
            eq_db: [0.0; 5],
            crossfade_secs: 0.0,
            scan_loudness: true,
        }
    }

    pub fn preset_flat() -> Self {
        Self {
            preamp_db: 0.0,
            normalize_rms_db: None,
            normalize_ceiling_db: -1.0,
            eq_db: [0.0; 5],
            crossfade_secs: 0.0,
            scan_loudness: false,
        }
    }

    pub fn preset_vinyl() -> Self {
        Self {
            preamp_db: -2.0,
            normalize_rms_db: Some(-20.0),
            normalize_ceiling_db: -1.0,
            eq_db: [-1.0, 0.5, 0.0, 1.0, 2.0],
            crossfade_secs: 0.0,
            scan_loudness: true,
        }
    }

    pub fn preset_rock() -> Self {
        Self {
            preamp_db: -2.0,
            normalize_rms_db: Some(-16.0),
            normalize_ceiling_db: -0.5,
            eq_db: [1.5, 1.0, 0.0, 1.5, 2.5],
            crossfade_secs: 0.0,
            scan_loudness: true,
        }
    }
}
