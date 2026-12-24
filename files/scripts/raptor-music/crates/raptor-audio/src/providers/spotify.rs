use reqwest::blocking::Client;
use raptor_core::models::{
    AudioSourceKind, PlaybackAccess, PlaybackTarget, ProviderTrackRecord, UnifiedTrack,
};
use serde_json::{json, Value};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use uuid::Uuid;

use crate::error::PlaybackError;
use crate::providers::{
    CatalogArtist, CatalogCollection, ProviderCapabilities, ProviderSearchPage, SearchProvider,
    SearchRequest,
};

/// Spotify's own public web-player client. The official web player signs in
/// with this client id and no secret, using PKCE; the anonymous token mint
/// below does exactly what that player does for a logged-out visitor.
/// Nothing here is a Raptor Music developer app and no user key is involved.
const WEB_CLIENT_ID: &str = "d8a5ed958d274c2e8ee717e6a4b0971d";
const WEB_CLIENT_VERSION: &str = "1.2.95.312.gda5d7e47";
const BROWSER_USER_AGENT: &str =
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) Firefox/152.0";

/// Persisted-query hashes for the web player's `searchDesktop` operation.
/// Spotify rotates these when the web player ships, so the adapter tries
/// each in turn and treats a `PersistedQueryNotFound` as "try the next one".
const SEARCH_HASHES: [&str; 2] = [
    "eff59fa0a3d026b88b56fddbcf4bdfa16a186b8175a5c1a358c072e053c2e5b0",
    "21b3fe49546912ba782db5c47e9ef5a7dbd20329520ba0c7d0fcfadee671d24e",
];

/// TOTP secrets the web player uses to mint anonymous tokens, newest first.
/// Each is stored the same way it appears in the player's public script —
/// obfuscated with a per-character xor — and decoded at runtime. If Spotify
/// rotates the secret, the mint fails loudly and search reports it instead
/// of silently returning nothing.
const TOTP_SECRETS: [(u32, &str); 3] = [
    (61, ",7/*F(\"rLJ2oxaKL^f+E1xvP@N"),
    (60, "OmE{ZA.J^\":0FG\\Uz?[@WW"),
    (59, "{iOFn;4}<1PFYKPV?5{%u14]M>/V0hDH"),
];

/// A minted anonymous session: the client token plus the short-lived
/// access token it unlocks. Cached in memory only, never written to disk.
#[derive(Clone)]
struct AnonymousSession {
    access_token: String,
    client_token: String,
    expires_at_unix: u64,
}

static SHARED_SESSION: OnceLock<Mutex<Option<AnonymousSession>>> = OnceLock::new();
static SESSION_MINT_LOCK: OnceLock<Mutex<()>> = OnceLock::new();
static DEVICE_ID: OnceLock<String> = OnceLock::new();

fn shared_session_slot() -> &'static Mutex<Option<AnonymousSession>> {
    SHARED_SESSION.get_or_init(|| Mutex::new(None))
}

fn session_mint_lock() -> &'static Mutex<()> {
    SESSION_MINT_LOCK.get_or_init(|| Mutex::new(()))
}

fn device_id() -> &'static str {
    DEVICE_ID.get_or_init(|| Uuid::new_v4().simple().to_string())
}

/// Spotify Web API adapter, keyless.
///
/// Metadata comes from Spotify's own web-player search (Pathfinder), using
/// an anonymous access token minted the same way the official web player
/// mints one for a logged-out visitor: a client token, then a TOTP-signed
/// token request. The anonymous session is shared by every search worker and
/// reused until shortly before expiry, so a new search does not mint another
/// token and simultaneous workers never mint duplicates. Tracks, artists,
/// albums, and playlists are metadata only: a Spotify result never claims
/// native playback, and the desktop plays a Spotify track through its
/// YouTube audio match, the way Spotube does.
pub struct SpotifyAdapter {
    client: Client,
}

impl SpotifyAdapter {
    pub fn new() -> Result<Self, PlaybackError> {
        let client = crate::public_http_client_builder()
            .timeout(Duration::from_secs(15))
            .user_agent(concat!("RaptorMusic/", env!("CARGO_PKG_VERSION")))
            .build()
            .map_err(|error| PlaybackError::SourceResolution(error.to_string()))?;
        Ok(Self { client })
    }

