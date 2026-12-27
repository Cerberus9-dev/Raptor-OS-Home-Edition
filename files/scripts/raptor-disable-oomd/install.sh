#!/bin/bash
set -euo pipefail

# =============================================================================
# Raptor OS: permanently disable systemd-oomd (the userspace OOM killer)
#
# Masking systemd-oomd.service alone does not keep oomd off. The Bazzite base
# image ships three enablement paths in /etc/systemd/system:
#
#   dbus-org.freedesktop.oom1.service -> /usr/lib/systemd/system/systemd-oomd.service
#   multi-user.target.wants/systemd-oomd.service -> the vendor unit
#   sockets.target.wants/systemd-oomd.socket -> the vendor socket
#
# systemd resolves unit names lazily. D-Bus activation asks for
# dbus-org.freedesktop.oom1.service, which loads the vendor unit through the
# unmasked alias even when systemd-oomd.service is masked (systemd issue
# #4122). oomctl uses that D-Bus name, so it can start oomd on demand.
# systemd-oomd.socket is enabled too. Fedora's 90-default.preset enables both
# units, so package scripts or first-boot presets can recreate the links.
#
# The recipe's systemd module masks systemd-oomd.service and
# systemd-oomd.socket in its declarative list. This script adds the D-Bus
# alias mask (the base image's existing alias symlink makes plain
# `systemctl mask` refuse it), removes every stale .wants/.requires/.upholds
# link, and fails the build if the final state is incomplete. The
# systemd-oomd-defaults kill policy is removed by raptor-remove-packages when
# present and overridden by the 99-raptor-no-oomd.conf slice drop-ins; the 00-
# preset keeps preset runs from turning oomd back on.
# =============================================================================

SYSTEM_UNIT_DIR=/etc/systemd/system
USER_UNIT_DIR=/etc/systemd/user

# Names that must be /dev/null masks. The D-Bus alias is a separate name:
# masking only the canonical unit cannot stop D-Bus activation through it.
OOMD_NAMES=(
    systemd-oomd.service
    systemd-oomd.socket
    dbus-org.freedesktop.oom1.service
)

# Remove links that enable oomd or make it a dependency, before replacing the
# alias with a mask. Only links inside /etc/systemd are touched; the vendor
# units in /usr/lib stay packaged by systemd-udev.
for unit_dir in "$SYSTEM_UNIT_DIR" "$USER_UNIT_DIR"; do
    [[ -d "$unit_dir" ]] || continue
    for name in "${OOMD_NAMES[@]}"; do
        while IFS= read -r -d '' link; do
            rm -f -- "$link"
        done < <(find "$unit_dir" -type l \
                      \( -path '*.wants/*' -o -path '*.requires/*' -o -path '*.upholds/*' \) \
                      -name "$name" -print0 2>/dev/null)
    done
done

# Mask all three names. -f replaces the base image's alias symlink, which
# systemctl mask without --force would reject with EEXIST.
mkdir -p "$SYSTEM_UNIT_DIR"
for name in "${OOMD_NAMES[@]}"; do
    ln -sfn /dev/null "$SYSTEM_UNIT_DIR/$name"
done

# Fail the build if any layer of the disable is missing, so a base image or
# recipe change cannot silently bring oomd back.
fail=0

for name in "${OOMD_NAMES[@]}"; do
    path="$SYSTEM_UNIT_DIR/$name"
    if [[ ! -L "$path" || "$(readlink "$path")" != /dev/null ]]; then
        echo "ERROR: $path is not a /dev/null mask" >&2
        fail=1
    fi
done

leftovers="$(find "$SYSTEM_UNIT_DIR" "$USER_UNIT_DIR" -type l 2>/dev/null \
    \( -path '*.wants/*' -o -path '*.requires/*' -o -path '*.upholds/*' \) \
    \( -name 'systemd-oomd.service' -o -name 'systemd-oomd.socket' -o -name 'dbus-org.freedesktop.oom1.service' \) \
    -print || true)"
if [[ -n "$leftovers" ]]; then
    echo "ERROR: systemd-oomd enablement links remain:" >&2
    printf '  %s\n' "$leftovers" >&2
    fail=1
fi

for dropin in /etc/systemd/system/slice.d/99-raptor-no-oomd.conf \
               /etc/systemd/user/slice.d/99-raptor-no-oomd.conf; do
    for setting in 'ManagedOOMMemoryPressure=auto' 'ManagedOOMSwap=auto'; do
        if ! grep -Fxq "$setting" "$dropin" 2>/dev/null; then
            echo "ERROR: $dropin is missing $setting" >&2
            fail=1
        fi
    done
done

for rule in 'disable systemd-oomd.service' 'disable systemd-oomd.socket'; do
    if ! grep -Fxq "$rule" /etc/systemd/system-preset/00-raptor-disable-oomd.preset 2>/dev/null; then
        echo "ERROR: /etc/systemd/system-preset/00-raptor-disable-oomd.preset is missing '$rule'" >&2
        fail=1
    fi
done

if [[ "$fail" -ne 0 ]]; then
    exit 1
fi

echo "OK: systemd-oomd is disabled (service, socket and D-Bus alias masked)."
