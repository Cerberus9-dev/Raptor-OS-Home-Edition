#!/bin/bash
set -uo pipefail

# =============================================================================
# Raptor OS (Xfce) — remove the Plasma desktop from the Bazzite base image
#
# The Xfce image starts from the same Bazzite base as the Plasma image, so
# the Plasma desktop and its KDE apps are installed and have to go — the
# Xfce image ships Xfce instead, and carrying both desktops would bloat an
# image meant for old PCs. This runs BEFORE the rpm-ostree install module,
# so Plasma is gone before Xfce and the 470 driver are installed.
#
# Same tolerant pattern as raptor-remove-packages/install.sh: the rpm-ostree
# `remove:` list aborts the WHOLE build with
#     error: No installed package matches '<pkg>'
# as soon as one listed package is absent, which happens every time Bazzite
# drops or renames a package. Here every package is checked first with
# `rpm -q`, absent ones are skipped, and a removal that fails (for example
# a dependency conflict) is a warning, not a failed build.
#
# Only the Plasma desktop and the KDE apps Xfce replaces are listed here.
# KDE/Qt libraries are NOT touched — the Qt Raptor apps (Cortex, Music)
# and the GTK apps still need them.
# =============================================================================

REMOVE=(
    # Plasma desktop and session
    plasma-desktop
    plasma-workspace
    plasma-workspace-wallpapers
    kwin
    kwin-wayland
    kscreen
    kscreenlocker
    kdeplasma-addons
    sddm-kcm
    drkonqi
    kde-gtk-config
    # Plasma applets and services (Xfce has its own panel plugins)
    plasma-discover
    plasma-nm
    plasma-pa
    plasma-thunderbolt
    plasma-systemmonitor
    plasma-browser-integration
    kdeconnectd
    kde-connect
    # KDE apps, replaced by the Xfce/GTK equivalents in recipe-xfce.yml
    dolphin
    konsole
    kate
    gwenview
    ark
    kcalc
)

present=()
for pkg in "${REMOVE[@]}"; do
    if rpm -q "$pkg" >/dev/null 2>&1; then
        present+=("$pkg")
    else
        echo "skip (not in base image): $pkg"
    fi
done

if [[ ${#present[@]} -eq 0 ]]; then
    echo "Nothing to remove."
    exit 0
fi

echo "Removing Plasma: ${present[*]}"
if rpm-ostree override remove "${present[@]}"; then
    echo "OK: removed ${#present[@]} Plasma package(s)"
    exit 0
fi

# Batch failed (e.g. one package is required by another) — go one by one so a
# single conflict does not leave the whole Plasma desktop installed.
echo "WARNING: batch removal failed, retrying one package at a time"
for pkg in "${present[@]}"; do
    rpm -q "$pkg" >/dev/null 2>&1 || continue
    rpm-ostree override remove "$pkg" || echo "WARNING: could not remove $pkg — leaving it installed"
done
exit 0
