//! Pluggable streaming-provider (connector) abstraction.
//!
//! A provider exposes `search` (metadata) and `resolve` (turn a hit into a
//! playable `PlaybackSource`). The audio layer can then play the result:
//! providers that yield a direct stream URL produce a `RemoteStream` tagged
//! with provider_id `"url"`, which the player downloads and decodes locally
//! (see `raptor_audio::player::resolve_playable_path`).
//!
//! Spotify/YouTube are stubbed here: they need credentials/API access and are
//! marked `NotConfigured` until wired. The local provider works offline.

use crate::models::{PlaybackSource, Track};
use std::path::PathBuf;
use uuid::Uuid;

/// A provider that failed to run, with a human-readable reason.
#[derive(Debug, Clone, PartialEq)]
pub enum ProviderError {
    /// Credentials / API access are required but not configured.
    NotConfigured(String),
    /// The provider request or parsing failed.
    Failed(String),
}

impl std::fmt::Display for ProviderError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            ProviderError::NotConfigured(r) => write!(f, "not configured: {r}"),
            ProviderError::Failed(r) => write!(f, "failed: {r}"),
        }
    }
}

impl std::error::Error for ProviderError {}

/// A single search hit from a provider (not yet playable).
#[derive(Debug, Clone, PartialEq)]
pub struct SearchHit {
    pub title: String,
    pub artist: String,
    pub album: Option<String>,
    /// Opaque provider id used by `resolve`.
    pub provider_track_id: String,
}

impl SearchHit {
    pub fn new(title: impl Into<String>, artist: impl Into<String>, provider_track_id: impl Into<String>) -> Self {
        Self {
            title: title.into(),
            artist: artist.into(),
            album: None,
            provider_track_id: provider_track_id.into(),
        }
    }
}

/// A pluggable music provider / connector.
pub trait Provider: Send + Sync {
    fn id(&self) -> &'static str;
    fn display_name(&self) -> &'static str;
    /// Search for tracks. Returns hits; the actual playable source comes from
    /// `resolve`.
    fn search(&self, _query: &str) -> Result<Vec<SearchHit>, ProviderError>;
    /// Resolve a hit to a playable source (usually a stream URL).
    fn resolve(&self, hit: &SearchHit) -> Result<PlaybackSource, ProviderError>;
}

/// Build a `Track` from a resolved remote source and hit metadata.
pub fn track_from_hit(provider_id: &str, hit: &SearchHit) -> Track {
    Track {
        id: Uuid::new_v4(),
        title: hit.title.clone(),
        artist: hit.artist.clone(),
        album: hit.album.clone(),
        duration_secs: None,
        source: PlaybackSource::RemoteStream {
            provider_id: provider_id.to_string(),
            provider_track_id: hit.provider_track_id.clone(),
        },
    }
}

/// Spotify connector stub. Requires API credentials; not configured yet.
pub struct SpotifyProvider;

impl Provider for SpotifyProvider {
    fn id(&self) -> &'static str {
        "spotify"
    }
    fn display_name(&self) -> &'static str {
        "Spotify"
    }
    fn search(&self, _query: &str) -> Result<Vec<SearchHit>, ProviderError> {
        Err(ProviderError::NotConfigured(
            "Spotify OAuth / Web API credentials are required".into(),
        ))
    }
    fn resolve(&self, _hit: &SearchHit) -> Result<PlaybackSource, ProviderError> {
        Err(ProviderError::NotConfigured(
            "Spotify playback credentials are required".into(),
        ))
    }
}

/// YouTube connector stub. Requires stream extraction / API access.
pub struct YouTubeProvider;

impl Provider for YouTubeProvider {
    fn id(&self) -> &'static str {
        "youtube"
    }
    fn display_name(&self) -> &'static str {
        "YouTube"
    }
    fn search(&self, _query: &str) -> Result<Vec<SearchHit>, ProviderError> {
        Err(ProviderError::NotConfigured(
            "YouTube stream extraction (e.g. yt-dlp) or API access is required".into(),
        ))
    }
    fn resolve(&self, _hit: &SearchHit) -> Result<PlaybackSource, ProviderError> {
        Err(ProviderError::NotConfigured(
            "YouTube stream extraction is required".into(),
        ))
    }
}

/// A provider that plays audio from a directory of local files (offline).
pub struct LocalFileProvider {
    dir: std::path::PathBuf,
}

impl LocalFileProvider {
    pub fn new(dir: std::path::PathBuf) -> Self {
        Self { dir }
    }
}

