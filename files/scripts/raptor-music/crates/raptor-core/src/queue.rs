use std::path::PathBuf;

use crate::models::{PlaybackSource, Track};
use uuid::Uuid;

/// A resolved playback target: either a local file or a remote provider stream.
#[derive(Debug, Clone)]
pub enum ResolvedSource {
    Local(PathBuf),
    Remote { provider_id: String, track_id: String, url: String },
}

impl ResolvedSource {
    pub fn from_track(track: &Track) -> Option<Self> {
        match &track.source {
            PlaybackSource::LocalFile { path } => Some(ResolvedSource::Local(path.clone())),
            PlaybackSource::RemoteStream { provider_id, provider_track_id } => Some(ResolvedSource::Remote {
                provider_id: provider_id.clone(),
                track_id: provider_track_id.clone(),
                url: String::new(),
            }),
            PlaybackSource::Unknown { .. } => None,
        }
    }
}

/// The state a queue entry needs to play, resolved from the library plus any
/// remote credentials supplied by a connector.
pub struct QueueResolver {
    tracks: Vec<Track>,
}

impl QueueResolver {
    pub fn new(tracks: Vec<Track>) -> Self {
        Self { tracks }
    }

    pub fn find(&self, track_id: Uuid) -> Option<&Track> {
        self.tracks.iter().find(|t| t.id == track_id)
    }
}

/// Metadata that survives a restart so a refreshed library keeps the UI intact.
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct PersistedTrack {
    pub id: String,
    pub title: String,
    pub artist: String,
    pub album: Option<String>,
    pub duration_secs: Option<u64>,
    pub source_type: String,
    pub source_uri: Option<String>,
    pub provider_id: Option<String>,
    pub provider_track_id: Option<String>,
}

impl From<&Track> for PersistedTrack {
    fn from(t: &Track) -> Self {
        Self {
            id: t.id.to_string(),
            title: t.title.clone(),
            artist: t.artist.clone(),
            album: t.album.clone(),
            duration_secs: t.duration_secs,
            source_type: match &t.source {
                PlaybackSource::LocalFile { .. } => "local".into(),
                PlaybackSource::RemoteStream { .. } => "remote".into(),
                PlaybackSource::Unknown { raw_type } => raw_type.clone(),
            },
            source_uri: match &t.source {
                PlaybackSource::LocalFile { path } => Some(path.to_string_lossy().to_string()),
                _ => None,
            },
            provider_id: match &t.source {
                PlaybackSource::RemoteStream { provider_id, .. } => Some(provider_id.clone()),
                _ => None,
            },
            provider_track_id: match &t.source {
                PlaybackSource::RemoteStream { provider_track_id, .. } => Some(provider_track_id.clone()),
                _ => None,
            },
        }
    }
}