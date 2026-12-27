#!/bin/bash
set -uo pipefail

# =============================================================================
# Raptor OS: low-memory Plasma 6 session defaults
#
# Installs:
#   /usr/lib/raptor/raptor-plasma-lowmem.sh              runtime apply script
#   /usr/lib/systemd/user/raptor-plasma-lowmem.service   applies at Plasma login
#
# The staged system kwinrc and skel kwinrc from
# files/system_files/raptor-windows-kwinrc own the default effect switches, so
# this script must not overwrite the skel file. It only writes the current
# user's config once per user for existing profiles and reloads KWin.
# =============================================================================

mkdir -p /usr/lib/raptor /usr/lib/systemd/user

# ---- Runtime apply script (guarded to Plasma sessions) ----------------------
cat > /usr/lib/raptor/raptor-plasma-lowmem.sh <<'EOF'
#!/bin/bash
set -uo pipefail
# Apply once per user. A marker stops this service from resetting effects that
# the user re-enables later in System Settings on every login.
STATE="${XDG_STATE_HOME:-$HOME/.local/state}/raptor/plasma-lowmem.v1"
if [ -e "$STATE" ]; then
    exit 0
fi
# Only do anything inside a Plasma graphical session.
pgrep -x plasmashell >/dev/null 2>&1 || pgrep -x kwin_x11 >/dev/null 2>&1 || pgrep -x kwin_wayland >/dev/null 2>&1 || exit 0
if ! command -v kwriteconfig6 >/dev/null 2>&1; then
    exit 0
fi
kwriteconfig6 --file kwinrc --group Compositing --key OpenGLIsUnsafe false 2>/dev/null || true
# KWin 6 stores effect switches in [Plugins] as <effectId>Enabled=false.
# Blur is the only heavy KWin 6.8 effect that is on by default; the old
# per-effect groups were KDE 5 style and KWin ignored them.
kwriteconfig6 --file kwinrc --group Plugins --key blurEnabled false 2>/dev/null || true
kwriteconfig6 --file kdeglobals --group KDE --key AnimationDurationFactor 0.25 2>/dev/null || true
# Ask the running compositor to reload kwinrc now; otherwise the changes only
# apply after the next login.
if command -v qdbus6 >/dev/null 2>&1; then
    qdbus6 org.kde.KWin /KWin reconfigure >/dev/null 2>&1 || true
elif command -v qdbus >/dev/null 2>&1; then
    qdbus org.kde.KWin /KWin reconfigure >/dev/null 2>&1 || true
elif command -v gdbus >/dev/null 2>&1; then
    gdbus call --session --dest org.kde.KWin --object-path /KWin --method org.kde.KWin.reconfigure >/dev/null 2>&1 || true
elif command -v dbus-send >/dev/null 2>&1; then
    dbus-send --session --type=method_call --dest=org.kde.KWin /KWin org.kde.KWin.reconfigure >/dev/null 2>&1 || true
fi
mkdir -p "${STATE%/*}" 2>/dev/null || true
: > "$STATE" 2>/dev/null || true
EOF
chmod 0755 /usr/lib/raptor/raptor-plasma-lowmem.sh

# ---- User systemd service: apply at Plasma login ----------------------------
cat > /usr/lib/systemd/user/raptor-plasma-lowmem.service <<'EOF'
[Unit]
Description=Apply low-memory Plasma 6 defaults (blur off, animation)
Documentation=https://github.com/Cerberus9-dev/Raptor-OS-Home-Edition
After=graphical-session.target plasma-plasmashell.service plasma-kwin_wayland.service plasma-kwin_x11.service
Wants=graphical-session.target

[Service]
Type=oneshot
# graphical-session.target can be reached before plasmashell is running.
# Wait up to 20 seconds so the script does not exit early and leave an
# existing user's kwinrc untouched.
ExecStartPre=/bin/sh -c 'i=0; while [ "$i" -lt 20 ]; do pgrep -x plasmashell >/dev/null 2>&1 && exit 0; i=$((i + 1)); sleep 1; done; exit 0'
ExecStart=/bin/bash /usr/lib/raptor/raptor-plasma-lowmem.sh
RemainAfterExit=yes

[Install]
WantedBy=graphical-session.target
EOF
chmod 0644 /usr/lib/systemd/user/raptor-plasma-lowmem.service

echo "OK: low-memory Plasma defaults installed"
