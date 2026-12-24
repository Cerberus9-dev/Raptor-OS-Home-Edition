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
    check_cancel, CatalogArtist, CatalogCollection, ProviderArtistProfile, ProviderCapabilities,
    ProviderSearchPage, SearchProvider, SearchRequest, SearchSort,
};

const API_ROOT: &str = "https://api.audius.co/v1";
const APP_NAME: &str = "RaptorMusic";

/// Audius's public catalog adapter.
///
/// Search uses the public v1 API (no account or developer key), returns
/// normalized tracks, artists, albums, and playlists, and supports offset
/// pagination. Playback streams from Audius's public stream endpoint through
/// the shared audio engine. Hidden, deleted, unlisted, gated, and
/// non-streamable tracks are filtered out before they reach the UI.
pub struct AudiusAdapter {
    client: Client,
}

impl AudiusAdapter {
    pub fn new() -> Result<Self, PlaybackError> {
        let client = crate::public_http_client_builder()
            .user_agent(concat!("RaptorMusic/", env!("CARGO_PKG_VERSION")))
            .connect_timeout(Duration::from_secs(8))
            .timeout(Duration::from_secs(15))
            .build()
            .map_err(|error| PlaybackError::SourceResolution(error.to_string()))?;
        Ok(Self { client })
    }

    fn get_json(
        &self,
        path: &str,
        query: &[(&str, &str)],
        cancel: Option<&CancelToken>,
    ) -> Result<Value, PlaybackError> {
        check_cancel(cancel)?;
        let response = self
            .client
            .get(format!("{API_ROOT}{path}"))
            .query(query)
            .send()
            .map_err(|error| {
                PlaybackError::SourceResolution(format!("Audius request failed: {error}"))
            })?;
        check_cancel(cancel)?;
        let response = response.error_for_status().map_err(|error| {
            PlaybackError::SourceResolution(format!("Audius request returned an error: {error}"))
        })?;
        response.json().map_err(|error| {
            PlaybackError::SourceResolution(format!("Audius returned unreadable data: {error}"))
        })
    }

    fn fetch_tracks_page(
        &self,
        query: &str,
        offset: u32,
        limit: u32,
        sort: SearchSort,
        cancel: Option<&CancelToken>,
    ) -> Result<(Vec<UnifiedTrack>, Option<u32>), PlaybackError> {
        let offset_value = offset.to_string();
        let limit_value = limit.to_string();
        let payload = self.get_json(
            "/tracks/search",
            &[
                ("query", query),
                ("limit", limit_value.as_str()),
                ("offset", offset_value.as_str()),
                ("sort_method", normalized_sort_method(sort)),
                ("app_name", APP_NAME),
            ],
            cancel,
        )?;
        let (tracks, raw_count) = parse_tracks_with_raw_count(&payload)?;
        let next_offset = if raw_count >= limit as usize {
            Some(offset.saturating_add(limit))
        } else {
            None
        };
        Ok((tracks, next_offset))
    }

    fn fetch_artist_page(
        &self,
        query: &str,
        offset: u32,
        limit: u32,
        sort: SearchSort,
        cancel: Option<&CancelToken>,
    ) -> Result<ProviderSearchPage, PlaybackError> {
        let offset_value = offset.to_string();
        let limit_value = limit.to_string();
        let payload = self.get_json(
            "/users/search",
            &[
                ("query", query),
                ("limit", limit_value.as_str()),
                ("offset", offset_value.as_str()),
                ("sort_method", normalized_sort_method(sort)),
                ("app_name", APP_NAME),
            ],
            cancel,
        )?;
        let raw_count = payload
            .get("data")
            .and_then(Value::as_array)
            .ok_or_else(|| {
                PlaybackError::SourceResolution(
                    "Audius returned an unexpected artist search response".into(),
                )
            })?
            .len();
        let mut seen = HashSet::new();
        let artists = parse_artist_search_page(&payload, &mut seen)?;
        let next_offset = if raw_count >= limit as usize {
            Some(offset.saturating_add(limit))
        } else {
            None
        };
        Ok(ProviderSearchPage {
            artists,
            next_offset,
            ..Default::default()
        })
    }

