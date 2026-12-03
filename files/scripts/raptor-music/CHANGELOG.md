# Raptor Music changelog

## Unreleased

Songs play again, the search box is back on screen, and the profile import
screen now signs into your real services.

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
browser any more, and a result with no in-app audio says so instead.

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

No ads, no tracking, nothing about what you listen to leaves your machine.
Searches go to the providers you asked about, and that's it.
