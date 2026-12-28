//! Provider response adapters.
//!
//! Real wrapper clients should deserialize their responses into these narrow
//! DTOs, then convert to ProviderTrackRecord. The desktop UI never consumes
//! provider-specific response objects.

use crate::models::{
    AudioSourceKind, ProviderTrackRecord, UnifiedTrack, PlaybackAccess, PlaybackTarget,
};

#[derive(Debug, Clone)]
pub struct SpotifyTrackData {
    pub id: String,
    pub name: String,
    pub artists: Vec<String>,
    pub album: Option<String>,
    pub artwork_url: Option<String>,
    pub duration_ms: Option<u64>,
    pub isrc: Option<String>,
}

impl From<SpotifyTrackData> for ProviderTrackRecord {
    fn from(track: SpotifyTrackData) -> Self {
        Self {
            source: AudioSourceKind::Spotify,
            source_track_id: track.id,
            title: track.name,
            artists: track.artists,
            album: track.album,
            artwork_url: track.artwork_url,
            duration_secs: track.duration_ms.map(|ms| ms / 1_000),
            isrc: track.isrc,
        }
    }
}

#[derive(Debug, Clone)]
pub struct YouTubeTrackData {
    pub video_id: String,
    pub title: String,
    pub channel_title: String,
    pub thumbnail_url: Option<String>,
    pub duration_secs: Option<u64>,
}

impl From<YouTubeTrackData> for ProviderTrackRecord {
    fn from(track: YouTubeTrackData) -> Self {
        Self {
            source: AudioSourceKind::YouTube,
            source_track_id: track.video_id,
            title: track.title,
            artists: vec![track.channel_title],
            album: None,
            artwork_url: track.thumbnail_url,
            duration_secs: track.duration_secs,
            isrc: None,
        }
    }
}

#[derive(Debug, Clone)]
pub struct BandcampTrackData {
    pub id: String,
    pub title: String,
    pub artist: String,
    pub album: Option<String>,
    pub artwork_url: Option<String>,
    pub duration_secs: Option<u64>,
    pub isrc: Option<String>,
}

impl From<BandcampTrackData> for ProviderTrackRecord {
    fn from(track: BandcampTrackData) -> Self {
        Self {
            source: AudioSourceKind::Bandcamp,
            source_track_id: track.id,
            title: track.title,
            artists: vec![track.artist],
            album: track.album,
            artwork_url: track.artwork_url,
            duration_secs: track.duration_secs,
            isrc: track.isrc,
        }
    }
}

/// Final adapter step: provider metadata plus an explicitly resolved playback
/// permission/target becomes the only track shape exposed to Raptor.
pub fn normalize_provider_track(
    record: impl Into<ProviderTrackRecord>,
    access: PlaybackAccess,
    target: PlaybackTarget,
) -> UnifiedTrack {
    UnifiedTrack::from_provider(record.into(), access, target)
}