    /// One page of Audius artist search. The desktop runs this beside the
    /// track, collection, and podcast workers so no endpoint blocks another.
    pub fn search_artists_page(
        &self,
        query: &str,
        offset: u32,
        limit: u32,
        sort: SearchSort,
        cancel: Option<&CancelToken>,
    ) -> Result<ProviderSearchPage, PlaybackError> {
        let query = query.trim();
        if query.is_empty() {
            return Ok(ProviderSearchPage::default());
        }
        check_cancel(cancel)?;
        self.fetch_artist_page(query, offset, limit.clamp(1, 50), sort, cancel)
    }

    /// Audius autocomplete returns albums and playlists in one response.
    pub fn search_collections(
        &self,
        query: &str,
        cancel: Option<&CancelToken>,
    ) -> Result<Vec<CatalogCollection>, PlaybackError> {
        let query = query.trim();
        if query.is_empty() {
            return Ok(Vec::new());
        }
        check_cancel(cancel)?;
        let payload = self.get_json(
            "/search/autocomplete",
            &[("query", query), ("app_name", APP_NAME)],
            cancel,
        )?;
        parse_collections(&payload)
    }

    /// First-page artist and album/playlist rows. These endpoints run
    /// concurrently and are best effort: a failure in one must not remove
    /// tracks already found by the other.
    fn first_page_entities(
        &self,
        query: &str,
        sort: SearchSort,
        cancel: Option<&CancelToken>,
    ) -> (Vec<CatalogArtist>, Vec<CatalogCollection>) {
        std::thread::scope(|scope| {
            let artists = scope.spawn(|| self.fetch_artist_page(query, 0, 20, sort, cancel));
            let collections = scope.spawn(|| self.search_collections(query, cancel));
            let artists = artists
                .join()
                .ok()
                .and_then(Result::ok)
                .map(|page| page.artists)
                .unwrap_or_default();
            let collections = collections
                .join()
                .ok()
                .and_then(Result::ok)
                .unwrap_or_default();
            (artists, collections)
        })
    }

    fn fetch_artist_profile(&self, artist: &CatalogArtist) -> Result<ProviderArtistProfile, String> {
        if artist.id.is_empty()
            || !artist
                .id
                .chars()
                .all(|ch| ch.is_ascii_alphanumeric() || ch == '-' || ch == '_')
        {
            return Err("Invalid artist identifier".to_string());
        }
        let payload = self
            .get_json(&format!("/users/{}", artist.id), &[("app_name", APP_NAME)], None)
            .map_err(|error| format!("Artist profile request failed: {error}"))?;
        let data = payload
            .get("data")
            .filter(|value| value.is_object())
            .ok_or_else(|| "Artist profile response had an unexpected shape".to_string())?;
        let name = data
            .get("name")
            .and_then(Value::as_str)
            .filter(|value| !value.trim().is_empty())
            .unwrap_or(&artist.name)
            .to_string();
        let handle = data
            .get("handle")
            .and_then(Value::as_str)
            .filter(|value| !value.trim().is_empty())
            .unwrap_or(&artist.handle)
            .to_string();
        let bio = data.get("bio").and_then(Value::as_str).unwrap_or("").to_string();
        let follower_count = data.get("follower_count").and_then(Value::as_u64).unwrap_or(0);
        let track_count = data.get("track_count").and_then(Value::as_u64).unwrap_or(0);

        // Albums and tracks are separate public endpoints. Load them in
        // parallel so one slow catalog does not add to the other's latency;
        // each loop is bounded and stops early on a short page.
        let this = self;
        let (albums_result, tracks_result) = std::thread::scope(|scope| {
            let albums_id = artist.id.clone();
            let albums_name = name.clone();
            let albums_handle = scope.spawn(move || this.fetch_artist_album_pages(&albums_id, &albums_name));
            let tracks_id = artist.id.clone();
            let tracks_name = name.clone();
            let tracks_handle = scope.spawn(move || this.fetch_artist_track_pages(&tracks_id, &tracks_name));
            (
                albums_handle
                    .join()
                    .unwrap_or_else(|_| Err("Artist album worker stopped unexpectedly".into())),
                tracks_handle
                    .join()
                    .unwrap_or_else(|_| Err("Artist track worker stopped unexpectedly".into())),
            )
        });
        let albums = albums_result?;
        let mut tracks = tracks_result?;
        for track in &mut tracks {
            if track.artists.first().is_some_and(|name| name == "Unknown artist") {
                track.artists = vec![name.clone()];
            }
        }
        Ok(ProviderArtistProfile {
            name,
            handle,
            bio,
            follower_count,
            track_count,
            albums,
            tracks,
        })
    }

