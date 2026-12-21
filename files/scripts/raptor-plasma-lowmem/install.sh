#!/bin/bash
set -uo pipefail

# =============================================================================
# Raptor OS: low-memory Plasma 6 session defaults
#
# Installs:
#   /usr/lib/raptor/raptor-plasma-lowmem.sh      runtime apply script
#   /usr/lib/systemd/user/raptor-plasma-lowmem.service  applies at Plasma login
#   /etc/skel/.config/kwinrc + kdeglobals          new users start lighter
#
# The runtime script is guarded to Plasma sessions (it does nothing unless
# plasmashell/kwin is running), so it is safe on Xfce images and headless builds.
# =============================================================================

mkdir -p /usr/lib/raptor /usr/lib/systemd/user /etc/skel/.config

# ---- Runtime apply script (guarded to Plasma sessions) ----------------------
cat > /usr/lib/raptor/raptor-plasma-lowmem.sh <<'EOF'
#!/bin/bash
set -uo pipefail
# Only do anything inside a Plasma graphical session.
pgrep -x plasmashell >/dev/null 2>&1 || pgrep -x kwin_x11 >/dev/null 2>&1 || pgrep -x kwin_wayland >/dev/null 2>&1 || exit 0
if ! command -v kwriteconfig6 >/dev/null 2>&1; then
    exit 0
fi
kwriteconfig6 --file kwinrc --group Compositing --key OpenGLIsUnsafe false 2>/dev/null || true
for effect in Blur DimScreen HighlightWindow CoverSwitch FlipSwitch MagicLamp Magnifier LoginScreen LogoutScreen; do
    kwriteconfig6 --file kwinrc --group "Effect-$effect" --key enabled false 2>/dev/null || true
done
kwriteconfig6 --file kdeglobals --group KDE --key AnimationDurationFactor 0.25 2>/dev/null || true
EOF
chmod 0755 /usr/lib/raptor/raptor-plasma-lowmem.sh

# ---- User systemd service: apply at Plasma login ----------------------------
cat > /usr/lib/systemd/user/raptor-plasma-lowmem.service <<'EOF'
[Unit]
Description=Apply low-memory Plasma 6 defaults (compositor effects, animation)
Documentation=https://github.com/Cerberus9-dev/Raptor-OS-Home-Edition
After=graphical-session.target plasma-shell.service
Wants=graphical-session.target

[Service]
Type=oneshot
ExecStart=/bin/bash /usr/lib/raptor/raptor-plasma-lowmem.sh
RemainAfterExit=yes

[Install]
WantedBy=graphical-session.target
EOF
chmod 0644 /usr/lib/systemd/user/raptor-plasma-lowmem.service

# ---- Config staged for new Plasma users -------------------------------------
cat > /etc/skel/.config/kwinrc <<'EOF'
[Compositing]
OpenGLIsUnsafe=false

[Effect-Blur]
enabled=false

[Effect-DimScreen]
enabled=false

[Effect-HighlightWindow]
enabled=false

[Effect-CoverSwitch]
enabled=false

[Effect-FlipSwitch]
enabled=false

[Effect-MagicLamp]
enabled=false

[Effect-Magnifier]
enabled=false

[Effect-LoginScreen]
enabled=false

[Effect-LogoutScreen]
enabled=false
EOF

cat > /etc/skel/.config/kdeglobals <<'EOF'
[KDE]
AnimationDurationFactor=0.25
EOF

chmod 0644 /etc/skel/.config/kwinrc /etc/skel/.config/kdeglobals 2>/dev/null || true

echo "OK: low-memory Plasma defaults installed"
