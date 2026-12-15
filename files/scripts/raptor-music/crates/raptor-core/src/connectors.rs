//! Real streaming-provider connectors.
//!
//! Spotify and YouTube/YouTube Music are backed by actual lookups rather than
//! stubs:
//!
//! * YouTube / YT Music shells out to `yt-dlp` to turn a search query (or a
//!   video id) into a direct media URL. The resulting URL is exposed as a
//!   `RemoteStream` with provider_id `"url"`, which the audio player already
//!   knows how to fetch and decode.
//! * Spotify uses the Client Credentials flow to obtain a token and the Web
//!   API `/search` endpoint for metadata. The Web API does not hand out free
//!   direct stream URLs to unlicensed clients, so resolution extracts a playable
//!   URL with `yt-dlp` from the track's open.spotify.com page as a fallback.
//!
//! Both degrade to `ProviderError::NotConfigured` when their prerequisites are
//! missing (no Spotify credentials, or no `yt-dlp` on PATH), so callers can
//! show a helpful message instead of failing silently.

use crate::models::PlaybackSource;
use crate::providers::{Provider, ProviderError, SearchHit};
use std::process::Command;

fn yt_dlp_available() -> bool {
    Command::new("yt-dlp").arg("--version").output().map(|o| o.status.success()).unwrap_or(false)
}

/// Run yt-dlp and return the first direct media URL for the given input.
pub fn yt_dlp_extract_url(input: &str) -> Result<String, ProviderError> {
    let out = Command::new("yt-dlp")
        .args(["-g", "--no-warnings", "--no-playlist", input])
        .output()
        .map_err(|e| ProviderError::Failed(format!("failed to run yt-dlp: {e}")))?;
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr);
        return Err(ProviderError::Failed(format!("yt-dlp failed: {}", stderr.trim())));
    }
    let url = String::from_utf8_lossy(&out.stdout);
    let url = url.lines().next().unwrap_or("").trim().to_string();
    if url.is_empty() {
        return Err(ProviderError::Failed("yt-dlp returned no stream URL".into()));
    }
    Ok(url)
}

/// YouTube / YouTube Music connector.
pub struct YouTubeProvider;

impl Provider for YouTubeProvider {
    fn id(&self) -> &'static str {
        "youtube"
    }
    fn display_name(&self) -> &'static str {
        "YouTube / YT Music"
    }
    fn search(&self, query: &str) -> Result<Vec<SearchHit>, ProviderError> {
        if !yt_dlp_available() {
            return Err(ProviderError::NotConfigured(
                "yt-dlp is required for YouTube search (install it or add it to PATH)".into(),
            ));
        }
        let q = query.trim();
        if q.is_empty() {
            return Err(ProviderError::Failed("empty search query".into()));
        }
        let out = Command::new("yt-dlp")
            .args([
                "--flat-playlist",
                "--dump-single-json",
                "--no-warnings",
                &format!("ytsearch20:{q}"),
            ])
            .output()
            .map_err(|e| ProviderError::Failed(format!("failed to run yt-dlp: {e}")))?;
        if !out.status.success() {
            let stderr = String::from_utf8_lossy(&out.stderr);
            return Err(ProviderError::Failed(format!("yt-dlp search failed: {}", stderr.trim())));
        }
        let json: serde_json::Value =
            serde_json::from_slice(&out.stdout).map_err(|e| ProviderError::Failed(e.to_string()))?;
        let entries = json
            .get("entries")
            .and_then(|e| e.as_array())
            .ok_or_else(|| ProviderError::Failed("unexpected yt-dlp output".into()))?;
        let mut hits = Vec::new();
        for entry in entries {
            let title = entry
                .get("title")
                .and_then(|t| t.as_str())
                .unwrap_or("unknown")
                .to_string();
            let artist = entry
                .get("uploader")
                .or_else(|| entry.get("channel"))
                .and_then(|t| t.as_str())
                .unwrap_or("")
                .to_string();
            let vid = entry
                .get("id")
                .and_then(|t| t.as_str())
                .unwrap_or("")
                .to_string();
            if vid.is_empty() {
                continue;
            }
            hits.push(SearchHit::new(title, artist, vid));
            if hits.len() >= 20 {
                break;
            }
        }
        Ok(hits)
    }

    fn resolve(&self, hit: &SearchHit) -> Result<PlaybackSource, ProviderError> {
        let url = yt_dlp_extract_url(&format!("https://www.youtube.com/watch?v={}", hit.provider_track_id))?;
        Ok(PlaybackSource::RemoteStream {
            provider_id: "url".into(),
            provider_track_id: url,
        })
    }
}

