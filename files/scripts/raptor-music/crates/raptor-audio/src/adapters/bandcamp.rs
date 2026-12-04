use reqwest::blocking::Client;
use raptor_core::models::{
    AudioSourceKind, PlaybackAccess, PlaybackSource, PlaybackTarget, ProviderTrackRecord,
    UnifiedTrack,
};
use serde_json::Value;
use std::time::Duration;

use crate::backend::{AudioSource, PlaybackError, ResolvedPlayback};

const SEARCH_ENDPOINT: &str =
    "https://bandcamp.com/api/bcsearch_public_api/1/autocomplete_elastic";

/// Bandcamp's public search adapter.
///
/// Bandcamp does not publish a general-purpose consumer catalogue API. Search
/// uses the same unauthenticated autocomplete endpoint used by its website.
/// Playback uses the public track page and the local audio engine; no browser
/// or second player window is opened.
pub struct BandcampAdapter {
    client: Client,
}

impl BandcampAdapter {
    pub fn new() -> Result<Self, PlaybackError> {
        let client = crate::public_http_client_builder()
            .timeout(Duration::from_secs(15))
            .user_agent(concat!("RaptorMusic/", env!("CARGO_PKG_VERSION")))
            .build()
            .map_err(|error| PlaybackError::SourceResolution(error.to_string()))?;
        Ok(Self { client })
    }

    fn result_id(item: &Value) -> Option<String> {
        item.get("item_id")
            .or_else(|| item.get("id"))
            .and_then(|value| {
                value.as_str().map(str::to_owned)
                    .or_else(|| value.as_u64().map(|number| number.to_string()))
            })
            .filter(|value| !value.trim().is_empty() && value.chars().all(|ch| ch.is_ascii_digit()))
    }

    fn track_page_url(item: &Value) -> Option<String> {
        let raw = item.get("item_url_path")
            .or_else(|| item.get("url"))
            .and_then(Value::as_str)?;
        let url = reqwest::Url::parse(raw).ok()?;
        if url.scheme() != "https" || !url.username().is_empty() || url.password().is_some()
            || url.query().is_some() || url.fragment().is_some()
            || !url.path().starts_with("/track/")
        {
            return None;
        }
        let host = url.host_str()?.to_ascii_lowercase();
        if host != "bandcamp.com" && !host.ends_with(".bandcamp.com") {
            return None;
        }
        Some(url.to_string())
    }

    fn parse_track(item: &Value) -> Option<UnifiedTrack> {
        if item.get("type").and_then(Value::as_str).is_some_and(|kind| kind != "t") {
            return None;
        }
        let id = Self::result_id(item)?;
        let title = item.get("name").and_then(Value::as_str)?.trim();
        let artist = item.get("band_name").and_then(Value::as_str)
            .or_else(|| item.get("artist").and_then(Value::as_str))?
            .trim();
        if title.is_empty() || artist.is_empty() {
            return None;
        }
        // A result without its public track page cannot be played natively.
        // Skip it instead of opening a provider window or a browser.
        let page_url = Self::track_page_url(item)?;

        let album = item.get("album_name")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|album| !album.is_empty())
            .map(str::to_owned);
        let artwork_url = item.get("img")
            .or_else(|| item.get("image_url"))
            .or_else(|| item.get("artwork_url"))
            .and_then(Value::as_str)
            .filter(|url| url.starts_with("https://"))
            .map(str::to_owned);

        Some(UnifiedTrack::from_provider(
            ProviderTrackRecord {
                source: AudioSourceKind::Bandcamp,
                source_track_id: id,
                title: title.to_owned(),
                artists: vec![artist.to_owned()],
                album,
                artwork_url,
                duration_secs: None,
                isrc: None,
            },
            PlaybackAccess::DirectStream,
            PlaybackTarget::Native(PlaybackSource::RemoteStream {
                provider_id: "bandcamp".into(),
                provider_track_id: page_url,
            }),
        ))
    }

    fn parse_search_payload(payload: &Value) -> Result<Vec<UnifiedTrack>, PlaybackError> {
        let results = payload.pointer("/auto/results")
            .or_else(|| payload.get("results"))
            .and_then(Value::as_array)
            .ok_or_else(|| PlaybackError::SourceResolution(
                "Bandcamp search response did not contain a results list".into()
            ))?;
        Ok(results.iter().filter_map(Self::parse_track).collect())
    }
}

impl AudioSource for BandcampAdapter {
    fn source_kind(&self) -> AudioSourceKind { AudioSourceKind::Bandcamp }

    fn search(&self, query: &str) -> Result<Vec<UnifiedTrack>, PlaybackError> {
        let query = query.trim();
        if query.is_empty() {
            return Ok(Vec::new());
        }

        let payload = serde_json::json!({
            "search_text": query,
            "search_filter": "t",
            "full_page": false,
            "fan_id": null
        });
        let response = self.client.post(SEARCH_ENDPOINT)
            .header(reqwest::header::ACCEPT, "application/json")
            .header(reqwest::header::REFERER, "https://bandcamp.com/")
            .json(&payload)
            .send()
            .map_err(|error| PlaybackError::SourceResolution(format!("Bandcamp search failed: {error}")))?
            .error_for_status()
            .map_err(|error| PlaybackError::SourceResolution(format!("Bandcamp search returned an error: {error}")))?;
        let body: Value = response.json()
            .map_err(|error| PlaybackError::SourceResolution(format!("Bandcamp returned unreadable search data: {error}")))?;
        Self::parse_search_payload(&body)
    }

