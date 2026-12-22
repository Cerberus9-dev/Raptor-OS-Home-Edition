#!/bin/bash
# Ensure Flatpak apps can reach the display sockets system-wide.
#
# Prism Launcher (and other sandboxed Flatpak games/launchers) crash or fail
# to open a window when their Flatpak sandbox lacks Wayland and X11 access.
# This grants BOTH the Wayland and X11 sockets at the SYSTEM level (all users,
# including accounts created later) via Flatpak's system override directory
# /var/lib/flatpak/overrides/:
#
#   wayland - native Wayland (Wayland-native apps such as Prism Launcher use it)
#   x11     - X11 (XWayland) for X11-only apps and as a fallback on Wayland
#
# Granting both (rather than fallback-x11) is deliberate: fallback-x11 does NOT
# expose the X11 socket when Wayland is usable, so an app forced to xcb (or any
# X11-only app) had no X11 socket on a Wayland session and died immediately.
# With wayland;x11 every app can use its native path and XWayland is always
# available. Prism is NOT forced to xcb so it uses Wayland natively. No other
# permissions (no filesystem/device/etc.) are added and Wayland/X11 are not
# disabled. The override is idempotent: it merges the sockets key into any
# existing global override (preserving all other keys and sections) and writes
# the Prism-specific file only when content changes, always with a trailing
# newline.
#
# Runs as root from a oneshot systemd unit on boot/first-boot. This is
# provisioning, not a per-launch workaround: the result lives in Flatpak's
# persistent system-override directory and applies to every user and launch.

set -euo pipefail

OVERRIDES_DIR="${FLATPAK_OVERRIDES_DIR:-/var/lib/flatpak/overrides}"
LOG_TAG="raptor-flatpak-display"
SOCKETS='sockets=wayland;x11'
PRISM_APP='org.prismlauncher.PrismLauncher'
PRISM_SOCKETS='sockets=wayland;x11'

log() { logger -t "$LOG_TAG" "$*" 2>/dev/null || echo "$LOG_TAG: $*" >&2; }

# Merge the sockets key into an override file's [Context] section, preserving
# all other keys/sections. Prints the resulting content to stdout. If the file
# does not exist, prints a minimal [Context] with the sockets.
merge_override() {
  local file="$1"
  if [[ ! -f "$file" ]]; then
    printf '[Context]\n%s\n' "$SOCKETS"
    return 0
  fi
  python3 - "$file" "$SOCKETS" <<'PY'
import sys
path, desired = sys.argv[1], sys.argv[2]
try:
    with open(path, encoding='utf-8') as f:
        lines = f.read().splitlines()
except OSError:
    print(f"[Context]\n{desired}")
    sys.exit(0)
out = []
in_ctx = False
ctx_seen = False
sockets_done = False
for line in lines:
    s = line.strip()
    if s.startswith('[') and s.endswith(']'):
        in_ctx = s.lower() == '[context]'
        if in_ctx:
            ctx_seen = True
        out.append(line)
        continue
    if in_ctx and s.lower().startswith('sockets') and '=' in s:
        out.append(desired)
        sockets_done = True
        continue
    out.append(line)
if not sockets_done:
    if ctx_seen:
        res = []
        inserted = False
        for line in out:
            res.append(line)
            if line.strip().lower() == '[context]' and not inserted:
                res.append(desired)
                inserted = True
        out = res
    else:
        out.append('')
        out.append('[Context]')
        out.append(desired)
sys.stdout.write('\n'.join(out) + '\n')
PY
}

write_if_changed() {
  local file="$1" content="$2"
  if [[ -f "$file" ]] && [[ "$(cat "$file")" == "$content" ]]; then
    log "unchanged: $file"
    return 0
  fi
  local tmp
  tmp="$(mktemp "$OVERRIDES_DIR/.override.XXXXXX")"
  # Ensure a trailing newline: merge_override strips it via command substitution
  # and some Flatpak versions/parsers are picky about a final line without LF.
  printf '%s\n' "${content%$'\n'}" > "$tmp"
  chmod 0644 "$tmp"
  mv -f -- "$tmp" "$file"
  log "updated: $file"
}

mkdir -p "$OVERRIDES_DIR"
chmod 0755 "$OVERRIDES_DIR"

# 1) System-wide global override: grant the X11 socket to every Flatpak app.
#    XWayland serves these apps on Wayland sessions too, so sandboxed games
#    and launchers open via XWayland on both X11-only and Wayland sessions.
write_if_changed "$OVERRIDES_DIR/global" "$(merge_override "$OVERRIDES_DIR/global")"

# 2) Prism Launcher: grant wayland + x11 and let Qt auto-select the platform
#    plugin. Do NOT force QT_QPA_PLATFORM=xcb: on a Wayland session forcing xcb
#    makes Prism launch via XWayland and it fails to open, while Nook (Electron,
#    not forced) works. With both sockets granted Wayland-native apps use Wayland
#    and X11 apps fall back to XWayland. No environment override is written.
prism_content="$(merge_override "$OVERRIDES_DIR/$PRISM_APP" "$PRISM_SOCKETS")"
write_if_changed "$OVERRIDES_DIR/$PRISM_APP" "$prism_content"

log "display socket policy ensured (wayland + x11 system-wide; Prism uses native Wayland)"

# Best-effort: ask Flatpak's system helper to re-read the overrides now so a
# running flatpakd picks up the sockets policy without waiting for the next
# app launch. try-restart only acts on units that are already running, and
# missing units are ignored. Overrides are also re-read from disk per app
# launch, so this is a reload hint, not a hard dependency.
systemctl try-restart flatpak-system-helper.service flatpak-system-setup.service 2>/dev/null || true
