#!/bin/bash
set -u

# =============================================================================
# Raptor OS: one-time per-user autostart cleanup.
#
# New users do not get Bazzite's Steam or Bazzite Portal autostart entries:
# the image removes them from /etc/skel. Existing users created on an older
# image still have copies in ~/.config/autostart. This runs once per user at
# login and deletes only the stock entries (matched by their Exec line), so
# custom user entries are left alone.
# =============================================================================

if [ -z "${HOME:-}" ]; then
    exit 0
fi

STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/raptor"
STATE="$STATE_DIR/idle-cleanup.v1"

remove_stock_autostart() {
    local name="$1"
    local pattern="$2"
    local file="$HOME/.config/autostart/$name"

    [ -f "$file" ] || return 0
    if grep -Fq -- "$pattern" "$file" 2>/dev/null; then
        rm -f -- "$file"
    fi
}

if [ ! -e "$STATE" ]; then
    # Bazzite starts Steam hidden at every login. Raptor starts Steam only when
    # the user opens it.
    remove_stock_autostart steam.desktop 'Exec=/usr/bin/bazzite-steam -silent %U'
    # Bazzite Portal (yafti) is Bazzite's own first-run app picker; Raptor has
    # its own first-boot chooser.
    remove_stock_autostart bazzite-portal.desktop 'Exec=yafti_gtk.py /usr/share/yafti/yafti.yml'

    mkdir -p -- "$STATE_DIR" 2>/dev/null || true
    : > "$STATE" 2>/dev/null || true
fi
exit 0
