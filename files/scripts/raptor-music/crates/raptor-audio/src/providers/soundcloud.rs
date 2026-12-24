use reqwest::blocking::Client;
use raptor_core::models::{
    AudioSourceKind, PlaybackAccess, PlaybackSource, PlaybackTarget, ProviderTrackRecord,
    UnifiedTrack,
};
use serde_json::Value;
use std::collections::HashSet;
use std::sync::{Mutex, OnceLock};
use std::time::Duration;

use crate::error::PlaybackError;
use crate::providers::{
    check_cancel, CatalogArtist, CatalogCollection, ProviderArtistProfile, ProviderCapabilities,
    ProviderSearchPage, SearchProvider, SearchRequest,
};

const API_ROOT: &str = "https://api-v2.soundcloud.com";
const BROWSER_USER_AGENT: &str =
    "Mozilla/5.0 (X11; Linux x86_64; rv:128.0) Gecko/20100101 Firefox/128.0";

/// SoundCloud's own web player signs its public API calls with a client id
/// baked into its JavaScript bundle. Raptor Music reads that same public
/// id out of the bundle at runtime — no account, no developer app, no key
/// the user has to supply. The last known public id is tried first so the
/// first search stays fast; if it is rejected the adapter scrapes a fresh
/// id once, shares it, and retries. If both fail, search reports the failure
/// instead of an empty list.
const FALLBACK_CLIENT_ID: &str = "QW0qbMDXBJPGUt2wdyYHyfRpJ2iBU0zr";

static SHARED_CLIENT_ID: OnceLock<Mutex<Option<String>>> = OnceLock::new();
static SCRAPE_LOCK: OnceLock<Mutex<()>> = OnceLock::new();

fn shared_client_id_slot() -> &'static Mutex<Option<String>> {
    SHARED_CLIENT_ID.get_or_init(|| Mutex::new(None))
}

fn scrape_lock() -> &'static Mutex<()> {
    SCRAPE_LOCK.get_or_init(|| Mutex::new(()))
}

fn cached_client_id() -> String {
    shared_client_id_slot()
        .lock()
        .unwrap()
        .clone()
        .unwrap_or_else(|| FALLBACK_CLIENT_ID.to_string())
}

fn store_client_id(client_id: String) {
    *shared_client_id_slot().lock().unwrap() = Some(client_id);
}

/// SoundCloud adapter: search and catalog metadata through the public
/// `api-v2` endpoints, playback through yt-dlp or a direct sndcdn stream.
/// SoundCloud streams are often encrypted HLS, so playback resolution hands
/// those pages to yt-dlp the same way the YouTube adapter does.
pub struct SoundCloudAdapter {
    client: Client,
}

impl SoundCloudAdapter {
    pub fn new() -> Result<Self, PlaybackError> {
        let client = crate::public_http_client_builder()
            .timeout(Duration::from_secs(15))
            .user_agent(concat!("RaptorMusic/", env!("CARGO_PKG_VERSION")))
            .build()
            .map_err(|error| PlaybackError::SourceResolution(error.to_string()))?;
        Ok(Self { client })
    }

    /// Pulls the public web client id out of SoundCloud's own JavaScript.
    /// The id lives in the app bundle served from `a-v2.sndcdn.com`; this
    /// reads the homepage, downloads the listed bundles, and takes the
    /// first `client_id:"..."` value it finds.
    fn scrape_client_id(client: &Client) -> Result<String, PlaybackError> {
        let homepage = client.get("https://soundcloud.com/")
            .header(reqwest::header::USER_AGENT, BROWSER_USER_AGENT)
            .send()
            .map_err(|error| PlaybackError::SourceResolution(format!("SoundCloud homepage failed: {error}")))?
            .error_for_status()
            .map_err(|error| PlaybackError::SourceResolution(format!("SoundCloud homepage returned an error: {error}")))?
            .text()
            .map_err(|error| PlaybackError::SourceResolution(format!("SoundCloud homepage was unreadable: {error}")))?;
        let mut bundle_urls = Vec::new();
        for part in homepage.split("https://a-v2.sndcdn.com/assets/") {
            let Some(end) = part.find(".js") else { continue };
            let name = &part[..end];
            if name.chars().all(|ch| ch.is_ascii_alphanumeric() || ch == '-' || ch == '_') {
                bundle_urls.push(format!("https://a-v2.sndcdn.com/assets/{name}.js"));
            }
        }
        for url in bundle_urls {
            let Ok(body) = client.get(&url)
                .header(reqwest::header::USER_AGENT, BROWSER_USER_AGENT)
                .send()
                .and_then(|response| response.error_for_status())
                .and_then(|response| response.text()) else { continue };
            if let Some(id) = extract_client_id(&body) {
                return Ok(id);
            }
        }
        Err(PlaybackError::SourceResolution(
            "Could not find SoundCloud's public client id in its web player".into(),
        ))
    }

