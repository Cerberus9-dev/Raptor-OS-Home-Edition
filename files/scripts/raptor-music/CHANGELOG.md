# Raptor Music changelog

## Unreleased

Search finally covers the whole catalogue, and connecting a Spotify account
just works now.

Discover searches Spotify, YouTube, SoundCloud, Bandcamp, Audius and Jamendo
in one go, and the results are mixed together instead of one provider filling
the whole list. A small artist from Bandcamp or SoundCloud shows up next to
a big name from Spotify, and a mid-tier act like femtanyl — big online
following, not top 40 — turns up from the places it actually lives. When
the same song appears on more than one service it collapses into a single
row, and the copy that plays best is the one you get.

Nothing needs a key any more for search. Spotify metadata comes from the
same anonymous session the official web player uses when you're logged out,
and the audio for those tracks comes from YouTube, the way Spotube does it.
YouTube search and playback run through yt-dlp, which ships with the image
now. SoundCloud uses its own public search, and its audio comes through
yt-dlp too. Audius and Bandcamp work the way they did before. Jamendo still
needs its free client ID if you want it included.

When a search comes back empty, the status line now says why instead of
just saying nothing matched — which providers failed, and which ones simply
aren't set up.

Connecting Spotify no longer asks for a developer app. It signs in with your
normal Spotify account, the same way the official web player does, and keeps
your tokens in the OS credential store. Your library, playlists, saved
tracks and followed artists import from there. TIDAL finally has a connect
button in Settings too, though it still needs a TIDAL developer client ID
first — there's no public client to borrow for TIDAL the way there is for
Spotify. YouTube account connect is unchanged and still needs a Google
client ID for the same reason.

No ads, no tracking, nothing about what you listen to leaves your machine.
Searches go to the providers you asked about, and that's it.
