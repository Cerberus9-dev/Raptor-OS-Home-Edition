#!/bin/bash
set -euo pipefail

# Ensure a yt-dlp new enough for YouTube's current player (2026-11-23+). The
# distro package can lag; Raptor Music resolves yt-dlp preferring
# /usr/local/bin/yt-dlp over /usr/bin, so upgrade it there during the image
# build. Install yt-dlp-ejs in the same environment too: without the local
# solver yt-dlp must download it from GitHub on every extraction, and when
# that fetch fails YouTube has no playable formats. Fatal on purpose: a
# silent old yt-dlp would leave YouTube playback broken while the build still
# passed.
python3 -m pip install --upgrade --break-system-packages "yt-dlp[default]" yt-dlp-ejs

# Raptor Music's native player opens ALSA through CPAL. On a PipeWire desktop
# the ALSA "default" PCM only reaches the running sound server when the
# pipewire-alsa bridge is installed; without it CPAL tries raw hardware that
# PipeWire already holds and every play attempt fails. The bridge ships in the
# recipe; report a missing one here so a broken image is obvious in the build
# log instead of appearing as silent failures in the app.
if [[ ! -e /etc/alsa/conf.d/99-pipewire-default.conf \
   && ! -e /usr/share/alsa/alsa.conf.d/99-pipewire-default.conf \
   && ! -e /usr/share/alsa/alsa.conf.d/50-pipewire.conf \
   && ! -e /etc/alsa/conf.d/99-pulseaudio-default.conf ]]; then
    echo "RAPTOR_MUSIC_WARN: no PipeWire/PulseAudio ALSA bridge config found; install pipewire-alsa or Raptor Music cannot open an audio output device." >&2
fi

# yt-dlp searches YouTube with Node.js and remuxes audio with ffmpeg. Both are
# recipe packages; warn loudly if either is missing from an image build.
for raptor_tool in yt-dlp node ffmpeg; do
    if ! command -v "$raptor_tool" >/dev/null 2>&1; then
        echo "RAPTOR_MUSIC_WARN: $raptor_tool is not on PATH; YouTube and SoundCloud playback may not work." >&2
    fi
done

# Raptor Music: install the desktop binary built and staged for every image build.
# The binary is built from ../../raptor-music and staged into files/staging/
# during every image build, then copied to
# /tmp/raptor-staging by the recipe's files module. Local builds without a binary are skipped
# with a warning instead of failing the whole image build.

STAGE_DIR="/tmp/raptor-staging"
SRC_BIN="${STAGE_DIR}/raptor-music"

# BlueBuild's files module exposes the source tree at /tmp/files during script
# modules. Fall back to that bind mount if its destination copy is unavailable.
if [[ ! -x "$SRC_BIN" && -x "/tmp/files/staging/raptor-music" ]]; then
    STAGE_DIR="/tmp/files/staging"
    SRC_BIN="${STAGE_DIR}/raptor-music"
fi

# The image build stages this executable. Local builds without a binary
# safely skip; no separate marker file is needed.
if [[ ! -x "$SRC_BIN" ]]; then
    echo "RAPTOR_MUSIC_SKIP: no Raptor Music payload in this image build."
    exit 0
fi
BIN_DEST="/usr/bin/raptor-music"

mkdir -p /usr/bin /usr/share/applications /usr/share/icons/hicolor/scalable/apps

install -m 0755 "$SRC_BIN" "$BIN_DEST"

# ── .desktop ──────────────────────────────────────────────────────────────────
cat << 'EOF' > /usr/share/applications/io.github.cerberus9dev.RaptorMusic.desktop
[Desktop Entry]
Version=1.0
Type=Application
Name=Raptor Music
GenericName=Music Player
Comment=Native music player for Raptor OS
Exec=/usr/bin/raptor-music
Icon=raptor-music
Terminal=false
Categories=X-RaptorOS;AudioVideo;Audio;Player;Music;
Keywords=music;audio;player;library;raptor;
StartupNotify=true
StartupWMClass=io.github.cerberus9dev.RaptorMusic
X-KDE-SubstituteUID=false
EOF

# ── Icon ──────────────────────────────────────────────────────────────────────
cat << 'SVGEOF' > /usr/share/icons/hicolor/scalable/apps/raptor-music.svg
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
  <defs>
    <radialGradient id="bg" cx="50%" cy="50%" r="50%">
      <stop offset="0%" stop-color="#7c3aed"/>
      <stop offset="100%" stop-color="#4c1d95"/>
    </radialGradient>
  </defs>
  <circle cx="32" cy="32" r="30" fill="url(#bg)"/>
  <path d="M24 44V22l20-5v22" fill="none" stroke="#e9d5ff" stroke-width="3"
        stroke-linecap="round" stroke-linejoin="round"/>
  <circle cx="21" cy="44" r="5" fill="#e9d5ff"/>
  <circle cx="41" cy="39" r="5" fill="#e9d5ff"/>
</svg>
SVGEOF

gtk-update-icon-cache /usr/share/icons/hicolor 2>/dev/null || true

# ── Self-check ────────────────────────────────────────────────────────────────
RAPTOR_EXPECTED_PAYLOAD="
$BIN_DEST
/usr/share/applications/io.github.cerberus9dev.RaptorMusic.desktop
/usr/share/icons/hicolor/scalable/apps/raptor-music.svg
"
raptor_missing=""
for raptor_f in $RAPTOR_EXPECTED_PAYLOAD; do
    [ -s "$raptor_f" ] || raptor_missing="$raptor_missing $raptor_f"
done
if [ -n "$raptor_missing" ]; then
    echo "RAPTOR_MUSIC_PAYLOAD_MISSING:$raptor_missing" >&2
    exit 1
fi
echo "RAPTOR_MUSIC_READY payload=$(echo $RAPTOR_EXPECTED_PAYLOAD | wc -w | tr -d ' ') files verified"
echo "Raptor Music installed successfully."
