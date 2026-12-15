# Raptor Music

A native Rust/Slint music player for Raptor OS (Bazzite): local library plus
Spotify and YouTube/YT Music catalogs, with EQ, volume, seek, queue and Discord
presence.

## Crates

- `raptor-core` — models, queue, provider abstraction, real Spotify/YouTube
  connectors, Discord Rich Presence, audio tuning.
- `raptor-audio` — cpal playback with EQ, loudness normalisation, resampling,
  channel conversion, volume and seek.
- `raptor-library` — SQLite library (local + remote tracks) and a persistent queue.
- `raptor-desktop` — Slint UI.

## Build & test

```
cargo build --workspace
cargo test --workspace
```

The desktop binary is `raptor-desktop` (installed as `/usr/bin/raptor-music`
by `install.sh` from a staging payload).

## Connecting catalogs

- **YouTube / YT Music** — needs [`yt-dlp`](https://github.com/yt-dlp/yt-dlp) on
  `PATH`. Search and playback extract a direct stream URL with it. No account
  required.
- **Spotify** — set two environment variables before launching:
  - `SPOTIFY_CLIENT_ID`
  - `SPOTIFY_CLIENT_SECRET`

  Create a free app in the [Spotify Developer Dashboard](https://developer.spotify.com/dashboard)
  and use the Client Credentials flow (no user login needed for search/metadata).
  Playback resolves a direct stream via yt-dlp extraction of the track page; if
  extraction is blocked, the track is skipped rather than stored broken.
- **Discord presence** — optional. Set `RAPTOR_DISCORD_APP_ID` to your Discord
  application ID. Presence works over the local Discord IPC socket when Discord
  is running.

## Using the app

1. **Scan folder** to import local files into the library.
2. Pick a search scope in the sidebar (**Local only**, **Spotify search**,
   **YT Music search**) and hit Search. Remote results resolve to playable
   streams and are stored in the library (marked with a globe), so they persist
   and can be queued/played like local tracks.
3. Use the now-playing bar for play/pause, next/previous, seek and volume; the
   equalizer presets (Spotify/Flat/Vinyl/Rock) apply real DSP.
4. **Discord** sets presence; Spotify/YT buttons report connector status.

## Notes

- Seek restarts the session and discards the head up to the target
  (seek-by-discard), so there is a short delay proportional to the seek point.
- Remote tracks are stored once resolved; if extraction fails at search time the
  track is not saved (avoids broken entries).