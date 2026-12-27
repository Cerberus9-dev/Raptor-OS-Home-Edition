#!/bin/bash
set -uo pipefail

# =============================================================================
# Raptor OS, remove unwanted base-image packages (tolerant)
#
# Fedora 45 / Bazzite 45 images are plain bootc images: there is no
# /sysroot/ostree inside the build container, so every rpm-ostree command
# aborts with
#     error: This system was not booted via libostree.
# The build therefore removes packages with dnf, the supported package
# manager for bootc images.
#
# This used to be the `remove:` list of the recipe's rpm-ostree module, which
# aborted the WHOLE image build with
#     error: No installed package matches '<pkg>'
# as soon as one listed package was absent from the base image, which happens
# every time Bazzite drops or renames a package. Here every package is checked
# first: absent ones are skipped, and a removal that fails (for example a
# dependency conflict) is a warning, not a failed build.
#
# Two groups of base packages are deliberately NOT removed, because dnf
# resolves a removal across the whole dependency graph and takes dependents
# with it:
#
#   * podman, bootc requires it. Removing podman also removes bootc,
#     rpm-ostree, greenboot and distrobox, which leaves an image that cannot
#     run `bootc switch`/`upgrade` or Raptor Update Manager, and it made the
#     later BlueBuild `kargs` module abort with "'bootc' package is not
#     installed".
#   * gcc and make, kernel-devel requires them. Removing either takes
#     kernel-devel and kernel-devel-matched with it, and the base excludes
#     kernel packages from dnf installs, so they cannot be reinstalled: the
#     Xfce image can no longer install `akmods` and its NVIDIA driver build
#     stops resolving.
#
# The check at the end fails the build if a future edit ever removes one of
# these again, rather than shipping an image that cannot update or build its
# drivers.
# =============================================================================

REMOVE=(
    # Fedora's userspace OOM killer policy, when the base ships it: marks user
    # slices (ManagedOOMMemoryPressure=kill at 80%). Without it systemd-oomd
    # has no kill targets; the oomd units themselves live in systemd-udev and
    # are disabled by raptor-disable-oomd/install.sh.
    systemd-oomd-defaults
    # Bazzite enables tuned.service even after tuned-ppd is removed, and
    # power-profiles-daemon owns CPU policy in Raptor. The leftover daemon
    # wastes memory and competes with PPD; remove both packages. The memory
    # cleanup script masks tuned.service if a dependency keeps it installed.
    tuned-ppd
    tuned
    plasma-systemmonitor
    neovim
    tmux
    ripgrep
    fzf
    ninja-build
    meson
    podman-compose
    thunderbird
    variety
    btop
    cmake
    krita
    vlc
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

# Packages that must survive every removal transaction: bootc and rpm-ostree
# are the image update path, and kernel-devel plus kernel-devel-matched are
# what akmods (the Xfce NVIDIA/470 driver build) resolves against. Record
# which ones this base actually ships, so the check below does not demand a
# package a future base has legitimately dropped.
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
# unused; clean_requirements_on_remove does the same for the older resolver
# setting. Packages that directly depend on a removed entry still go with it,
# which is intended for the Plasma stack.
DNF_REMOVE=("$DNF_BIN" -y remove --no-autoremove --setopt=clean_requirements_on_remove=False)

echo "Removing: ${present[*]}"
if "${DNF_REMOVE[@]}" "${present[@]}"; then
    echo "OK: removed ${#present[@]} package(s)"
else
    # Batch failed (e.g. one package is required by another), go one by one so
    # a single conflict does not leave everything else installed.
    echo "WARNING: batch removal failed, retrying one package at a time"
    for pkg in "${present[@]}"; do
        rpm -q "$pkg" >/dev/null 2>&1 || continue
        "${DNF_REMOVE[@]}" "$pkg" || echo "WARNING: could not remove $pkg, leaving it installed"
    done
fi

# The update path and the akmods toolchain must survive every removal
# transaction. If a listed package ever takes one of them with it again, stop
# here with a clear error instead of failing later in the image build (or,
# worse, publishing an image that cannot update).
for required in "${required_present[@]}"; do
    if ! rpm -q "$required" >/dev/null 2>&1; then
        echo "ERROR: $required disappeared during package removal; it is required for image updates (bootc, rpm-ostree) or the NVIDIA driver build (kernel-devel, kernel-devel-matched)." >&2
        echo "ERROR: check the removal transaction above and drop the package that dragged it in from REMOVE." >&2
        exit 1
    fi
done
exit 0