/// Resolve a free-text query (e.g. "Track Artist") to a YouTube direct
/// stream URL by trying the top results in order and skipping ones that are
/// unavailable/removed, so a dead top hit doesn't block playback.
pub fn youtube_resolve_query(query: &str) -> Result<PlaybackSource, ProviderError> {
    let provider = YouTubeProvider;
    let hits = provider.search(query)?;
    let mut last_err = None;
    for hit in hits.into_iter().take(10) {
        match provider.resolve(&hit) {
            Ok(source) => return Ok(source),
            Err(e) => last_err = Some(e),
        }
    }
    Err(last_err.unwrap_or_else(|| ProviderError::Failed("no YouTube results".into())))
}

/// Spotify connector using the Client Credentials flow.
pub struct SpotifyProvider {
    client_id: Option<String>,
    client_secret: Option<String>,
}

impl SpotifyProvider {
    pub fn from_env() -> Self {
        Self {
            client_id: std::env::var("SPOTIFY_CLIENT_ID").ok(),
            client_secret: std::env::var("SPOTIFY_CLIENT_SECRET").ok(),
        }
    }

    fn credentials(&self) -> Result<(&str, &str), ProviderError> {
        match (&self.client_id, &self.client_secret) {
            (Some(id), Some(secret)) if !id.is_empty() && !secret.is_empty() => Ok((id, secret)),
            _ => Err(ProviderError::NotConfigured(
                "set SPOTIFY_CLIENT_ID and SPOTIFY_CLIENT_SECRET (Spotify dashboard app)".into(),
            )),
        }
    }

    /// Obtain a client-credentials access token, cached per-process via a
    /// simple lazy static stored in a once-cell style via a Mutex.
    fn token(&self) -> Result<String, ProviderError> {
        use std::sync::{Mutex, OnceLock};
        static CACHE: OnceLock<Mutex<Option<String>>> = OnceLock::new();
        let cell = CACHE.get_or_init(|| Mutex::new(None));
        if let Some(guard) = cell.lock().ok().and_then(|g| g.clone()) {
            return Ok(guard);
        }
        let (id, secret) = self.credentials()?;
        let resp = reqwest::blocking::Client::new()
            .post("https://accounts.spotify.com/api/token")
            .basic_auth(id, Some(secret))
            .form(&[("grant_type", "client_credentials")])
            .send()
            .map_err(|e| ProviderError::Failed(format!("Spotify token request failed: {e}")))?;
        if !resp.status().is_success() {
            return Err(ProviderError::Failed(format!(
                "Spotify token failed: {}",
                resp.status()
            )));
        }
        let json: serde_json::Value = resp
            .json()
            .map_err(|e| ProviderError::Failed(e.to_string()))?;
        let token = json
            .get("access_token")
            .and_then(|t| t.as_str())
            .ok_or_else(|| ProviderError::Failed("no access_token in response".into()))?
            .to_string();
        if let Ok(mut g) = cell.lock() {
            *g = Some(token.clone());
        }
        Ok(token)
    }

    fn search_api(&self, query: &str) -> Result<serde_json::Value, ProviderError> {
        let token = self.token()?;
        let encoded = urlencoding_query(query);
        let url = format!("https://api.spotify.com/v1/search?q={encoded}&type=track&limit=20");
        let resp = reqwest::blocking::Client::new()
            .get(&url)
            .bearer_auth(token)
            .send()
            .map_err(|e| ProviderError::Failed(format!("Spotify search failed: {e}")))?;
        if !resp.status().is_success() {
            return Err(ProviderError::Failed(format!(
                "Spotify search failed: {}",
                resp.status()
            )));
        }
        resp.json()
            .map_err(|e| ProviderError::Failed(format!("parsing Spotify response: {e}")))
    }
}

/// Percent-encode a query string for a URL query parameter (minimal, sufficient
/// for search terms).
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