    fn fetch_artist_album_pages(
        &self,
        artist_id: &str,
        artist_name: &str,
    ) -> Result<Vec<CatalogCollection>, String> {
        let mut albums = Vec::new();
        let mut seen_album_ids = HashSet::new();
        for page in 0..4 {
            let offset = (page * 50).to_string();
            let payload = self
                .get_json(
                    &format!("/users/{artist_id}/albums"),
                    &[("limit", "50"), ("offset", offset.as_str()), ("sort_method", "recent"), ("app_name", APP_NAME)],
                    None,
                )
                .map_err(|error| format!("Artist albums request failed: {error}"));
            let payload = match payload {
                Ok(payload) => payload,
                Err(error) if page == 0 => return Err(error),
                Err(_) => break,
            };
            let page_albums = match parse_artist_albums(&payload, artist_name) {
                Ok(albums) => albums,
                Err(error) if page == 0 => return Err(error.to_string()),
                Err(_) => break,
            };
            let page_len = page_albums.len();
            for album in page_albums {
                if seen_album_ids.insert(album.id.clone()) {
                    albums.push(album);
                }
            }
            if page_len < 50 {
                break;
            }
        }
        Ok(albums)
    }

    fn fetch_artist_track_pages(
        &self,
        artist_id: &str,
        artist_name: &str,
    ) -> Result<Vec<UnifiedTrack>, String> {
        let mut tracks = Vec::new();
        let mut seen_track_ids = HashSet::new();
        for page in 0..6 {
            let offset = (page * 50).to_string();
            let payload = self
                .get_json(
                    &format!("/users/{artist_id}/tracks"),
                    &[
                        ("limit", "50"),
                        ("offset", offset.as_str()),
                        ("filter_tracks", "public"),
                        ("gate_condition", "ungated"),
                        ("sort", "date"),
                        ("sort_direction", "desc"),
                        ("app_name", APP_NAME),
                    ],
                    None,
                )
                .map_err(|error| format!("Artist tracks request failed: {error}"));
            let payload = match payload {
                Ok(payload) => payload,
                Err(error) if page == 0 => return Err(error),
                Err(_) => break,
            };
            let page_tracks = match parse_audius_tracks(&payload) {
                Ok(tracks) => tracks,
                Err(error) if page == 0 => return Err(error.to_string()),
                Err(_) => break,
            };
            let page_len = page_tracks.len();
            for track in page_tracks {
                let key = format!("{}:{}", track.id, track.title);
                if seen_track_ids.insert(key) {
                    tracks.push(track);
                }
            }
            if page_len < 50 {
                break;
            }
        }
        if tracks.is_empty() && artist_name.trim().is_empty() {
            return Err("Artist has no playable tracks".into());
        }
        Ok(tracks)
    }
}

impl SearchProvider for AudiusAdapter {
    fn source_kind(&self) -> AudioSourceKind {
        AudioSourceKind::Audius
    }

    fn capabilities(&self) -> ProviderCapabilities {
        ProviderCapabilities {
            tracks: true,
            artists: true,
            albums: true,
            playlists: true,
            metadata: true,
            artwork: true,
            native_playback: true,
            collection_playback: true,
            recommendations: true,
        }
    }

    fn search_page(&self, request: &SearchRequest<'_>) -> Result<ProviderSearchPage, PlaybackError> {
        request.check_cancelled()?;
        let query = request.query.trim();
        if query.is_empty() {
            return Ok(ProviderSearchPage::default());
        }
        let limit = request.limit.clamp(1, 100);
        let offset = request.offset;
        if request.sort == SearchSort::Independent {
            // Independent discovery mixes the relevant and newest public
            // uploads so smaller artists are not buried under popular tracks.
            let relevant_request = SearchRequest {
                query,
                offset,
                limit,
                sort: SearchSort::Relevant,
                cancel: request.cancel,
            };
            let recent_request = SearchRequest {
                query,
                offset,
                limit,
                sort: SearchSort::Recent,
                cancel: request.cancel,
            };
            let (relevant, recent) = std::thread::scope(|scope| {
                let recent = scope.spawn(|| self.search_page(&recent_request));
                let relevant = self.search_page(&relevant_request);
                (
                    relevant,
                    recent
                        .join()
                        .unwrap_or_else(|_| Err(PlaybackError::SourceResolution("Recent discovery worker stopped unexpectedly".into()))),
                )
            });
            let relevant = relevant?;
            let recent = recent.unwrap_or_default();
            let next_offset = relevant.next_offset.or(recent.next_offset);
            let tracks = interleave_discovery(relevant.tracks, recent.tracks);
            return Ok(ProviderSearchPage {
                tracks,
                next_offset,
                ..Default::default()
            });
        }
        let (tracks_result, (artists, collections)) = std::thread::scope(|scope| {
            let entities = if offset == 0 {
                Some(scope.spawn(|| self.first_page_entities(query, request.sort, request.cancel)))
            } else {
                None
            };
            let tracks = self.fetch_tracks_page(query, offset, limit, request.sort, request.cancel);
            let entities = entities
                .and_then(|handle| handle.join().ok())
                .unwrap_or_default();
            (tracks, entities)
        });
        let (tracks, next_offset) = tracks_result?;
        let (albums, playlists) = collections
            .into_iter()
            .partition(|collection| collection.kind == "Album");
        Ok(ProviderSearchPage {
            tracks,
            artists,
            albums,
            playlists,
            next_offset,
        })
    }

