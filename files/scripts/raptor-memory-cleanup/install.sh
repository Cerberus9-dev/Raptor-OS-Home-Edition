#!/bin/bash
set -euo pipefail

# =============================================================================
# Raptor OS: stop leftover background services and verify KSM/memory setup
#
# The Bazzite base image leaves several units enabled or autostarted that
# duplicate Raptor's own services or hold RAM at idle:
#
#   tuned.service                 Bazzite enables tuned in the base layer even
#                                 after tuned-ppd is removed. Raptor removed
#                                 the tuned package too, but mask the unit in
#                                 case a dependency keeps it installed.
#   uupd.timer                    daily background updates. Raptor Update
#                                 Manager is manual; keep uupd.service so the
#                                 uupd command still works when run by hand.
#   dnf-makecache.timer           daily dnf metadata refresh; bootc images use
#                                 rpm-ostree, not dnf, for updates.
#   input-remapper.service        optional controller-mapping daemon enabled
#                                 at boot. Raptor has no presets by default, so
#                                 the daemon and its login autoload stay off
#                                 until the user enables them.
#   akonadi_control.service       Akonadi D-Bus user service. No PIM apps ship
#                                 in the base, so it should never start.
#   kde-baloo.service,
#   kde-baloo-idle-monitor.service
#                                 KDE 6 Baloo user units. KDE 5 system unit
#                                 names did nothing, so an existing profile
#                                 with indexing enabled could still start the
#                                 indexer and hold hundreds of MiB.
#   kdeconnectd.service,
#   app-org.kde.kdeconnect.daemon@autostart.service
#                                 KDE Connect autostart (both images: Xfce
#                                 usually has no package, but the hidden file
#                                 and masks cover a leftover install).
#   kunifiedpush-distributor.service
#                                 KUnifiedPush distributor starts with every
#                                 user session from vendor wants and an XDG
#                                 autostart file. It only serves KDE Connect /
#                                 UnifiedPush apps, which are off by default.
#
# The base image also puts Steam (started hidden) and Bazzite Portal (yafti)
# into /etc/skel/.config/autostart. Remove both templates so new users never
# start them, and the one-time user cleanup handles existing profiles.
#
# This script removes stale .wants/.requires/.upholds links from the base
# image and fails the build if a mask, autostart override or memory config is
# missing.
# =============================================================================

SYSTEM_UNIT_DIR=/etc/systemd/system
USER_UNIT_DIR=/etc/systemd/user

SYSTEM_MASKS=(
    tuned.service
    uupd.timer
    dnf-makecache.timer
    input-remapper.service
    abrtd.service
    abrt-journal-core.service
    abrt-oops.service
    abrt-xorg.service
)
USER_MASKS=(
    kde-baloo.service
    kde-baloo-idle-monitor.service
    akonadi_control.service
    kdeconnectd.service
    app-org.kde.kdeconnect.daemon@autostart.service
    kunifiedpush-distributor.service
    localsearch-3.service
    tracker-miner-fs-3.service
    tracker-miner-rss-3.service
    tracker-extract-3.service
    tracker-writeback-3.service
    evolution-addressbook-factory.service
    evolution-calendar-factory.service
    evolution-source-registry.service
    evolution-user-prompter.service
)

mask_units() {
    local unit_dir="$1"
    shift
    local name link

    mkdir -p "$unit_dir"
    for name in "$@"; do
        while IFS= read -r -d '' link; do
            rm -f -- "$link"
        done < <(find "$unit_dir" -type l \
                      \( -path '*.wants/*' -o -path '*.requires/*' -o -path '*.upholds/*' \) \
                      -name "$name" -print0 2>/dev/null)
        ln -sfn /dev/null "$unit_dir/$name"
    done
}

mask_units "$SYSTEM_UNIT_DIR" "${SYSTEM_MASKS[@]}"
mask_units "$USER_UNIT_DIR" "${USER_MASKS[@]}"

# The vendor graphical-session target pulls the KUnifiedPush distributor into
# every user session. The user-unit mask stops it; remove the vendor wants
# link too so the target does not keep trying to start it.
rm -f /usr/lib/systemd/user/graphical-session.target.wants/kunifiedpush-distributor.service

