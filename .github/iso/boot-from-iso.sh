#!/usr/bin/env bash
# Add a one-time GRUB entry that boots the Raptor OS installer from an ISO
# file on this machine's disk. The installer copies the ISO into RAM before
# it erases the disk, so the install can overwrite the running system on a
# single-disk machine. Run as root from the directory that holds the ISO.
set -euo pipefail

ISO_NAME="@ISO_NAME@"
KS_NAME="raptor-ks-@VARIANT@.cfg"

usage() {
    echo "Usage: sudo $0 /path/to/$ISO_NAME" >&2
    exit 1
}

[[ $# -eq 1 ]] || usage
ISO="$1"
[[ -f "$ISO" ]] || { echo "Not a file: $ISO" >&2; exit 1; }
ISO="$(readlink -f "$ISO")"
[[ $EUID -eq 0 ]] || { echo "Run this helper as root." >&2; exit 1; }

if ! dd if="$ISO" bs=1 skip=32769 count=5 status=none | grep -q 'CD001'; then
    echo "Not an ISO 9660 image: $ISO" >&2
    exit 1
fi

# The ISO must carry the Raptor kickstart. Mount it read-only and take the
# kickstart out, so the installer can read it from the same filesystem as
# the ISO file.
MNT="$(mktemp -d)"
cleanup() {
    umount "$MNT" 2>/dev/null || true
    rmdir "$MNT" 2>/dev/null || true
}
trap cleanup EXIT
mount -o loop,ro "$ISO" "$MNT"
if [[ ! -f "$MNT/$KS_NAME" ]]; then
    echo "The ISO does not contain $KS_NAME; is this a Raptor OS ISO?" >&2
    exit 1
fi

KS_PATH="$(dirname "$ISO")/$KS_NAME"
{
    echo "# Added by the Raptor no-USB helper: erase the disk that holds the ISO."
    echo "zerombr"
    echo "clearpart --all --initlabel"
    echo "autopart --type=btrfs --noswap"
    cat "$MNT/$KS_NAME"
} > "$KS_PATH"
cleanup
trap - EXIT

# Find the filesystem that holds the ISO. GRUB can read these filesystems
# directly; LVM, RAID, LUKS and loop devices need extra setup, so refuse
# them with a clear message instead of writing an entry that cannot boot.
ISO_DIR="$(dirname "$ISO")"
SRC_DEV="$(findmnt -no SOURCE --target "$ISO_DIR")"
SRC_DEV="${SRC_DEV%%[*}"
SRC_TYPE="$(findmnt -no FSTYPE --target "$ISO_DIR")"
case "$SRC_TYPE" in
    ext2|ext3|ext4|btrfs|xfs|vfat) ;;
    *)
        echo "The ISO is on $SRC_TYPE; put it on a plain ext4, btrfs, xfs or vfat partition." >&2
        exit 1
        ;;
esac
case "$SRC_DEV" in
    /dev/mapper/*|/dev/md*|/dev/loop*|/dev/dm-*)
        echo "The ISO is on $SRC_DEV; GRUB cannot read it there. Put the ISO on a plain partition." >&2
        exit 1
        ;;
esac
SRC_UUID="$(blkid -s UUID -o value "$SRC_DEV")"
[[ -n "$SRC_UUID" ]] || { echo "Cannot read the UUID of $SRC_DEV." >&2; exit 1; }

# GRUB paths are relative to the filesystem root, not the mount point.
SRC_MNT="$(findmnt -no TARGET --target "$ISO_DIR")"
GRUB_ISO="${ISO#"$SRC_MNT"}"
GRUB_KS="${KS_PATH#"$SRC_MNT"}"
if [[ "$GRUB_ISO" != /* || "$GRUB_KS" != /* ]]; then
    echo "Cannot map the ISO path into GRUB." >&2
    exit 1
fi
case "$GRUB_ISO$GRUB_KS" in
    *" "*|*"'"*|*'"'*|*:*)
        echo "Paths with spaces, quotes or colons are not supported; move the ISO to a simple path." >&2
        exit 1
        ;;
esac

command -v grub2-mkconfig >/dev/null 2>&1 || {
    echo "grub2-mkconfig is missing; install grub2-tools and run this helper again." >&2
    exit 1
}

cat <<'WARN'
WARNING: The installer erases the target disk, including this ISO file and
everything else on it. Back up your files first. The installer needs about
8 GB of RAM because it copies the ISO into memory before erasing the disk.
WARN
read -r -p "Type ERASE to continue: " answer
[[ "$answer" == "ERASE" ]] || { echo "Cancelled."; exit 1; }

ENTRY=/etc/grub.d/45_raptor_iso
cat > "$ENTRY" <<EOF
#!/bin/sh
exec tail -n +3 \$0
menuentry 'Raptor OS Installer (from ISO file)' --class fedora --class gnu-linux --class os {
    insmod part_gpt
    insmod part_msdos
    insmod ext2
    insmod btrfs
    insmod xfs
    insmod loopback
    insmod iso9660
    set isofile='$GRUB_ISO'
    loopback loop \$isofile
    linux (loop)/images/pxeboot/vmlinuz inst.stage2=hd:UUID=$SRC_UUID:$GRUB_ISO inst.repo=hd:UUID=$SRC_UUID:$GRUB_ISO inst.ks=hd:UUID=$SRC_UUID:$GRUB_KS inst.graphical
    initrd (loop)/images/pxeboot/initrd.img
}
EOF
chmod 0755 "$ENTRY"

if [[ -d /sys/firmware/efi ]]; then
    EFI_VENDOR="$(find /boot/efi/EFI -mindepth 1 -maxdepth 1 -type d ! -name BOOT -printf '%f\n' 2>/dev/null | head -n1)"
    GRUB_CFG="/boot/efi/EFI/${EFI_VENDOR:-fedora}/grub.cfg"
else
    GRUB_CFG=/boot/grub2/grub.cfg
fi
grub2-mkconfig -o "$GRUB_CFG"

echo
echo "Added the GRUB entry. Reboot and choose 'Raptor OS Installer (from ISO file)'."
echo "The installer copies the ISO to RAM, then erases the disk you choose."