    fn collection_tracks(&self, collection: &CatalogCollection) -> Result<Vec<UnifiedTrack>, PlaybackError> {
        if collection.id.is_empty()
            || !collection
                .id
                .chars()
                .all(|ch| ch.is_ascii_alphanumeric() || ch == '-' || ch == '_')
        {
            return Err(PlaybackError::SourceResolution(
                "Invalid album or playlist identifier".into(),
            ));
        }
        let payload = self
            .get_json(
                &format!("/playlists/{}/tracks", collection.id),
                &[("app_name", APP_NAME)],
                None,
            )
            .map_err(|error| {
                PlaybackError::SourceResolution(format!("Could not load {}: {error}", collection.title))
            })?;
        let mut tracks = parse_audius_tracks(&payload)?;
        for track in &mut tracks {
            if track.album.is_none() && !collection.title.trim().is_empty() {
                track.album = Some(collection.title.clone());
            }
        }
        Ok(tracks)
    }

    fn artist_profile(&self, artist: &CatalogArtist) -> Result<ProviderArtistProfile, PlaybackError> {
        self.fetch_artist_profile(artist)
            .map_err(PlaybackError::SourceResolution)
    }

    fn related_tracks(&self, seed: &UnifiedTrack, limit: usize) -> Result<Vec<UnifiedTrack>, PlaybackError> {
        if seed.source != AudioSourceKind::Audius {
            return Err(PlaybackError::SourceResolution(
                "Audius related tracks need an Audius seed track".into(),
            ));
        }
        let id = seed.source_track_id.trim();
        if id.is_empty()
            || !id
                .chars()
                .all(|ch| ch.is_ascii_alphanumeric() || ch == '-' || ch == '_')
        {
            return Err(PlaybackError::SourceResolution(
                "Audius returned an invalid track identifier".into(),
            ));
        }
        let limit = limit.clamp(1, 25);
        let limit_value = limit.to_string();
        let payload = self.get_json(
            &format!("/tracks/{id}/related"),
            &[("limit", limit_value.as_str()), ("app_name", APP_NAME)],
            None,
        )?;
        Ok(parse_audius_tracks(&payload)?
            .into_iter()
            .filter(|track| track.id != seed.id)
            .take(limit)
            .collect())
    }
}

/// Public Audius API sort name. "Independent" is handled by the adapter as an
/// interleave of relevant and recent pages, so this maps to relevant.
fn normalized_sort_method(value: SearchSort) -> &'static str {
    match value {
        SearchSort::Popular => "popular",
        SearchSort::Recent => "recent",
        SearchSort::Relevant | SearchSort::Independent => "relevant",
    }
}

/// Interleaves relevant and recent discovery rows, keeping the first copy of
/// a duplicate track id and preserving one row from each source in turn.
fn interleave_discovery(relevant: Vec<UnifiedTrack>, recent: Vec<UnifiedTrack>) -> Vec<UnifiedTrack> {
    let mut seen = HashSet::new();
    let mut merged = Vec::with_capacity(relevant.len() + recent.len());
    let mut relevant_iter = relevant.into_iter().peekable();
    let mut recent_iter = recent.into_iter().peekable();
    let mut take_relevant = true;
    loop {
        let next = if take_relevant {
            relevant_iter.next().or_else(|| recent_iter.next())
        } else {
            recent_iter.next().or_else(|| relevant_iter.next())
        };
        let Some(track) = next else { break };
        if seen.insert(track.id) {
            merged.push(track);
            take_relevant = !take_relevant;
        }
    }
    merged
}

