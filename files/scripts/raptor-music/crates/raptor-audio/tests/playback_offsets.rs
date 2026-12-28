//! Offset regression tests for Raptor Music.
//!
//! Each fixture has the same two 100 ms 440 Hz bursts: one at 0.5 s and one
//! at 1.0 s. The fixtures are decoded through the real `open_decoder` and
//! `OutputProcessor` path. Before the fixes, MP3 and M4A/AAC played content
//! 21-25 ms late (encoder delay/priming), and Ogg Vorbis played content about
//! 23 ms early after a seek (its first packet after a decoder reset decoded
//! to zero frames). All three now land within a few milliseconds.

use raptor_audio::cancel::CancelToken;
use raptor_audio::engine::processor::{AudioSettings, OutputProcessor};
use raptor_audio::source::{open_decoder, ResolvedAudio};
use std::path::{Path, PathBuf};

const MP3: &[u8] = include_bytes!("fixtures/click-tone.mp3");
const OGG: &[u8] = include_bytes!("fixtures/click-tone.ogg");
const M4A: &[u8] = include_bytes!("fixtures/click-tone.m4a");

const OUTPUT_RATE: u32 = 48_000;
const OUTPUT_CHANNELS: usize = 2;
const TOLERANCE_SECS: f64 = 0.004;
const FIXTURE_SECS: f64 = 1.3;
const DURATION_TOLERANCE_SECS: f64 = 0.015;

fn fixture(bytes: &[u8], name: &str) -> (tempfile::TempDir, PathBuf) {
    let dir = tempfile::tempdir().expect("tempdir");
    let path = dir.path().join(name);
    std::fs::write(&path, bytes).expect("write fixture");
    (dir, path)
}

fn decode_from(path: &Path, start_secs: f64) -> Vec<f32> {
    let cancel = CancelToken::new();
    let resolved = ResolvedAudio::LocalFile {
        path: path.to_path_buf(),
        prefetched: false,
    };
    let opened = open_decoder(&resolved, start_secs, &cancel)
        .unwrap_or_else(|error| panic!("{}: open failed: {error:?}", path.display()));
    let mut decoder = opened.decoder;
    let rate = decoder.sample_rate();
    let channels = decoder.channels();
    let mut processor = OutputProcessor::new(
        rate,
        channels,
        OUTPUT_RATE,
        OUTPUT_CHANNELS,
        opened.frames_to_skip,
        AudioSettings::default(),
    )
    .expect("processor");
    let mut output = Vec::new();
    while let Some(samples) = decoder.next_packet_samples().expect("decode") {
        output.extend(processor.process(&samples).expect("process"));
    }
    output.extend(processor.flush().expect("flush"));
    output
}

fn onset_at_or_after(samples: &[f32], from_secs: f64) -> Option<f64> {
    let start_frame = (from_secs * OUTPUT_RATE as f64).floor() as usize;
    for (frame_index, frame) in samples.chunks_exact(OUTPUT_CHANNELS).enumerate().skip(start_frame) {
        if frame.iter().any(|sample| sample.abs() > 0.05) {
            return Some(frame_index as f64 / OUTPUT_RATE as f64);
        }
    }
    None
}

fn assert_burst_at(name: &str, path: &Path, start_secs: f64, search_from: f64, expected: f64) {
    let samples = decode_from(path, start_secs);
    let onset = onset_at_or_after(&samples, search_from)
        .unwrap_or_else(|| panic!("{name}: no tone burst decoded from {start_secs}s after {search_from}s"));
    let error = onset - expected;
    assert!(
        error.abs() < TOLERANCE_SECS,
        "{name} from {start_secs}s: burst was {:.1} ms off (expected {expected:.3}s, got {onset:.3}s)",
        error * 1000.0
    );
}

fn assert_on_time(name: &str, path: &Path, start_secs: f64, expected_after_start: f64) {
    assert_burst_at(name, path, start_secs, 0.0, expected_after_start);
}

fn assert_full_duration(name: &str, path: &Path) {
    let samples = decode_from(path, 0.0);
    let duration = samples.len() as f64 / (OUTPUT_RATE as f64 * OUTPUT_CHANNELS as f64);
    assert!(
        (duration - FIXTURE_SECS).abs() < DURATION_TOLERANCE_SECS,
        "{name}: decoded duration is {duration:.4}s, expected {FIXTURE_SECS:.3}s (end padding or trim error)"
    );
    assert_burst_at(name, path, 0.0, 0.75, 1.0);
}

#[test]
fn mp3_playback_starts_and_seeks_without_encoder_delay_offset() {
    let (_dir, path) = fixture(MP3, "click-tone.mp3");
    assert_on_time("mp3", &path, 0.0, 0.5);
    assert_on_time("mp3", &path, 0.40, 0.10);
    assert_on_time("mp3", &path, 0.75, 0.25);
    assert_full_duration("mp3", &path);
}

#[test]
fn ogg_playback_starts_and_seeks_without_overlap_offset() {
    let (_dir, path) = fixture(OGG, "click-tone.ogg");
    assert_on_time("ogg", &path, 0.0, 0.5);
    assert_on_time("ogg", &path, 0.40, 0.10);
    assert_on_time("ogg", &path, 0.75, 0.25);
    assert_full_duration("ogg", &path);
}

#[test]
fn m4a_playback_starts_and_seeks_without_priming_offset() {
    let (_dir, path) = fixture(M4A, "click-tone.m4a");
    assert_on_time("m4a", &path, 0.0, 0.5);
    assert_on_time("m4a", &path, 0.40, 0.10);
    assert_on_time("m4a", &path, 0.75, 0.25);
    assert_full_duration("m4a", &path);
}