    /// Replaces a rejected client id once. Concurrent callers that failed
    /// with the same old id share the fresh id instead of scraping again.
    fn refresh_client_id(&self, rejected: &str) -> Result<String, PlaybackError> {
        let _guard = scrape_lock().lock().unwrap();
        let current = shared_client_id_slot().lock().unwrap().clone();
        if let Some(current) = current {
            if current != rejected {
                return Ok(current);
            }
        }
        let fresh = Self::scrape_client_id(&self.client)?;
        store_client_id(fresh.clone());
        Ok(fresh)
    }

    fn request_json(
        &self,
        url: &str,
        query: &[(&str, &str)],
    ) -> Result<Value, PlaybackError> {
        let mut client_id = cached_client_id();
        for attempt in 0..2 {
            let mut params = query.to_vec();
            params.push(("client_id", client_id.as_str()));
            let response = self.client.get(url)
                .query(&params)
                .send()
                .map_err(|error| PlaybackError::SourceResolution(format!("SoundCloud request failed: {error}")))?;
            if response.status() == reqwest::StatusCode::UNAUTHORIZED && attempt == 0 {
                client_id = self.refresh_client_id(&client_id).map_err(|_| {
                    PlaybackError::SourceResolution(
                        "SoundCloud rejected its client id and a fresh one could not be found".into(),
                    )
                })?;
                continue;
            }
            let response = response.error_for_status()
                .map_err(|error| PlaybackError::SourceResolution(format!("SoundCloud request returned an error: {error}")))?;
            return response.json()
                .map_err(|error| PlaybackError::SourceResolution(format!("SoundCloud returned unreadable data: {error}")));
        }
        Err(PlaybackError::SourceResolution("SoundCloud request failed".into()))
    }

    fn parse_track(item: &Value) -> Option<UnifiedTrack> {
        let id = item.get("id").and_then(Value::as_u64)
            .or_else(|| item.get("id").and_then(Value::as_str).and_then(|value| value.parse().ok()))?;
        let title = item.get("title").and_then(Value::as_str)?.trim();
        if title.is_empty() {
            return None;
        }
        let artist = item.pointer("/user/username").and_then(Value::as_str)
            .filter(|name| !name.trim().is_empty())
            .unwrap_or("Unknown artist")
            .to_owned();
        let artwork_url = item.get("artwork_url").and_then(Value::as_str)
            .map(|url| url.replace("-large.", "-t500x500."))
            .filter(|url| url.starts_with("https://"));
        let permalink = item.get("permalink_url").and_then(Value::as_str)
            .filter(|url| url.starts_with("https://soundcloud.com/"))?;
        let duration_secs = item.get("duration").and_then(Value::as_u64).map(|ms| ms / 1_000);
        let album = item.get("playlist_title").and_then(Value::as_str)
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .map(str::to_owned);

        let record = ProviderTrackRecord {
            source: AudioSourceKind::SoundCloud,
            source_track_id: id.to_string(),
            title: title.to_owned(),
            artists: vec![artist],
            album,
            artwork_url,
            duration_secs,
            isrc: None,
        };
        // SoundCloud advertises only encrypted HLS transcodings for tracks it
        // restricts. yt-dlp refuses those as DRM protected, so label them as
        // metadata-only instead of promising a stream they cannot play. A
        // same song with a playable copy on another provider then wins dedup.
        let streamable = item.get("streamable").and_then(Value::as_bool).unwrap_or(true);
        let drm_only = item
            .pointer("/media/transcodings")
            .and_then(Value::as_array)
            .is_some_and(|transcodings| {
                !transcodings.is_empty()
                    && transcodings.iter().all(|transcoding| {
                        transcoding
                            .pointer("/format/protocol")
                            .and_then(Value::as_str)
                            .is_some_and(|protocol| {
                                protocol.starts_with("ctr-") || protocol.starts_with("cbc-")
                            })
                    })
            });
        if !streamable || drm_only {
            return Some(UnifiedTrack::from_provider(
                record,
                PlaybackAccess::Unavailable,
                PlaybackTarget::Unavailable,
            ));
        }
        Some(UnifiedTrack::from_provider(
            record,
            PlaybackAccess::DirectStream,
            PlaybackTarget::Native(PlaybackSource::RemoteStream {
                provider_id: "soundcloud".into(),
                provider_track_id: permalink.to_owned(),
            }),
        ))
    }