fn audius_flag(value: &Value, key: &str, default: bool) -> bool {
    match value.get(key) {
        Some(Value::Bool(flag)) => *flag,
        Some(Value::String(flag)) => flag.eq_ignore_ascii_case("true"),
        _ => default,
    }
}

fn parse_tracks_with_raw_count(payload: &Value) -> Result<(Vec<UnifiedTrack>, usize), PlaybackError> {
    let rows = payload
        .get("data")
        .and_then(Value::as_array)
        .ok_or_else(|| {
            PlaybackError::SourceResolution("Audius returned an unexpected search response".into())
        })?;
    let raw_count = rows.len();
    let mut tracks = Vec::new();
    for row in rows {
        // Do not display hidden, unavailable, gated, or non-streamable items as
        // playable results. The player repeats this provider check at playback.
        if !audius_flag(row, "is_streamable", false)
            || audius_flag(row, "is_unlisted", false)
            || audius_flag(row, "is_stream_gated", false)
            || !audius_flag(row, "is_available", true)
            || audius_flag(row, "is_delete", false)
        {
            continue;
        }
        let Some(provider_track_id) = row.get("id").and_then(Value::as_str) else {
            continue;
        };
        if provider_track_id.is_empty()
            || !provider_track_id
                .chars()
                .all(|ch| ch.is_ascii_alphanumeric() || ch == '-' || ch == '_')
        {
            continue;
        }
        let Some(title) = row
            .get("title")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|title| !title.is_empty())
        else {
            continue;
        };
        let artist = row
            .get("user")
            .and_then(|user| user.get("name"))
            .and_then(Value::as_str)
            .filter(|name| !name.trim().is_empty())
            .unwrap_or("Unknown artist");
        let album = row
            .get("album")
            .and_then(|album| album.get("title"))
            .and_then(Value::as_str)
            .filter(|value| !value.trim().is_empty())
            .map(str::to_owned);
        let duration_secs = row.get("duration").and_then(Value::as_u64);
        let artwork_url = audius_artwork_url(row, "artwork");
        tracks.push(UnifiedTrack::from_provider(
            ProviderTrackRecord {
                source: AudioSourceKind::Audius,
                source_track_id: provider_track_id.to_owned(),
                title: title.to_owned(),
                artists: vec![artist.to_owned()],
                album,
                artwork_url,
                duration_secs,
                isrc: None,
            },
            PlaybackAccess::DirectStream,
            PlaybackTarget::Native(PlaybackSource::RemoteStream {
                provider_id: "audius".into(),
                provider_track_id: provider_track_id.to_owned(),
            }),
        ));
    }
    Ok((tracks, raw_count))
}

fn parse_audius_tracks(payload: &Value) -> Result<Vec<UnifiedTrack>, PlaybackError> {
    Ok(parse_tracks_with_raw_count(payload)?.0)
}

fn valid_audius_id(value: &str) -> bool {
    !value.is_empty()
        && value
            .chars()
            .all(|ch| ch.is_ascii_alphanumeric() || ch == '-' || ch == '_')
}

fn audius_external_url(row: &Value) -> Option<String> {
    let permalink = row.get("permalink").and_then(Value::as_str)?.trim();
    if !permalink.starts_with('/')
        || permalink.contains(char::is_whitespace)
        || permalink.contains("..")
    {
        return None;
    }
    Some(format!("https://audius.co{permalink}"))
}

fn parse_collections(payload: &Value) -> Result<Vec<CatalogCollection>, PlaybackError> {
    let data = payload.get("data").ok_or_else(|| {
        PlaybackError::SourceResolution(
            "Audius returned an unexpected collection search response".into(),
        )
    })?;
    let mut collections = Vec::new();
    for (key, kind) in [("albums", "Album"), ("playlists", "Playlist")] {
        let Some(rows) = data.get(key).and_then(Value::as_array) else {
            continue;
        };
        for row in rows {
            let Some(id) = row.get("id").and_then(Value::as_str) else {
                continue;
            };
            if !valid_audius_id(id) {
                continue;
            }
            if row.get("is_private").and_then(Value::as_bool) == Some(true)
                || row.get("is_delete").and_then(Value::as_bool) == Some(true)
            {
                continue;
            }
            let title = row
                .get("playlist_name")
                .and_then(Value::as_str)
                .or_else(|| row.get("title").and_then(Value::as_str))
                .map(str::trim)
                .filter(|value| !value.is_empty());
            let Some(title) = title else {
                continue;
            };
            let creator = row
                .get("user")
                .and_then(|user| user.get("name"))
                .and_then(Value::as_str)
                .filter(|name| !name.trim().is_empty())
                .unwrap_or("Unknown artist");
            collections.push(CatalogCollection {
                provider: "audius".into(),
                id: id.to_string(),
                title: title.to_string(),
                creator: creator.to_string(),
                kind: kind.to_string(),
                artwork_url: audius_artwork_url(row, "artwork"),
                external_url: audius_external_url(row),
                track_count: row.get("track_count").and_then(Value::as_u64),
            });
        }
    }
    Ok(collections)
}

