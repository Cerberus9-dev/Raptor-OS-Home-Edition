#!/bin/bash
# Ensure Flatpak apps can reach the display sockets system-wide.
#
# Prism Launcher (and other sandboxed Flatpak games/launchers) crash or fail
# to open a window when their Flatpak sandbox lacks Wayland and X11 access.
# This grants the X11 socket at the SYSTEM level (all users, including
# accounts created later) via Flatpak's system override directory
# /var/lib/flatpak/overrides/:
#
#   x11 - X11 (XWayland) access for sandboxed apps. XWayland runs on Bazzite's
#         Wayland sessions too, so apps open via XWayland on both X11-only and
#         Wayland sessions. The Wayland socket is deliberately NOT granted: Qt
#         apps (Prism is Qt) probe Wayland first and can crash before opening
#         on an X11-only session. Prism is forced to the xcb (X11) plugin below.
#
# Runs as root from a oneshot systemd unit on boot/first-boot. This is
# provisioning, not a per-launch workaround: the result lives in Flatpak's
# persistent system-override directory and applies to every user and launch.

set -euo pipefail

OVERRIDES_DIR="${FLATPAK_OVERRIDES_DIR:-/var/lib/flatpak/overrides}"
LOG_TAG="raptor-flatpak-display"
SOCKETS='sockets=x11'
PRISM_APP='org.prismlauncher.PrismLauncher'
PRISM_SOCKETS='sockets=x11'
PRISM_ENV='[Environment]\nQT_QPA_PLATFORM=xcb'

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

# 2) Prism Launcher: grant the x11 socket and force the xcb Qt platform plugin
#    so it never probes Wayland first (which crashes on X11 sessions).
prism_content="$(merge_override "$OVERRIDES_DIR/$PRISM_APP" "$PRISM_SOCKETS")"
# Ensure an [Environment] section with QT_QPA_PLATFORM=xcb exists.
if ! printf '%s' "$prism_content" | grep -q '^\[Environment\]'; then
    prism_content=$(printf '%s\n\n[Environment]\nQT_QPA_PLATFORM=xcb' "$prism_content")
fi
write_if_changed "$OVERRIDES_DIR/$PRISM_APP" "$prism_content"

log "display socket policy ensured (x11 system-wide for XWayland; Prism forced to xcb)"

# Best-effort: ask Flatpak's system helper to re-read the overrides now so a
# running flatpakd picks up the sockets policy without waiting for the next
# app launch. try-restart only acts on units that are already running, and
# missing units are ignored. Overrides are also re-read from disk per app
# launch, so this is a reload hint, not a hard dependency.
systemctl try-restart flatpak-system-helper.service flatpak-system-setup.service 2>/dev/null || true