    fn parse_track_list(payload: &Value) -> Result<(Vec<UnifiedTrack>, usize), PlaybackError> {
        let items = payload.get("collection").and_then(Value::as_array)
            .ok_or_else(|| PlaybackError::SourceResolution(
                "SoundCloud search response did not contain a track list".into()
            ))?;
        let raw_count = items.len();
        Ok((items.iter().filter_map(Self::parse_track).collect(), raw_count))
    }

    fn parse_user(item: &Value) -> Option<CatalogArtist> {
        let id = item.get("id").and_then(Value::as_u64)
            .or_else(|| item.get("id").and_then(Value::as_str).and_then(|value| value.parse().ok()))?;
        let name = item.get("username").and_then(Value::as_str)
            .or_else(|| item.get("full_name").and_then(Value::as_str))?
            .trim();
        if name.is_empty() {
            return None;
        }
        let permalink = item.get("permalink_url").and_then(Value::as_str)
            .filter(|url| url.starts_with("https://soundcloud.com/"))?;
        let handle = permalink
            .trim_end_matches('/')
            .rsplit('/')
            .next()
            .unwrap_or("")
            .to_owned();
        if handle.is_empty() && name.is_empty() {
            return None;
        }
        let artwork_url = item.get("avatar_url").and_then(Value::as_str)
            .map(|url| url.replace("-large.", "-t500x500."))
            .filter(|url| url.starts_with("https://"));
        Some(CatalogArtist {
            provider: "soundcloud".into(),
            id: id.to_string(),
            name: name.to_owned(),
            handle: if handle.is_empty() { name.to_lowercase() } else { handle },
            artwork_url,
            external_url: Some(permalink.to_owned()),
            followers: item.get("followers_count").and_then(Value::as_u64),
            track_count: item.get("track_count").and_then(Value::as_u64),
        })
    }

    fn parse_playlist(item: &Value) -> Option<CatalogCollection> {
        let id = item.get("id").and_then(Value::as_u64)
            .or_else(|| item.get("id").and_then(Value::as_str).and_then(|value| value.parse().ok()))?;
        let title = item.get("title").and_then(Value::as_str)?.trim();
        if title.is_empty() {
            return None;
        }
        let permalink = item.get("permalink_url").and_then(Value::as_str)
            .filter(|url| url.starts_with("https://soundcloud.com/"))?;
        let creator = item.pointer("/user/username").and_then(Value::as_str)
            .filter(|name| !name.trim().is_empty())
            .unwrap_or("Unknown artist");
        let artwork_url = item.get("artwork_url").and_then(Value::as_str)
            .map(|url| url.replace("-large.", "-t500x500."))
            .filter(|url| url.starts_with("https://"));
        let kind = if item.get("is_album").and_then(Value::as_bool) == Some(true) {
            "Album"
        } else {
            "Playlist"
        };
        Some(CatalogCollection {
            provider: "soundcloud".into(),
            id: id.to_string(),
            title: title.to_owned(),
            creator: creator.to_owned(),
            kind: kind.into(),
            artwork_url,
            external_url: Some(permalink.to_owned()),
            track_count: item.get("track_count").and_then(Value::as_u64),
        })
    }

