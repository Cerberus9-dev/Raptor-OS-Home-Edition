#!/bin/bash
# Pre-install optional-app selection for Raptor OS (runs in the installer live
# environment, right after GRUB / before the installation finishes, so chosen
# apps are applied before the user first boots instead of being layered on
# afterwards by the first-boot picker).
#
# Usage:
#   raptor-preinstall-apps.sh select [MANIFEST]   # show the picker, write a manifest
#   raptor-preinstall-apps.sh apply  MANIFEST      # install what a manifest lists
#   raptor-preinstall-apps.sh list                 # print the catalogue
#
# The catalogue is the shared raptor-app-catalog.sh (same list as the
# first-boot picker), so the two can't drift. IDs are Flathub app IDs or
# "rpm:<pkg...>" for rpm-ostree layering. Selection is non-fatal: if the
# terminal UI is unavailable it falls back to a numbered menu.
set -euo pipefail

CATALOG="${RAPTOR_APP_CATALOG:-/usr/share/raptor/raptor-app-catalog.sh}"
LOG_TAG="raptor-preinstall-apps"
log() { logger -t "$LOG_TAG" -- "$*" 2>/dev/null || echo "$LOG_TAG: $*" >&2; }

load_catalog() {
    # shellcheck disable=SC1090
    source "$CATALOG"
}

# Print "N<TAB>Category | Name" lines for a numbered menu, and keep the raw
# entries in APP_CATALOGUE for the apply step.
numbered_menu() {
    local i=0 entry cat name id desc
    for entry in "${APP_CATALOGUE[@]}"; do
        i=$((i+1))
        IFS='|' read -r cat name id desc <<< "$entry"
        printf '%d\t%s | %s\n' "$i" "$cat" "$name"
    done
}

select_menu() {
    local out
    out="$(mktemp)"
    trap 'rm -f "$out"' RETURN
    if command -v whiptail >/dev/null 2>&1; then
        local args=() i=0 entry cat name id desc
        for entry in "${APP_CATALOGUE[@]}"; do
            i=$((i+1))
            IFS='|' read -r cat name id desc <<< "$entry"
            args+=( "$i" "$cat | $name" ON )
        done
        whiptail --title "Raptor OS, pre-install apps" \
            --checklist "Select apps to install before first boot (Space=toggle, OK=confirm):" 24 78 8 \
            "${args[@]}" --output-file "$out" 3>&1 1>/dev/null 2>&3 || true
        cat "$out"
    elif command -v dialog >/dev/null 2>&1; then
        local args=() i=0 entry cat name id desc
        for entry in "${APP_CATALOGUE[@]}"; do
            i=$((i+1))
            IFS='|' read -r cat name id desc <<< "$entry"
            args+=( "$i" "$cat | $name" on )
        done
        dialog --clear --title "Raptor OS, pre-install apps" \
            --checklist "Select apps to install before first boot:" 24 78 8 \
            "${args[@]}" 2>"$out" || true
        cat "$out"
    else
        # No terminal UI: numbered prompt, one number per line, blank to finish.
        echo "Available apps (enter numbers to install, blank to finish):" >&2
        numbered_menu >&2
        local line
        while true; do
            read -r -p "Number (blank to done): " line || break
            [[ -z "$line" ]] && break
            printf '%s\n' "$line"
        done
    fi
}

# Parse a whiptail/dialog checklist result ("tag\ttag...") or plain numbers
# into the selected APP_CATALOGUE entries' IDs.

# Convert a catalogue entry into the install command/ID. Echoes a shell-safe
# line: "flatpak <id>" or "rpm <pkg...>".
entry_to_install_line() {
    local entry="$1" id
    IFS='|' read -r _ _ id _ <<< "$entry"
    # Trim surrounding whitespace but KEEP internal spaces: an rpm id may be
    # "rpm:pkg1 pkg2 ..." (multiple packages to layer), and flattening them
    # would silently merge them into one invalid package name.
    id="${id#"${id%%[![:space:]]*}"}"
    id="${id%"${id##*[![:space:]]}"}"
    if [[ "$id" == rpm:* ]]; then
        printf 'rpm %s\n' "${id#rpm:}"
    else
        printf 'flatpak %s\n' "$id"
    fi
}

# Turn a selection (indices or whiptail tags, whitespace/newline separated)
# into a manifest file of install lines ("flatpak <id>" / "rpm <pkgs>").
build_manifest() {
    local selection="$1" out="$2" entry tok n
    : > "$out"
    for tok in $selection; do
        if [[ "$tok" =~ ^[0-9]+$ ]]; then
            n=$((tok))
            if (( n >= 1 && n <= ${#APP_CATALOGUE[@]} )); then
                entry="${APP_CATALOGUE[$((n-1))]}"
                entry_to_install_line "$entry" >> "$out"
            fi
        fi
    done
    # Deduplicate while preserving order.
    if [[ -s "$out" ]]; then
        awk '!seen[$0]++' "$out" > "${out}.u" && mv "${out}.u" "$out"
    fi
}

cmd_select() {
    local manifest="${1:-/run/install/raptor-preinstall-apps.list}"
    load_catalog
    local sel
    sel="$(select_menu)" || { log "selection cancelled"; return 1; }
    [[ -z "$sel" ]] && { log "no selection"; return 0; }
    local tmp
    tmp="$(mktemp)"
    build_manifest "$sel" "$tmp"
    if [[ ! -s "$tmp" ]]; then
        log "no selection parsed"
        rm -f "$tmp"
        return 0
    fi
    mkdir -p "$(dirname "$manifest")"
    cp "$tmp" "$manifest"
    log "wrote manifest with $(wc -l < "$manifest") app(s) to $manifest"
    rm -f "$tmp"
}

cmd_apply() {
    local manifest="${1:-/run/install/raptor-preinstall-apps.list}"
    [[ -f "$manifest" ]] || { log "no manifest: $manifest"; return 1; }
    local line kind pkg rc=0
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        read -r kind pkg _ <<< "$line"
        case "$kind" in
            flatpak)
                if flatpak remote-info flathub "$pkg" >/dev/null 2>&1 \
                   && flatpak install --user -y --noninteractive flathub "$pkg"; then
                    log "installed flatpak: $pkg"
                else
                    log "FAILED flatpak: $pkg"; rc=1
                fi
                ;;
            rpm)
                # rpm-ostree layering; needs a reboot to take effect.
                if rpm-ostree install --idempotent --allow-inactive $pkg; then
                    log "staged rpm: $pkg (reboot required)"
                else
                    log "FAILED rpm: $pkg"; rc=1
                fi
                ;;
        esac
    done < "$manifest"
    return $rc
}

cmd_list() { load_catalog; printf '%s\n' "${APP_CATALOGUE[@]}"; }

# Only run the dispatch when executed directly (not when sourced for tests).
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    case "${1:-}" in
        select) shift; cmd_select "${1:-}" ;;
        apply)  shift; cmd_apply  "${1:-}" ;;
        list)   cmd_list ;;
        *) echo "Usage: $0 {select [MANIFEST]|apply MANIFEST|list}" >&2; exit 2 ;;
    esac
fi
