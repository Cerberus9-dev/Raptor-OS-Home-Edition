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
- **Spotify** — full OAuth PKCE login ("Log in to Spotify" in the app; browser
  + loopback redirect). Creates/refreshes a session in `~/.config/raptor-music/`.
  With a session, Spotify search uses the Web API (unified tracks/albums/artists/
  playlists) and tracks are resolved to a local stream for playback. Because
  Spotify audio is DRM-protected, Spotify-only tracks that can't be resolved to a
  local stream are skipped (not stored broken); YouTube/YT Music playback works
  directly via yt-dlp. Needs `SPOTIFY_CLIENT_ID` (and `SPOTIFY_CLIENT_SECRET`
  only if you later use the client-credentials path).
- **Discord presence** — optional. Set `RAPTOR_DISCORD_APP_ID` to your Discord
  application ID. Presence works over the local Discord IPC socket when Discord
  is running.

## Using the app

1. **Scan folder** to import local files into the library.
2. Pick a scope (**Local / Spotify / YT Music**) and search. Remote results
   resolve to playable streams and are stored in the library (globe-marked), so
   they persist and can be queued/played like local tracks. **Play all** queues
   and starts the current results.
3. Now-playing bar: play/pause, next/previous, seek, volume; equalizer presets
   (Spotify/Flat/Vinyl/Rock) apply real DSP. **Log in to Spotify** for account
   access; **Discord presence** sets your activity.
4. Queue shows upcoming tracks; play/pause/seek/volume behave like a typical
   music client.

## Notes

- Seek restarts the session and discards the head up to the target
  (seek-by-discard), so there is a short delay proportional to the seek point.
- Spotify audio is DRM-protected and cannot be streamed by a third-party desktop
  client without Spotify's own SDK/contract; the app therefore integrates Spotify
  fully via the Web API (login, search, browse, queue) and plays what it can
  resolve to a local stream, skipping DRM-only tracks cleanly.