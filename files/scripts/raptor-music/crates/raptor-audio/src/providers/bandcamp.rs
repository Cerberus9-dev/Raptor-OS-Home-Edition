use reqwest::blocking::Client;
use raptor_core::models::{
    AudioSourceKind, PlaybackAccess, PlaybackSource, PlaybackTarget, ProviderTrackRecord,
    UnifiedTrack,
};
use serde_json::Value;
use std::collections::HashSet;
use std::time::Duration;

use crate::cancel::CancelToken;
use crate::error::PlaybackError;
use crate::providers::{
    check_cancel, CatalogArtist, CatalogCollection, ProviderCapabilities, ProviderSearchPage,
    SearchProvider, SearchRequest,
};

const SEARCH_ENDPOINT: &str =
    "https://bandcamp.com/api/bcsearch_public_api/1/autocomplete_elastic";
const PAGE_TIMEOUT_SECONDS: u64 = 20;
const MAX_ALBUM_TRACKS: usize = 300;

/// Bandcamp's public search adapter.
///
/// Bandcamp does not publish a general-purpose consumer catalogue API. Search
/// uses the same unauthenticated autocomplete endpoint used by its website,
/// asking once for tracks and once for mixed album/artist results. Playback
/// uses public track pages and the local audio engine; album rows load their
/// public album page track list, where each track links to its own public
/// track page. No browser or second player window is opened.
pub struct BandcampAdapter {
    client: Client,
    page_client: Client,
}

