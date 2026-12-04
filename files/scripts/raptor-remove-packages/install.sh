#!/bin/bash
set -uo pipefail

# =============================================================================
# Raptor OS — remove unwanted base-image packages (tolerant)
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
# as soon as one listed package was absent from the base image — which happens
# every time Bazzite drops or renames a package. Here every package is checked
# first: absent ones are skipped, and a removal that fails (for example a
# dependency conflict) is a warning, not a failed build.
# =============================================================================

REMOVE=(
    tuned-ppd
    plasma-systemmonitor
    neovim
    tmux
    ripgrep
    fzf
    ninja-build
    meson
    podman
    podman-compose
    thunderbird
    variety
    btop
    gcc
    make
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
    exit 0
fi

# Batch failed (e.g. one package is required by another) — go one by one so a
# single conflict does not leave everything else installed.
echo "WARNING: batch removal failed, retrying one package at a time"
for pkg in "${present[@]}"; do
    rpm -q "$pkg" >/dev/null 2>&1 || continue
    "${DNF_REMOVE[@]}" "$pkg" || echo "WARNING: could not remove $pkg — leaving it installed"
done
exit 0
