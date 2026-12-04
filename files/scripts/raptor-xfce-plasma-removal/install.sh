#!/bin/bash
set -uo pipefail

# =============================================================================
# Raptor OS (Xfce) — remove the Plasma desktop from the Bazzite base image
#
# The Xfce image starts from the same Bazzite base as the Plasma image, so
# the Plasma desktop and its KDE apps are installed and have to go — the
# Xfce image ships Xfce instead, and carrying both desktops would bloat an
# image meant for old PCs. This runs BEFORE the dnf install modules, so
# Plasma is gone before Xfce and the 470 driver are installed.
#
# Fedora 45 / Bazzite 45 images are plain bootc images: there is no
# /sysroot/ostree inside the build container, so every rpm-ostree command
# aborts with
#     error: This system was not booted via libostree.
# dnf is the supported package manager for bootc images, so removal uses it.
#
# Same tolerant pattern as raptor-remove-packages/install.sh: every package is
# checked with `rpm -q` first, absent ones are skipped, and a removal that
# fails (for example a dependency conflict) is a warning, not a failed build.
#
# Only the Plasma desktop and the KDE apps Xfce replaces are listed here.
# KDE/Qt libraries are NOT touched — removing them would break any Qt app
# on the image.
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

# Packages that must survive every removal transaction. This script runs right
# after raptor-remove-packages in the Xfce recipe, and dnf removes direct
# dependents with the package: removing podman takes bootc and rpm-ostree,
# and removing gcc or make takes kernel-devel and kernel-devel-matched, which
# the base cannot reinstall because its dnf excludes kernel packages. Record
# which ones this base ships so a future base that drops one does not fail.
REQUIRED_AFTER_REMOVAL=(bootc rpm-ostree kernel-devel kernel-devel-matched)
required_present=()
for required in "${REQUIRED_AFTER_REMOVAL[@]}"; do
    if rpm -q "$required" >/dev/null 2>&1; then
        required_present+=("$required")
    fi
done

# Fedora 45 defaults to dnf5, but some images only ship the dnf5 binary. Use
# whichever is present so a base-image change cannot turn removal into a no-op.
if command -v dnf >/dev/null 2>&1; then
    DNF_BIN=dnf
elif command -v dnf5 >/dev/null 2>&1; then
    DNF_BIN=dnf5
else
    echo "ERROR: neither dnf nor dnf5 is available; cannot remove packages." >&2
    exit 1
fi

# --no-autoremove keeps dnf from also deleting packages that merely became
# unused. Packages that directly depend on a removed entry still go with it,
# which is what stripping the Plasma stack means; the rest of the base,
# including the Xfce packages installed later, is untouched.
DNF_REMOVE=("$DNF_BIN" -y remove --no-autoremove --setopt=clean_requirements_on_remove=False)

echo "Removing Plasma: ${present[*]}"
if "${DNF_REMOVE[@]}" "${present[@]}"; then
    echo "OK: removed ${#present[@]} Plasma package(s)"
else
    # Batch failed (e.g. one package is required by another) — go one by one
    # so a single conflict does not leave the whole Plasma desktop installed.
    echo "WARNING: batch removal failed, retrying one package at a time"
    for pkg in "${present[@]}"; do
        rpm -q "$pkg" >/dev/null 2>&1 || continue
        "${DNF_REMOVE[@]}" "$pkg" || echo "WARNING: could not remove $pkg — leaving it installed"
    done
fi

# Stop here if a removal took the update path or the akmods toolchain with it,
# instead of failing later in the kargs module or the NVIDIA driver install.
for required in "${required_present[@]}"; do
    if ! rpm -q "$required" >/dev/null 2>&1; then
        echo "ERROR: $required disappeared during Plasma removal; it is required for image updates (bootc, rpm-ostree) or the NVIDIA driver build (kernel-devel, kernel-devel-matched)." >&2
        exit 1
    fi
done
exit 0
