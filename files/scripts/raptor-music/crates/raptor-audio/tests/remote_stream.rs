//! Remote-stream playback plumbing: a provider stream tagged with provider_id
//! "url" downloads to a temp file that the existing decoder can play, and
//! unconfigured providers surface a clear error.

use std::io::{Read, Write};
use std::net::TcpListener;

use raptor_audio::player::AudioPlayer;
use raptor_core::models::PlaybackSource;

/// Minimal WAV (PCM 16-bit mono) builder.
fn wav_bytes(secs: u32) -> Vec<u8> {
    let sample_rate: u32 = 8000;
    let channels: u16 = 1;
    let bits: u16 = 16;
    let bytes_per_sec = sample_rate * channels as u32 * (bits as u32 / 8);
    let data_len = bytes_per_sec * secs as u32;
    let mut v = Vec::new();
    v.extend_from_slice(b"RIFF");
    v.extend_from_slice(&(36 + data_len).to_le_bytes());
    v.extend_from_slice(b"WAVE");
    v.extend_from_slice(b"fmt ");
    v.extend_from_slice(&16u32.to_le_bytes());
    v.extend_from_slice(&1u16.to_le_bytes());
    v.extend_from_slice(&channels.to_le_bytes());
    v.extend_from_slice(&sample_rate.to_le_bytes());
    v.extend_from_slice(&bytes_per_sec.to_le_bytes());
    v.extend_from_slice(&(channels * bits).to_le_bytes());
    v.extend_from_slice(&bits.to_le_bytes());
    v.extend_from_slice(b"data");
    v.extend_from_slice(&data_len.to_le_bytes());
    for _ in 0..(sample_rate * secs as u32) {
        v.extend_from_slice(&0i16.to_le_bytes());
    }
    v
}

/// Start a one-shot HTTP server that responds to a single GET with `body`.
/// Returns the URL and a handle to shut it down.
fn serve_once(body: Vec<u8>) -> (String, std::thread::JoinHandle<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let h = std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        // Read the request until the header terminator.
        let mut buf = [0u8; 1024];
        let _ = stream.read(&mut buf);
        let resp = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: audio/wav\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            body.len()
        )
        .into_bytes();
        stream.write_all(&resp).unwrap();
        stream.write_all(&body).unwrap();
        let _ = stream.flush();
    });
    (format!("http://{addr}/track.wav"), h)
}

#[test]
fn remote_url_downloads_to_playable_temp_file() {
    let body = wav_bytes(1);
    let (url, _server) = serve_once(body.clone());
    let src = PlaybackSource::RemoteStream {
        provider_id: "url".into(),
        provider_track_id: url,
    };
    let path = AudioPlayer::resolve_playable_path(&src).expect("should download remote url");
    let bytes = std::fs::read(&path).unwrap();
    assert_eq!(bytes, body, "downloaded bytes should match the served WAV");
    assert!(path.extension().is_some());
    let _ = std::fs::remove_file(&path);
}

#[test]
fn unconfigured_provider_is_rejected() {
    let src = PlaybackSource::RemoteStream {
        provider_id: "spotify".into(),
        provider_track_id: "track".into(),
    };
    let err = AudioPlayer::resolve_playable_path(&src).unwrap_err();
    assert!(err.contains("not configured"), "unexpected error: {err}");
}

#[test]
fn unknown_source_is_rejected() {
    let src = PlaybackSource::Unknown { raw_type: "weird".into() };
    assert!(AudioPlayer::resolve_playable_path(&src).is_err());
}