fn parse_artist_search_page(
    payload: &Value,
    seen: &mut HashSet<String>,
) -> Result<Vec<CatalogArtist>, PlaybackError> {
    let data = payload
        .get("data")
        .and_then(Value::as_array)
        .ok_or_else(|| {
            PlaybackError::SourceResolution(
                "Audius returned an unexpected artist search response".into(),
            )
        })?;
    let mut artists = Vec::new();
    for entry in data {
        let Some(id) = entry.get("id").and_then(Value::as_str) else {
            continue;
        };
        let Some(handle) = entry.get("handle").and_then(Value::as_str) else {
            continue;
        };
        let name = entry
            .get("name")
            .and_then(Value::as_str)
            .filter(|name| !name.trim().is_empty())
            .or_else(|| entry.get("handle").and_then(Value::as_str));
        let Some(name) = name else {
            continue;
        };
        if !valid_audius_id(id)
            || handle.is_empty()
            || handle.contains('/')
            || !seen.insert(id.to_string())
        {
            continue;
        }
        artists.push(CatalogArtist {
            provider: "audius".into(),
            id: id.to_string(),
            name: name.to_string(),
            handle: handle.to_string(),
            artwork_url: audius_artwork_url(entry, "profile_picture"),
            external_url: audius_external_url(entry),
            followers: entry.get("follower_count").and_then(Value::as_u64),
            track_count: entry.get("track_count").and_then(Value::as_u64),
        });
    }
    Ok(artists)
}

fn parse_artist_albums(
    payload: &Value,
    artist_name: &str,
) -> Result<Vec<CatalogCollection>, PlaybackError> {
    let rows = payload
        .get("data")
        .and_then(Value::as_array)
        .ok_or_else(|| {
            PlaybackError::SourceResolution(
                "Audius artist albums response had an unexpected shape".into(),
            )
        })?;
    let mut albums = Vec::new();
    let mut seen = HashSet::new();
    for row in rows {
        let Some(id) = row.get("id").and_then(Value::as_str) else {
            continue;
        };
        if !valid_audius_id(id) || !seen.insert(id.to_string()) {
            continue;
        }
        let title = row
            .get("playlist_name")
            .and_then(Value::as_str)
            .or_else(|| row.get("title").and_then(Value::as_str))
            .or_else(|| row.get("name").and_then(Value::as_str))
            .map(str::trim)
            .filter(|value| !value.is_empty());
        let Some(title) = title else {
            continue;
        };
        let creator = row
            .get("user")
            .and_then(|user| user.get("name"))
            .and_then(Value::as_str)
            .filter(|value| !value.trim().is_empty())
            .unwrap_or(artist_name);
        albums.push(CatalogCollection {
            provider: "audius".into(),
            id: id.to_string(),
            title: title.to_string(),
            creator: creator.to_string(),
            kind: "Album".into(),
            artwork_url: audius_artwork_url(row, "artwork"),
            external_url: audius_external_url(row),
            track_count: row.get("track_count").and_then(Value::as_u64),
        });
    }
    Ok(albums)
}

/// Audius returns artwork as a size map; pick the best size whose host is an
/// approved Audius content host. Missing or malformed artwork stays absent
/// and the UI shows its music-note placeholder.
fn audius_artwork_url(value: &Value, field: &str) -> Option<String> {
    let artwork = value.get(field)?;
    for key in ["480x480", "1000x1000", "150x150", "small", "medium", "large"] {
        let Some(candidate) = artwork.get(key).and_then(Value::as_str) else {
            continue;
        };
        let Ok(parsed) = reqwest::Url::parse(candidate) else {
            continue;
        };
        if parsed.scheme() == "https"
            && parsed.port_or_known_default() == Some(443)
            && is_approved_audius_artwork_host(parsed.host_str().unwrap_or_default())
        {
            return Some(candidate.to_string());
        }
    }
    None
}