    fn parse_search_page(
        &self,
        query: &str,
        offset: u32,
        limit: u32,
        cancel: Option<&crate::cancel::CancelToken>,
    ) -> Result<ProviderSearchPage, PlaybackError> {
        check_cancel(cancel)?;
        let offset_value = offset.to_string();
        let limit_value = limit.to_string();
        let tracks_url = format!("{API_ROOT}/search/tracks");
        let tracks_payload = self.request_json(
            &tracks_url,
            &[("q", query), ("limit", limit_value.as_str()), ("offset", offset_value.as_str())],
        )?;
        let (tracks, tracks_raw) = Self::parse_track_list(&tracks_payload)?;
        check_cancel(cancel)?;

        // Users, albums, and playlists are independent public endpoints.
        // Fetch them together after the track request has validated the
        // shared client id; an entity failure must not hide tracks.
        let (users_result, albums_result, playlists_result) = std::thread::scope(|scope| {
            let users = scope.spawn(|| self.request_json(
                &format!("{API_ROOT}/search/users"),
                &[("q", query), ("limit", limit_value.as_str()), ("offset", offset_value.as_str())],
            ));
            let albums = scope.spawn(|| self.request_json(
                &format!("{API_ROOT}/search/albums"),
                &[("q", query), ("limit", limit_value.as_str()), ("offset", offset_value.as_str())],
            ));
            let playlists = scope.spawn(|| self.request_json(
                &format!("{API_ROOT}/search/playlists"),
                &[("q", query), ("limit", limit_value.as_str()), ("offset", offset_value.as_str())],
            ));
            (
                users.join().unwrap_or_else(|_| Err(PlaybackError::SourceResolution("SoundCloud artist worker stopped unexpectedly".into()))),
                albums.join().unwrap_or_else(|_| Err(PlaybackError::SourceResolution("SoundCloud album worker stopped unexpectedly".into()))),
                playlists.join().unwrap_or_else(|_| Err(PlaybackError::SourceResolution("SoundCloud playlist worker stopped unexpectedly".into()))),
            )
        });
        let users_payload = users_result.unwrap_or(Value::Null);
        let albums_payload = albums_result.unwrap_or(Value::Null);
        let playlists_payload = playlists_result.unwrap_or(Value::Null);
        let users_items = users_payload.get("collection").and_then(Value::as_array);
        let album_items = albums_payload.get("collection").and_then(Value::as_array);
        let playlist_items = playlists_payload.get("collection").and_then(Value::as_array);
        let users_raw = users_items.map_or(0, Vec::len);
        let albums_raw = album_items.map_or(0, Vec::len);
        let playlists_raw = playlist_items.map_or(0, Vec::len);

        let artists = users_items.map(|items| items.iter().filter_map(Self::parse_user).collect())
            .unwrap_or_default();
        let mut seen_collections = HashSet::new();
        let mut albums = Vec::new();
        for item in album_items.into_iter().flatten() {
            if let Some(collection) = Self::parse_playlist(item) {
                if seen_collections.insert(collection.id.clone()) {
                    albums.push(collection);
                }
            }
        }
        let mut playlists = Vec::new();
        for item in playlist_items.into_iter().flatten() {
            // The albums endpoint already supplies album results. Keep only
            // non-album playlists here so both sections stay distinct.
            if item.get("is_album").and_then(Value::as_bool) == Some(true) {
                continue;
            }
            if let Some(collection) = Self::parse_playlist(item) {
                if seen_collections.insert(collection.id.clone()) {
                    playlists.push(collection);
                }
            }
        }
        let limit_usize = limit as usize;
        let any_full = tracks_raw >= limit_usize
            || users_raw >= limit_usize
            || albums_raw >= limit_usize
            || playlists_raw >= limit_usize;
        Ok(ProviderSearchPage {
            tracks,
            artists,
            albums,
            playlists,
            next_offset: any_full.then(|| offset.saturating_add(limit)),
        })
    }
}

/// Finds the first `client_id:"<32 alphanumerics>"` in a JavaScript bundle.
fn extract_client_id(bundle: &str) -> Option<String> {
    for part in bundle.split("client_id:\"").skip(1) {
        let candidate = &part[..part.find('"').unwrap_or(0)];
        if candidate.len() == 32
            && candidate.bytes().all(|byte| byte.is_ascii_alphanumeric())
        {
            return Some(candidate.to_owned());
        }
    }
    None
}