# New users inherit /etc/skel. Delete Bazzite's Steam and Portal autostart
# templates so they do not start at login; Raptor has its own first-boot flow
# and starts Steam only when the user opens it.
rm -f /etc/skel/.config/autostart/steam.desktop \
      /etc/skel/.config/autostart/bazzite-portal.desktop

# The files module copies these scripts into /usr/lib/raptor. Make sure they
# stay executable even if the source mode was lost in the copy.
chmod 0755 /usr/lib/raptor/waydroid-memory-guard \
           /usr/lib/raptor/raptor-idle-cleanup.sh

# Write the Hidden=true overrides here, not in the files module: package
# removals (for example KDE Connect on Xfce) run after the files module and
# can delete an overridden package file. Running last guarantees they exist.
write_hidden_autostart() {
    local dest="$1" name="$2" exec_line="$3"
    mkdir -p "${dest%/*}"
    cat > "$dest" <<EOF
# Raptor OS: keep this background daemon from auto-starting.
[Desktop Entry]
Type=Application
Name=$name
Exec=$exec_line
Hidden=true
NoDisplay=true
EOF
    chmod 0644 "$dest"
}

write_hidden_autostart /etc/xdg/autostart/baloo_file.desktop \
    'Baloo File Daemon' '/usr/libexec/kf6/baloo_file'
write_hidden_autostart /etc/xdg/autostart/org.kde.kunifiedpush-distributor.desktop \
    'UnifiedPush Distributor' 'kunifiedpush-distributor'
write_hidden_autostart /etc/xdg/autostart/org.kde.kdeconnect.daemon.desktop \
    'KDE Connect' '/usr/bin/kdeconnectd'
write_hidden_autostart /etc/xdg/autostart/input-remapper-autoload.desktop \
    'input-remapper-autoload' 'bash -c "input-remapper-control --command stop-all && input-remapper-control --command autoload"'
# Optional desktop indexers and PIM daemons that hold RAM at idle on both
# images. None are required to browse files, use apps or play games.
write_hidden_autostart /etc/xdg/autostart/tracker-miner-fs.desktop \
    'Tracker File Indexer' '/usr/libexec/tracker-miner-fs'
write_hidden_autostart /etc/xdg/autostart/tracker-miner-fs-3.desktop \
    'Tracker File Indexer' '/usr/libexec/tracker-miner-fs-3'
write_hidden_autostart /etc/xdg/autostart/tracker-miner-rss-3.desktop \
    'Tracker RSS Indexer' '/usr/libexec/tracker-miner-rss-3'
write_hidden_autostart /etc/xdg/autostart/evolution-alarm-notify.desktop \
    'Evolution Alarm Notify' '/usr/libexec/evolution-alarm-notify'

fail=0

check_mask() {
    local unit_dir="$1" name="$2" path
    path="$unit_dir/$name"
    if [[ ! -L "$path" || "$(readlink "$path")" != /dev/null ]]; then
        echo "ERROR: $path is not a /dev/null mask" >&2
        fail=1
    fi
}

check_contains() {
    local file="$1" needle="$2" label="${3:-$1}"
    if ! grep -Fq -- "$needle" "$file" 2>/dev/null; then
        echo "ERROR: $label is missing '$needle'" >&2
        fail=1
    fi
}

for name in "${SYSTEM_MASKS[@]}"; do
    check_mask "$SYSTEM_UNIT_DIR" "$name"
done
for name in "${USER_MASKS[@]}"; do
    check_mask "$USER_UNIT_DIR" "$name"
done

leftovers="$(find "$SYSTEM_UNIT_DIR" "$USER_UNIT_DIR" -type l 2>/dev/null \
    \( -path '*.wants/*' -o -path '*.requires/*' -o -path '*.upholds/*' \) \
    \( -name 'tuned.service' -o -name 'uupd.timer' \
       -o -name 'dnf-makecache.timer' -o -name 'input-remapper.service' \
       -o -name 'kde-baloo.service' -o -name 'kde-baloo-idle-monitor.service' \
       -o -name 'akonadi_control.service' \
       -o -name 'kunifiedpush-distributor.service' \
       -o -name 'kdeconnectd.service' \
       -o -name 'app-org.kde.kdeconnect.daemon@autostart.service' \
       -o -name 'abrtd.service' -o -name 'abrt-journal-core.service' \
       -o -name 'abrt-oops.service' -o -name 'abrt-xorg.service' \
       -o -name 'localsearch-3.service' -o -name 'tracker-miner-fs-3.service' \
       -o -name 'tracker-miner-rss-3.service' -o -name 'tracker-extract-3.service' \
       -o -name 'tracker-writeback-3.service' \
       -o -name 'evolution-addressbook-factory.service' \
       -o -name 'evolution-calendar-factory.service' \
       -o -name 'evolution-source-registry.service' \
       -o -name 'evolution-user-prompter.service' \) \
    -print || true)"
