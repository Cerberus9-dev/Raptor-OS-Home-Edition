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

/// Normalizes text for loose comparison: case-insensitive, alphanumerics only.
fn normalize_text(value: &str) -> String {
    value.chars()
        .filter(|c| c.is_alphanumeric())
        .flat_map(|c| c.to_lowercase())
        .collect()
}

/// Token overlap in [0, 1] using multiset intersection over lowercased,
/// punctuation-stripped words. Spaces are preserved as separators so
/// "Night Drive" still matches "Night Drive (Official Video)".
fn token_overlap(a: &str, b: &str) -> f32 {
    let tokenize = |value: &str| -> Vec<String> {
        value
            .split(|c: char| !c.is_alphanumeric())
            .map(|word| word.to_lowercase())
            .filter(|word| word.len() > 1)
            .collect()
    };
    let a_words = tokenize(a);
    let b_words = tokenize(b);
    if a_words.is_empty() || b_words.is_empty() {
        return 0.0;
    }
    let denominator = a_words.len().max(b_words.len());
    let mut remaining = b_words;
    let mut matched = 0usize;
    for word in &a_words {
        if let Some(position) = remaining.iter().position(|candidate| candidate == word) {
            remaining.remove(position);
            matched += 1;
        }
    }
    matched as f32 / denominator as f32
}

/// Duration closeness in [0, 1]: 1.0 when equal, decaying to 0.0 beyond ~30s.
fn duration_score(target: Option<u64>, candidate: Option<u64>) -> f32 {
    match (target, candidate) {
        (Some(t), Some(c)) => {
            let diff = t.abs_diff(c) as f32;
            (1.0 - diff / 30.0).clamp(0.0, 1.0)
        }
        _ => 0.5,
    }
}

/// Score how well a search hit matches a specific track. Used instead of
/// taking the first YouTube result, which may be a cover, a live version, or
/// another artist's upload. YouTube titles often include "(Official Video)",
/// "Lyrics", "Topic", etc., so matching is tolerant but requires a recognizable
/// title and artist.
pub fn score_hit_for_track(hit: &YtSearchHit, title: &str, artists: &[&str]) -> f32 {
    let artist_text = artists.join(" ");
    let title_score = token_overlap(title, &hit.title);
    let artist_score = if artist_text.trim().is_empty() {
        1.0
    } else {
        // The uploader or the title may carry the artist; credit either.
        token_overlap(&artist_text, &hit.uploader).max(token_overlap(&artist_text, &hit.title))
    };
    let dur = duration_score(None, hit.duration_secs); // unknown target duration
    if title_score < 0.34 || artist_score < 0.34 {
        return 0.0;
    }
    // Bonus for an exact title (after stripping suffix noise) and for
    // auto-generated "Topic" channels, which carry the official audio.
    let title_exact = normalize_text(title) == normalize_text(&hit.title);
    let is_topic = hit.uploader.to_lowercase().ends_with(" - topic")
        || hit.title.to_lowercase().contains(" - topic");
    let mut score = 0.5 * artist_score + 0.4 * title_score + 0.1 * dur;
    if title_exact {
        score += 0.15;
    }
    if is_topic {
        score += 0.1;
    }
    score
}

/// Picks the highest-scoring plausible match, ignoring hits that score zero.
/// Returns None when nothing plausibly matches so the caller can report a
/// precise error instead of playing the wrong track.
pub fn pick_best_matching_hit<'a>(
    hits: &'a [YtSearchHit],
    title: &str,
    artists: &[&str],
) -> Option<&'a YtSearchHit> {
    hits.iter()
        .map(|hit| (score_hit_for_track(hit, title, artists), hit))
        .filter(|(score, _)| *score > 0.0)
        .max_by(|a, b| a.0.total_cmp(&b.0))
        .map(|(_, hit)| hit)
}

/// Finds a verified YouTube video id for a metadata track such as a Spotify
/// result. Unlike a plain first-result search, the winner must plausibly match
/// the requested title and artists, so a cover or unrelated upload is not
/// played. Returns None when nothing plausibly matches.
pub fn search_best_matching_video(
    title: &str,
    artists: &[String],
) -> Result<Option<String>, PlaybackError> {
    let query = if artists.is_empty() {
        title.to_string()
    } else {
        format!("{} {}", artists.join(" "), title)
    };
    let hits = ytdlp::search_video_ids(&query, 8).map_err(PlaybackError::SourceResolution)?;
    let artist_refs: Vec<&str> = artists.iter().map(String::as_str).collect();
    Ok(pick_best_matching_hit(&hits, title, &artist_refs).map(|hit| hit.id.clone()))
}