impl Provider for SpotifyProvider {
    fn id(&self) -> &'static str {
        "spotify"
    }
    fn display_name(&self) -> &'static str {
        "Spotify"
    }
    fn search(&self, query: &str) -> Result<Vec<SearchHit>, ProviderError> {
        let q = query.trim();
        if q.is_empty() {
            return Err(ProviderError::Failed("empty search query".into()));
        }
        let json = self.search_api(q)?;
        let items = json
            .pointer("/tracks/items")
            .and_then(|t| t.as_array())
            .ok_or_else(|| ProviderError::Failed("unexpected Spotify response".into()))?;
        let mut hits = Vec::new();
        for item in items {
            let title = item
                .get("name")
                .and_then(|t| t.as_str())
                .unwrap_or("unknown")
                .to_string();
            let artist = item
                .get("artists")
                .and_then(|a| a.as_array())
                .and_then(|a| a.first())
                .and_then(|a| a.get("name"))
                .and_then(|t| t.as_str())
                .unwrap_or("")
                .to_string();
            let album = item
                .get("album")
                .and_then(|a| a.get("name"))
                .and_then(|t| t.as_str())
                .map(|t| t.to_string());
            let uri = item
                .get("uri")
                .and_then(|u| u.as_str())
                .unwrap_or("")
                .to_string();
            if uri.is_empty() {
                continue;
            }
            let mut hit = SearchHit::new(title, artist, uri.clone());
            hit.album = album;
            hits.push(hit);
            if hits.len() >= 20 {
                break;
            }
        }
        Ok(hits)
    }

    fn resolve(&self, hit: &SearchHit) -> Result<PlaybackSource, ProviderError> {
        // Spotify audio is DRM-protected; resolve through YouTube instead so
        // the Spotify catalog plays ad-free via a local stream (and covers
        // YT-only artists). Falls back to the Spotify page extraction if the
        // YouTube lookup somehow yields nothing.
        match crate::connectors::youtube_resolve_query(&format!("{} {}", hit.title, hit.artist)) {
            Ok(source) => Ok(source),
            Err(_) => {
                let page = hit.provider_track_id.trim_start_matches("spotify:track:");
                let web_url = format!("https://open.spotify.com/track/{page}");
                yt_dlp_extract_url(&web_url).map(|url| PlaybackSource::RemoteStream {
                    provider_id: "url".into(),
                    provider_track_id: url,
                })
            }
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn url_encoding_encodes_spaces_and_keeps_unreserved() {
        assert_eq!(urlencoding_query("hello world"), "hello%20world");
        assert_eq!(urlencoding_query("a-b_c.d~e"), "a-b_c.d~e");
        assert_eq!(urlencoding_query("x&y"), "x%26y");
    }

    #[test]
    fn youtube_without_ytdlp_is_not_configured() {
        // If yt-dlp happens to be installed this returns Ok instead; only assert
        // the NotConfigured path when it is absent.
        if !yt_dlp_available() {
            let y = YouTubeProvider;
            match y.search("anything") {
                Err(ProviderError::NotConfigured(_)) => {}
                other => panic!("expected NotConfigured without yt-dlp, got {other:?}"),
            }
        }
    }

    #[test]
    fn spotify_without_credentials_is_not_configured() {
        // Build a provider with empty credentials to force the NotConfigured path.
        let p = SpotifyProvider {
            client_id: Some("".into()),
            client_secret: Some("".into()),
        };
        assert!(matches!(p.search("x"), Err(ProviderError::NotConfigured(_))));
    }

    #[test]
    #[ignore = "requires network and yt-dlp"]
    fn youtube_resolve_query_returns_playable_url() {
        if !yt_dlp_available() {
            assert!(youtube_resolve_query("raptor os").is_err());
            return;
        }
        match youtube_resolve_query("raptor os") {
            Ok(PlaybackSource::RemoteStream { provider_id, provider_track_id }) => {
                assert_eq!(provider_id, "url");
                assert!(provider_track_id.starts_with("http"), "expected a media URL");
            }
            Ok(other) => panic!("expected remote url source, got {other:?}"),
            Err(e) => panic!("youtube resolve failed: {e}"),
        }
    }
}

#[cfg(test)]
mod live_tests {
    use super::*;

    #[test]
    #[ignore = "requires network and yt-dlp"]
    fn spotify_hit_wraps_to_playable_youtube_url() {
        // Simulate the app's playback resolution for a Spotify catalog track:
        // resolve via YouTube wrap and return a playable stream URL.
        let hit = SearchHit::new(
            "Blinding Lights",
            "The Weeknd",
            String::from("spotify:track:0u6lUc7F0LZbIbIN04zsU2"),
        );
        match youtube_resolve_query(&format!("{} {}", hit.title, hit.artist)) {
            Ok(PlaybackSource::RemoteStream { provider_id, provider_track_id }) => {
                assert_eq!(provider_id, "url");
                assert!(provider_track_id.starts_with("http"));
            }
            Ok(other) => panic!("expected url source, got {other:?}"),
            Err(e) => panic!("wrap resolve failed: {e}"),
        }
    }

    #[test]
    #[ignore = "requires network and yt-dlp"]
    fn youtube_search_returns_live_hits() {
        let y = YouTubeProvider;
        match y.search("raptor os") {
            Ok(hits) => {
                assert!(!hits.is_empty(), "expected some youtube hits");
                assert!(hits.iter().all(|h| !h.provider_track_id.is_empty()));
            }
            Err(e) => panic!("youtube search failed: {e}"),
        }
    }
}