    fn now_unix() -> u64 {
        SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs()
    }

    fn mint_client_token(&self) -> Result<String, PlaybackError> {
        let body = json!({
            "client_data": {
                "client_version": WEB_CLIENT_VERSION,
                "client_id": WEB_CLIENT_ID,
                "js_sdk_data": {
                    "device_brand": "unknown",
                    "device_model": "unknown",
                    "os": "windows",
                    "os_version": "NT 10.0",
                    "device_id": device_id(),
                    "device_type": "computer"
                }
            }
        });
        let response = self.client.post("https://clienttoken.spotify.com/v1/clienttoken")
            .header(reqwest::header::ACCEPT, "application/json")
            .json(&body)
            .send()
            .map_err(|error| PlaybackError::SourceResolution(format!("Spotify client-token request failed: {error}")))?
            .error_for_status()
            .map_err(|error| PlaybackError::SourceResolution(format!("Spotify client-token request returned an error: {error}")))?;
        let payload: Value = response.json()
            .map_err(|error| PlaybackError::SourceResolution(format!("Spotify client-token response was unreadable: {error}")))?;
        payload.pointer("/granted_token/token").and_then(Value::as_str)
            .filter(|token| !token.is_empty())
            .map(str::to_owned)
            .ok_or_else(|| PlaybackError::SourceResolution(
                "Spotify did not issue a client token".into()
            ))
    }

    /// Mints an anonymous access token, trying each known TOTP secret
    /// version in turn. A rotated secret shows up as `totpVerExpired`.
    fn mint_access_token(&self, client_token: &str) -> Result<(String, u64), PlaybackError> {
        let now_ms = SystemTime::now().duration_since(UNIX_EPOCH)
            .unwrap_or_default().as_millis() as u64;
        let mut last_error = "Spotify would not issue an anonymous access token".to_string();
        for (version, obfuscated) in TOTP_SECRETS {
            let secret = decode_totp_secret(obfuscated);
            let code = totp_code(&secret, now_ms);
            let response = self.client.get("https://open.spotify.com/api/token")
                .header(reqwest::header::USER_AGENT, BROWSER_USER_AGENT)
                .header("client-token", client_token)
                .query(&[
                    ("reason", "transport"),
                    ("productType", "web-player"),
                    ("totp", code.as_str()),
                    ("totpServer", code.as_str()),
                    ("totpVer", &version.to_string()),
                ])
                .send();
            let response = match response {
                Ok(response) => response,
                Err(error) => {
                    last_error = format!("Spotify token request failed: {error}");
                    continue;
                }
            };
            let status = response.status();
            let payload: Value = match response.json() {
                Ok(payload) => payload,
                Err(error) => {
                    last_error = format!("Spotify token response was unreadable: {error}");
                    continue;
                }
            };
            if status.is_success() {
                if let Some(token) = payload.get("accessToken").and_then(Value::as_str)
                    .filter(|token| !token.is_empty())
                {
                    let expires_ms = payload.get("accessTokenExpirationTimestampMs")
                        .and_then(Value::as_u64)
                        .unwrap_or(now_ms + 3_600_000);
                    return Ok((token.to_owned(), expires_ms / 1_000));
                }
            }
            let detail = payload.get("error")
                .and_then(|error| error.as_str().map(str::to_owned)
                    .or_else(|| error.get("message").and_then(Value::as_str).map(str::to_owned)))
                .unwrap_or_else(|| "unknown error".to_string());
            last_error = format!("Spotify token request failed: {detail}");
            if !detail.contains("totpVerExpired") {
                break;
            }
        }
        Err(PlaybackError::SourceResolution(last_error))
    }

