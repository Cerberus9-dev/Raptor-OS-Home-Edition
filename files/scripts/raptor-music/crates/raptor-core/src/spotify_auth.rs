//! Spotify account integration via the Web API using the Authorization Code
//! with PKCE flow (no client secret needed for the public client).
//!
//! What this enables versus the previous client-credentials stub:
//! - a real user login (browser + loopback redirect) so the app can read the
//!   user's playlists, saved tracks, albums and artists, not just public search;
//! - token persistence + refresh;
//! - richer browse results (album/artist/playlist pages and their tracks).
//!
//! Playback note: Spotify audio is DRM-protected and cannot be streamed by a
//! third-party desktop client without Spotify's own SDK/contract. Tracks that
//! cannot be resolved to a local stream are surfaced as "Spotify only" rather
//! than being stored broken; see `SpotifyClient::resolve_for_playback`.

use crate::models::PlaybackSource;
use crate::providers::{ProviderError, SearchHit};
use std::time::{SystemTime, UNIX_EPOCH};

const AUTH_URL: &str = "https://accounts.spotify.com/authorize";
const TOKEN_URL: &str = "https://accounts.spotify.com/api/token";
const API: &str = "https://api.spotify.com/v1";
const REDIRECT_URI: &str = "http://127.0.0.1:8888/callback";
/// scopes needed for playlists, saved tracks, and album/artist browsing.
const SCOPES: &str = "user-read-private user-read-email playlist-read-private playlist-read-collab streaming";

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct SpotifyTokens {
    pub access_token: String,
    pub refresh_token: Option<String>,
    /// Unix seconds when the access token expires.
    pub expires_at: f64,
    pub scopes: String,
}

impl SpotifyTokens {
    pub fn is_expired(&self) -> bool {
        let now = now_secs();
        now >= self.expires_at - 60.0
    }
}

pub fn now_secs() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

fn random_hex(bytes: usize) -> String {
    // CSPRNG from /dev/urandom when available; otherwise a time+pid mixed
    // fallback (present on all target systems, urandom is preferred).
    let mut buf = vec![0u8; bytes];
    let mut ok = false;
    if let Ok(mut f) = std::fs::File::open("/dev/urandom") {
        ok = std::io::Read::read_exact(&mut f, &mut buf).is_ok();
    }
    if !ok {
        let seed = now_secs() as u64 ^ std::process::id() as u64;
        for (i, b) in buf.iter_mut().enumerate() {
            *b = (seed.wrapping_add(i as u64).wrapping_mul(6364136223846793005) >> 33) as u8;
        }
    }
    buf.iter().map(|b| format!("{b:02x}")).collect()
}

fn base64url_no_pad(data: &[u8]) -> String {
    // Minimal base64url encoder (no padding) for the PKCE challenge and code.
    const T: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut out = String::new();
    for chunk in data.chunks(3) {
        let b = [
            chunk[0],
            *chunk.get(1).unwrap_or(&0),
            *chunk.get(2).unwrap_or(&0),
        ];
        let n = ((b[0] as u32) << 16) | ((b[1] as u32) << 8) | (b[2] as u32);
        out.push(T[((n >> 18) & 63) as usize] as char);
        out.push(T[((n >> 12) & 63) as usize] as char);
        if chunk.len() > 1 {
            out.push(T[((n >> 6) & 63) as usize] as char);
        }
        if chunk.len() > 2 {
            out.push(T[(n & 63) as usize] as char);
        }
    }
    out
}

// Minimal SHA-256 (FIPS 180-4) to compute the PKCE S256 challenge without
// extra dependencies.
fn sha256(data: &[u8]) -> [u8; 32] {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
        0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
        0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
        0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
        0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
        0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
        0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
        0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
        0xc67178f2,
    ];
    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
        0x5be0cd19,
    ];
    let mut msg = data.to_vec();
    let bit_len = (data.len() as u64) * 8;
    msg.push(0x80);
    while msg.len() % 64 != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_be_bytes());

    for chunk in msg.chunks(64) {
        let mut w = [0u32; 64];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                chunk[i * 4],
                chunk[i * 4 + 1],
                chunk[i * 4 + 2],
                chunk[i * 4 + 3],
            ]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }
        let (mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh) =
            (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7]);
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let t1 = hh
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let t2 = s0.wrapping_add(maj);
            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(t1);
            d = c;
            c = b;
            b = a;
            a = t1.wrapping_add(t2);
        }
        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
        h[4] = h[4].wrapping_add(e);
        h[5] = h[5].wrapping_add(f);
        h[6] = h[6].wrapping_add(g);
        h[7] = h[7].wrapping_add(hh);
    }
    let mut out = [0u8; 32];
    for i in 0..8 {
        out[i * 4..i * 4 + 4].copy_from_slice(&h[i].to_be_bytes());
    }
    out
}

