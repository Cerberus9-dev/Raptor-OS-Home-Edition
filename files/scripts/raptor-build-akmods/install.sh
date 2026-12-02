#!/bin/bash
set -e

# =============================================================================
# Fedora 44 akmods in an image build
# =============================================================================
# akmods 0.6.2 added a guard to /usr/sbin/akmodsbuild:
#
#     if [[ -w /var ]] ; then
#         echo "ERROR: Not to be used as root; ..." >&2
#         exit 1
#     fi
#
# The guard assumes the script only ever runs inside the rpm-ostree %post
# sandbox, where /var is a read-only rofiles-fuse mount. A container image
# build has a writable /var, so the guard fires and the akmod's %post aborts
# the whole rpm-ostree transaction. That is exactly what stopped the Xfce
# image: akmod-nvidia-470xx could not build its module and the transaction
# rolled back.
#
# Patching the guard out is a temporary build workaround: the %post
# compiles and extracts the kernel module into the image. The recipe restores
# the original helper immediately after the driver transaction so the patched
# build helper is never shipped in the finished image.
AKMODSBUILD=/usr/sbin/akmodsbuild

if [ ! -f "$AKMODSBUILD" ]; then
    echo "ERROR: akmodsbuild is missing after the akmods package install." >&2
    exit 1
fi

if grep -q '\[\[ -w /var \]\]' "$AKMODSBUILD"; then
    cp -p "$AKMODSBUILD" /usr/sbin/akmodsbuild.raptor-orig
    # Remove the whole guard block (the if line through its closing fi).
    sed -i '/if \[\[ -w \/var \]\] ; then/,/^[[:space:]]*fi$/d' "$AKMODSBUILD"
    if grep -q '\[\[ -w /var \]\]' "$AKMODSBUILD"; then
        echo "ERROR: could not remove the akmodsbuild root guard." >&2
        exit 1
    fi
    echo "Patched akmodsbuild so akmods can build inside the image build."
else
    echo "akmodsbuild has no root guard; nothing to patch."
fi
