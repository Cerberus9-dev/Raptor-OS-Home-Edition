//! Background prefetch cache for the next queue track.
//!
//! Completed downloads live in a small on-disk cache, so the next queue
//! transition is a local file open instead of a network round trip. The cache
//! is bounded by file count and total bytes. Prefetch never blocks playback
//! and is skipped for podcasts and unsupported providers.

use crate::cancel::CancelToken;
use crate::source::resolver::{cache_root, download_to_temp};
use raptor_core::models::PlaybackSource;
use std::collections::hash_map::DefaultHasher;
use std::hash::{Hash, Hasher};
use std::path::PathBuf;

const PREFETCH_SUFFIXES: [&str; 7] = [
    ".mp3", ".m4a", ".aac", ".ogg", ".opus", ".wav", ".flac",
];
const MAX_PREFETCH_FILES: usize = 200;
const MAX_PREFETCH_BYTES: u64 = 2 * 1024 * 1024 * 1024; // 2 GiB

/// The native player can fetch these providers. Old library rows for removed
/// catalogues must not start a background download.
pub fn is_streamable_provider(provider_id: &str) -> bool {
    matches!(
        provider_id,
        "audius" | "youtube" | "soundcloud" | "bandcamp" | "podcast"
    )
}

/// Stable identity for the on-disk prefetch cache. The public track id is
/// enough to identify the audio even when a queue row is recreated.
pub fn remote_source_key(source: &PlaybackSource) -> Option<String> {
    match source {
        PlaybackSource::RemoteStream {
            provider_id,
            provider_track_id,
        } => Some(format!("{provider_id}\u{1f}{provider_track_id}")),
        _ => None,
    }
}

fn prefetch_cache_dir() -> PathBuf {
    cache_root().join("raptor-music").join("prefetched")
}

fn prefetch_hash(key: &str) -> String {
    let mut hasher = DefaultHasher::new();
    key.hash(&mut hasher);
    format!("{:016x}", hasher.finish())
}

/// Find a completed download from this run or an earlier one. The cache is
/// deterministic, so a song played yesterday skips the network today.
pub fn cached_prefetch_path(source: &PlaybackSource) -> Option<PathBuf> {
    let key = remote_source_key(source)?;
    let dir = prefetch_cache_dir();
    let hash = prefetch_hash(&key);
    for suffix in PREFETCH_SUFFIXES {
        let path = dir.join(format!("{hash}{suffix}"));
        if is_usable_file(&path) {
            return Some(path);
        }
    }
    None
}

fn is_usable_file(path: &std::path::Path) -> bool {
    path.is_file()
        && std::fs::metadata(path)
            .map(|info| info.len() > 0)
            .unwrap_or(false)
}

/// Download one remote source into the persistent cache and return its path.
/// Podcasts are skipped because episodes are usually much larger than songs
/// and should not be downloaded ahead of time.
pub fn prefetch_to_cache(source: &PlaybackSource, cancel: &CancelToken) -> Result<PathBuf, String> {
    let PlaybackSource::RemoteStream { provider_id, .. } = source else {
        return Err("Only online sources are prefetched".into());
    };
    if !is_streamable_provider(provider_id) {
        return Err("This provider is not prefetched".into());
    }
    if provider_id == "podcast" {
        return Err("Podcasts are not prefetched".into());
    }
    let key = remote_source_key(source).ok_or_else(|| "Source has no cache key".to_string())?;
    if let Some(path) = cached_prefetch_path(source) {
        return Ok(path);
    }
    cancel.check()?;
    let file = download_to_temp(source, cancel)?;
    let suffix = file
        .path()
        .extension()
        .and_then(|value| value.to_str())
        .map(|value| format!(".{value}"))
        .filter(|value| PREFETCH_SUFFIXES.contains(&value.as_str()))
        .unwrap_or_else(|| ".mp3".into());
    persist_prefetched(file, &key, &suffix)
}

/// Persist a completed background download and prune the cache to its bounds.
fn persist_prefetched(
    file: tempfile::NamedTempFile,
    key: &str,
    suffix: &str,
) -> Result<PathBuf, String> {
    let dir = prefetch_cache_dir();
    std::fs::create_dir_all(&dir)
        .map_err(|error| format!("Could not create the prefetch cache: {error}"))?;
    let path = dir.join(format!("{}{suffix}", prefetch_hash(key)));
    if is_usable_file(&path) {
        return Ok(path);
    }
    let persisted = file
        .persist(&path)
        .map_err(|error| format!("Could not keep the prefetched track: {}", error.error))?;
    drop(persisted);
    prune_cache(&path);
    Ok(path)
}

fn prune_cache(keep: &std::path::Path) {
    let Ok(entries) = std::fs::read_dir(prefetch_cache_dir()) else {
        return;
    };
    let mut files = entries
        .filter_map(|entry| entry.ok())
        .map(|entry| entry.path())
        .filter(|path| path.is_file())
        .filter_map(|path| {
            let metadata = std::fs::metadata(&path).ok()?;
            let modified = metadata.modified().ok();
            Some((path, metadata.len(), modified))
        })
        .collect::<Vec<_>>();
    files.sort_by_key(|(_, _, modified)| *modified);
    let mut total = files.iter().map(|(_, size, _)| *size).sum::<u64>();
    let mut count = files.len();
    for (old, size, _) in &files {
        if count <= MAX_PREFETCH_FILES && total <= MAX_PREFETCH_BYTES {
            break;
        }
        if old == keep {
            continue;
        }
        let _ = std::fs::remove_file(old);
        total = total.saturating_sub(*size);
        count = count.saturating_sub(1);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_supported_remote_providers_are_prefetched() {
        assert!(is_streamable_provider("youtube"));
        assert!(is_streamable_provider("audius"));
        assert!(is_streamable_provider("soundcloud"));
        assert!(is_streamable_provider("bandcamp"));
        assert!(!is_streamable_provider("jamendo"));
        assert!(!is_streamable_provider("apple_music_preview"));
    }

    #[test]
    fn podcasts_and_local_files_are_not_prefetched() {
        let cancel = CancelToken::new();
        let podcast = PlaybackSource::RemoteStream {
            provider_id: "podcast".into(),
            provider_track_id: "https://cdn.example.com/episode.mp3".into(),
        };
        assert!(prefetch_to_cache(&podcast, &cancel).is_err());
        let local = PlaybackSource::LocalFile {
            path: PathBuf::from("/music/song.flac"),
        };
        assert!(prefetch_to_cache(&local, &cancel).is_err());
        assert!(remote_source_key(&local).is_none());
    }

    #[test]
    fn source_keys_are_stable_and_provider_specific() {
        let one = PlaybackSource::RemoteStream {
            provider_id: "youtube".into(),
            provider_track_id: "dQw4w9WgXcQ".into(),
        };
        let two = PlaybackSource::RemoteStream {
            provider_id: "soundcloud".into(),
            provider_track_id: "dQw4w9WgXcQ".into(),
        };
        assert_eq!(remote_source_key(&one), remote_source_key(&one.clone()));
        assert_ne!(remote_source_key(&one), remote_source_key(&two));
    }
}
