#!/bin/bash
set -euo pipefail

# =============================================================================
# Raptor OS (Xfce), Xfce session setup
#
# Makes Xfce the only login option and the session the display manager
# offers. The base image's display manager (Plasma Login Manager, plasmalogin)
# stays; with the Plasma session files gone there is only one session for it
# to offer, so Xfce is the default by construction with no config key to guess
# at.
#
# This runs AFTER the Xfce packages are installed, so the Xfce session file
# is in place before anything here runs. Everything is tolerant (`rm -f`,
# `mkdir -p`): the Plasma session files should already be gone with the
# plasma-workspace package, and this is the backstop if one lingers.
# =============================================================================

# Plasma session files. If plasma-workspace was removed cleanly these are
# already gone; if one survived (a renamed package, a leftover file), take
# it out so Plasma never shows up as a login option.
rm -f /usr/share/xsessions/plasma.desktop
rm -f /usr/share/xsessions/plasmawayland.desktop
rm -f /usr/share/wayland-sessions/plasma.desktop
rm -f /usr/share/wayland-sessions/plasmawayland.desktop

# The Xfce session file must exist, or the display manager has nothing to
# offer at all.
# Fail loudly here rather than shipping an image with no login session.
if ! ls /usr/share/xsessions/xfce.desktop >/dev/null 2>&1; then
    echo "ERROR: /usr/share/xsessions/xfce.desktop is missing, Xfce did not install a session file." >&2
    ls /usr/share/xsessions/ >&2 || true
    exit 1
fi

echo "OK: Xfce is the only login session (plasma session files removed)"