fn is_audio(path: &std::path::Path) -> bool {
    matches!(
        path.extension().and_then(|e| e.to_str()).map(|e| e.to_lowercase()),
        Some(ext) if matches!(ext.as_str(), "flac" | "mp3" | "wav" | "ogg" | "m4a")
    )
}

impl Provider for LocalFileProvider {
    fn id(&self) -> &'static str {
        "local"
    }
    fn display_name(&self) -> &'static str {
        "Local files"
    }
    fn search(&self, query: &str) -> Result<Vec<SearchHit>, ProviderError> {
        let q = query.to_lowercase();
        let mut hits = Vec::new();
        let entries = match std::fs::read_dir(&self.dir) {
            Ok(e) => e,
            Err(_) => return Ok(hits),
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if !path.is_file() || !is_audio(&path) {
                continue;
            }
            let title = path
                .file_stem()
                .and_then(|s| s.to_str())
                .unwrap_or("unknown")
                .to_string();
            if !q.is_empty() && !title.to_lowercase().contains(&q) {
                continue;
            }
            let id = path.to_string_lossy().into_owned();
            hits.push(SearchHit::new(title, "", id));
        }
        Ok(hits)
    }
    fn resolve(&self, _hit: &SearchHit) -> Result<PlaybackSource, ProviderError> {
        // The provider ids here are content hashes of the path; re-derive the
        // path from the id is not possible without the dir, so callers should
        // use `track_from_hit` with a source that carries the path. This
        // provider is primarily used for search metadata; resolution returns
        // a RemoteStream url placeholder that callers should override.
        Err(ProviderError::Failed(
            "use LocalFileProvider::resolve_path to get a local file".into(),
        ))
    }
}

impl LocalFileProvider {
    /// Resolve a hit (created by `search`) back to a concrete local path.
    pub fn resolve_path(&self, hit: &SearchHit) -> Option<PathBuf> {
        // search ids are content hashes; store the mapping by re-reading the dir.
        let q = hit.provider_track_id.as_str();
        let entries = std::fs::read_dir(&self.dir).ok()?;
        for entry in entries.flatten() {
            let path = entry.path();
            if !path.is_file() || !is_audio(&path) {
                continue;
            }
            if path.to_string_lossy() == q {
                return Some(path);
            }
        }
        None
    }
}



#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    fn write_wav(path: &std::path::Path) {
        let sr: u32 = 8000;
        let data_len = sr * 2;
        let mut v = Vec::new();
        v.extend_from_slice(b"RIFF");
        v.extend_from_slice(&(36 + data_len).to_le_bytes());
        v.extend_from_slice(b"WAVEfmt ");
        v.extend_from_slice(&16u32.to_le_bytes());
        v.extend_from_slice(&1u16.to_le_bytes());
        v.extend_from_slice(&1u16.to_le_bytes());
        v.extend_from_slice(&sr.to_le_bytes());
        v.extend_from_slice(&sr.to_le_bytes());
        v.extend_from_slice(&2u16.to_le_bytes());
        v.extend_from_slice(&16u16.to_le_bytes());
        v.extend_from_slice(b"data");
        v.extend_from_slice(&data_len.to_le_bytes());
        for _ in 0..sr * 2 {
            v.extend_from_slice(&0i16.to_le_bytes());
        }
        let mut f = std::fs::File::create(path).unwrap();
        f.write_all(&v).unwrap();
    }

    #[test]
    fn spotify_and_youtube_are_not_configured() {
        let s = SpotifyProvider;
        assert_eq!(s.id(), "spotify");
        assert!(s.search("anything").is_err());
        let y = YouTubeProvider;
        assert_eq!(y.id(), "youtube");
        assert!(y.search("anything").is_err());
    }

    #[test]
    fn local_provider_searches_and_resolves() {
        let dir = std::env::temp_dir().join(format!("raptor_prov_{}", Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        write_wav(&dir.join("song one.wav"));
        write_wav(&dir.join("other.mp3"));

        let p = LocalFileProvider::new(dir.clone());
        let hits = p.search("song").unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].title, "song one");

        // resolve_path maps the id back to the file.
        let path = p.resolve_path(&hits[0]).expect("should resolve local path");
        assert_eq!(path, dir.join("song one.wav"));

        // Empty query returns all audio entries.
        let all = p.search("").unwrap();
        assert_eq!(all.len(), 2);

        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn track_from_hit_uses_remote_stream_source() {
        let hit = SearchHit::new("T", "A", "prov1");
        let t = track_from_hit("url", &hit);
        match &t.source {
            PlaybackSource::RemoteStream { provider_id, provider_track_id } => {
                assert_eq!(provider_id, "url");
                assert_eq!(provider_track_id, "prov1");
            }
            _ => panic!("expected remote stream source"),
        }
    }
}
