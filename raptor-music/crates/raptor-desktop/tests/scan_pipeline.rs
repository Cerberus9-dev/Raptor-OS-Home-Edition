//! Integration test: scanning a folder discovers tracks via the same pipeline
//! the desktop UI uses (extract metadata -> upsert -> get_all_tracks), and the
//! resulting track list feeds the library/queue resolution.

use std::io::Write;
use std::path::PathBuf;

use raptor_audio::decoder::AudioDecoder;
use raptor_core::models::{PlaybackSource, Track};
use raptor_library::LibraryDatabase;

/// Writes a minimal valid 16-bit PCM WAV (silence) so symphonia can decode it.
fn write_wav(path: &PathBuf, secs: u32) {
    let sample_rate: u32 = 8000;
    let channels: u16 = 1;
    let bits: u16 = 16;
    let bytes_per_sec = sample_rate * (channels as u32) * (bits as u32 / 8);
    let data_len = bytes_per_sec * secs as u32;
    let mut f = std::fs::File::create(path).unwrap();
    let mut hdr = Vec::new();
    hdr.extend_from_slice(b"RIFF");
    hdr.extend_from_slice(&(36 + data_len).to_le_bytes());
    hdr.extend_from_slice(b"WAVE");
    hdr.extend_from_slice(b"fmt ");
    hdr.extend_from_slice(&16u32.to_le_bytes());
    hdr.extend_from_slice(&1u16.to_le_bytes()); // PCM
    hdr.extend_from_slice(&channels.to_le_bytes());
    hdr.extend_from_slice(&sample_rate.to_le_bytes());
    hdr.extend_from_slice(&bytes_per_sec.to_le_bytes());
    hdr.extend_from_slice(&(channels * bits).to_le_bytes());
    hdr.extend_from_slice(&bits.to_le_bytes());
    hdr.extend_from_slice(b"data");
    hdr.extend_from_slice(&data_len.to_le_bytes());
    f.write_all(&hdr).unwrap();
    // silence samples
    let frames = (sample_rate * secs as u32) as usize;
    for _ in 0..frames {
        f.write_all(&0i16.to_le_bytes()).unwrap();
    }
}

#[test]
fn scan_discovers_tracks_and_queue_resolves() {
    let dir = std::env::temp_dir().join(format!("raptor_scan_test_{}", uuid::Uuid::new_v4()));
    std::fs::create_dir_all(&dir).unwrap();
    let track1 = dir.join("a.wav");
    let track2 = dir.join("b.wav");
    write_wav(&track1, 1);
    write_wav(&track2, 1);

    let db_path = dir.join("test.db");
    let mut db = LibraryDatabase::new(&db_path).unwrap();
    let _ = db.run_migrations();

    // Same pipeline as import_folder(): extract metadata, upsert.
    for p in [&track1, &track2] {
        if let Ok(meta) = AudioDecoder::extract_metadata(p) {
            let id = LibraryDatabase::generate_stable_track_id(p, "local");
            let track = Track {
                id,
                title: meta.title,
                artist: meta.artist,
                album: meta.album,
                duration_secs: meta.duration_secs,
                source: PlaybackSource::LocalFile { path: p.clone() },
            };
            db.upsert_track(&track).unwrap();
        }
    }

    let tracks = db.get_all_tracks().unwrap();
    assert_eq!(tracks.len(), 2, "expected 2 tracks, got {}", tracks.len());
    assert!(
        tracks.iter().all(|t| matches!(t.source, PlaybackSource::LocalFile { .. })),
        "all tracks should be local files"
    );

    // Queue resolver resolves a known track id to a local path.
    let queue = raptor_core::queue::QueueResolver::new(tracks.clone());
    let first = &tracks[0];
    assert!(queue.find(first.id).is_some());

    std::fs::remove_dir_all(&dir).ok();
}
