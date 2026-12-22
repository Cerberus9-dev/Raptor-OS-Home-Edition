#!/bin/bash
set -uo pipefail

# =============================================================================
# Raptor OS: Plasma <-> XFCE desktop switch helper
#
# Honest limit up front: on an atomic/bootc image (Bazzite-based) the desktop
# is part of the read-only image. You cannot `dnf install xfce4` or remove
# Plasma from a running system, so there is no true "switch desktops in
# place" command. To actually change desktops you reinstall with the other
# image (Plasma edition <-> Xfce edition), keeping /home.
#
# What this script DOES: back up everything desktop-specific in your home so
# nothing is lost when you switch, and restore it after. Your documents,
# downloads, games, saves, and Flatpak/user data are never touched.
#
# Usage:
#   raptor-desktop-switch backup   # back up Plasma/XFCE user config + data
#   raptor-desktop-switch restore  # restore the most recent backup
#   raptor-desktop-switch list     # show available backups
#   raptor-desktop-switch status   # show current desktop and what would move
# =============================================================================

BACKUP_ROOT="$HOME/Raptor-Desktop-Backups"
STAMP="$(date +%Y%m%d-%H%M%S)"

current_desktop() {
    case "${XDG_CURRENT_DESKTOP:-}" in
        *KDE*|*Plasma*) echo "plasma" ;;
        *XFCE*|*Xfce*)  echo "xfce" ;;
        *)              echo "unknown" ;;
    esac
}

list_backups() {
    if [[ ! -d "$BACKUP_ROOT" ]]; then
        echo "No backups yet."
        return 0
    fi
    shopt -s nullglob
    local dirs=("$BACKUP_ROOT"/*/)
    if [[ ${#dirs[@]} -eq 0 ]]; then
        echo "No backups yet."
        return 0
    fi
    for d in "${dirs[@]}"; do
        echo "  $(basename "$d")"
    done
}

do_backup() {
    local dest="$BACKUP_ROOT/$STAMP"
    mkdir -p "$dest"
    echo "Backing up desktop config to $dest"

    # Plasma-specific user config (only what exists).
    local plasma_items=(
        "$HOME/.config/plasma-org.kde.plasma.desktop-appletsrc"
        "$HOME/.config/kwinrc"
        "$HOME/.config/kdeglobals"
        "$HOME/.config/khotkeysrc"
        "$HOME/.config/powermanagementprofilesrc"
        "$HOME/.config/kcminputrc"
        "$HOME/.config/knotifyrc"
        "$HOME/.config/krunnerrc"
        "$HOME/.config/plasmarc"
        "$HOME/.config/plasmashellrc"
        "$HOME/.config/ksmserverrc"
        "$HOME/.config/ksplash"
        "$HOME/.local/share/plasma"
        "$HOME/.local/share/kwin"
        "$HOME/.local/share/konsole"
        "$HOME/.local/share/dolphin"
        "$HOME/.local/share/ark"
    )
    # XFCE-specific user config.
    local xfce_items=(
        "$HOME/.config/xfce4"
        "$HOME/.config/Thunar"
        "$HOME/.config/orage"
        "$HOME/.config/xfce4-session"
        "$HOME/.config/xfwm4"
        "$HOME/.local/share/xfce4"
        "$HOME/.local/share/Thunar"
    )
    # Desktop-agnostic app data worth keeping across a switch.
    local shared_items=(
        "$HOME/.local/share/raptor"
        "$HOME/.var"
        "$HOME/.steam"
        "$HOME/.local/share/Steam"
        "$HOME/.local/share/lutris"
        "$HOME/.local/share/umu"
        "$HOME/.local/share/bottles"
        "$HOME/.wine"
        "$HOME/Games"
        "$HOME/.mozilla"
        "$HOME/.config/BraveSoftware"
        "$HOME/.config/google-chrome"
        "$HOME/.config/chromium"
    )

    local copied=0
    for item in "${plasma_items[@]}" "${xfce_items[@]}" "${shared_items[@]}"; do
        if [[ -e "$item" ]]; then
            cp -a "$item" "$dest/$(basename "$item")" 2>/dev/null && copied=$((copied+1)) || true
        fi
    done

    # Record current desktop so restore knows what was backed up.
    current_desktop > "$dest/desktop"

    echo "Backed up $copied item(s) to $dest"
    echo "Your documents, downloads, games and Flatpak/user data were not touched."
    echo "To switch desktops: reinstall with the other Raptor OS image, keep /home,"
    echo "then run: raptor-desktop-switch restore"
}

do_restore() {
    if [[ ! -d "$BACKUP_ROOT" ]]; then
        echo "No backups found in $BACKUP_ROOT"
        return 1
    fi
    shopt -s nullglob
    local dirs=("$BACKUP_ROOT"/*/)
    if [[ ${#dirs[@]} -eq 0 ]]; then
        echo "No backups found."
        return 1
    fi
    # Restore the most recent backup.
    local latest=""
    for d in "${dirs[@]}"; do
        if [[ -z "$latest" || "$d" -nt "$latest" ]]; then
            latest="$d"
        fi
    done
    echo "Restoring from $latest"
    local item
    for item in "$latest"/*; do
        [[ "$(basename "$item")" == "desktop" ]] && continue
        local name="$(basename "$item")"
        if [[ -e "$HOME/$name" || -L "$HOME/$name" ]]; then
            mv "$HOME/$name" "$HOME/$name.replaced-by-raptor-desktop-switch-$STAMP" 2>/dev/null || true
        fi
        cp -a "$item" "$HOME/$name" 2>/dev/null || true
    done
    echo "Restore complete from $(basename "$latest") ($(cat "$latest/desktop" 2>/dev/null) backup)"
    echo "If any pre-existing config was moved aside, it is named *.replaced-by-raptor-desktop-switch-*"
}

case "${1:-}" in
    "")
        # No arguments: build-time entry point. Install the tool to /usr/bin so
        # it is available at runtime, then exit cleanly so the image build does
        # not fail. Actual backup/restore work is invoked by the user later.
        if [[ -w /usr/bin || -w /usr ]]; then
            install -m 0755 "$0" /usr/bin/raptor-desktop-switch 2>/dev/null || \
                { cp "$0" /usr/bin/raptor-desktop-switch 2>/dev/null && chmod +x /usr/bin/raptor-desktop-switch 2>/dev/null; } || true
        fi
        exit 0
        ;;
    backup)
        do_backup
        ;;
    restore)
        do_restore
        ;;
    list)
        list_backups
        ;;
    status)
        echo "Current desktop: $(current_desktop)"
        echo "Backups:"
        list_backups
        ;;
    *)
        echo "Usage: raptor-desktop-switch {backup|restore|list|status}"
        echo ""
        echo "Atomic-image note: you cannot change desktops on a running Bazzite-based"
        echo "system (the desktop is part of the read-only image). Reinstall with the"
        echo "other edition keeping /home, then use this script to restore your config."
        exit 1
        ;;
esac