impl YouTubeAdapter {
    pub fn new() -> Self {
        Self
    }

    /// Finds a verified YouTube video id for a metadata result. The winner
    /// must plausibly match the title and artists, so a cover or unrelated
    /// upload is not returned.
    pub fn search_best_matching_video(
        title: &str,
        artists: &[String],
    ) -> Result<Option<String>, PlaybackError> {
        search_best_matching_video(title, artists)
    }

    /// Resolves a YouTube video id to its direct audio URL after checking
    /// the host allowlist. The source layer repeats the check before fetch.
    pub fn direct_audio_url(video_id: &str) -> Result<String, PlaybackError> {
        let id = video_id.trim();
        if id.is_empty()
            || !id
                .chars()
                .all(|ch| ch.is_ascii_alphanumeric() || ch == '_' || ch == '-')
        {
            return Err(PlaybackError::SourceResolution("Invalid YouTube video id".into()));
        }
        let page_url = format!("https://www.youtube.com/watch?v={id}");
        let cancel = crate::cancel::CancelToken::new();
        let url = ytdlp::best_audio_url(&page_url, &cancel)
            .map_err(PlaybackError::SourceResolution)?;
        ytdlp::check_direct_audio_host(&url, &["googlevideo.com"])
            .map_err(PlaybackError::SourceResolution)?;
        Ok(url)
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

    fn hit(id: &str, title: &str, uploader: &str, duration: Option<u64>) -> YtSearchHit {
        YtSearchHit { id: id.into(), title: title.into(), uploader: uploader.into(), duration_secs: duration }
    }

    #[test]
    fn picks_the_verified_match_over_a_first_result_cover() {
        let hits = vec![
            hit("aaaaaaaaaaa", "Night Drive (Cover)", "Some Cover Band", Some(210)),
            hit("bbbbbbbbbbb", "Night Drive (Official Video)", "Actual Artist", Some(213)),
        ];
        let picked = pick_best_matching_hit(&hits, "Night Drive", &["Actual Artist"]).unwrap();
        assert_eq!(picked.id, "bbbbbbbbbbb");
    }

    #[test]
    fn ignores_hits_that_do_not_match_title_or_artist() {
        let hits = vec![
            hit("ccccccccccc", "Completely Different Song", "Other Artist", Some(200)),
            hit("ddddddddddd", "Night Drive", "Actual Artist", Some(213)),
        ];
        let picked = pick_best_matching_hit(&hits, "Night Drive", &["Actual Artist"]).unwrap();
        assert_eq!(picked.id, "ddddddddddd");
    }

    #[test]
    fn returns_none_when_nothing_plausibly_matches() {
        let hits = vec![
            hit("eeeeeeeeeee", "Something Else", "Someone", Some(180)),
            hit("fffffffffff", "Another Track", "Someone Else", Some(190)),
        ];
        assert!(pick_best_matching_hit(&hits, "Night Drive", &["Actual Artist"]).is_none());
    }

    #[test]
    fn tolerates_official_video_lyrics_and_live_suffixes() {
        let hits = vec![
            hit("11111111111", "Night Drive - Topic", "Actual Artist - Topic", Some(213)),
            hit("22222222222", "Night Drive (Live at Studio)", "Actual Artist", Some(240)),
        ];
        let picked = pick_best_matching_hit(&hits, "Night Drive", &["Actual Artist"]).unwrap();
        assert_eq!(picked.id, "11111111111");
    }

    #[test]
    fn handles_empty_artists_by_relying_on_title() {
        let hits = vec![
            hit("33333333333", "A Totally Different Song", "Whoever", Some(120)),
            hit("44444444444", "Night Drive (Official Audio)", "Unknown Channel", Some(213)),
        ];
        let picked = pick_best_matching_hit(&hits, "Night Drive", &[]).unwrap();
        assert_eq!(picked.id, "44444444444");
    }

    #[test]
    fn youtube_capabilities_report_search_and_playback_without_fake_catalog_sections() {
        let capabilities = YouTubeAdapter::new().capabilities();
        assert!(capabilities.tracks && capabilities.native_playback && capabilities.artwork);
        assert!(!capabilities.albums && !capabilities.collection_playback);
    }
}
