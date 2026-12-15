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

## Playback model (Spotify-like, via YouTube)

- **Catalog** comes from Spotify (Web API: search, albums, artists, playlists,
  and your library when logged in) and YouTube/YT Music.
- **Playback is wrapped through YouTube**: a Spotify track is matched on YouTube
  ("Title Artist") and the first available result's direct stream is played
  locally. This is fast, ad-free (no YouTube ads in the app), bypasses Spotify's
  DRM streaming limitation, and also covers artists/tracks that exist **only on
  YouTube**. Unavailable top hits are skipped and the next result is used.
- Spotify login (PKCE, browser + loopback) is optional but unlocks your personal
  playlist/library catalog; YouTube needs `yt-dlp` on `PATH`.

## Notes