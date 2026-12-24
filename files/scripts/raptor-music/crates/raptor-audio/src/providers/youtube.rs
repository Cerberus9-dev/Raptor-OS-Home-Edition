use raptor_core::models::{
    AudioSourceKind, PlaybackAccess, PlaybackSource, PlaybackTarget, ProviderTrackRecord,
    UnifiedTrack,
};

use crate::error::PlaybackError;
use crate::providers::ytdlp::{self, YtSearchHit};
use crate::providers::{
    ProviderCapabilities, ProviderSearchPage, SearchProvider, SearchRequest,
};

/// YouTube adapter, driven by yt-dlp instead of the YouTube Data API.
///
/// Search asks yt-dlp for the same public search results a browser would see.
/// No API key, no Google developer app, no account. yt-dlp ships with the
/// Raptor OS image; without it search reports that plainly instead of
/// pretending YouTube is empty. Audio resolution happens later, in the source
/// layer, only for the track the listener plays. Later pages reuse yt-dlp's
/// search prefix and skip already-seen rows; the desktop bounds how many
/// pages are requested so a deep page does not multiply search latency.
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
}

impl Default for YouTubeAdapter {
    fn default() -> Self {
        Self::new()
    }
}

impl SearchProvider for YouTubeAdapter {
    fn source_kind(&self) -> AudioSourceKind {
        AudioSourceKind::YouTube
    }

    fn capabilities(&self) -> ProviderCapabilities {
        ProviderCapabilities {
            tracks: true,
            metadata: true,
            artwork: true,
            native_playback: true,
            artists: false,
            albums: false,
            playlists: false,
            collection_playback: false,
            recommendations: false,
        }
    }

    fn search_page(&self, request: &SearchRequest<'_>) -> Result<ProviderSearchPage, PlaybackError> {
        request.check_cancelled()?;
        let query = request.query.trim();
        if query.is_empty() {
            return Ok(ProviderSearchPage::default());
        }
        let limit = request.limit.clamp(1, 20);
        let offset = request.offset;
        let hits = ytdlp::search_video_ids_page(query, offset, limit, request.cancel)
            .map_err(PlaybackError::SourceResolution)?;
        let next_offset = if hits.len() >= limit as usize {
            Some(offset.saturating_add(limit))
        } else {
            None
        };
        Ok(ProviderSearchPage {
            tracks: hits.iter().map(Self::parse_hit).collect(),
            next_offset,
            ..Default::default()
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
        assert!(matches!(
            track.target,
            PlaybackTarget::Native(PlaybackSource::RemoteStream { provider_id, .. })
                if provider_id == "youtube"
        ));
        assert_eq!(
            track.artwork_url.as_deref(),
            Some("https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg")
        );
    }

    #[test]
    fn youtube_adapter_parses_a_flat_playlist_dump() {
        let stdout = "{\"id\":\"dQw4w9WgXcQ\",\"title\":\"Night Drive\",\"uploader\":\"Independent Artist\",\"duration\":213}\n\
                      {\"id\":\"aB3dEfGhIjK\",\"title\":\"Short Song\",\"channel\":\"Indie Channel\"}\n";
        let hits: Vec<YtSearchHit> = stdout
            .lines()
            .filter_map(|line| {
                let value: Value = serde_json::from_str(line).ok()?;
                Some(YtSearchHit {
                    id: value.get("id")?.as_str()?.to_owned(),
                    title: value.get("title")?.as_str()?.to_owned(),
                    uploader: value
                        .get("uploader")
                        .or_else(|| value.get("channel"))?
                        .as_str()?
                        .to_owned(),
                    duration_secs: value
                        .get("duration")
                        .and_then(Value::as_f64)
                        .map(|seconds| seconds as u64),
                })
            })
            .collect();
        assert_eq!(hits.len(), 2);
        let tracks: Vec<UnifiedTrack> = hits.iter().map(YouTubeAdapter::parse_hit).collect();
        assert!(tracks
            .iter()
            .all(|track| track.access == PlaybackAccess::DirectStream));
    }

    #[test]
    fn youtube_capabilities_report_search_and_playback_without_fake_catalog_sections() {
        let capabilities = YouTubeAdapter::new().capabilities();
        assert!(capabilities.tracks && capabilities.native_playback && capabilities.artwork);
        assert!(!capabilities.albums && !capabilities.collection_playback);
    }
}