if [[ -n "$leftovers" ]]; then
    echo "ERROR: background service enablement links remain:" >&2
    printf '  %s\n' "$leftovers" >&2
    fail=1
fi

if [ -e /usr/lib/systemd/user/graphical-session.target.wants/kunifiedpush-distributor.service ]; then
    echo "ERROR: vendor KUnifiedPush user wants link remains" >&2
    fail=1
fi

for skel_file in steam.desktop bazzite-portal.desktop; do
    if [ -e "/etc/skel/.config/autostart/$skel_file" ]; then
        echo "ERROR: /etc/skel/.config/autostart/$skel_file still exists" >&2
        fail=1
    fi
done

# KSM: the user manager and the login manager tree opt in. plasmalogin.service
# is the base image's display-manager unit on both images.
for conf in /etc/systemd/system/user@.service.d/99-raptor-ksm.conf \
            /etc/systemd/system/plasmalogin.service.d/99-raptor-ksm.conf \
            /etc/systemd/system/waydroid-container.service.d/99-raptor-memory.conf; do
    check_contains "$conf" 'MemoryKSM=yes' "$conf"
done

check_contains /etc/systemd/system/waydroid-container.service.d/99-raptor-memory.conf \
    'ExecStartPre=-/usr/lib/raptor/waydroid-memory-guard'
if [ ! -x /usr/lib/raptor/waydroid-memory-guard ]; then
    echo "ERROR: /usr/lib/raptor/waydroid-memory-guard is missing or not executable" >&2
    fail=1
else
    check_contains /usr/lib/raptor/waydroid-memory-guard 'lxc.cgroup2.memory.high'
    check_contains /usr/lib/raptor/waydroid-memory-guard 'lxc.cgroup2.memory.max'
fi

if [ ! -x /usr/lib/raptor/raptor-idle-cleanup.sh ]; then
    echo "ERROR: /usr/lib/raptor/raptor-idle-cleanup.sh is missing or not executable" >&2
    fail=1
fi
check_contains /etc/xdg/autostart/raptor-idle-cleanup.desktop \
    'Exec=/usr/lib/raptor/raptor-idle-cleanup.sh'

# Hidden=true autostart overrides for background daemons on both images.
for desktop in /etc/xdg/autostart/baloo_file.desktop \
               /etc/xdg/autostart/org.kde.kunifiedpush-distributor.desktop \
               /etc/xdg/autostart/org.kde.kdeconnect.daemon.desktop \
               /etc/xdg/autostart/input-remapper-autoload.desktop \
               /etc/xdg/autostart/tracker-miner-fs.desktop \
               /etc/xdg/autostart/tracker-miner-fs-3.desktop \
               /etc/xdg/autostart/tracker-miner-rss-3.desktop \
               /etc/xdg/autostart/evolution-alarm-notify.desktop; do
    check_contains "$desktop" 'Hidden=true' "$desktop"
done

# Baloo config is staged on both images now, so the Xfce login cannot index.
check_contains /etc/xdg/baloofilerc 'Indexing-Enabled=false'
check_contains /etc/skel/.config/baloofilerc 'Indexing-Enabled=false'

for rule in \
    'w /sys/kernel/mm/ksm/pages_to_scan - - - - 100' \
    'w /sys/kernel/mm/ksm/sleep_millisecs - - - - 50' \
    'w /sys/kernel/mm/ksm/use_zero_pages - - - - 1' \
    'w /sys/kernel/mm/ksm/run - - - - 1'; do
    check_contains /etc/tmpfiles.d/99-raptor-ksm.conf "$rule"
done

if [[ "$fail" -ne 0 ]]; then
    exit 1
fi

echo "OK: leftover background units masked, autostart cuts verified, KSM and Waydroid guard ready."