    /// Returns a valid shared anonymous session. The mint lock is held only
    /// when a token really has to be requested, and the cache is checked
    /// again inside the lock so two simultaneous searches share one mint.
    fn session(&self) -> Result<AnonymousSession, PlaybackError> {
        let cached = shared_session_slot().lock().unwrap().clone();
        if let Some(session) = cached {
            if Self::now_unix().saturating_add(120) < session.expires_at_unix {
                return Ok(session);
            }
        }
        let _mint_guard = session_mint_lock().lock().unwrap();
        let cached = shared_session_slot().lock().unwrap().clone();
        if let Some(session) = cached {
            if Self::now_unix().saturating_add(120) < session.expires_at_unix {
                return Ok(session);
            }
        }
        let client_token = self.mint_client_token()?;
        let (access_token, expires_at_unix) = self.mint_access_token(&client_token)?;
        let session = AnonymousSession { access_token, client_token, expires_at_unix };
        *shared_session_slot().lock().unwrap() = Some(session.clone());
        Ok(session)
    }

    fn forget_session(&self) {
        *shared_session_slot().lock().unwrap() = None;
    }

    /// Runs one Pathfinder search page. Returns `Ok(None)` when the persisted
    /// query hash is stale, so the caller can try the next hash.
    fn pathfinder_search(
        &self,
        session: &AnonymousSession,
        query: &str,
        offset: u32,
        limit: u32,
        hash: &str,
    ) -> Result<Option<Value>, PlaybackError> {
        let variables = json!({
            "searchTerm": query,
            "offset": offset,
            "limit": limit,
            "numberOfTopResults": 1,
            "includeAudiobooks": false
        });
        let extensions = json!({
            "persistedQuery": {"version": 1, "sha256Hash": hash}
        });
        let response = self.client.get("https://api-partner.spotify.com/pathfinder/v1/query")
            .header(reqwest::header::USER_AGENT, BROWSER_USER_AGENT)
            .header(reqwest::header::ACCEPT, "application/json")
            .header("app-platform", "WebPlayer")
            .header("spotify-app-version", WEB_CLIENT_VERSION)
            .header("Authorization", format!("Bearer {}", session.access_token))
            .header("client-token", session.client_token.as_str())
            .header("Referer", "https://open.spotify.com/")
            .header("Origin", "https://open.spotify.com")
            .query(&[
                ("operationName", "searchDesktop"),
                ("variables", &variables.to_string()),
                ("extensions", &extensions.to_string()),
            ])
            .send()
            .map_err(|error| PlaybackError::SourceResolution(format!("Spotify search request failed: {error}")))?;
        if response.status() == reqwest::StatusCode::UNAUTHORIZED {
            return Err(PlaybackError::SourceResolution(
                "Spotify anonymous session expired".into()
            ));
        }
        let response = response.error_for_status()
            .map_err(|error| PlaybackError::SourceResolution(format!("Spotify search returned an error: {error}")))?;
        let payload: Value = response.json()
            .map_err(|error| PlaybackError::SourceResolution(format!("Spotify search response was unreadable: {error}")))?;
        if payload.get("errors").and_then(Value::as_array).is_some_and(|errors| {
            errors.iter().any(|error| {
                error.get("message").and_then(Value::as_str)
                    .is_some_and(|message| message.contains("PersistedQueryNotFound"))
            })
        }) {
            return Ok(None);
        }
        if payload.pointer("/data/searchV2").is_some() {
            Ok(Some(payload))
        } else {
            Err(PlaybackError::SourceResolution(
                "Spotify search returned an unexpected response".into()
            ))
        }
    }

