#!/usr/bin/env bash
# Install Raptor OS from an ISO file on this machine's disk.
# No USB drive is needed. It works on SATA, NVMe and USB disks, and on
# plain, LVM and LUKS systems: when GRUB cannot read the folder that holds
# the ISO, the helper copies the ISO to a plain partition that GRUB and the
# installer can both read.
#
# Run it with no arguments from the mounted ISO (open the ISO and start this
# file), or pass the ISO path.
# This expects the usual Fedora and Ubuntu btrfs layout, where the default
# subvolume is the top level. Move the ISO to ext4 if that changes.
# The installer copies the ISO into RAM before it erases the disk, so the
# ISO can sit on the disk that gets replaced.
set -euo pipefail

die() {
    echo "Error: $*" >&2
    exit 1
}

usage() {
    cat >&2 <<'USAGE'
Usage: sudo bash install-raptor.sh [ISO_FILE [COPY_FOLDER]]
Run it with no ISO_FILE from the mounted ISO to install that ISO.
USAGE
    exit 1
}

[[ $# -le 2 ]] || usage

# Ask for the password instead of failing when the helper is started from a
# file manager or a normal terminal.
if [[ $EUID -ne 0 ]]; then
    command -v sudo >/dev/null 2>&1 || die "Run this helper as root."
    exec sudo -- bash "$(readlink -f -- "$0")" "$@"
fi

# Started from inside the mounted ISO: find the ISO file behind the mount.
# The user can open the ISO and run this file, with no path to type.
if [[ $# -eq 0 ]]; then
    SELF="$(readlink -f -- "$0")"
    SELF_DIR="$(dirname -- "$SELF")"
    MOUNT_SRC="$(findmnt -no SOURCE --target "$SELF_DIR" 2>/dev/null || true)"
    MOUNT_SRC="${MOUNT_SRC%%[*}"
    if [[ -n "$MOUNT_SRC" ]]; then
        LOOP_DISK="$(lsblk -no PKNAME "$MOUNT_SRC" 2>/dev/null | head -n1)"
        if [[ -n "$LOOP_DISK" ]]; then
            MOUNT_SRC="/dev/$LOOP_DISK"
        fi
        if [[ "$MOUNT_SRC" == /dev/loop* ]]; then
            BACKING="$(losetup -no BACK-FILE "$MOUNT_SRC" 2>/dev/null || true)"
            if [[ -n "$BACKING" && -f "$BACKING" ]]; then
                set -- "$BACKING"
            fi
        fi
    fi
    [[ $# -ge 1 ]] || die "Run this file from the mounted ISO, or pass the ISO path:
  sudo bash install-raptor.sh /path/to/raptor-os-home-edition.iso"
fi

ISO="$(readlink -f -- "$1")"
[[ -f "$ISO" ]] || die "Not a file: $1"
dd if="$ISO" bs=1 skip=32769 count=5 status=none | grep -q CD001 \
    || die "Not an ISO 9660 image: $ISO"
ISO_SIZE="$(stat -c '%s' "$ISO")"

MNT="$(mktemp -d)"
cleanup() {
    umount "$MNT" 2>/dev/null || true
    rmdir "$MNT" 2>/dev/null || true
}
trap cleanup EXIT
mount -o loop,ro "$ISO" "$MNT" || die "Cannot mount $ISO; is it a complete download?"

KS_SRC="$(find "$MNT" -maxdepth 1 -type f -name 'raptor-ks-*.cfg' -print -quit)"
[[ -n "$KS_SRC" ]] || die "The ISO holds no Raptor kickstart; is this a Raptor OS ISO?"

# ---------------------------------------------------------------------------
# Filesystem checks
# ---------------------------------------------------------------------------

fs_source() {
    local src
    src="$(findmnt -no SOURCE --target "$1" 2>/dev/null || true)"
    printf '%s' "${src%%[*}"
}

fs_type() {
    findmnt -no FSTYPE --target "$1" 2>/dev/null || true
}

fs_writable() {
    local opts
    opts="$(findmnt -no OPTIONS --target "$1" 2>/dev/null || true)"
    [[ -n "$opts" && ",$opts," != *,ro,* ]]
}

# GRUB reads a plain partition. It cannot read LVM, RAID or a LUKS container,
# and the installer cannot read them either without a passphrase, so both
# need the ISO on a plain partition.
grub_readable() {
    local src type
    src="$(fs_source "$1")"
    type="$(fs_type "$1")"
    case "$src" in
        /dev/mapper/*|/dev/dm-*|/dev/md*|/dev/loop*) return 1 ;;
    esac
    case "$type" in
        ext2|ext3|ext4|btrfs|xfs|vfat) return 0 ;;
    esac
    return 1
}

# btrfs subvolumes appear in GRUB's view of the filesystem, so the subvolume
# name goes in front of the path inside the mount point.
fs_subvol() {
    findmnt -no OPTIONS --target "$1" 2>/dev/null \
        | tr ',' '\n' | sed -n 's/^subvol=//p' | head -n1
}

# Turn a path inside a mount into the path GRUB sees from the filesystem root.
grub_path() {
    local dir="$1" target sub rel
    target="$(findmnt -no TARGET --target "$dir")"
    sub="$(fs_subvol "$dir")"
    sub="${sub#/}"
    [[ -n "$sub" ]] && sub="/$sub"
    rel="${dir#"$target"}"
    [[ "$rel" = /* ]] || rel="/$rel"
    printf '%s%s' "$sub" "$rel"
}

free_bytes() {
    df --output=avail -B1 "$1" 2>/dev/null | tail -n1 | tr -d ' '
}

# ---------------------------------------------------------------------------
# Pick a folder that GRUB and the installer can read
# ---------------------------------------------------------------------------

SOURCE_DIR="$(dirname "$ISO")"
BOOT_DIR=""
NEED_COPY=0

if grub_readable "$SOURCE_DIR" && fs_writable "$SOURCE_DIR"; then
    BOOT_DIR="$SOURCE_DIR"
elif [[ $# -eq 2 ]]; then
    BOOT_DIR="$(readlink -f -- "$2")"
    [[ -d "$BOOT_DIR" ]] || die "Not a folder: $2"
    grub_readable "$BOOT_DIR" \
        || die "$BOOT_DIR is not on a plain ext4, btrfs, xfs or fat partition that GRUB can read."
    fs_writable "$BOOT_DIR" || die "$BOOT_DIR is read-only."
    NEED_COPY=1
else
    echo "The ISO is on $(fs_type "$SOURCE_DIR") ($(fs_source "$SOURCE_DIR"))."
    echo "GRUB and the installer cannot read that; looking for a plain partition."
    # Prefer /boot, then the plain partition with the most free space.
    BEST=""
    BEST_FREE=-1
    while IFS= read -r target; do
        [[ -d "$target" ]] || continue
        case "$target" in
            /proc|/proc/*|/sys|/sys/*|/dev|/dev/*|/run|/run/*) continue ;;
        esac
        grub_readable "$target" || continue
        fs_writable "$target" || continue
        type="$(fs_type "$target")"
        if [[ "$type" == vfat ]] && (( ISO_SIZE >= 4294967296 )); then
            continue
        fi
        avail="$(free_bytes "$target")"
        [[ -n "$avail" ]] || continue
        (( avail > ISO_SIZE + 1048576 )) || continue
        if [[ "$target" == /boot && "$(fs_type "$target")" != vfat ]]; then
            BEST="$target"
            break
        fi
        if (( avail > BEST_FREE )); then
            BEST="$target"
            BEST_FREE="$avail"
        fi
    done < <(findmnt -rno TARGET)
    [[ -n "$BEST" ]] || die "No plain ext4, btrfs, xfs or fat partition has room for the ISO.
Move the ISO to such a partition and run this helper again, or pass a folder:
  sudo bash $0 $ISO /path/to/folder"
    BOOT_DIR="$BEST"
    NEED_COPY=1
fi

if (( NEED_COPY )); then
    AVAIL="$(free_bytes "$BOOT_DIR")"
    if [[ -z "$AVAIL" ]] || (( AVAIL < ISO_SIZE + 1048576 )); then
        die "$BOOT_DIR needs $(( (ISO_SIZE + 1048576) / 1024 / 1024 )) MiB free for the ISO copy."
    fi
    echo "The ISO will be copied to $BOOT_DIR so GRUB can read it."
fi

# The installer copies the ISO to RAM before it erases the disk. State the
# real figure, because the image makes the ISO several gigabytes.
NEED_RAM_MB=$(( ISO_SIZE / 1048576 + 1024 ))
cat <<WARN
WARNING: The installer erases the whole target disk, including this ISO file
and everything else on it. Copy your files somewhere else first. The
installer copies the ISO into RAM, so it needs about ${NEED_RAM_MB} MB of RAM.
WARN
read -r -p "Type ERASE to continue: " answer
[[ "$answer" == "ERASE" ]] || { echo "Cancelled."; exit 1; }

# ---------------------------------------------------------------------------
# Write the ISO, the wipe kickstart and the GRUB entry
# ---------------------------------------------------------------------------

ISO_BASE="$(basename "$ISO")"
BOOT_ISO="$BOOT_DIR/$ISO_BASE"
if (( NEED_COPY )); then
    cp --reflink=auto "$ISO" "$BOOT_ISO" || die "Cannot copy the ISO to $BOOT_DIR."
else
    BOOT_ISO="$ISO"
fi

VARIANT="$(basename "$KS_SRC" .cfg)"
VARIANT="${VARIANT#raptor-ks-}"
WIPE_KS="$BOOT_DIR/raptor-ks-${VARIANT}-wipe.cfg"
# The ISO's kickstart already erases the chosen disk with the clear and
# autopart directives. The helper only needs a copy of it on the boot
# partition; the bootc payload erases the disk that holds the ISO because
# the user chose that disk.
{
    echo "# Copy of the ISO kickstart written by install-raptor.sh."
    cat "$KS_SRC"
} > "$WIPE_KS"

FS_UUID="$(findmnt -no UUID --target "$BOOT_DIR")"
[[ -n "$FS_UUID" ]] || die "Cannot read the filesystem UUID of $BOOT_DIR."
GRUB_ISO="$(grub_path "$BOOT_ISO")"
GRUB_KS="$(grub_path "$WIPE_KS")"
case "$GRUB_ISO$GRUB_KS" in
    *" "*|*"'"*|*'"'*|*:*|*'$'*|*'&'*|*';'*|*'#'*)
        echo "Paths with spaces, quotes, colons or shell characters are not supported by GRUB here." >&2
        echo "Move the ISO to a simpler path and run this helper again." >&2
        exit 1
        ;;
esac
if [[ "$GRUB_ISO" != /* || "$GRUB_KS" != /* ]]; then
    die "Cannot map the ISO path into GRUB."
fi

# Write the real GRUB config, not the small stub on the EFI system
# partition. Fedora keeps its menu in /boot/grub2/grub.cfg; Debian and
# Ubuntu keep theirs in /boot/grub/grub.cfg. The EFI binary chainloads the
# first one, so overwriting the stub would remove the module search path.
if command -v grub2-mkconfig >/dev/null 2>&1; then
    GRUB_MKCONFIG=grub2-mkconfig
    GRUB_CFG=/boot/grub2/grub.cfg
elif command -v grub-mkconfig >/dev/null 2>&1; then
    GRUB_MKCONFIG=grub-mkconfig
    GRUB_CFG=/boot/grub/grub.cfg
else
    die "grub2-mkconfig or grub-mkconfig is missing; install grub2-tools or grub-common and run this helper again."
fi

ENTRY=/etc/grub.d/45_raptor_iso
cat > "$ENTRY" <<EOF
#!/bin/sh
exec tail -n +3 \$0
menuentry 'Install Raptor OS (from ISO file)' --class fedora --class gnu-linux --class os {
    insmod part_gpt
    insmod part_msdos
    insmod ext2
    insmod btrfs
    insmod xfs
    insmod fat
    insmod search_fs_uuid
    insmod loopback
    insmod iso9660
    search --no-floppy --fs-uuid --set=root $FS_UUID
    set isofile='$GRUB_ISO'
    loopback loop \$isofile
    linux (loop)/images/pxeboot/vmlinuz inst.stage2=hd:UUID=$FS_UUID:$GRUB_ISO inst.repo=hd:UUID=$FS_UUID:$GRUB_ISO inst.ks=hd:UUID=$FS_UUID:$GRUB_KS inst.graphical
    initrd (loop)/images/pxeboot/initrd.img
}
EOF
chmod 0755 "$ENTRY"

"$GRUB_MKCONFIG" -o "$GRUB_CFG"
if ! grep -Fq "Install Raptor OS (from ISO file)" "$GRUB_CFG"; then
    die "The GRUB entry did not land in $GRUB_CFG."
fi

echo
echo "Added the GRUB entry 'Install Raptor OS (from ISO file)'."
echo "Reboot and choose it. The installer preselects the disk that holds the ISO for erase; you can change the disk in the installer."