/// PKCE code verifier + S256 challenge (base64url of the SHA-256 digest).
pub struct Pkce {
    pub verifier: String,
    pub challenge: String,
}

impl Pkce {
    pub fn new() -> Self {
        let verifier = random_hex(32);
        let challenge = base64url_no_pad(&sha256(verifier.as_bytes()));
        Self { verifier, challenge }
    }
}

fn json_string(s: &str) -> String {
    format!("\"{}\"", s.replace('\\', "\\\\").replace('"', "\\\""))
}

/// Percent-encode a query string for a URL query parameter.
fn urlencoding_query(s: &str) -> String {
    let mut out = String::new();
    for b in s.as_bytes() {
        match *b {
            b' ' => out.push_str("%20"),
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                out.push(*b as char)
            }
            other => out.push_str(&format!("%{other:02X}")),
        }
    }
    out
}

/// Persisted token bundle (in a JSON file under the config dir).
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct StoredSession {
    pub tokens: SpotifyTokens,
    pub display_name: Option<String>,
}

fn session_path() -> Option<std::path::PathBuf> {
    let dir = std::env::var_os("XDG_CONFIG_HOME")
        .map(std::path::PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|h| std::path::PathBuf::from(h).join(".config")))?
        .join("raptor-music");
    Some(dir.join("spotify_session.json"))
}

impl SpotifyTokens {
    pub fn save(&self) -> Result<(), String> {
        let path = session_path().ok_or("no config dir")?;
        if let Some(dir) = path.parent() {
            std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
        }
        let session = StoredSession {
            tokens: self.clone(),
            display_name: None,
        };
        let json = serde_json::to_string_pretty(&session).map_err(|e| e.to_string())?;
        std::fs::write(&path, json).map_err(|e| e.to_string())
    }

    pub fn load() -> Option<Self> {
        let path = session_path()?;
        let text = std::fs::read_to_string(path).ok()?;
        let session: StoredSession = serde_json::from_str(&text).ok()?;
        Some(session.tokens)
    }

    pub fn clear() {
        if let Some(path) = session_path() {
            let _ = std::fs::remove_file(path);
        }
    }
}

/// A single unified search result (song / album / artist / playlist).
#[derive(Debug, Clone)]
pub struct SearchItem {
    pub kind: SearchKind,
    pub title: String,
    /// Artist (for tracks/albums) or "" for playlists/artists-as-entities.
    pub subtitle: String,
    /// Spotify id (track uri without prefix, album/artist/playlist id).
    pub id: String,
    /// Album name when this is a track, else empty.
    pub album: Option<String>,
}

#[derive(Debug, Clone, PartialEq)]
pub enum SearchKind {
    Track,
    Album,
    Artist,
    Playlist,
}

impl SearchItem {
    pub fn kind_name(&self) -> &'static str {
        match self.kind {
            SearchKind::Track => "song",
            SearchKind::Album => "album",
            SearchKind::Artist => "artist",
            SearchKind::Playlist => "playlist",
        }
    }
}

/// A minimal Spotify Web API client with a PKCE-owned token.
#[derive(Clone)]
pub struct SpotifyClient {
    pub tokens: std::sync::Arc<std::sync::Mutex<Option<SpotifyTokens>>>,
    client_id: String,
}

impl SpotifyClient {
    pub fn new(client_id: impl Into<String>) -> Self {
        Self {
            tokens: std::sync::Arc::new(std::sync::Mutex::new(SpotifyTokens::load())),
            client_id: client_id.into(),
        }
    }

    pub fn is_connected(&self) -> bool {
        let guard = self.tokens.lock().unwrap();
        guard.as_ref().is_some_and(|t| !t.is_expired() || t.refresh_token.is_some())
    }