impl SearchProvider for SoundCloudAdapter {
    fn source_kind(&self) -> AudioSourceKind {
        AudioSourceKind::SoundCloud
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
            recommendations: false,
        }
    }

    fn search_page(&self, request: &SearchRequest<'_>) -> Result<ProviderSearchPage, PlaybackError> {
        request.check_cancelled()?;
        let query = request.query.trim();
        if query.is_empty() {
            return Ok(ProviderSearchPage::default());
        }
        let limit = request.limit.clamp(1, 50);
        self.parse_search_page(query, request.offset, limit, request.cancel)
    }

    fn collection_tracks(&self, collection: &CatalogCollection) -> Result<Vec<UnifiedTrack>, PlaybackError> {
        if collection.id.is_empty() || !collection.id.chars().all(|ch| ch.is_ascii_digit()) {
            return Err(PlaybackError::SourceResolution("Invalid SoundCloud playlist identifier".into()));
        }
        let payload = self.request_json(&format!("{API_ROOT}/playlists/{}", collection.id), &[])?;
        let tracks = payload.get("tracks").and_then(Value::as_array)
            .ok_or_else(|| PlaybackError::SourceResolution("SoundCloud playlist response did not contain tracks".into()))?;
        let mut parsed = tracks.iter().take(500).filter_map(Self::parse_track).collect::<Vec<_>>();
        for track in &mut parsed {
            if track.album.is_none() && !collection.title.trim().is_empty() {
                track.album = Some(collection.title.clone());
            }
        }
        Ok(parsed)
    }

    fn artist_profile(&self, artist: &CatalogArtist) -> Result<ProviderArtistProfile, PlaybackError> {
        if artist.id.is_empty() || !artist.id.chars().all(|ch| ch.is_ascii_digit()) {
            return Err(PlaybackError::SourceResolution("Invalid SoundCloud artist identifier".into()));
        }
        let (tracks_result, playlists_result) = std::thread::scope(|scope| {
            let tracks = scope.spawn(|| self.request_json(
                &format!("{API_ROOT}/users/{}/tracks", artist.id),
                &[("limit", "50"), ("offset", "0")],
            ));
            let playlists = scope.spawn(|| self.request_json(
                &format!("{API_ROOT}/users/{}/playlists", artist.id),
                &[("limit", "20"), ("offset", "0")],
            ));
            (
                tracks.join().unwrap_or_else(|_| Err(PlaybackError::SourceResolution("SoundCloud artist tracks worker stopped unexpectedly".into()))),
                playlists.join().unwrap_or_else(|_| Err(PlaybackError::SourceResolution("SoundCloud artist playlists worker stopped unexpectedly".into()))),
            )
        });
        let tracks_payload = tracks_result?;
        let (mut tracks, _) = Self::parse_track_list(&tracks_payload)?;
        for track in &mut tracks {
            if track.artists.first().is_some_and(|name| name == "Unknown artist") {
                track.artists = vec![artist.name.clone()];
            }
        }
        let albums = playlists_result.ok()
            .and_then(|payload| payload.get("collection").and_then(Value::as_array).cloned())
            .map(|items| items.iter().filter_map(Self::parse_playlist).collect::<Vec<_>>())
            .unwrap_or_default();
        Ok(ProviderArtistProfile {
            name: artist.name.clone(),
            handle: artist.handle.clone(),
            bio: "SoundCloud tracks and playlists".into(),
            follower_count: artist.followers.unwrap_or(0),
            track_count: artist.track_count.unwrap_or(tracks.len() as u64),
            albums,
            tracks,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_soundcloud_search_results_into_native_direct_streams() {
        let (tracks, raw) = SoundCloudAdapter::parse_track_list(&serde_json::json!({
            "collection": [{
                "id": 1645520397,
                "title": "GIRL HELL 1999",
                "duration": 145417,
                "permalink_url": "https://soundcloud.com/femtanyl/girl-hell-1999",
                "artwork_url": "https://i1.sndcdn.com/artworks-JohaMYrLCLmX-0-large.jpg",
                "user": {"username": "Femtanyl"}
            }, {
                "id": 12,
                "title": "No link here",
                "user": {"username": "Someone"}
            }]
        })).expect("valid public search response");

        assert_eq!(raw, 2);
        assert_eq!(tracks.len(), 1);
        assert_eq!(tracks[0].source, AudioSourceKind::SoundCloud);
        assert_eq!(tracks[0].source_track_id, "1645520397");
        assert_eq!(tracks[0].title, "GIRL HELL 1999");
        assert_eq!(tracks[0].artists, vec!["Femtanyl"]);
        assert_eq!(tracks[0].duration_secs, Some(145));
        assert_eq!(tracks[0].artwork_url.as_deref(),
            Some("https://i1.sndcdn.com/artworks-JohaMYrLCLmX-0-t500x500.jpg"));
        assert_eq!(tracks[0].access, PlaybackAccess::DirectStream);
        assert!(matches!(&tracks[0].target, PlaybackTarget::Native(
            PlaybackSource::RemoteStream { provider_id, provider_track_id }
        ) if provider_id == "soundcloud"
            && provider_track_id == "https://soundcloud.com/femtanyl/girl-hell-1999"));
    }

    #[test]
    fn marks_encrypted_only_soundcloud_tracks_as_unavailable_metadata() {
        let payload = serde_json::json!({
            "collection": [{
                "id": 1645520397,
                "title": "GIRL HELL 1999",
                "duration": 145417,
                "permalink_url": "https://soundcloud.com/femtanyl/girl-hell-1999",
                "streamable": true,
                "media": {"transcodings": [
                    {"format": {"protocol": "cbc-encrypted-hls"}},
                    {"format": {"protocol": "ctr-encrypted-hls"}}
                ]},
                "user": {"username": "Femtanyl"}
            }, {
                "id": 88335161,
                "title": "Get Lucky [Original Version] - Daft Punk",
                "duration": 246381,
                "permalink_url": "https://soundcloud.com/daft-punk/get-lucky",
                "streamable": true,
                "media": {"transcodings": [
                    {"format": {"protocol": "hls"}},
                    {"format": {"protocol": "ctr-encrypted-hls"}}
                ]},
                "user": {"username": "Daft Punk"}
            }]
        });
        let (tracks, raw) = SoundCloudAdapter::parse_track_list(&payload).expect("valid public search response");
        assert_eq!(raw, 2);
        assert_eq!(tracks[0].access, PlaybackAccess::Unavailable);
        assert_eq!(tracks[0].target, PlaybackTarget::Unavailable);
        assert_eq!(tracks[1].access, PlaybackAccess::DirectStream);
        assert!(matches!(tracks[1].target, PlaybackTarget::Native(_)));
    }

    #[test]
    fn extracts_the_public_client_id_from_a_script_bundle() {
        let bundle = r#"var config={other:"x",client_application_id:46941,client_id:"QW0qbMDXBJPGUt2wdyYHyfRpJ2iBU0zr",client_is_expiring:!1};"#;
        assert_eq!(
            extract_client_id(bundle).as_deref(),
            Some("QW0qbMDXBJPGUt2wdyYHyfRpJ2iBU0zr")
        );
        assert!(extract_client_id("no client id here").is_none());
        assert!(extract_client_id(r#"client_id:"too-short""#).is_none());
    }

    #[test]
    fn parses_soundcloud_artists_albums_and_playlists() {
        let artist = SoundCloudAdapter::parse_user(&serde_json::json!({
            "id": 203812859,
            "username": "Daft Punk",
            "permalink_url": "https://soundcloud.com/daftpunkofficialmusic",
            "avatar_url": "https://i1.sndcdn.com/avatars-000212547066-q3gomi-large.jpg",
            "followers_count": 142062,
            "track_count": 216
        })).expect("valid user");
        assert_eq!(artist.provider, "soundcloud");
        assert_eq!(artist.name, "Daft Punk");
        assert_eq!(artist.handle, "daftpunkofficialmusic");
        assert_eq!(artist.followers, Some(142062));
        assert_eq!(artist.artwork_url.as_deref(), Some("https://i1.sndcdn.com/avatars-000212547066-q3gomi-t500x500.jpg"));

        let album = SoundCloudAdapter::parse_playlist(&serde_json::json!({
            "id": 243583729,
            "title": "Discovery",
            "is_album": true,
            "track_count": 14,
            "permalink_url": "https://soundcloud.com/daftpunkofficialmusic/sets/discovery-8",
            "artwork_url": "https://i1.sndcdn.com/artworks-5ed8b987-005f-4cb6-9421-bea04d6fbcaf-0-large.jpg",
            "user": {"username": "Daft Punk"}
        })).expect("valid album");
        assert_eq!(album.kind, "Album");
        assert_eq!(album.creator, "Daft Punk");
        assert_eq!(album.track_count, Some(14));
        assert_eq!(album.provider, "soundcloud");

        let playlist = SoundCloudAdapter::parse_playlist(&serde_json::json!({
            "id": 42,
            "title": "My mix",
            "is_album": false,
            "permalink_url": "https://soundcloud.com/someone/sets/my-mix",
            "user": {"username": "Someone"}
        })).expect("valid playlist");
        assert_eq!(playlist.kind, "Playlist");
    }

    #[test]
    fn soundcloud_capabilities_include_collection_playback() {
        let adapter = SoundCloudAdapter {
            client: Client::new(),
        };
        let capabilities = adapter.capabilities();
        assert!(capabilities.tracks && capabilities.artists && capabilities.albums && capabilities.playlists);
        assert!(capabilities.native_playback && capabilities.collection_playback);
    }
}