fn is_approved_audius_artwork_host(host: &str) -> bool {
    let host = host.trim_end_matches('.').to_ascii_lowercase();
    host == "audius.co"
        || host.ends_with(".audius.co")
        || host.ends_with(".audiususercontent.com")
        || host.ends_with(".figment.io")
        || host.ends_with(".monophonic.digital")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn online_search_keeps_only_public_streamable_tracks() {
        let payload = serde_json::json!({
            "data": [
                {
                    "id": "track_public_01",
                    "title": "Example Song",
                    "user": { "name": "Example Artist" },
                    "album": { "title": "Example Album" },
                    "genre": "Electronic",
                    "duration": 187,
                    "is_streamable": true,
                    "is_unlisted": false,
                    "is_stream_gated": false,
                    "is_available": true,
                    "is_delete": false,
                    "artwork": { "480x480": "https://audius-content-1.figment.io/art.jpg" }
                },
                { "id": "track_hidden_02", "title": "Hidden Song", "is_streamable": true, "is_unlisted": true },
                { "id": "track_gated_03", "title": "Gated Song", "is_streamable": true, "is_stream_gated": true },
                { "id": "track_unavailable_04", "title": "Unavailable Song", "is_streamable": true, "is_available": false },
                { "id": "track_nonstreamable_05", "title": "Non-streamable Song", "is_streamable": false },
                { "id": "invalid/id", "title": "Invalid Identifier", "is_streamable": true }
            ]
        });

        let tracks = parse_audius_tracks(&payload).expect("valid provider response");
        assert_eq!(tracks.len(), 1);
        let track = &tracks[0];
        assert_eq!(track.source, AudioSourceKind::Audius);
        assert_eq!(track.title, "Example Song");
        assert_eq!(track.artists, vec!["Example Artist"]);
        assert_eq!(track.album.as_deref(), Some("Example Album"));
        assert_eq!(track.duration_secs, Some(187));
        assert_eq!(track.access, PlaybackAccess::DirectStream);
        assert_eq!(
            track.artwork_url.as_deref(),
            Some("https://audius-content-1.figment.io/art.jpg")
        );
        assert_eq!(
            track.target,
            PlaybackTarget::Native(PlaybackSource::RemoteStream {
                provider_id: "audius".into(),
                provider_track_id: "track_public_01".into(),
            })
        );

        let repeated = parse_audius_tracks(&payload).expect("same provider response");
        assert_eq!(track.id, repeated[0].id, "online IDs must remain stable across searches");
    }

    #[test]
    fn unexpected_online_search_shape_is_reported() {
        let error = parse_audius_tracks(&serde_json::json!({"results": []}))
            .expect_err("unexpected API shape must not look like an empty successful search");
        assert!(error.to_string().contains("unexpected search response"));
    }

    #[test]
    fn parses_album_and_playlist_results_without_private_items() {
        let payload = serde_json::json!({"data": {
            "albums": [
                {"id": "album_1", "playlist_name": "Independent EP", "user": {"name": "Small Artist"}, "is_private": false},
                {"id": "album_2", "playlist_name": "Hidden", "is_private": true}
            ],
            "playlists": [
                {"id": "playlist_1", "playlist_name": "Deep Cuts", "user": {"name": "Curator"}, "is_delete": false, "permalink": "/curator/playlist/deep-cuts"}
            ]
        }});
        let items = parse_collections(&payload).expect("valid autocomplete payload");
        assert_eq!(items.len(), 2);
        assert_eq!(items[0].kind, "Album");
        assert_eq!(items[0].creator, "Small Artist");
        assert_eq!(items[1].kind, "Playlist");
        assert_eq!(items[1].provider, "audius");
        assert_eq!(items[1].external_url.as_deref(), Some("https://audius.co/curator/playlist/deep-cuts"));
    }

    #[test]
    fn malformed_collection_payload_is_not_an_empty_success() {
        assert!(parse_collections(&serde_json::json!({"oops": []})).is_err());
    }

    #[test]
    fn artist_search_page_filters_invalid_rows_and_deduplicates_across_pages() {
        let mut seen = HashSet::new();
        let first = serde_json::json!({"data": [
            {"id": "artist-1", "name": "femtanyl", "handle": "femtanyl", "follower_count": 12},
            {"id": "artist-1", "name": "Duplicate", "handle": "duplicate"},
            {"id": "bad/id", "name": "Invalid", "handle": "invalid"},
            {"id": "artist-2", "name": "", "handle": "artist_two"}
        ]});
        let second = serde_json::json!({"data": [
            {"id": "artist-1", "name": "femtanyl duplicate", "handle": "femtanyl"},
            {"id": "artist-3", "name": "New Artist", "handle": "new_artist"}
        ]});
        let mut artists = parse_artist_search_page(&first, &mut seen).unwrap();
        artists.extend(parse_artist_search_page(&second, &mut seen).unwrap());
        assert_eq!(artists.len(), 3);
        assert_eq!(artists[0].provider, "audius");
        assert_eq!(artists[0].name, "femtanyl");
        assert_eq!(artists[0].followers, Some(12));
        assert_eq!(artists[1].name, "artist_two");
        assert_eq!(artists[2].name, "New Artist");
    }

    #[test]
    fn artist_search_page_rejects_unexpected_response_shape() {
        let error = parse_artist_search_page(&serde_json::json!({"results": []}), &mut HashSet::new())
            .expect_err("unexpected provider shape must not appear as empty success");
        assert!(error
            .to_string()
            .contains("unexpected artist search response"));
    }

    #[test]
    fn parses_and_deduplicates_audius_artist_albums() {
        let payload = serde_json::json!({"data": [
            {"id": "album-1", "playlist_name": "First EP", "user": {"name": "Indie Artist"}},
            {"id": "album-1", "playlist_name": "Duplicate EP", "user": {"name": "Indie Artist"}},
            {"id": "album-2", "title": "Second Album"},
            {"id": "bad id", "title": "Invalid"}
        ]});
        let albums = parse_artist_albums(&payload, "Fallback Artist").unwrap();
        assert_eq!(albums.len(), 2);
        assert_eq!(albums[0].title, "First EP");
        assert_eq!(albums[0].creator, "Indie Artist");
        assert_eq!(albums[0].provider, "audius");
        assert_eq!(albums[0].kind, "Album");
        assert_eq!(albums[1].title, "Second Album");
        assert_eq!(albums[1].creator, "Fallback Artist");
    }

    #[test]
    fn malformed_audius_artist_album_payload_is_not_an_empty_success() {
        assert!(parse_artist_albums(&serde_json::json!({"data": null}), "Artist").is_err());
    }

    #[test]
    fn audius_artwork_uses_the_first_https_allowlisted_size() {
        let row = serde_json::json!({
            "artwork": {
                "150x150": "http://insecure.audiususercontent.com/a.jpg",
                "480x480": "https://audius-content-1.audiususercontent.com/b.jpg",
                "1000x1000": "https://evil.invalid/c.jpg"
            }
        });
        assert_eq!(
            audius_artwork_url(&row, "artwork").as_deref(),
            Some("https://audius-content-1.audiususercontent.com/b.jpg")
        );
        assert!(audius_artwork_url(&serde_json::json!({}), "artwork").is_none());
        assert!(audius_artwork_url(&serde_json::json!({
            "artwork": {"480x480": "https://evil.invalid/c.jpg"}
        }), "artwork").is_none());
    }

    #[test]
    fn independent_discovery_interleaves_and_deduplicates_sources() {
        let track = |id: &str, title: &str| {
            UnifiedTrack::from_provider(
                ProviderTrackRecord {
                    source: AudioSourceKind::Audius,
                    source_track_id: id.into(),
                    title: title.into(),
                    artists: vec!["Independent artist".into()],
                    album: None,
                    artwork_url: None,
                    duration_secs: Some(120),
                    isrc: None,
                },
                PlaybackAccess::DirectStream,
                PlaybackTarget::Native(PlaybackSource::RemoteStream {
                    provider_id: "audius".into(),
                    provider_track_id: id.into(),
                }),
            )
        };
        let relevant = vec![track("1", "Relevant A"), track("2", "Shared"), track("3", "Relevant B")];
        let recent = vec![track("4", "Recent A"), track("2", "Shared duplicate"), track("5", "Recent B")];
        let merged = interleave_discovery(relevant, recent);
        assert_eq!(merged.len(), 5);
        assert_eq!(merged[0].title, "Relevant A");
        assert_eq!(merged[1].title, "Recent A");
        assert_eq!(merged[2].title, "Shared");
        assert_eq!(merged[3].title, "Recent B");
        assert_eq!(merged[4].title, "Relevant B");
    }
}
