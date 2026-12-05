//! Raptor Music must never hand music playback to another application.
//!
//! This is a source-level guard rather than an audio test: it fails if a
//! system-browser opener or a removed external service link is added back to
//! the desktop crate's Rust or Slint sources. Playback itself is covered by
//! the provider/audio tests.

use std::fs;
use std::path::{Path, PathBuf};

const FORBIDDEN: &[&str] = &[
    "Command::new(\"gio\")",
    "Command::new(\"xdg-open\")",
    "open_external_service",
    "open_apple_music_link",
    "webbrowser",
    "open_url",
    "open-url",
];

fn source_files(dir: &Path, extension: &str, out: &mut Vec<PathBuf>) {
    let mut entries: Vec<PathBuf> = fs::read_dir(dir)
        .unwrap_or_else(|error| panic!("could not read {}: {error}", dir.display()))
        .map(|entry| entry.unwrap().path())
        .collect();
    entries.sort();
    for path in entries {
        if path.is_dir() {
            source_files(&path, extension, out);
        } else if path.extension().and_then(|value| value.to_str()) == Some(extension) {
            out.push(path);
        }
    }
}

#[test]
fn desktop_playback_has_no_external_handoff() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR"));
    let mut files = Vec::new();
    source_files(&root.join("src"), "rs", &mut files);
    source_files(&root.join("ui"), "slint", &mut files);
    assert!(files.len() >= 5, "expected the desktop sources to be present");

    for path in &files {
        let source = fs::read_to_string(path).unwrap();
        for needle in FORBIDDEN {
            assert!(
                !source.contains(needle),
                "{} still hands playback to an outside application: {needle}",
                path.display()
            );
        }
    }

    let main = fs::read_to_string(root.join("src/main.rs")).unwrap();
    assert!(main.contains("This result has no audio that Raptor Music can play"));
    let sign_in = fs::read_to_string(root.join("src/web_signin.rs")).unwrap();
    assert!(sign_in.contains(".with_new_window_req_handler"));
    assert!(!root.join("src/embedded_player.rs").exists());
}