    fn parse_track(data: &Value) -> Option<UnifiedTrack> {
        let uri = data.get("uri")?.as_str()?;
        let id = uri.strip_prefix("spotify:track:")?;
        if id.is_empty() || !id.bytes().all(|byte| byte.is_ascii_alphanumeric()) {
            return None;
        }
        let title = data.get("name")?.as_str()?.trim();
        if title.is_empty() {
            return None;
        }
        let artists = data.get("artists").and_then(|artists| artists.get("items")).and_then(Value::as_array)
            .map(|items| {
                items.iter()
                    .filter_map(|artist| artist.pointer("/profile/name").and_then(Value::as_str))
                    .map(str::to_owned)
                    .collect::<Vec<_>>()
            })
            .filter(|artists| !artists.is_empty())
            .unwrap_or_else(|| vec!["Unknown artist".to_string()]);
        let album = data.pointer("/albumOfTrack/name").and_then(Value::as_str)
            .filter(|name| !name.trim().is_empty())
            .map(str::to_owned);
        let artwork_url = largest_image_url(data.pointer("/albumOfTrack/coverArt/sources"));
        let duration_secs = data.pointer("/duration/totalMilliseconds")
            .and_then(Value::as_u64)
            .map(|ms| ms / 1_000);

        let record = ProviderTrackRecord {
            source: AudioSourceKind::Spotify,
            source_track_id: id.to_owned(),
            title: title.to_owned(),
            artists,
            album,
            artwork_url,
            duration_secs,
            isrc: None,
        };
        let handoff = format!("https://open.spotify.com/track/{id}");
        Some(UnifiedTrack::from_provider(
            record,
            PlaybackAccess::ExternalHandoff,
            PlaybackTarget::ExternalHandoff { url: handoff },
        ))
    }

    fn parse_album(data: &Value) -> Option<CatalogCollection> {
        let uri = data.get("uri")?.as_str()?;
        let id = uri.strip_prefix("spotify:album:")?;
        if id.is_empty() || !id.bytes().all(|byte| byte.is_ascii_alphanumeric()) {
            return None;
        }
        let title = data.get("name")?.as_str()?.trim();
        if title.is_empty() {
            return None;
        }
        let creator = data.pointer("/artists/items").and_then(Value::as_array)
            .map(|items| {
                items.iter()
                    .filter_map(|artist| artist.pointer("/profile/name").and_then(Value::as_str))
                    .map(str::trim)
                    .filter(|name| !name.is_empty())
                    .collect::<Vec<_>>()
                    .join(", ")
            })
            .filter(|creator| !creator.is_empty())
            .unwrap_or_else(|| "Unknown artist".to_string());
        let artwork_url = largest_image_url(data.pointer("/coverArt/sources"))
            .or_else(|| largest_image_url(data.pointer("/visualIdentity/squareCoverImage/sources")));
        Some(CatalogCollection {
            provider: "spotify".into(),
            id: id.to_owned(),
            title: title.to_owned(),
            creator,
            kind: "Album".into(),
            artwork_url,
            external_url: Some(format!("https://open.spotify.com/album/{id}")),
            track_count: data.pointer("/tracks/totalCount").and_then(Value::as_u64),
        })
    }

    fn parse_artist(data: &Value) -> Option<CatalogArtist> {
        let uri = data.get("uri")?.as_str()?;
        let id = uri.strip_prefix("spotify:artist:")?;
        if id.is_empty() || !id.bytes().all(|byte| byte.is_ascii_alphanumeric()) {
            return None;
        }
        let name = data.pointer("/profile/name")?.as_str()?.trim();
        if name.is_empty() {
            return None;
        }
        let artwork_url = largest_image_url(data.pointer("/visuals/avatarImage/sources"))
            .or_else(|| largest_image_url(data.pointer("/visualIdentity/squareCoverImage/sources")))
            .or_else(|| largest_image_url(data.pointer("/avatar/sources")));
        Some(CatalogArtist {
            provider: "spotify".into(),
            id: id.to_owned(),
            name: name.to_owned(),
            handle: name.to_lowercase().replace(' ', "-"),
            artwork_url,
            external_url: Some(format!("https://open.spotify.com/artist/{id}")),
            followers: data.pointer("/stats/followers").and_then(Value::as_u64),
            track_count: None,
        })
    }

