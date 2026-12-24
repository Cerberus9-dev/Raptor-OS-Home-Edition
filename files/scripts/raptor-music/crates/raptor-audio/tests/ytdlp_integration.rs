//! Integration test for the yt-dlp-backed YouTube/Spotify audio resolution
//! using a fake `yt-dlp` selected via the `RAPTOR_YTDLP` override. Exercises
//! the real resolution path (search -> verified pick -> direct URL -> host
//! allowlist) without network access or a real yt-dlp.
//!
//! Everything lives in one test because the override is process-global and
//! tests in a binary run in parallel; a single sequential test avoids races.

use raptor_audio::providers::YouTubeAdapter;
use std::fs;
use std::path::{Path, PathBuf};

static COUNTER: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

fn temp_tag() -> u64 {
    COUNTER.fetch_add(1, std::sync::atomic::Ordering::SeqCst)
}

fn fake_ytdlp(dir: &Path) -> PathBuf {
    let script = dir.join("yt-dlp");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::write(
            &script,
            r#"#!/bin/sh
# Fake yt-dlp: answers --version, ytsearch dumps, and --get-url.
for arg in "$@"; do
  case "$arg" in
    --version) echo "2026.12.06"; exit 0 ;;
  esac
done
for arg in "$@"; do
  case "$arg" in
    ytsearch*)
      cat <<'JSON'
{"id":"aaaaaaaaaaa","title":"Night Drive (Cover)","uploader":"Some Cover Band","duration":210}
{"id":"bbbbbbbbbbb","title":"Night Drive (Official Video)","uploader":"Actual Artist","duration":213}
{"id":"ccccccccccc","title":"Unrelated Thing","uploader":"Someone","duration":120}
JSON
      exit 0 ;;
    --get-url)
      echo "https://rr1---sn-abc.googlevideo.com/videoplayback?expire=1"
      exit 0 ;;
  esac
done
echo "fake yt-dlp: unexpected arguments" >&2
exit 2 ;;
"#,
        );
        let mut perms = fs::metadata(&script).unwrap().permissions();
        perms.set_mode(0o755);
        fs::set_permissions(&script, perms).unwrap();
    }
    script
}

#[test]
fn resolves_a_verified_track_and_reports_missing_ytdlp_cleanly() {
    let dir = std::env::temp_dir().join(format!("raptor-ytdlp-test-{}", temp_tag()));
    fs::create_dir_all(&dir).unwrap();
    let fake = fake_ytdlp(&dir);

    // Happy path: a cover is first in the results; the picker must skip it and
    // choose the verified match, then resolve an allowlisted HTTPS URL.
    std::env::set_var("RAPTOR_YTDLP", &fake);
    let picked = YouTubeAdapter::search_best_matching_video(
        "Night Drive",
        &["Actual Artist".to_string()],
    );
    assert!(picked.is_ok(), "search should succeed: {:?}", picked.err());
    assert_eq!(picked.unwrap().as_deref(), Some("bbbbbbbbbbb"));

    let url = YouTubeAdapter::direct_audio_url("bbbbbbbbbbb")
        .expect("direct audio url should resolve");
    assert!(url.starts_with("https://"), "url must be https: {url}");

    // A missing yt-dlp must fail cleanly rather than panic or hang.
    let missing = std::env::temp_dir().join(format!("no-such-ytdlp-{}", temp_tag()));
    std::env::set_var("RAPTOR_YTDLP", &missing);
    let err = YouTubeAdapter::search_best_matching_video("Night Drive", &["Actual Artist".to_string()])
        .expect_err("missing yt-dlp must be an error");
    assert!(!err.to_string().is_empty());

    fs::remove_dir_all(&dir).ok();
}