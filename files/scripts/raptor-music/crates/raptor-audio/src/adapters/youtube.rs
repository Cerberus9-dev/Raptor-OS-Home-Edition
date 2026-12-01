use raptor_core::models::{
    AudioSourceKind, PlaybackAccess, PlaybackTarget, PlaybackSource, ProviderTrackRecord,
    UnifiedTrack,
};

use crate::adapters::ytdlp::{self, YtSearchHit};
use crate::backend::{AudioSource, PlaybackError, ResolvedPlayback};

/// YouTube adapter, driven by yt-dlp instead of the YouTube Data API.
///
/// Search asks yt-dlp for the same public search results a browser would
/// see, and playback asks yt-dlp for the direct audio URL behind a video.
/// No API key, no Google developer app, no account. yt-dlp ships with the
/// Raptor OS image; without it search reports that plainly instead of
/// pretending YouTube is empty.
pub struct YouTubeAdapter;

impl YouTubeAdapter {
    pub fn new() -> Self {
        Self
    }

    fn parse_hit(hit: &YtSearchHit) -> UnifiedTrack {
        let record = ProviderTrackRecord {
            source: AudioSourceKind::YouTube,
            source_track_id: hit.id.clone(),
            title: hit.title.clone(),
            artists: vec![hit.uploader.clone()],
            album: None,
            artwork_url: Some(format!("https://i.ytimg.com/vi/{}/hqdefault.jpg", hit.id)),
            duration_secs: hit.duration_secs,
            isrc: None,
        };
        UnifiedTrack::from_provider(
            record,
            PlaybackAccess::DirectStream,
            PlaybackTarget::Native(PlaybackSource::RemoteStream {
                provider_id: "youtube".into(),
                provider_track_id: hit.id.clone(),
            }),
        )
    }

    /// Finds the best-matching video for a "artist title" style query.
    /// Used when a Spotify metadata result needs real audio: Spotube plays
    /// Spotify tracks through YouTube, and Raptor Music does the same.
    pub fn search_best_match(query: &str) -> Result<Option<String>, PlaybackError> {
        let hits = ytdlp::search_video_ids(query, 5)
            .map_err(PlaybackError::SourceResolution)?;
        Ok(hits.into_iter().next().map(|hit| hit.id))
    }

    /// Resolves a YouTube video id to its direct audio URL. The player
    /// downloads from that URL; it must be a googlevideo host.
    pub fn direct_audio_url(video_id: &str) -> Result<String, PlaybackError> {
        if video_id.trim().is_empty()
            || !video_id.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_')
        {
            return Err(PlaybackError::SourceResolution("YouTube returned an invalid video ID".into()));
        }
        let page_url = format!("https://www.youtube.com/watch?v={video_id}");
        let url = ytdlp::best_audio_url(&page_url)
            .map_err(PlaybackError::SourceResolution)?;
        ytdlp::check_direct_audio_host(&url, &["googlevideo.com"])
            .map_err(PlaybackError::SourceResolution)?;
        Ok(url)
    }
}

impl AudioSource for YouTubeAdapter {
    fn source_kind(&self) -> AudioSourceKind { AudioSourceKind::YouTube }

    fn search(&self, query: &str) -> Result<Vec<UnifiedTrack>, PlaybackError> {
        if query.trim().is_empty() { return Ok(Vec::new()); }
        let hits = ytdlp::search_video_ids(query, 20)
            .map_err(PlaybackError::SourceResolution)?;
        Ok(hits.iter().map(Self::parse_hit).collect())
    }

    fn resolve(&self, track: &UnifiedTrack) -> Result<ResolvedPlayback, PlaybackError> {
        if track.source != AudioSourceKind::YouTube {
            return Err(PlaybackError::SourceResolution("YouTube adapter received a non-YouTube track".into()));
        }
        if track.source_track_id.trim().is_empty() {
            return Err(PlaybackError::EmptyUri);
        }
        let url = Self::direct_audio_url(&track.source_track_id)?;
        Ok(ResolvedPlayback {
            uri: url,
            access: PlaybackAccess::DirectStream,
            engine_source: PlaybackSource::RemoteStream {
                provider_id: "youtube".into(),
                provider_track_id: track.source_track_id.clone(),
            },
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;

    #[test]
    fn youtube_search_hit_becomes_a_native_direct_stream() {
        let track = YouTubeAdapter::parse_hit(&YtSearchHit {
            id: "dQw4w9WgXcQ".into(),
            title: "Night Drive".into(),
            uploader: "Independent Artist".into(),
            duration_secs: Some(213),
        });

        assert_eq!(track.source, AudioSourceKind::YouTube);
        assert_eq!(track.source_track_id, "dQw4w9WgXcQ");
        assert_eq!(track.access, PlaybackAccess::DirectStream);
        assert_eq!(track.duration_secs, Some(213));
        assert!(matches!(track.target, PlaybackTarget::Native(PlaybackSource::RemoteStream {
            provider_id, ..
        }) if provider_id == "youtube"));
        assert_eq!(track.artwork_url.as_deref(), Some("https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg"));
    }

    #[test]
    fn youtube_adapter_parses_a_flat_playlist_dump() {
        let stdout = "{\"id\":\"dQw4w9WgXcQ\",\"title\":\"Night Drive\",\"uploader\":\"Independent Artist\",\"duration\":213}\n\
                      {\"id\":\"aB3dEfGhIjK\",\"title\":\"Short Song\",\"channel\":\"Indie Channel\"}\n";
        let hits: Vec<YtSearchHit> = stdout.lines().filter_map(|line| {
            let value: Value = serde_json::from_str(line).ok()?;
            Some(YtSearchHit {
                id: value.get("id")?.as_str()?.to_owned(),
                title: value.get("title")?.as_str()?.to_owned(),
                uploader: value.get("uploader").or_else(|| value.get("channel"))?.as_str()?.to_owned(),
                duration_secs: value.get("duration").and_then(Value::as_f64).map(|seconds| seconds as u64),
            })
        }).collect();
        assert_eq!(hits.len(), 2);
        let tracks: Vec<UnifiedTrack> = hits.iter().map(YouTubeAdapter::parse_hit).collect();
        assert!(tracks.iter().all(|track| track.access == PlaybackAccess::DirectStream));
    }

    #[test]
    fn direct_audio_url_rejects_ids_that_are_not_video_ids() {
        assert!(YouTubeAdapter::direct_audio_url("https://www.youtube.com/watch?v=dQw4w9WgXcQ").is_err());
        assert!(YouTubeAdapter::direct_audio_url("bad id").is_err());
        assert!(YouTubeAdapter::direct_audio_url("").is_err());
    }
}
