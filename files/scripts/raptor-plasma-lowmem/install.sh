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
# Apply once per detected tier and user. A marker stops this service from
# resetting effects that the user re-enables later in System Settings on every
# login, while still applying new lower-footprint values when the tier changes.
STATE="${XDG_STATE_HOME:-$HOME/.local/state}/raptor/plasma-lowmem.v3"
ram_tier="medium"
gpu_tier="low"
tier_file="${RAPTOR_TIER_FILE:-/run/raptor/resource-tier}"
if [ -r "$tier_file" ]; then
    value="$(awk -F= '$1=="ram_tier"{print $2; exit}' "$tier_file" 2>/dev/null || true)"
    [ -n "$value" ] && ram_tier="$value"
    value="$(awk -F= '$1=="gpu_tier"{print $2; exit}' "$tier_file" 2>/dev/null || true)"
    [ -n "$value" ] && gpu_tier="$value"
fi
signature="${ram_tier}:${gpu_tier}"
if [ -e "$STATE" ] && [ "$(cat "$STATE" 2>/dev/null || true)" = "$signature" ]; then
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
if [ "$ram_tier" != "high" ] || [ "$gpu_tier" = "low" ]; then
    # Extra compositor savings for 4/8 GB machines and integrated/old GPUs:
    # no background contrast pass, no sliding popup animations and a 30 FPS
    # compositor cap leave more GPU time and memory for apps and games.
    kwriteconfig6 --file kwinrc --group Plugins --key backgroundcontrastEnabled false 2>/dev/null || true
    kwriteconfig6 --file kwinrc --group Plugins --key slidingpopupsEnabled false 2>/dev/null || true
    # More animation effects off on medium/low-RAM and integrated GPUs: they
    # keep extra buffers and compositor passes alive during normal desktop
    # use. Windows still open, move, minimise and switch normally, just with
    # less GPU/CPU work and RAM held by KWin.
    for effect in magiclamp scale squash glide diminactive translucency fade; do
        kwriteconfig6 --file kwinrc --group Plugins --key "${effect}Enabled" false 2>/dev/null || true
    done
    kwriteconfig6 --file kwinrc --group Compositing --key MaxFPS 30 2>/dev/null || true
fi
if [ "$ram_tier" = "low" ]; then
    kwriteconfig6 --file kdeglobals --group KDE --key AnimationDurationFactor 0 2>/dev/null || true
    # Low-RAM systems keep the lightweight X11 session tidy: no automatic
    # toolkit/Qt6 window effect pass on the desktop shell itself.
    kwriteconfig6 --file kdeglobals --group KDE --key MenuBarIndependent false 2>/dev/null || true
elif [ "$ram_tier" = "medium" ] || [ "$gpu_tier" = "low" ]; then
    kwriteconfig6 --file kdeglobals --group KDE --key AnimationDurationFactor 0.25 2>/dev/null || true
fi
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
printf '%s\n' "$signature" > "$STATE" 2>/dev/null || true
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