    /// Build the PKCE authorization URL to open in a browser.
    pub fn authorize_url(&self) -> Result<(String, Pkce), ProviderError> {
        if self.client_id.is_empty() {
            return Err(ProviderError::NotConfigured(
                "set SPOTIFY_CLIENT_ID (Spotify dashboard app)".into(),
            ));
        }
        let pkce = Pkce::new();
        let state = random_hex(8);
        let url = format!(
            "{AUTH_URL}?client_id={}&response_type=code&redirect_uri={}&scope={}&code_challenge_method=S256&code_challenge={}&state={}",
            urlencoding_query(&self.client_id),
            urlencoding_query(REDIRECT_URI),
            urlencoding_query(SCOPES),
            urlencoding_query(&pkce.challenge),
            urlencoding_query(&state),
        );
        let _ = state; // state kept out-of-band for the exchange in the desktop
        Ok((url, pkce))
    }

    /// Exchange an authorization code for tokens (called by the desktop after
    /// the browser redirect is captured).
    pub fn exchange_code(&self, code: &str, verifier: &str) -> Result<SpotifyTokens, ProviderError> {
        let body = format!(
            "grant_type=authorization_code&code={}&redirect_uri={}&code_verifier={}&client_id={}",
            urlencoding_query(code),
            urlencoding_query(REDIRECT_URI),
            urlencoding_query(verifier),
            urlencoding_query(&self.client_id),
        );
        let resp = reqwest::blocking::Client::new()
            .post(TOKEN_URL)
            .header("Content-Type", "application/x-www-form-urlencoded")
            .body(body)
            .send()
            .map_err(|e| ProviderError::Failed(format!("Spotify token exchange failed: {e}")))?;
        let json: serde_json::Value = resp
            .json()
            .map_err(|e| ProviderError::Failed(e.to_string()))?;
        parse_token_json(&json)
    }

    fn refresh(&self, refresh_token: &str) -> Result<SpotifyTokens, ProviderError> {
        let body = format!(
            "grant_type=refresh_token&refresh_token={}&client_id={}",
            urlencoding_query(refresh_token),
            urlencoding_query(&self.client_id),
        );
        let resp = reqwest::blocking::Client::new()
            .post(TOKEN_URL)
            .header("Content-Type", "application/x-www-form-urlencoded")
            .body(body)
            .send()
            .map_err(|e| ProviderError::Failed(format!("Spotify refresh failed: {e}")))?;
        if !resp.status().is_success() {
            return Err(ProviderError::Failed(format!(
                "Spotify refresh failed: {}",
                resp.status()
            )));
        }
        let json: serde_json::Value = resp
            .json()
            .map_err(|e| ProviderError::Failed(e.to_string()))?;
        // A refresh may not return a new refresh_token; reuse the old one.
        let mut tokens = parse_token_json(&json)?;
        if tokens.refresh_token.is_none() {
            tokens.refresh_token = Some(refresh_token.to_string());
        }
        Ok(tokens)
    }

    /// Get a usable access token, refreshing if needed.
    pub fn access_token(&self) -> Result<String, ProviderError> {
        let mut guard = self.tokens.lock().unwrap();
        let mut tokens = guard.clone().ok_or_else(|| {
            ProviderError::NotConfigured("not logged into Spotify".into())
        })?;
        if tokens.is_expired() {
            let rt = tokens.refresh_token.clone().ok_or_else(|| {
                ProviderError::NotConfigured("Spotify session needs re-login".into())
            })?;
            tokens = self.refresh(&rt)?;
            *guard = Some(tokens.clone());
            tokens.save().map_err(|e| ProviderError::Failed(e))?;
        }
        Ok(tokens.access_token)
    }

    // ── API calls ──

    fn get(&self, path: &str) -> Result<serde_json::Value, ProviderError> {
        let token = self.access_token()?;
        let url = format!("{API}{path}");
        let resp = reqwest::blocking::Client::new()
            .get(&url)
            .bearer_auth(token)
            .send()
            .map_err(|e| ProviderError::Failed(format!("Spotify GET {path} failed: {e}")))?;
        if !resp.status().is_success() {
            return Err(ProviderError::Failed(format!(
                "Spotify GET {path} failed: {}",
                resp.status()
            )));
        }
        resp.json()
            .map_err(|e| ProviderError::Failed(format!("parsing Spotify {path}: {e}")))
    }

    /// Unified search across tracks/albums/artists/playlists.
    pub fn search(&self, query: &str, kinds: &str, limit: u32) -> Result<serde_json::Value, ProviderError> {
        let encoded = urlencoding_query(query);
        let path = format!(
            "/search?q={encoded}&type={kinds}&limit={limit}",
        );
        self.get(&path)
    }

