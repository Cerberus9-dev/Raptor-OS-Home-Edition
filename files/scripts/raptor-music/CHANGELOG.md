# Raptor Music — changelog

## Rewrite (files/scripts/raptor-music)
This directory is now the single, canonical Raptor Music source. It replaces the
previous tree under this path (the older app did not build or run). The workspace
here is a complete Slint + Rust music player:

- `raptor-core`: models, queue, provider abstraction, real Spotify/YouTube
  connectors (Client Credentials + Web API for Spotify; yt-dlp for YouTube/YT
  Music), Discord Rich Presence over the local IPC socket, and audio tuning.
- `raptor-audio`: cpal output with EQ, loudness normalisation, resampling,
  channel conversion, volume control, and seek (seek-by-discard).
- `raptor-library`: SQLite library with local/remote tracks and a persistent queue.
- `raptor-desktop`: Slint UI (sidebar, library with remote results, now-playing
  bar with seek/volume, EQ presets, connector buttons) wired to the crates.

Build/test (from this directory):

    cargo build --workspace
    cargo test --workspace

The desktop binary is installed by `install.sh` from a staging payload.