    fn parse_playlist(data: &Value) -> Option<CatalogCollection> {
        let uri = data.get("uri")?.as_str()?;
        let id = uri.strip_prefix("spotify:playlist:")?;
        if id.is_empty() || !id.bytes().all(|byte| byte.is_ascii_alphanumeric()) {
            return None;
        }
        let title = data.get("name")?.as_str()?.trim();
        if title.is_empty() {
            return None;
        }
        let creator = data.pointer("/ownerV2/data/name").and_then(Value::as_str)
            .or_else(|| data.pointer("/ownerV2/data/username").and_then(Value::as_str))
            .map(str::trim)
            .filter(|name| !name.is_empty())
            .unwrap_or("Spotify")
            .to_owned();
        let artwork_url = largest_image_url(data.pointer("/images/items/0/sources"))
            .or_else(|| largest_image_url(data.pointer("/visualIdentity/squareCoverImage/sources")));
        Some(CatalogCollection {
            provider: "spotify".into(),
            id: id.to_owned(),
            title: title.to_owned(),
            creator,
            kind: "Playlist".into(),
            artwork_url,
            external_url: Some(format!("https://open.spotify.com/playlist/{id}")),
            track_count: None,
        })
    }

    fn parse_search_page(
        payload: &Value,
        offset: u32,
        limit: u32,
    ) -> Result<ProviderSearchPage, PlaybackError> {
        let search = payload.pointer("/data/searchV2").ok_or_else(|| {
            PlaybackError::SourceResolution("Spotify search response did not contain results".into())
        })?;
        let track_items = search.pointer("/tracksV2/items").and_then(Value::as_array)
            .ok_or_else(|| PlaybackError::SourceResolution(
                "Spotify search response did not contain tracks".into()
            ))?;
        let tracks = track_items.iter()
            .filter_map(|item| item.pointer("/item/data").or_else(|| item.get("data")))
            .filter_map(Self::parse_track)
            .collect::<Vec<_>>();

        let section = |name: &str| -> &[Value] {
            search.get(name)
                .and_then(|value| value.get("items"))
                .and_then(Value::as_array)
                .map(Vec::as_slice)
                .unwrap_or(&[])
        };
        let album_items = section("albumsV2");
        let artist_items = section("artists");
        let playlist_items = section("playlists");
        let albums = album_items.iter()
            .filter_map(|item| item.get("data").or_else(|| item.pointer("/item/data")))
            .filter_map(Self::parse_album)
            .collect::<Vec<_>>();
        let artists = artist_items.iter()
            .filter_map(|item| item.get("data").or_else(|| item.pointer("/item/data")))
            .filter_map(Self::parse_artist)
            .collect::<Vec<_>>();
        let playlists = playlist_items.iter()
            .filter_map(|item| item.get("data").or_else(|| item.pointer("/item/data")))
            .filter_map(Self::parse_playlist)
            .collect::<Vec<_>>();

        let limit = limit.max(1) as usize;
        let any_full = track_items.len() >= limit
            || album_items.len() >= limit
            || artist_items.len() >= limit
            || playlist_items.len() >= limit;
        Ok(ProviderSearchPage {
            tracks,
            artists,
            albums,
            playlists,
            next_offset: any_full.then(|| offset.saturating_add(limit as u32)),
        })
    }

    #[cfg(test)]
    fn parse_search_payload(payload: &Value) -> Result<Vec<UnifiedTrack>, PlaybackError> {
        Self::parse_search_page(payload, 0, 20).map(|page| page.tracks)
    }
}

fn largest_image_url(sources: Option<&Value>) -> Option<String> {
    let sources = sources?.as_array()?;
    sources.iter()
        .filter_map(|source| {
            let url = source.get("url")?.as_str()?;
            if !url.starts_with("https://") {
                return None;
            }
            let width = source.get("width").and_then(Value::as_u64).unwrap_or(0);
            let height = source.get("height").and_then(Value::as_u64).unwrap_or(0);
            Some((width.max(height), url))
        })
        .max_by_key(|(size, _)| *size)
        .map(|(_, url)| url.to_owned())
}

impl SearchProvider for SpotifyAdapter {
    fn source_kind(&self) -> AudioSourceKind {
        AudioSourceKind::Spotify
    }