    fn resolve(&self, track: &UnifiedTrack) -> Result<ResolvedPlayback, PlaybackError> {
        if track.source != AudioSourceKind::Bandcamp {
            return Err(PlaybackError::SourceResolution(
                "Bandcamp adapter received a non-Bandcamp track".into()
            ));
        }
        let page_url = match &track.target {
            PlaybackTarget::Native(PlaybackSource::RemoteStream { provider_id, provider_track_id })
                if provider_id == "bandcamp" => provider_track_id.clone(),
            _ => return Err(PlaybackError::SourceResolution(
                "Bandcamp playback needs a public track-page URL".into(),
            )),
        };
        let parsed = reqwest::Url::parse(&page_url)
            .map_err(|error| PlaybackError::SourceResolution(error.to_string()))?;
        let host = parsed.host_str().unwrap_or_default().to_ascii_lowercase();
        if parsed.scheme() != "https" || !parsed.username().is_empty()
            || parsed.password().is_some() || parsed.query().is_some()
            || !parsed.path().starts_with("/track/")
            || (host != "bandcamp.com" && !host.ends_with(".bandcamp.com"))
        {
            return Err(PlaybackError::SourceResolution(
                "Bandcamp playback must use a public HTTPS bandcamp.com track page".into(),
            ));
        }
        Ok(ResolvedPlayback {
            uri: page_url.clone(),
            access: PlaybackAccess::DirectStream,
            engine_source: PlaybackSource::RemoteStream {
                provider_id: "bandcamp".into(),
                provider_track_id: page_url,
            },
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_bandcamp_track_search_results_into_normalized_embedded_targets() {
        let tracks = BandcampAdapter::parse_search_payload(&serde_json::json!({
            "auto": {
                "results": [{
                    "type": "t",
                    "item_id": 123456,
                    "name": "Night Drive",
                    "band_name": "Independent Artist",
                    "item_url_path": "https://independentartist.bandcamp.com/track/night-drive",
                    "album_name": "Night Drive",
                    "img": "https://f4.bcbits.com/img/a1234567890_2.jpg"
                }, {
                    "type": "a",
                    "item_id": 999,
                    "name": "Album result",
                    "band_name": "Artist"
                }]
            }
        })).expect("valid public search response");

        assert_eq!(tracks.len(), 1);
        assert_eq!(tracks[0].source, AudioSourceKind::Bandcamp);
        assert_eq!(tracks[0].source_track_id, "123456");
        assert_eq!(tracks[0].title, "Night Drive");
        assert_eq!(tracks[0].artists, vec!["Independent Artist"]);
        assert_eq!(tracks[0].access, PlaybackAccess::DirectStream);
        assert!(matches!(&tracks[0].target, PlaybackTarget::Native(
            PlaybackSource::RemoteStream { provider_id, provider_track_id }
        ) if provider_id == "bandcamp"
            && provider_track_id == "https://independentartist.bandcamp.com/track/night-drive"));
    }

    #[test]
    fn rejects_results_without_a_public_bandcamp_track_page() {
        let tracks = BandcampAdapter::parse_search_payload(&serde_json::json!({
            "auto": {"results": [
                {"type": "t", "item_id": 1, "name": "No page", "band_name": "Artist"},
                {"type": "t", "item_id": 2, "name": "Wrong host", "band_name": "Artist", "item_url_path": "https://example.com/track/x"},
                {"type": "t", "item_id": 3, "name": "HTTP", "band_name": "Artist", "item_url_path": "http://artist.bandcamp.com/track/x"}
            ]}
        })).unwrap();
        assert!(tracks.is_empty());
    }

    #[test]
    fn rejects_non_numeric_ids_and_non_track_results() {
        let tracks = BandcampAdapter::parse_search_payload(&serde_json::json!({
            "auto": {"results": [
                {"type": "t", "item_id": "not-a-number", "name": "Bad", "band_name": "Artist", "item_url_path": "https://artist.bandcamp.com/track/bad"},
                {"type": "a", "item_id": 55, "name": "Album", "band_name": "Artist", "item_url_path": "https://artist.bandcamp.com/album/a"}
            ]}
        })).unwrap();
        assert!(tracks.is_empty());
    }

    #[test]
    fn resolves_a_public_bandcamp_track_page() {
        let track = BandcampAdapter::parse_track(&serde_json::json!({
            "type": "t", "item_id": 42, "name": "Track", "band_name": "Artist",
            "item_url_path": "https://artist.bandcamp.com/track/track"
        })).unwrap();
        let resolved = BandcampAdapter::new().unwrap().resolve(&track).unwrap();
        assert_eq!(resolved.access, PlaybackAccess::DirectStream);
        assert_eq!(resolved.uri, "https://artist.bandcamp.com/track/track");
    }
}