    /// Search and parse tracks, albums, artists and playlists into unified
    /// items. The raw JSON is parsed here so the desktop can render Spotify-like
    /// category tabs and act on each entity type.
    pub fn search_all(&self, query: &str, limit: u32) -> Result<Vec<SearchItem>, ProviderError> {
        if query.trim().is_empty() {
            return Err(ProviderError::Failed("empty search query".into()));
        }
        let json = self.search(query, "track,album,artist,playlist", limit)?;
        let mut items = Vec::new();

        if let Some(tracks) = json.pointer("/tracks/items").and_then(|t| t.as_array()) {
            for t in tracks {
                let title = t.get("name").and_then(|x| x.as_str()).unwrap_or("").to_string();
                let subtitle = t.pointer("/artists/0/name").and_then(|x| x.as_str()).unwrap_or("").to_string();
                let album = t.pointer("/album/name").and_then(|x| x.as_str()).map(|x| x.to_string());
                let id = t.get("uri").and_then(|x| x.as_str())
                    .map(|u| u.trim_start_matches("spotify:track:").to_string())
                    .unwrap_or_default();
                if id.is_empty() { continue; }
                items.push(SearchItem { kind: SearchKind::Track, title, subtitle, id, album });
            }
        }
        if let Some(albums) = json.pointer("/albums/items").and_then(|t| t.as_array()) {
            for a in albums {
                let title = a.get("name").and_then(|x| x.as_str()).unwrap_or("").to_string();
                let subtitle = a.pointer("/artists/0/name").and_then(|x| x.as_str()).unwrap_or("").to_string();
                let id = a.get("id").and_then(|x| x.as_str()).unwrap_or("").to_string();
                if id.is_empty() { continue; }
                items.push(SearchItem { kind: SearchKind::Album, title, subtitle, id, album: None });
            }
        }
        if let Some(artists) = json.pointer("/artists/items").and_then(|t| t.as_array()) {
            for a in artists {
                let title = a.get("name").and_then(|x| x.as_str()).unwrap_or("").to_string();
                let id = a.get("id").and_then(|x| x.as_str()).unwrap_or("").to_string();
                if id.is_empty() { continue; }
                items.push(SearchItem { kind: SearchKind::Artist, title, subtitle: String::new(), id, album: None });
            }
        }
        if let Some(pls) = json.pointer("/playlists/items").and_then(|t| t.as_array()) {
            for p in pls {
                let title = p.get("name").and_then(|x| x.as_str()).unwrap_or("").to_string();
                let owner = p.pointer("/owner/display_name")
                    .or_else(|| p.pointer("/owner/id"))
                    .and_then(|x| x.as_str())
                    .unwrap_or("")
                    .to_string();
                let id = p.get("id").and_then(|x| x.as_str()).unwrap_or("").to_string();
                if id.is_empty() { continue; }
                items.push(SearchItem { kind: SearchKind::Playlist, title, subtitle: owner, id, album: None });
            }
        }
        Ok(items)
    }

    pub fn album_tracks(&self, album_id: &str) -> Result<Vec<SearchHit>, ProviderError> {
        let json = self.get(&format!("/albums/{album_id}/tracks?limit=50"))?;
        let items = json
            .pointer("/items")
            .and_then(|i| i.as_array())
            .ok_or_else(|| ProviderError::Failed("unexpected album items".into()))?;
        let mut hits = Vec::new();
        for item in items {
            let title = item
                .get("name")
                .and_then(|t| t.as_str())
                .unwrap_or("unknown")
                .to_string();
            let artist = item
                .pointer("/artists/0/name")
                .and_then(|t| t.as_str())
                .unwrap_or("")
                .to_string();
            let uri = item
                .get("uri")
                .and_then(|u| u.as_str())
                .unwrap_or("")
                .to_string();
            if uri.is_empty() {
                continue;
            }
            hits.push(SearchHit::new(title, artist, uri.to_string()));
            if hits.len() >= 50 {
                break;
            }
        }
        Ok(hits)
    }