    fn capabilities(&self) -> ProviderCapabilities {
        ProviderCapabilities {
            tracks: true,
            artists: true,
            albums: true,
            playlists: true,
            metadata: true,
            artwork: true,
            native_playback: false,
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
        let limit = request.limit.clamp(1, 50);
        let offset = request.offset;
        // One retry with a fresh session covers a token that expired
        // between the cache check and the search request.
        for attempt in 0..2 {
            let session = self.session()?;
            let mut unauthorized = false;
            for hash in SEARCH_HASHES {
                match self.pathfinder_search(&session, query, offset, limit, hash) {
                    Ok(Some(payload)) => return Self::parse_search_page(&payload, offset, limit),
                    Ok(None) => continue,
                    Err(error) if error.to_string().contains("session expired") => {
                        unauthorized = true;
                        break;
                    }
                    Err(error) => return Err(error),
                }
            }
            if unauthorized && attempt == 0 {
                self.forget_session();
                continue;
            }
            return Err(PlaybackError::SourceResolution(
                "Spotify search is unavailable right now — its search format may have changed".into()
            ));
        }
        Err(PlaybackError::SourceResolution(
            "Spotify search is unavailable right now".into()
        ))
    }

    fn collection_tracks(&self, collection: &CatalogCollection) -> Result<Vec<UnifiedTrack>, PlaybackError> {
        let _ = collection;
        Err(PlaybackError::SourceResolution(
            "Spotify albums and playlists are metadata only in Raptor Music; play a Spotify song to match its audio on YouTube".into(),
        ))
    }
}

/// Decodes the web player's obfuscated TOTP secret. The player's public
/// script stores each character code xored with its position, as a decimal
/// string: `keyStr += (charCode ^ (i % 33 + 9)).toString()`.
fn decode_totp_secret(obfuscated: &str) -> String {
    obfuscated.chars().enumerate()
        .map(|(index, ch)| ((ch as u32) ^ ((index % 33 + 9) as u32)).to_string())
        .collect()
}

/// Time-based one-time code for the token mint, 30-second steps, six digits.
fn totp_code(secret_key: &str, timestamp_ms: u64) -> String {
    let counter = (timestamp_ms / 1_000) / 30;
    let digest = hmac_sha1(secret_key.as_bytes(), &counter.to_be_bytes());
    let offset = (digest[19] & 0x0f) as usize;
    let code = ((u32::from(digest[offset]) & 0x7f) << 24
        | u32::from(digest[offset + 1]) << 16
        | u32::from(digest[offset + 2]) << 8
        | u32::from(digest[offset + 3]))
        % 1_000_000;
    format!("{code:06}")
}

fn hmac_sha1(key: &[u8], message: &[u8]) -> [u8; 20] {
    let mut key_block = [0u8; 64];
    if key.len() > 64 {
        let hashed = sha1(key);
        key_block[..20].copy_from_slice(&hashed);
    } else {
        key_block[..key.len()].copy_from_slice(key);
    }
    let mut inner = Vec::with_capacity(64 + message.len());
    inner.extend(key_block.iter().map(|byte| byte ^ 0x36));
    inner.extend_from_slice(message);
    let inner_hash = sha1(&inner);
    let mut outer = Vec::with_capacity(64 + 20);
    outer.extend(key_block.iter().map(|byte| byte ^ 0x5c));
    outer.extend_from_slice(&inner_hash);
    sha1(&outer)
}

/// SHA-1 (FIPS 180-1), kept in-house so the token mint needs no new crates.
fn sha1(data: &[u8]) -> [u8; 20] {
    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut message = data.to_vec();
    message.push(0x80);
    while message.len() % 64 != 56 {
        message.push(0);
    }
    message.extend_from_slice(&bit_len.to_be_bytes());

    let mut h: [u32; 5] = [0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0];
    for chunk in message.chunks_exact(64) {
        let mut w = [0u32; 80];
        for (index, word) in chunk.chunks_exact(4).enumerate().take(16) {
            w[index] = u32::from_be_bytes([word[0], word[1], word[2], word[3]]);
        }
        for index in 16..80 {
            w[index] = (w[index - 3] ^ w[index - 8] ^ w[index - 14] ^ w[index - 16]).rotate_left(1);
        }
        let (mut a, mut b, mut c, mut d, mut e) = (h[0], h[1], h[2], h[3], h[4]);
        for (index, &word) in w.iter().enumerate() {
            let (f, k) = match index {
                0..=19 => ((b & c) | ((!b) & d), 0x5A827999u32),
                20..=39 => (b ^ c ^ d, 0x6ED9EBA1),
                40..=59 => ((b & c) | (b & d) | (c & d), 0x8F1BBCDC),
                _ => (b ^ c ^ d, 0xCA62C1D6),
            };
            let tmp = a.rotate_left(5)
                .wrapping_add(f)
                .wrapping_add(e)
                .wrapping_add(k)
                .wrapping_add(word);
            e = d;
            d = c;
            c = b.rotate_left(30);
            b = a;
            a = tmp;
        }
        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
        h[4] = h[4].wrapping_add(e);
    }
    let mut out = [0u8; 20];
    for (index, word) in h.iter().enumerate() {
        out[index * 4..index * 4 + 4].copy_from_slice(&word.to_be_bytes());
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn hex(bytes: &[u8]) -> String {
        bytes.iter().map(|byte| format!("{byte:02x}")).collect()
    }

    #[test]
    fn sha1_matches_the_standard_test_vectors() {
        assert_eq!(hex(&sha1(b"abc")), "a9993e364706816aba3e25717850c26c9cd0d89d");
        assert_eq!(hex(&sha1(b"")), "da39a3ee5e6b4b0d3255bfef95601890afd80709");
        assert_eq!(
            hex(&sha1(b"The quick brown fox jumps over the lazy dog")),
            "2fd4e1c67a2d28fced849ee1bb76e7391b93eb12"
        );
    }

    #[test]
    fn hmac_sha1_matches_rfc_2202() {
        assert_eq!(
            hex(&hmac_sha1(b"Jefe", b"what do ya want for nothing?")),
            "effcdf6ae5eb2fa2d27416d5f184df9c259a7c79"
        );
    }

    #[test]
    fn totp_secret_decodes_to_the_known_key() {
        assert_eq!(
            decode_totp_secret(TOTP_SECRETS[0].1),
            "376136387538459893883312310911992847112448894410210511297108"
        );
    }

    #[test]
    fn totp_code_is_a_six_digit_number() {
        let code = totp_code(&decode_totp_secret(TOTP_SECRETS[0].1), 1_766_000_000_000);
        assert_eq!(code.len(), 6);
        assert!(code.bytes().all(|byte| byte.is_ascii_digit()));
    }

    #[test]
    fn spotify_search_record_normalizes_pathfinder_metadata_and_keeps_handoff_access() {
        let track = SpotifyAdapter::parse_track(&serde_json::json!({
            "uri": "spotify:track:5iAE3uBqaZm9aHUx9yy6a0",
            "name": "KATAMARI",
            "artists": {"items": [{"profile": {"name": "femtanyl"}}]},
            "albumOfTrack": {
                "name": "KATAMARI",
                "coverArt": {"sources": [
                    {"url": "https://i.scdn.co/image/small", "width": 64, "height": 64},
                    {"url": "https://i.scdn.co/image/large", "width": 640, "height": 640}
                ]}
            },
            "duration": {"totalMilliseconds": 121000}
        })).expect("valid Pathfinder track");

        assert_eq!(track.source, AudioSourceKind::Spotify);
        assert_eq!(track.source_track_id, "5iAE3uBqaZm9aHUx9yy6a0");
        assert_eq!(track.title, "KATAMARI");
        assert_eq!(track.artists, vec!["femtanyl"]);
        assert_eq!(track.album.as_deref(), Some("KATAMARI"));
        assert_eq!(track.duration_secs, Some(121));
        assert_eq!(track.artwork_url.as_deref(), Some("https://i.scdn.co/image/large"));
        assert_eq!(track.access, PlaybackAccess::ExternalHandoff);
        assert!(matches!(track.target, PlaybackTarget::ExternalHandoff { .. }));
    }

    #[test]
    fn pathfinder_search_payload_parses_tracks_and_ignores_other_sections() {
        let tracks = SpotifyAdapter::parse_search_payload(&serde_json::json!({
            "data": {"searchV2": {"tracksV2": {"items": [
                {"item": {"data": {
                    "uri": "spotify:track:07Lnncx7fTArEe4BHLnLWJ",
                    "name": "ALL THE TIME",
                    "artists": {"items": [{"profile": {"name": "femtanyl"}}]},
                    "duration": {"totalMilliseconds": 90000}
                }}},
                {"item": {"data": {"uri": "spotify:episode:bad", "name": "Not a track"}}}
            ]}, "albumsV2": {"items": []}}}
        })).expect("valid Pathfinder response");
        assert_eq!(tracks.len(), 1);
        assert_eq!(tracks[0].title, "ALL THE TIME");
    }

    #[test]
    fn spotify_page_parses_artists_albums_playlists_and_reports_continuation() {
        let payload = serde_json::json!({
            "data": {"searchV2": {
                "tracksV2": {"items": [
                    {"item": {"data": {"uri": "spotify:track:track1", "name": "One", "artists": {"items": [{"profile": {"name": "Artist"}}]}}}},
                    {"item": {"data": {"uri": "spotify:track:track2", "name": "Two", "artists": {"items": [{"profile": {"name": "Artist"}}]}}}}
                ]},
                "albumsV2": {"items": [
                    {"data": {"uri": "spotify:album:album1", "name": "Discovery", "artists": {"items": [{"profile": {"name": "Daft Punk"}}]},
                        "coverArt": {"sources": [{"url": "https://i.scdn.co/image/cover", "width": 640, "height": 640}]}}}
                ]},
                "artists": {"items": [
                    {"data": {"uri": "spotify:artist:artist1", "profile": {"name": "Daft Punk"},
                        "visuals": {"avatarImage": {"sources": [{"url": "https://i.scdn.co/image/avatar", "width": 640, "height": 640}]}}}}
                ]},
                "playlists": {"items": [
                    {"data": {"uri": "spotify:playlist:playlist1", "name": "Mix", "ownerV2": {"data": {"name": "Curator"}},
                        "images": {"items": [{"sources": [{"url": "https://mosaic.scdn.co/640/cover", "width": 640, "height": 640}]}]}}}
                ]}
            }}
        });
        let page = SpotifyAdapter::parse_search_page(&payload, 0, 2).expect("valid page");
        assert_eq!(page.tracks.len(), 2);
        assert_eq!(page.next_offset, Some(2));
        assert_eq!(page.albums.len(), 1);
        assert_eq!(page.albums[0].kind, "Album");
        assert_eq!(page.albums[0].creator, "Daft Punk");
        assert_eq!(page.albums[0].external_url.as_deref(), Some("https://open.spotify.com/album/album1"));
        assert_eq!(page.artists.len(), 1);
        assert_eq!(page.artists[0].name, "Daft Punk");
        assert_eq!(page.artists[0].artwork_url.as_deref(), Some("https://i.scdn.co/image/avatar"));
        assert_eq!(page.playlists.len(), 1);
        assert_eq!(page.playlists[0].kind, "Playlist");
        assert_eq!(page.playlists[0].creator, "Curator");
        assert_eq!(page.playlists[0].artwork_url.as_deref(), Some("https://mosaic.scdn.co/640/cover"));

        let final_page = SpotifyAdapter::parse_search_page(&payload, 2, 3).expect("valid page");
        assert_eq!(final_page.next_offset, None);
    }

    #[test]
    fn spotify_capabilities_keep_metadata_search_separate_from_native_playback() {
        let adapter = SpotifyAdapter {
            client: Client::new(),
        };
        let capabilities = adapter.capabilities();
        assert!(capabilities.tracks && capabilities.artists && capabilities.albums && capabilities.playlists);
        assert!(!capabilities.native_playback);
        assert!(!capabilities.collection_playback);
        assert_eq!(adapter.source_kind(), AudioSourceKind::Spotify);
    }

    #[test]
    fn persisted_query_not_found_is_detected_as_a_stale_hash() {
        let payload = serde_json::json!({
            "errors": [{"message": "PersistedQueryNotFound"}]
        });
        assert!(payload.get("errors").and_then(Value::as_array).is_some_and(|errors| {
            errors.iter().any(|error| {
                error.get("message").and_then(Value::as_str)
                    .is_some_and(|message| message.contains("PersistedQueryNotFound"))
            })
        }));
    }
}