impl BandcampAdapter {
    pub fn new() -> Result<Self, PlaybackError> {
        let client = crate::public_http_client_builder()
            .timeout(Duration::from_secs(15))
            .user_agent(concat!("RaptorMusic/", env!("CARGO_PKG_VERSION")))
            .build()
            .map_err(|error| PlaybackError::SourceResolution(error.to_string()))?;
        // Plain HTTP/1.1 with the RaptorMusic user agent gets the normal
        // Bandcamp page; a browser-like HTTP/2 request triggers a client
        // challenge for a non-browser client.
        let page_client = crate::public_http_client_builder()
            .timeout(Duration::from_secs(PAGE_TIMEOUT_SECONDS))
            .connect_timeout(Duration::from_secs(8))
            .http1_only()
            .redirect(reqwest::redirect::Policy::limited(3))
            .user_agent(concat!("RaptorMusic/", env!("CARGO_PKG_VERSION")))
            .build()
            .map_err(|error| PlaybackError::SourceResolution(error.to_string()))?;
        Ok(Self { client, page_client })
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

    fn public_url(raw: &str, allowed_path_prefixes: &[&str]) -> Option<String> {
        let url = reqwest::Url::parse(raw).ok()?;
        if url.scheme() != "https" || !url.username().is_empty() || url.password().is_some()
            || url.query().is_some() || url.fragment().is_some()
        {
            return None;
        }
        let host = url.host_str()?.to_ascii_lowercase();
        if host != "bandcamp.com" && !host.ends_with(".bandcamp.com") {
            return None;
        }
        if !allowed_path_prefixes.iter().any(|prefix| url.path().starts_with(prefix)) {
            return None;
        }
        Some(url.to_string())
    }

    fn track_page_url(item: &Value) -> Option<String> {
        let raw = item.get("item_url_path")
            .or_else(|| item.get("url"))
            .and_then(Value::as_str)?;
        Self::public_url(raw, &["/track/"])
    }

    fn artwork_url(item: &Value) -> Option<String> {
        item.get("img")
            .or_else(|| item.get("image_url"))
            .or_else(|| item.get("artwork_url"))
            .and_then(Value::as_str)
            .filter(|url| url.starts_with("https://"))
            .map(str::to_owned)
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
        let artwork_url = Self::artwork_url(item);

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

    fn parse_album(item: &Value) -> Option<CatalogCollection> {
        if item.get("type").and_then(Value::as_str) != Some("a") {
            return None;
        }
        let id = Self::result_id(item)?;
        let title = item.get("name").and_then(Value::as_str)?.trim();
        let creator = item.get("band_name").and_then(Value::as_str)
            .or_else(|| item.get("artist").and_then(Value::as_str))?
            .trim();
        if title.is_empty() || creator.is_empty() {
            return None;
        }
        let raw = item.get("item_url_path").and_then(Value::as_str)?;
        let external_url = Self::public_url(raw, &["/album/"])?;
        Some(CatalogCollection {
            provider: "bandcamp".into(),
            id,
            title: title.to_owned(),
            creator: creator.to_owned(),
            kind: "Album".into(),
            artwork_url: Self::artwork_url(item),
            external_url: Some(external_url),
            track_count: item.get("track_count").and_then(Value::as_u64),
        })
    }

    fn parse_artist(item: &Value) -> Option<CatalogArtist> {
        if item.get("type").and_then(Value::as_str) != Some("b") {
            return None;
        }
        let id = Self::result_id(item)?;
        let name = item.get("name").and_then(Value::as_str)?.trim();
        if name.is_empty() {
            return None;
        }
        let raw = item.get("item_url_root").and_then(Value::as_str)?;
        let external_url = Self::public_url(raw, &["/"])?;
        let host = reqwest::Url::parse(&external_url).ok()?.host_str()?.to_ascii_lowercase();
        let handle = host.strip_suffix(".bandcamp.com").unwrap_or(&host).to_owned();
        Some(CatalogArtist {
            provider: "bandcamp".into(),
            id,
            name: name.to_owned(),
            handle,
            artwork_url: Self::artwork_url(item),
            external_url: Some(external_url),
            followers: None,
            track_count: None,
        })
    }

    fn results(payload: &Value) -> Result<&Vec<Value>, PlaybackError> {
        payload.pointer("/auto/results")
            .or_else(|| payload.get("results"))
            .and_then(Value::as_array)
            .ok_or_else(|| PlaybackError::SourceResolution(
                "Bandcamp search response did not contain a results list".into()
            ))
    }

    fn parse_search_payload(payload: &Value) -> Result<Vec<UnifiedTrack>, PlaybackError> {
        Ok(Self::results(payload)?.iter().filter_map(Self::parse_track).collect())
    }

    fn parse_mixed_payload(payload: &Value) -> Result<(Vec<UnifiedTrack>, Vec<CatalogCollection>, Vec<CatalogArtist>), PlaybackError> {
        let results = Self::results(payload)?;
        let tracks = results.iter().filter_map(Self::parse_track).collect();
        let albums = results.iter().filter_map(Self::parse_album).collect();
        let artists = results.iter().filter_map(Self::parse_artist).collect();
        Ok((tracks, albums, artists))
    }

    fn post_search(&self, query: &str, filter: &str, cancel: Option<&CancelToken>) -> Result<Value, PlaybackError> {
        check_cancel(cancel)?;
        let payload = serde_json::json!({
            "search_text": query,
            "search_filter": filter,
            "full_page": false,
            "fan_id": null
        });
        let response = self.client.post(SEARCH_ENDPOINT)
            .header(reqwest::header::ACCEPT, "application/json")
            .header(reqwest::header::REFERER, "https://bandcamp.com/")
            .json(&payload)
            .send()
            .map_err(|error| PlaybackError::SourceResolution(format!("Bandcamp search failed: {error}")))?;
        check_cancel(cancel)?;
        let response = response.error_for_status()
            .map_err(|error| PlaybackError::SourceResolution(format!("Bandcamp search returned an error: {error}")))?;
        response.json()
            .map_err(|error| PlaybackError::SourceResolution(format!("Bandcamp returned unreadable search data: {error}")))
    }

    fn html_unescape_attribute(value: &str) -> String {
        value
            .replace("&quot;", "\"")
            .replace("&#34;", "\"")
            .replace("&#39;", "'")
            .replace("&#x27;", "'")
            .replace("&lt;", "<")
            .replace("&gt;", ">")
            .replace("&amp;", "&")
    }

    /// Converts a public Bandcamp album page into playable tracks. Each track
    /// links to its own public `/track/` page, which is the page the source
    /// resolver already knows how to stream. Tracks without a public track
    /// link are skipped instead of pretending the album page is playable.
    fn parse_album_html_page(html: &str, collection: &CatalogCollection) -> Result<Vec<UnifiedTrack>, PlaybackError> {
        let marker = "data-tralbum=\"";
        let start = html.find(marker)
            .map(|index| index + marker.len())
            .ok_or_else(|| PlaybackError::SourceResolution(
                "Bandcamp album page did not contain a track list".into()
            ))?;
        let rest = &html[start..];
        let end = rest.find('"').ok_or_else(|| PlaybackError::SourceResolution(
            "Bandcamp album page track list was truncated".into()
        ))?;
        let decoded = Self::html_unescape_attribute(&rest[..end]);
        let payload: Value = serde_json::from_str(&decoded)
            .map_err(|error| PlaybackError::SourceResolution(format!("Bandcamp album page track list was unreadable: {error}")))?;
        let trackinfo = payload.get("trackinfo").and_then(Value::as_array)
            .ok_or_else(|| PlaybackError::SourceResolution(
                "Bandcamp album page did not contain a track list".into()
            ))?;
        let album_url = collection.external_url.as_deref()
            .and_then(|url| Self::public_url(url, &["/album/"]))
            .ok_or_else(|| PlaybackError::SourceResolution(
                "Bandcamp album row did not carry a public album page".into()
            ))?;
        let album_parsed = reqwest::Url::parse(&album_url)
            .map_err(|_| PlaybackError::SourceResolution("Bandcamp album page URL is invalid".into()))?;
        let host = album_parsed.host_str().ok_or_else(|| PlaybackError::SourceResolution(
            "Bandcamp album page URL is invalid".into()
        ))?.to_ascii_lowercase();
        let album_title = payload.pointer("/current/title").and_then(Value::as_str)
            .map(str::trim)
            .filter(|title| !title.is_empty())
            .map(str::to_owned)
            .unwrap_or_else(|| collection.title.clone());
        let album_artist = payload.pointer("/current/artist").and_then(Value::as_str)
            .map(str::trim)
            .filter(|artist| !artist.is_empty())
            .map(str::to_owned)
            .unwrap_or_else(|| collection.creator.clone());

        let mut tracks = Vec::new();
        let mut seen_pages = HashSet::new();
        for (index, track) in trackinfo.iter().take(MAX_ALBUM_TRACKS).enumerate() {
            let Some(title) = track.get("title").and_then(Value::as_str)
                .map(str::trim)
                .filter(|title| !title.is_empty())
            else {
                continue;
            };
            let Some(title_link) = track.get("title_link").and_then(Value::as_str) else {
                continue;
            };
            if !title_link.starts_with("/track/") || title_link.contains(char::is_whitespace) {
                continue;
            }
            let page_url = format!("https://{host}{title_link}");
            let Some(page_url) = Self::public_url(&page_url, &["/track/"]) else {
                continue;
            };
            if !seen_pages.insert(page_url.clone()) {
                continue;
            }
            let source_track_id = match track.get("id") {
                Some(Value::Number(number)) => number.to_string(),
                Some(Value::String(value)) if !value.trim().is_empty() => value.clone(),
                _ => format!("album-track-{}", index + 1),
            };
            let artist = track.get("artist").and_then(Value::as_str)
                .map(str::trim)
                .filter(|artist| !artist.is_empty())
                .map(str::to_owned)
                .unwrap_or_else(|| album_artist.clone());
            let duration_secs = track.get("duration").and_then(Value::as_f64)
                .filter(|seconds| *seconds >= 0.0)
                .map(|seconds| seconds.round() as u64);
            tracks.push(UnifiedTrack::from_provider(
                ProviderTrackRecord {
                    source: AudioSourceKind::Bandcamp,
                    source_track_id,
                    title: title.to_owned(),
                    artists: vec![artist],
                    album: Some(album_title.clone()),
                    artwork_url: collection.artwork_url.clone(),
                    duration_secs,
                    isrc: None,
                },
                PlaybackAccess::DirectStream,
                PlaybackTarget::Native(PlaybackSource::RemoteStream {
                    provider_id: "bandcamp".into(),
                    provider_track_id: page_url,
                }),
            ));
        }
        Ok(tracks)
    }
}

impl SearchProvider for BandcampAdapter {
    fn source_kind(&self) -> AudioSourceKind {
        AudioSourceKind::Bandcamp
    }

    fn capabilities(&self) -> ProviderCapabilities {
        ProviderCapabilities {
            tracks: true,
            artists: true,
            albums: true,
            metadata: true,
            artwork: true,
            native_playback: true,
            collection_playback: true,
            playlists: false,
            recommendations: false,
        }
    }

    fn search_page(&self, request: &SearchRequest<'_>) -> Result<ProviderSearchPage, PlaybackError> {
        request.check_cancelled()?;
        let query = request.query.trim();
        if query.is_empty() {
            return Ok(ProviderSearchPage::default());
        }
        // The autocomplete endpoint has no continuation token. Ask once for
        // the wider track list and once for mixed tracks, albums, and bands.
        let (track_result, mixed_result) = std::thread::scope(|scope| {
            let mixed = scope.spawn(|| self.post_search(query, "", request.cancel));
            let tracks = self.post_search(query, "t", request.cancel);
            (
                tracks,
                mixed
                    .join()
                    .unwrap_or_else(|_| Err(PlaybackError::SourceResolution("Bandcamp catalog worker stopped unexpectedly".into()))),
            )
        });
        request.check_cancelled()?;
        if track_result.is_err() && mixed_result.is_err() {
            return Err(track_result.err().unwrap());
        }
        let mut tracks = Vec::new();
        let mut seen_pages = HashSet::new();
        let mut albums = Vec::new();
        let mut artists = Vec::new();
        if let Ok(payload) = track_result {
            for track in Self::parse_search_payload(&payload)? {
                if let Some(page) = track_target_page(&track) {
                    if seen_pages.insert(page) {
                        tracks.push(track);
                    }
                }
            }
        }
        if let Ok(payload) = mixed_result {
            let (mixed_tracks, mixed_albums, mixed_artists) = Self::parse_mixed_payload(&payload)?;
            for track in mixed_tracks {
                let page = track_target_page(&track).unwrap_or_else(|| track.source_track_id.clone());
                if seen_pages.insert(page) {
                    tracks.push(track);
                }
            }
            albums = mixed_albums;
            artists = mixed_artists;
        }
        Ok(ProviderSearchPage {
            tracks,
            artists,
            albums,
            playlists: Vec::new(),
            next_offset: None,
        })
    }

    fn collection_tracks(&self, collection: &CatalogCollection) -> Result<Vec<UnifiedTrack>, PlaybackError> {
        let album_url = collection.external_url.as_deref()
            .and_then(|url| Self::public_url(url, &["/album/"]))
            .ok_or_else(|| PlaybackError::SourceResolution(
                "Bandcamp album row did not carry a public album page".into()
            ))?;
        let response = self.page_client.get(&album_url)
            .send()
            .map_err(|error| PlaybackError::SourceResolution(format!("Could not load {}: {error}", collection.title)))?
            .error_for_status()
            .map_err(|error| PlaybackError::SourceResolution(format!("Could not load {}: {error}", collection.title)))?;
        let final_url = response.url().to_string();
        if Self::public_url(&final_url, &["/album/"]).is_none() {
            return Err(PlaybackError::SourceResolution(
                "Bandcamp album page redirected to an unsafe address".into()
            ));
        }
        let body = response.text()
            .map_err(|error| PlaybackError::SourceResolution(format!("Bandcamp album page was unreadable: {error}")))?;
        Self::parse_album_html_page(&body, collection)
    }
}

fn track_target_page(track: &UnifiedTrack) -> Option<String> {
    match &track.target {
        PlaybackTarget::Native(PlaybackSource::RemoteStream { provider_id, provider_track_id })
            if provider_id == "bandcamp" => Some(provider_track_id.clone()),
        _ => None,
    }
}