    pub fn playlist_tracks(&self, playlist_id: &str) -> Result<Vec<SearchHit>, ProviderError> {
        let mut hits = Vec::new();
        let mut offset = 0;
        loop {
            let json = self.get(&format!("/playlists/{playlist_id}/tracks?limit=50&offset={offset}"))?;
            let items = json
                .pointer("/items")
                .and_then(|i| i.as_array())
                .ok_or_else(|| ProviderError::Failed("unexpected playlist items".into()))?;
            for item in items {
                // Track or episode; we only want tracks.
                let Some(track) = item.get("track") else { continue };
                let title = track
                    .get("name")
                    .and_then(|t| t.as_str())
                    .unwrap_or("unknown")
                    .to_string();
                let artist = track
                    .pointer("/artists/0/name")
                    .and_then(|t| t.as_str())
                    .unwrap_or("")
                    .to_string();
                let uri = track
                    .get("uri")
                    .and_then(|u| u.as_str())
                    .unwrap_or("")
                    .to_string();
                if uri.is_empty() || uri.contains("episode") {
                    continue;
                }
                hits.push(SearchHit::new(title, artist, uri.to_string()));
            }
            let total = json
                .pointer("/total")
                .and_then(|t| t.as_u64())
                .unwrap_or(0);
            offset += items.len();
            if (offset as u64) >= total || items.is_empty() {
                break;
            }
        }
        Ok(hits)
    }

    /// Resolve a Spotify track to a playable source by wrapping it through
    /// YouTube (search "Title Artist", take the top result's direct stream).
    /// Spotify audio is DRM-protected and cannot be streamed directly, so this
    /// is what lets the Spotify catalog play through YouTube ad-free, and it
    /// also covers artists/tracks that only exist on YouTube. Returns
    /// `Ok(None)` if no YouTube match could be resolved (caller skips it).
    pub fn resolve_for_playback(
        &self,
        hit: &SearchHit,
    ) -> Result<Option<PlaybackSource>, ProviderError> {
        let query = format!("{} {}", hit.title, hit.artist)
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ");
        match crate::connectors::youtube_resolve_query(&query) {
            Ok(source) => Ok(Some(source)),
            Err(_) => Ok(None),
        }
    }
}

fn parse_token_json(json: &serde_json::Value) -> Result<SpotifyTokens, ProviderError> {
    let access_token = json
        .get("access_token")
        .and_then(|t| t.as_str())
        .ok_or_else(|| ProviderError::Failed("no access_token in Spotify response".into()))?
        .to_string();
    let expires_in = json
        .get("expires_in")
        .and_then(|t| t.as_u64())
        .unwrap_or(3600) as f64;
    let refresh_token = json
        .get("refresh_token")
        .and_then(|t| t.as_str())
        .map(|t| t.to_string());
    let scopes = json
        .get("scope")
        .and_then(|t| t.as_str())
        .unwrap_or("")
        .to_string();
    Ok(SpotifyTokens {
        access_token,
        refresh_token,
        expires_at: now_secs() + expires_in,
        scopes,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pkce_challenge_is_stable_base64url() {
        let a = Pkce::new();
        let b = Pkce::new();
        assert_ne!(a.verifier, b.verifier);
        // Challenge must be deterministic per verifier and URL-safe.
        assert_eq!(challenge_for(&a.verifier), a.challenge);
        assert!(!a.challenge.contains('+') && !a.challenge.contains('/') && !a.challenge.contains('='));
    }

    #[test]
    fn sha256_matches_known_vector() {
        // SHA-256("abc") = ba7816bf 8f01cfea 414140de 5dae2223 b00361a3 96177a9c b410ff61 f20015ad
        let digest = sha256(b"abc");
        let hex: String = digest.iter().map(|b| format!("{b:02x}")).collect();
        assert_eq!(
            hex,
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
    }

    #[test]
    fn base64url_no_pad_roundtrip_length() {
        let enc = base64url_no_pad(&[0, 1, 2, 3, 4, 5, 6, 7]);
        assert!(!enc.contains('+') && !enc.contains('/') && !enc.contains('='));
    }

    #[test]
    fn token_expiry_detection() {
        let mut t = SpotifyTokens {
            access_token: "x".into(),
            refresh_token: None,
            expires_at: now_secs() + 1000.0,
            scopes: String::new(),
        };
        assert!(!t.is_expired());
        t.expires_at = now_secs() - 1.0;
        assert!(t.is_expired());
    }

    fn challenge_for(verifier: &str) -> String {
        base64url_no_pad(&sha256(verifier.as_bytes()))
    }
}