# Raptor Music changelog

## Unreleased

I fixed playback, brought the search box back on screen, and made profile
imports sign into your real services.

I replaced the audio backend with four separate layers: providers for search
and metadata, sources for local files and online audio, a playback engine for
decoding, output, buffering and state, and a queue manager for ordering and
failed-track handling. The engine keeps a short bounded buffer in memory,
opens a fresh output stream for each play or seek, and reports Playing only
after real audio frames reach the output device. Loading always ends in
playback or a clear error, and an output-device failure is reported without
stopping the engine. YouTube tries direct range streaming first and falls back
to a complete yt-dlp download when the CDN rejects the URL; SoundCloud uses
yt-dlp for HLS tracks, while Audius and Bandcamp stream directly from their
public media hosts. Next, Previous, natural queue advance and playback-failure
recovery now use the queue manager, so a failed track is skipped instead of
freezing the queue. The desktop UI is unchanged.

Playback was still stuck because YouTube changed its media URLs: the address
yt-dlp extracts now returns 403 to every other program, and nearly every saved
song is matched to YouTube audio. The player no longer fetches that address —
yt-dlp downloads the audio itself — and the fallback download no longer writes
an empty file (yt-dlp skips a destination that already exists). The next queue
row is prefetched, so a song after the first one starts straight from disk. A
claimed session also fails into a visible message after a bounded wait even if
the audio engine never reports anything, so Loading can no longer be the last
thing on screen.

MusicBrainz, Apple Music, Jamendo and TIDAL were only hidden before; the code
that signed into or searched them is gone now, including the Apple Music
sign-in bridge and its separate token storage. Their source kinds stay in the
library model so old rows still load, and a play attempt still explains that
they cannot play. The player's four copies of the stop, pause, resume, seek
and play handling are one function now, so a command behaves the same while
decoding, while filling the buffer and after the last packet.

Search covers Spotify, YouTube, SoundCloud, Bandcamp and Audius in one go,
and mixes the results instead of letting one provider fill the whole list. A
small artist from Bandcamp or SoundCloud shows up next to a big name from
Spotify, and the same song on two services collapses into one row. Spotify
metadata comes from the same anonymous session the official web player uses
while logged out, and its audio comes from YouTube through yt-dlp. YouTube
search and playback run through yt-dlp as well. SoundCloud uses its public
search and plays through yt-dlp, and Audius and Bandcamp work as before.
Nothing needs an API key for search, and MusicBrainz, Apple Music and
Jamendo are no longer offered as playable catalogues — MusicBrainz was
metadata-only and always sent you to its website, and the other two needed
developer credentials the app cannot ship. Nothing hands playback off to a
browser or another player. The last code paths that could — the old YouTube
and Discord service links, Apple Music's web link and the browser OAuth
fallback — are no longer exposed in the app. Spotify and YouTube Music sign
in inside Raptor Music;
YouTube, Spotify, SoundCloud and Audius audio decodes in the local player;
Bandcamp now plays through the local player from its public track page, so
no second player window opens for any provider. A result with no in-app
audio says so instead.

Connecting Spotify no longer asks for a developer app or opens a loopback
redirect. It opens Spotify's real sign-in inside Raptor Music and imports
your library, playlists, saved tracks and followed artists. YouTube Music
has the same in-app sign-in now: it saves the site's own session for search
and playback, so subscriptions and age-restricted items work. Neither one
needs a Google or Spotify developer client. TIDAL and Apple Music no longer
appear as connection options, because there is no public client to borrow
and a developer token is not something you should have to supply. The old
Open Audius and Open Jamendo buttons, and the Music Providers settings tab,
are gone as well.

The YouTube import is connected now. Connecting YouTube imports your YouTube
playlists as an Imported profile and creates real playlists whose videos play
through yt-dlp. It opens your normal browser for the Google sign-in, because
Google refuses its login page inside an embedded window, and receives the
callback on a loopback port. It needs a Google OAuth desktop client in
RAPTOR_GOOGLE_CLIENT_ID and, for installed-app clients, a client secret in
RAPTOR_GOOGLE_CLIENT_SECRET. Before this, the import had no way to start and
materialized no tracks even when called directly; both are fixed, and the
saved grant is refreshed on startup and can be disconnected again.

When a search comes back empty, the status line says why: which provider
failed, and which one simply has no match.

Signing in to Spotify or YouTube Music now puts the imported playlists and
saved tracks into Your playlists as real, playable playlists. Spotify tracks
keep their provider IDs and play through the same YouTube audio match as a
search result; YouTube Music tracks play through yt-dlp with the signed-in
session. Reconnecting does not duplicate playlists, and the Imported Profiles
screen has an Add playlists to library button for profiles imported before
this change. The summary also says how many playlists and tracks were added.
Song menus are a centered popup with Play now, Play next, Add to queue,
Start song radio, Find artist, Find album, Save to library and, in the
queue, Remove from queue. The home screen has Recently played, Recommended
for you and Recently played playlists shelves, and the player shows cover art
for the current track. Settings has a Live preview and Reset defaults for
Discord Rich Presence, and rarely used buttons are quieter, with primary
actions highlighted.

Playback is one tap and keeps going. Search results play when you tap the
row, albums and playlists have a Play button that replaces the queue with the
whole collection, and podcasts now have their own search section. Podcast
shows come from the public iTunes directory, their episodes come from the
show's own RSS feed, and the local player plays the episode audio in order.
When a music queue reaches the end, Raptor Music fills it with a radio mix
based on the last song instead of stopping, and it repeats only after the
catalogue is exhausted. A first song or podcast episode now starts from a
range stream instead of waiting for the whole file; if the host cannot provide
a trustworthy stream, playback falls back to buffering the complete file. The
next queue track downloads while the current one plays, and finished downloads
stay in a small local cache, so skips and queue transitions start from disk
instead of waiting on the network. Podcast episodes skip the look-ahead
download because they are usually much larger than a song. Nothing here opens
a browser, a podcast app or a second player window. Local files and completed
downloads now seek to the requested position instead of restarting at the
beginning. The stream, podcast feed and enclosure paths share one public-HTTPS
guard that checks every redirect, podcast HLS enclosures are refused
instead of being passed to the external downloader, and old playlist rows
from removed catalogues are skipped when a collection replaces the queue.

No ads, no tracking. Searches go to the providers you asked about; Raptor
does not send listening history anywhere else.
Searches go to the providers you asked about, and that's it.
