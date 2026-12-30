#!/bin/bash
set -e

# =============================================================================
# Raptor Cortex v4.3, system performance and hardware controls
# • CPU/GPU telemetry and power-profile controls
# • Pressure-aware memory reclaim
# • Optional Game Mode suspend/resume
# • PCIe and NVMe power settings where supported
# • KDE Powerdevil and power-profiles-daemon retain CPU policy
# • One-tap boost with a before/after summary
# =============================================================================

# ── Custom icon ───────────────────────────────────────────────────────────────
mkdir -p /usr/share/icons/hicolor/scalable/apps
cat << 'SVGEOF' > /usr/share/icons/hicolor/scalable/apps/raptor-cortex.svg
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
  <defs>
    <radialGradient id="bg" cx="50%" cy="50%" r="50%">
      <stop offset="0%" stop-color="#33ff33"/>
      <stop offset="100%" stop-color="#07170b"/>
    </radialGradient>
    <radialGradient id="core" cx="50%" cy="50%" r="50%">
      <stop offset="0%" stop-color="#c8ffd0"/>
      <stop offset="100%" stop-color="#33ff33"/>
    </radialGradient>
  </defs>
  <circle cx="32" cy="32" r="30" fill="url(#bg)"/>
  <circle cx="32" cy="32" r="24" fill="none" stroke="#69e886" stroke-width="1.5"
          stroke-dasharray="12 4" stroke-linecap="round"/>
  <line x1="32" y1="10" x2="32" y2="18" stroke="#c8ffd0" stroke-width="2" stroke-linecap="round"/>
  <line x1="32" y1="46" x2="32" y2="54" stroke="#c8ffd0" stroke-width="2" stroke-linecap="round"/>
  <line x1="10" y1="32" x2="18" y2="32" stroke="#c8ffd0" stroke-width="2" stroke-linecap="round"/>
  <line x1="46" y1="32" x2="54" y2="32" stroke="#c8ffd0" stroke-width="2" stroke-linecap="round"/>
  <line x1="16.7" y1="16.7" x2="22.4" y2="22.4" stroke="#c8ffd0" stroke-width="1.5" stroke-linecap="round"/>
  <line x1="41.6" y1="41.6" x2="47.3" y2="47.3" stroke="#c8ffd0" stroke-width="1.5" stroke-linecap="round"/>
  <line x1="47.3" y1="16.7" x2="41.6" y2="22.4" stroke="#c8ffd0" stroke-width="1.5" stroke-linecap="round"/>
  <line x1="22.4" y1="41.6" x2="16.7" y2="47.3" stroke="#c8ffd0" stroke-width="1.5" stroke-linecap="round"/>
  <circle cx="32" cy="32" r="9" fill="url(#core)"/>
  <path d="M 29 26 L 35 26 L 33 31 L 36 31 L 29 40 L 31 33 L 28 33 Z"
        fill="white" opacity="0.95"/>
</svg>
SVGEOF

# Tab icons for the Cortex view switcher. They are installed in hicolor and
# loaded by the page's icon-name; the stock symbolic names rendered as red
# missing-icon placeholders on KDE images that do not ship Adwaita.
mkdir -p /usr/share/icons/hicolor/scalable/actions
cat << 'SVGEOF' > /usr/share/icons/hicolor/scalable/actions/raptor-tab-overview-symbolic.svg
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">
  <g fill="none" stroke="#2e3436" stroke-width="2" stroke-linejoin="round">
    <rect x="3" y="3" width="7" height="7" rx="1.5"/>
    <rect x="14" y="3" width="7" height="7" rx="1.5"/>
    <rect x="3" y="14" width="7" height="7" rx="1.5"/>
    <rect x="14" y="14" width="7" height="7" rx="1.5"/>
  </g>
</svg>
SVGEOF
cat << 'SVGEOF' > /usr/share/icons/hicolor/scalable/actions/raptor-tab-graphics-symbolic.svg
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">
  <g fill="none" stroke="#2e3436" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
    <rect x="2.5" y="4" width="19" height="12.5" rx="2"/>
    <path d="M8 20.5h8M12 16.5v4"/>
  </g>
</svg>
SVGEOF
cat << 'SVGEOF' > /usr/share/icons/hicolor/scalable/actions/raptor-tab-games-symbolic.svg
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">
  <g fill="none" stroke="#2e3436" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
    <path d="M7.5 8h9a5 5 0 0 1 4.8 6.3l-.6 2.5a2.4 2.4 0 0 1-4.1 1.1L15 16H9l-1.6 1.9a2.4 2.4 0 0 1-4.1-1.1l-.6-2.5A5 5 0 0 1 7.5 8Z"/>
    <path d="M8 11v3M6.5 12.5h3"/>
    <circle cx="15.5" cy="11.8" r="1" fill="#2e3436" stroke="none"/>
    <circle cx="17.6" cy="13.8" r="1" fill="#2e3436" stroke="none"/>
  </g>
</svg>
SVGEOF
cat << 'SVGEOF' > /usr/share/icons/hicolor/scalable/actions/raptor-tab-optimize-symbolic.svg
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">
  <g fill="none" stroke="#2e3436" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
    <rect x="5" y="5" width="14" height="14" rx="2.5"/>
    <rect x="9" y="9" width="6" height="6" rx="1"/>
    <path d="M9 2v3M15 2v3M9 19v3M15 19v3M2 9h3M2 15h3M19 9h3M19 15h3"/>
  </g>
</svg>
SVGEOF
cat << 'SVGEOF' > /usr/share/icons/hicolor/scalable/actions/raptor-tab-storage-symbolic.svg
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">
  <g fill="none" stroke="#2e3436" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
    <rect x="3" y="4" width="18" height="6.5" rx="2"/>
    <rect x="3" y="13.5" width="18" height="6.5" rx="2"/>
    <path d="M7 7.25h.01M7 16.75h.01" stroke-width="2.6"/>
  </g>
</svg>
SVGEOF
cat << 'SVGEOF' > /usr/share/icons/hicolor/scalable/actions/raptor-tab-settings-symbolic.svg
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">
  <g fill="none" stroke="#2e3436" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
    <circle cx="12" cy="12" r="5.5"/>
    <circle cx="12" cy="12" r="2.2"/>
    <path d="M12 3v2.5M12 18.5V21M3 12h2.5M18.5 12H21M5.6 5.6l1.8 1.8M16.6 16.6l1.8 1.8M18.4 5.6l-1.8 1.8M7.4 16.6l-1.8 1.8"/>
  </g>
</svg>
SVGEOF

gtk-update-icon-cache /usr/share/icons/hicolor 2>/dev/null || true

# ── Privileged helper ─────────────────────────────────────────────────────────
mkdir -p /usr/lib/raptor

cat << 'EOF' > /usr/lib/raptor/cortex-helper
#!/bin/bash
# Args: CACHE COMPACT ZRAM OOM DEEP SWAP THP CPU | trim-background |
#       restore-background | set-mode <power_saving|balanced|performance>
ACTION="${1:-help}"
GAME_MODE_MARKER="/run/raptor-game-mode-active"
GAME_MODE_PROCS_FILE="/run/raptor-game-mode-procs"

# ── Suspended process set ─────────────────────────────────────────────────────
# Single source of truth for both trim-background and restore-background.
# These two MUST stay identical: any process stopped here and not CONT'd there
# stays SIGSTOP'd for the rest of the session (until reboot). Previously the two
# lists drifted and 7 processes were left frozen permanently.
#
# Package managers, communications, user applications, audio, and device
# services are deliberately excluded from Game Mode suspension.
BACKGROUND_PROCS=(
    # Indexing, thumbnail generation, and the KDE crash reporter only.
    # Keep communications, audio, package management, printers, storage
    # maintenance, and user applications running.
    "tracker-miner" "tracker-store" "tracker3"
    "baloo_file" "baloo_file_extractor" "kio_thumbnail"
    "zeitgeist" "tumblerd" "updatedb" "mlocate" "drkonqi"
)

# ── Hardware power helpers ────────────────────────────────────────────────────

# True when running from mains / USB-C power, or when there is no battery
# (desktop). Used so battery-draining gaming tweaks never run on battery.
_on_ac() {
    local s t found=0 online=0
    for s in /sys/class/power_supply/*; do
        t=$(cat "$s/type" 2>/dev/null) || continue
        case "$t" in
            Mains|USB|USB_C|USB_PD|USB_PD_DRP|USB_DCP|USB_CDP|USB_ACA)
                found=1
                [ "$(cat "$s/online" 2>/dev/null)" = "1" ] && online=1 ;;
        esac
    done
    [ "$found" = "0" ] && return 0
    [ "$online" = "1" ]
}

_apply_pcie_aspm() {
    # powersave | performance | default
    local P="$1"
    [ -f /sys/module/pcie_aspm/parameters/policy ] && \
        echo "$P" > /sys/module/pcie_aspm/parameters/policy 2>/dev/null || true
}

_apply_nvme_power() {
    # Linux runtime-PM power/control accepts only "auto" or "on".
    # NVMe APST policy is a separate controller setting and is not changed here.
    local state="$1" f
    case "$state" in
        auto|on) ;;
        *) echo "Invalid NVMe runtime-PM mode: $state" >&2; return 2 ;;
    esac
    for f in /sys/class/nvme/nvme*/power/control; do
        [ -w "$f" ] || continue
        printf '%s\n' "$state" > "$f" 2>/dev/null || true
    done
}

_apply_usb_autosuspend() {
    # 1 = enable (power save), 0 = disable (performance)
    #
    # Skips any device (or interface) bound to btusb (Bluetooth adapters),
    # usbhid (USB keyboards/mice/HID), or snd-usb-audio (USB audio devices.
    # this covers wireless headset/gaming dongles, which almost always
    # enumerate as a USB audio device regardless of the RF protocol they use
    # internally). The previous version only excluded btusb/usbhid, missing
    # this class entirely, applying autosuspend to a USB audio device mid-
    # stream is a well-known cause of exactly the kind of crackling/dropout
    # this was producing.
    local mode="$1"
    for dev_path in /sys/bus/usb/devices/*/; do
        dev_path="${dev_path%/}"
        [ -f "$dev_path/power/control" ] || continue

        local skip=0
        for drv_link in "$dev_path"/*/driver "$dev_path/driver"; do
            [ -L "$drv_link" ] || continue
            local drv_name
            drv_name=$(basename "$(readlink -f "$drv_link")" 2>/dev/null)
            if [ "$drv_name" = "btusb" ] || [ "$drv_name" = "usbhid" ] || [ "$drv_name" = "snd-usb-audio" ]; then
                skip=1
                break
            fi
        done
        [ "$skip" = "1" ] && continue

        if [ "$mode" = "1" ]; then
            echo 2000 > "$dev_path/power/autosuspend_delay_ms" 2>/dev/null || true
            echo auto > "$dev_path/power/control" 2>/dev/null || true
        else
            echo on > "$dev_path/power/control" 2>/dev/null || true
        fi
    done
}

_apply_runtime_pm() {
    # auto | on
    local P="$1"
    for f in /sys/bus/pci/devices/*/power/control; do
        # Network (0x02xxxx) and wireless-controller (0x0dxxxx) PCI devices are
        # ALWAYS kept awake: runtime-suspending a Wi-Fi/Bluetooth card is a known
        # cause of dropouts and of "never reconnects after resume" (mt7921e,
        # rtw89, ath11k and others). The saving is a fraction of a watt.
        local cls
        cls=$(cat "${f%/power/control}/class" 2>/dev/null || echo 0)
        # Keep network, wireless, and multimedia/audio controllers awake.
        # Runtime-suspending PCI audio hardware can create wake-up pops or
        # intermittent device loss on some laptop chipsets.
        case "$cls" in
            0x02*|0x04*|0x0d*) echo on > "$f" 2>/dev/null || true; continue ;;
        esac
        echo "$P" > "$f" 2>/dev/null || true
    done
}

_apply_sata_link_power() {
    # min_power | medium_power | max_performance
    local P="$1"
    for f in /sys/class/scsi_host/host*/link_power_management_policy; do
        echo "$P" > "$f" 2>/dev/null || true
    done
}

# CPU governor, boost, EPP, frequency caps and firmware platform profile
# are exclusively managed by power-profiles-daemon. Do not write those sysfs
# controls from Cortex; KDE Powerdevil must remain free to change them.

_apply_net_runtime_pm() {
    # Enable runtime power management for network devices.
    # This powers down the NIC hardware when idle, does NOT disconnect WiFi.
    # The driver keeps the association; the radio powers down between packets.
    local MODE="$1"   # auto | on
    for dev in /sys/class/net/*/device/power/control; do
        # Wireless NICs are always kept awake (see _apply_runtime_pm); only
        # wired NICs are runtime-suspended.
        local netdir
        netdir="${dev%/device/power/control}"
        if [ -d "$netdir/wireless" ] || [ -d "$netdir/phy80211" ]; then
            echo on > "$dev" 2>/dev/null || true
            continue
        fi
        echo "$MODE" > "$dev" 2>/dev/null || true
    done
}

_apply_audio_powersave() {
    # 1 or 0
    for f in /sys/module/snd_hda_intel/parameters/power_save \
              /sys/module/snd_ac97_codec/parameters/power_save; do
        [ -f "$f" ] && echo "$1" > "$f" 2>/dev/null || true
    done
}

# ── Pressure-aware cgroup v2 reclaim ─────────────────────────────────────────
# The kernel already manages useful file/page caches; flushing them makes
# games reload data from storage and can create stutter. Only ask user.slice
# to reclaim a small amount when MemAvailable is genuinely low. Never touch
# the root cgroup, which would include system services and unrelated tasks.
_reclaim_user_slice() {
    # Automatic scheduled runs reclaim only under real memory pressure.
    # A manual optimize passes force=1: it asks the kernel to swap cold pages
    # of this user's apps into zram (up to the capped amount) and drop stale
    # file cache, which actually lowers RAM usage without killing anything.
    local amount="${1:-268435456}"  # capped request, default 256 MiB
    local force="${2:-0}"
    local total_kb available_kb threshold_kb
    if [ "$force" != "1" ]; then
        total_kb=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null)
        available_kb=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo 2>/dev/null)
        [[ "$total_kb" =~ ^[0-9]+$ && "$available_kb" =~ ^[0-9]+$ ]] || return 0
        threshold_kb=$(( total_kb / 10 ))
        [ "$threshold_kb" -lt 524288 ] && threshold_kb=524288
        [ "$available_kb" -ge "$threshold_kb" ] && return 0
    fi

    local f
    for f in /sys/fs/cgroup/user.slice/memory.reclaim \
             /sys/fs/cgroup/user.slice/user-*.slice/memory.reclaim \
             /sys/fs/cgroup/user.slice/user-*.slice/session-*.scope/memory.reclaim \
             /sys/fs/cgroup/user.slice/user-*.slice/user@*/app.slice/*.scope/memory.reclaim; do
        [ -n "$f" ] || continue
        if [ -w "$f" ] && echo "$amount" > "$f" 2>/dev/null; then
            return 0
        fi
    done
    return 0
}

# ── GPU profile, Wi-Fi power save and battery charge limit ───────────────────

# Keep the GPU profile tied to the active power mode, including changes made
# from the battery icon / KDE Powerdevil instead of Cortex's own buttons.
# Older versions saved "gpu_follows_mode": false; that stale preference is
# ignored so every power mode change moves the GPU profile too.
_apply_gpu_profile() {
    local mode="$1" profile=""
    [ -x /usr/lib/raptor/gpu-detect.sh ] || return 0
    case "$mode" in
        performance)  profile="performance" ;;
        balanced)     profile="balanced" ;;
        power_saving) profile="powersave" ;;
        *) return 0 ;;
    esac
    rm -f /etc/raptor-force-extreme /etc/raptor-force-performance \
          /etc/raptor-force-powersave /etc/raptor-force-balanced 2>/dev/null || true
    : > "/etc/raptor-force-$profile" 2>/dev/null || return 0
    timeout 45s /usr/lib/raptor/gpu-detect.sh >/dev/null 2>&1 || true
}

# Apply 802.11 power save at runtime. Performance mode turns it off so Steam
# downloads and games do not stall on beacon sleep; Power Saving turns it back
# on for battery life. NetworkManager's connection default stays untouched.
_apply_wifi_power_save() {
    local state="$1" net dev
    command -v iw >/dev/null 2>&1 || return 0
    for net in /sys/class/net/*; do
        [ -d "$net/wireless" ] || continue
        dev=$(basename "$net")
        timeout 3s iw dev "$dev" set power_save "$state" >/dev/null 2>&1 || true
    done
}

_battery_dirs() {
    local bat type
    for bat in /sys/class/power_supply/*; do
        [ -d "$bat" ] || continue
        type="$(cat "$bat/type" 2>/dev/null || true)"
        if [ "${type,,}" = "battery" ]; then
            printf '%s\n' "$bat"
            continue
        fi
        case "${bat##*/}" in
            BAT*|battery)
                if [ -z "$type" ] || [ "${type,,}" = "battery" ]; then
                    printf '%s\n' "$bat"
                fi
                ;;
        esac
    done
}

_threshold_end_path() {
    local bat="$1" path
    for path in "$bat/charge_control_end_threshold" \
                "$bat/charge_stop_threshold" \
                "$bat/stop_charge_threshold"; do
        [ -e "$path" ] && { printf '%s\n' "$path"; return 0; }
    done
    return 1
}

_threshold_start_path() {
    local bat="$1" path
    for path in "$bat/charge_control_start_threshold" \
                "$bat/charge_start_threshold" \
                "$bat/start_charge_threshold"; do
        [ -e "$path" ] && { printf '%s\n' "$path"; return 0; }
    done
    return 1
}

_threshold_device() {
    local bat
    while IFS= read -r bat; do
        [ -n "$bat" ] || continue
        if _threshold_end_path "$bat" >/dev/null; then
            printf '%s\n' "$bat"
            return 0
        fi
    done < <(_battery_dirs)
    return 1
}

# Lenovo, Acer and Samsung expose a fixed battery-care switch on the
# platform device instead of a percentage threshold on the battery.
_vendor_device() {
    local path
    for path in /sys/bus/platform/devices/*/conservation_mode \
                /sys/bus/platform/devices/*/health_mode \
                /sys/bus/platform/devices/*/battery_life_extender; do
        [ -e "$path" ] && { printf '%s\n' "$path"; return 0; }
    done
    return 1
}


# Charger Bypass is built in and on by default. The battery charges to 100%,
# then charging stops and the laptop runs from the charger instead of cycling
# the battery. It is applied on every boot, on every power mode change, and
# re-applied by a timer because some embedded controllers reset the control
# after resume or after the charger is plugged back in. The on/off switch is
# stored in /etc/raptor/charger-bypass.conf. There is deliberately no
# /etc/raptor/charge-limit.conf: older versions wrote one, and it is ignored.
#
# It uses the kernel charge_behaviour control (inhibit-charge or
# inhibit-charge-awake) where available, a percentage charge threshold on
# other laptops, or a fixed vendor battery-care mode (Lenovo conservation
# mode, Acer health mode, Samsung battery life extender). A fixed mode stops
# charging at the laptop's own lower limit (often 60% or 80%), so it is
# switched on only at 100% and off again at 95% or below. That keeps the
# rule the same on every laptop: charge to 100%, stop charging, run from the
# charger. If firmware drains the battery while the mode is on, the
# 60-second timer switches the mode off again at 95%.
CHARGE_FULL_PERCENT=100
CHARGE_HOLD_PERCENT=99
CHARGE_RESUME_PERCENT=95
CHARGER_BYPASS_CONF="/etc/raptor/charger-bypass.conf"

_ac_online() {
    local p type
    for p in /sys/class/power_supply/*; do
        [ -d "$p" ] || continue
        type="$(cat "$p/type" 2>/dev/null || true)"
        case "${type,,}" in
            mains|usb|usb_c|usb_pd|usb_pd_drp|usb_dcp|usb_cdp|usb_aca|wireless) ;;
            *)
                case "${p##*/}" in
                    AC*|ADP*|ACAD*) ;;
                    *) continue ;;
                esac
                ;;
        esac
        [ "$(cat "$p/online" 2>/dev/null | tr -d '[:space:]')" = "1" ] && return 0
    done
    return 1
}

# Read the active value ("active") or a stop value ("stop") from
# charge_behaviour: "[auto] inhibit-charge force-discharge".
_behaviour_token() {
    local file="$1" mode="$2" raw token fallback=""
    local -a tokens=()
    IFS=$' \t\n' read -r -a tokens < "$file" 2>/dev/null || return 1
    for raw in "${tokens[@]}"; do
        token="${raw#[}"
        token="${token%]}"
        if [ "$mode" = "active" ]; then
            if [ "$raw" != "$token" ]; then
                printf '%s' "$token"
                return 0
            fi
            continue
        fi
        case "$token" in
            inhibit-charge)
                printf '%s' "$token"
                return 0
                ;;
            inhibit-charge-awake)
                fallback="$token"
                ;;
        esac
    done
    if [ "$mode" = "active" ]; then
        # Some simple drivers and test doubles show one plain value.
        raw="$(tr -d '[:space:]' < "$file" 2>/dev/null || true)"
        case "$raw" in
            auto|inhibit-charge|inhibit-charge-awake|force-discharge)
                printf '%s' "$raw"
                return 0
                ;;
        esac
        return 1
    fi
    [ -n "$fallback" ] || return 1
    printf '%s' "$fallback"
}

# Return the first battery directory that offers a kernel charge stop.
_behaviour_device() {
    local bat file
    while IFS= read -r bat; do
        file="$bat/charge_behaviour"
        [ -r "$file" ] || continue
        if _behaviour_token "$file" stop >/dev/null; then
            printf '%s\n' "$bat"
            return 0
        fi
    done < <(_battery_dirs)
    return 1
}

_write_behaviour() {
    local bat="$1" want="$2" file="$1/charge_behaviour" got
    printf '%s\n' "$want" > "$file" 2>/dev/null || return 1
    got=$(_behaviour_token "$file" active || true)
    [ "$got" = "$want" ] && return 0
    case "$want:$got" in
        inhibit-charge:inhibit-charge-awake|inhibit-charge-awake:inhibit-charge)
            return 0
            ;;
    esac
    return 1
}

_charger_bypass_enabled() {
    if [ -r "$CHARGER_BYPASS_CONF" ] && \
       grep -q '^[[:space:]]*enabled[[:space:]]*=[[:space:]]*0[[:space:]]*$' \
           "$CHARGER_BYPASS_CONF" 2>/dev/null; then
        printf '0'
    else
        printf '1'
    fi
}

_charger_bypass_set_enabled() {
    local value="$1" dir tmp
    case "$value" in 0|1) ;; *) return 2 ;; esac
    dir="$(dirname "$CHARGER_BYPASS_CONF")"
    mkdir -p "$dir" || return 1
    tmp="$(mktemp "$dir/.charger-bypass.XXXXXX")" || return 1
    if ! printf 'enabled=%s\n' "$value" > "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    chmod 0644 "$tmp" 2>/dev/null || true
    if ! mv -f "$tmp" "$CHARGER_BYPASS_CONF"; then
        rm -f "$tmp"
        return 1
    fi
}

_read_uint() {
    local raw
    raw=$(tr -d '[:space:]' < "$1" 2>/dev/null || true)
    [[ "$raw" =~ ^[0-9]+$ ]] || return 1
    printf '%s' "$raw"
}

_write_value() {
    local file="$1" value="$2" got
    got=$(tr -d '[:space:]' < "$file" 2>/dev/null || true)
    [ "$got" = "$value" ] && return 0
    printf '%s\n' "$value" > "$file" 2>/dev/null || return 1
    got=$(tr -d '[:space:]' < "$file" 2>/dev/null || true)
    [ "$got" = "$value" ]
}

# Put one battery's percentage thresholds in the normal charging state:
# charge to 100%, recharge at 95% or below. Returns 1 if the end threshold
# rejects the write.
_threshold_charge_to_full() {
    local end="$1" start="$2" failed=0
    _write_value "$end" "$CHARGE_FULL_PERCENT" || failed=1
    if [ -n "$start" ]; then
        _write_value "$start" "$CHARGE_RESUME_PERCENT" || true
    fi
    [ "$failed" = "0" ]
}

# At 100%, stop charging and let the charger power the laptop: set the end
# threshold one point below full. The battery keeps its charge until it
# reaches the resume point.
_threshold_hold_full() {
    local end="$1" start="$2"
    if [ -n "$start" ]; then
        # The start threshold must stay below the end threshold.
        _write_value "$start" "$CHARGE_RESUME_PERCENT" || true
    fi
    _write_value "$end" "$CHARGE_HOLD_PERCENT"
}

# Return 0 when the battery is full: 100%, or 99% or more (or an unreadable
# capacity) with the controller reporting Full or Not charging.
_battery_full() {
    local bat="$1" cap status
    cap=$(_read_uint "$bat/capacity" || true)
    if [[ -n "$cap" ]] && [ "$cap" -ge "$CHARGE_FULL_PERCENT" ]; then
        return 0
    fi
    status=$(cat "$bat/status" 2>/dev/null || true)
    status=${status,,}
    case "$status" in
        full|"not charging") ;;
        *) return 1 ;;
    esac
    [ -z "$cap" ] || [ "$cap" -ge "$CHARGE_HOLD_PERCENT" ]
}

# Apply the policy to one battery with percentage charge thresholds.
_threshold_bypass_policy() {
    local bat="$1" enabled="$2" ac="$3" end start cur cap status
    end=$(_threshold_end_path "$bat" || true)
    [ -n "$end" ] || return 0
    start=$(_threshold_start_path "$bat" || true)
    if [ "$enabled" != "1" ] || [ "$ac" != "1" ]; then
        _threshold_charge_to_full "$end" "$start"
        return $?
    fi
    if _battery_full "$bat"; then
        _threshold_hold_full "$end" "$start"
        return $?
    fi
    cap=$(_read_uint "$bat/capacity" || true)
    if [[ -n "$cap" ]] && [ "$cap" -le "$CHARGE_RESUME_PERCENT" ]; then
        _threshold_charge_to_full "$end" "$start"
        return $?
    fi
    # Between the resume point and full: stay bypassed unless the controller
    # has started charging again; otherwise let it charge to 100%.
    cur=$(_read_uint "$end" || true)
    status=$(cat "$bat/status" 2>/dev/null || true)
    status=${status,,}
    if [ "$cur" = "$CHARGE_HOLD_PERCENT" ] && [ "$status" != "charging" ]; then
        return 0
    fi
    _threshold_charge_to_full "$end" "$start"
}

# Apply the policy to one battery with a kernel charge_behaviour stop value.
_behaviour_bypass_policy() {
    local bat="$1" enabled="$2" ac="$3" file active stop cap inhibited=0
    file="$bat/charge_behaviour"
    active=$(_behaviour_token "$file" active || true)
    stop=$(_behaviour_token "$file" stop || true)
    case "$active" in
        inhibit-charge|inhibit-charge-awake) inhibited=1 ;;
    esac
    if [ "$enabled" != "1" ] || [ "$ac" != "1" ]; then
        # Off or on battery: allow normal charging.
        [ "$inhibited" = "1" ] || return 0
        _write_behaviour "$bat" auto
        return $?
    fi
    if [ "$inhibited" = "1" ]; then
        # Already bypassed: charge again once the battery reaches the resume
        # point.
        cap=$(_read_uint "$bat/capacity" || true)
        if [[ -n "$cap" ]] && [ "$cap" -le "$CHARGE_RESUME_PERCENT" ]; then
            _write_behaviour "$bat" auto
            return $?
        fi
        return 0
    fi
    [ -n "$stop" ] || return 1
    if _battery_full "$bat"; then
        _write_behaviour "$bat" "$stop"
        return $?
    fi
    # Not full yet: let the battery charge to 100%. Clear a leftover
    # force-discharge value so it can charge.
    case "$active" in
        force-discharge|force-discharge-awake)
            _write_behaviour "$bat" auto
            return $?
            ;;
    esac
    return 0
}

# Apply the policy to a fixed vendor battery-care mode. The mode stops
# charging at the laptop's own lower limit (often 60% or 80%), so it is
# turned on only at 100% and turned off at 95% or below. That follows the
# same rule as the other controls: charge to 100%, stop charging, run from
# the charger. Returns 1 if the controller rejects a write.
_vendor_bypass_policy() {
    local vendor="$1" enabled="$2" ac="$3" bat cap status cur
    local seen=0 any_cap=0 all_full=1 any_low=0 any_charging=0
    if [ "$enabled" != "1" ] || [ "$ac" != "1" ]; then
        _write_value "$vendor" 0
        return $?
    fi
    # The vendor switch is shared by all batteries, so check every battery.
    while IFS= read -r bat; do
        [ -n "$bat" ] || continue
        cap=$(_read_uint "$bat/capacity" || true)
        status=$(cat "$bat/status" 2>/dev/null || true)
        status=${status,,}
        [ -n "$cap" ] || [ -n "$status" ] || continue
        seen=1
        [ -n "$cap" ] && any_cap=1
        _battery_full "$bat" || all_full=0
        if [[ -n "$cap" ]] && [ "$cap" -le "$CHARGE_RESUME_PERCENT" ]; then
            any_low=1
        elif [ -z "$cap" ] && [ "$status" = "discharging" ]; then
            # Without a percentage, a draining battery is the only sign
            # that charging must start again.
            any_low=1
        fi
        case "$status" in
            charging) any_charging=1 ;;
        esac
    done < <(_battery_dirs)
    if [ "$seen" != "1" ]; then
        # No battery reading: do not leave a mode that stops below full on.
        _write_value "$vendor" 0
        return $?
    fi
    if [ "$all_full" = "1" ]; then
        _write_value "$vendor" 1
        return $?
    fi
    if [ "$any_low" = "1" ]; then
        _write_value "$vendor" 0
        return $?
    fi
    # Between the resume point and full: stay stopped once the mode is on,
    # unless a battery is charging again. Without a percentage reading the
    # mode is never held, so a stale setting cannot stop a low battery.
    cur=$(_read_uint "$vendor" || true)
    if [ "$cur" = "1" ] && [ "$any_charging" = "0" ] && \
       [ "$any_cap" = "1" ]; then
        return 0
    fi
    _write_value "$vendor" 0
}

# Apply the Charger Bypass policy. Each battery uses its own charge_behaviour
# or percentage threshold control; a fixed vendor battery-care mode is the
# fallback when no battery exposes either. Returns 1 if a controller rejects
# a write.
_apply_charger_bypass_policy() {
    local enabled ac=0 bat file managed=0 failed=0 vendor
    enabled=$(_charger_bypass_enabled)
    _ac_online && ac=1
    while IFS= read -r bat; do
        [ -n "$bat" ] || continue
        file="$bat/charge_behaviour"
        if [ -r "$file" ] && _behaviour_token "$file" stop >/dev/null; then
            managed=1
            # A percentage threshold on the same battery must not hold it
            # below 100%; bypass uses charge_behaviour here.
            if _threshold_end_path "$bat" >/dev/null; then
                _threshold_charge_to_full \
                    "$(_threshold_end_path "$bat" || true)" \
                    "$(_threshold_start_path "$bat" || true)" || failed=1
            fi
            _behaviour_bypass_policy "$bat" "$enabled" "$ac" || failed=1
        elif _threshold_end_path "$bat" >/dev/null; then
            managed=1
            _threshold_bypass_policy "$bat" "$enabled" "$ac" || failed=1
        fi
    done < <(_battery_dirs)
    if [ "$managed" = "1" ]; then
        [ "$failed" = "0" ]
        return
    fi
    # Fixed vendor battery-care mode: used only when no battery exposes
    # charge_behaviour or a percentage threshold. The switch stays off while
    # charging to 100%, turns on at 100% to stop charging, and turns off
    # again at 95% or below.
    vendor=$(_vendor_device || true)
    if [ -n "$vendor" ]; then
        _vendor_bypass_policy "$vendor" "$enabled" "$ac"
        return $?
    fi
    return 0
}

_apply_saved_charge_limit() {
    _apply_charger_bypass_policy >/dev/null 2>&1 || true
}

_charge_limit_status() {
    local path current="" capacity="" status="" supported=0 bat enabled
    bat=$(_threshold_device || true)
    if [ -n "$bat" ]; then
        supported=1
        path=$(_threshold_end_path "$bat" || true)
        [ -n "$path" ] && \
            current=$(tr -d '[:space:]' < "$path" 2>/dev/null || true)
    fi
    if _behaviour_device >/dev/null || _vendor_device >/dev/null; then
        supported=1
    fi
    [ -n "$bat" ] || bat=$(_battery_dirs | head -1)
    if [ -n "$bat" ]; then
        capacity=$(cat "$bat/capacity" 2>/dev/null | tr -d '[:space:]')
        status=$(cat "$bat/status" 2>/dev/null | tr -d '[:space:]')
    fi
    enabled=$(_charger_bypass_enabled)
    echo "supported=$supported current=${current:-none} limit=$CHARGE_FULL_PERCENT bypass=$enabled capacity=${capacity:-0} status=${status:-Unknown}"
}

# FIX: clear Powerdevil session action so switching to power-saver
# doesn't trigger a logout/suspend. Patches every user's config and
# tells the running daemon to reload.
# Powerdevil owns lid, idle, suspend and button actions. Cortex must never
# rewrite a user's power-management configuration or disable their sleep policy.

case "$ACTION" in
    # ── RAM optimization flags ─────────────────────────────────────────────
    0|1|2|3|4|5|6|7|8)
        DO_CACHE="${1:-0}";  DO_COMPACT="${2:-0}"; DO_ZRAM="${3:-0}"
        DO_OOM="${4:-0}";    DO_DEEP="${5:-0}";    DO_SWAP="${6:-0}"
        DO_THP="${7:-0}";    DO_CPU="${8:-0}"
        # DO_DEEP=1 is the manual forced reclaim (15% of RAM, capped at 2 GiB).

        if [ "$DO_CACHE" = "1" ]; then
            # Keep useful file/game caches; reclaim only under real pressure.
            _reclaim_user_slice 268435456
        fi
        [ "$DO_COMPACT" = "1" ] && echo 1 > /proc/sys/vm/compact_memory 2>/dev/null || true
        if [ "$DO_ZRAM" = "1" ] && [ -w /sys/block/zram0/recompress ]; then
            # Recompress a bounded number of idle pages only. No backing device
            # is configured, so writeback is deliberately never requested.
            echo all > /sys/block/zram0/idle 2>/dev/null || true
            echo "type=idle max_pages=1024" > /sys/block/zram0/recompress 2>/dev/null || true
        fi
        if [ "$DO_OOM" = "1" ]; then
            # Keep the desktop shell, file manager and audio server alive under
            # memory pressure on both Plasma and Xfce. Prefer reclaiming tabs
            # and chat windows over the session itself.
            for proc in plasmashell kwin_wayland kwin_x11 ksmserver kded6 \
                        xfce4-session xfwm4 xfce4-panel xfdesktop \
                        Thunar pipewire pipewire-pulse wireplumber; do
                for pid in $(pgrep -x "$proc" 2>/dev/null || true); do
                    echo -800 > /proc/$pid/oom_score_adj 2>/dev/null || true
                done
            done
            for proc in chrome chromium brave firefox firefox-bin \
                        brave-browser google-chrome chromium-browse microsoft-edge \
                        msedge vivaldi-bin vivaldi-stable opera zen zen-bin floorp \
                        floorp-bin waterfox waterfox-bin librewolf librewolf-bin \
                        discord vesktop equibop goofcord spotify slack element \
                        telegram-deskto signal-desktop thunderbird; do
                for pid in $(pgrep -x "$proc" 2>/dev/null || true); do
                    echo 300 > /proc/$pid/oom_score_adj 2>/dev/null || true
                done
            done
        fi
        if [ "$DO_DEEP" = "1" ]; then
            # Manual Quick Optimize: force a capped reclaim of this user's
            # cold pages into zram, even when RAM is not under pressure.
            # Target 15% of installed RAM, between 1 GiB and 2 GiB, so a
            # large idle cache actually drops while the request stays bounded.
            total_kb=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null)
            [[ "$total_kb" =~ ^[0-9]+$ ]] || total_kb=8388608
            target_mb=$(( total_kb / 1024 * 15 / 100 ))
            [ "$target_mb" -lt 1024 ] && target_mb=1024
            [ "$target_mb" -gt 2048 ] && target_mb=2048
            _reclaim_user_slice $(( target_mb * 1024 * 1024 )) 1
        fi
        if [ "$DO_SWAP" = "1" ]; then
            # Do not temporarily rewrite global swappiness; ask the kernel for
            # bounded reclaim only if the same low-memory threshold is crossed.
            _reclaim_user_slice 536870912
        fi
        if [ "$DO_THP" = "1" ]; then
            echo madvise       > /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || true
            echo defer+madvise > /sys/kernel/mm/transparent_hugepage/defrag  2>/dev/null || true
        fi
        # CPU boost is controlled by power-profiles-daemon, never by Cortex's
        # memory-optimization path.
        ;;

    # ── Per-mode kernel tuning ─────────────────────────────────────────────
    set-mode)
        MODE="${2:-balanced}"
        case "$MODE" in
            power_saving|balanced|performance) ;;
            *) echo "Invalid Cortex mode: $MODE" >&2; exit 2 ;;
        esac

        # CPU policy is deliberately owned by power-profiles-daemon (PPD).
        # KDE Powerdevil's battery slider and Cortex both talk to that same
        # service. Cortex must not write scaling_governor, EPP, boost, or
        # scaling_max_freq directly: doing so races PPD and makes the tray
        # profile appear stuck or immediately revert. The mode below selects
        # the matching PPD profile; Cortex only tunes independent devices.
        command -v powerprofilesctl >/dev/null 2>&1 || {
            echo "powerprofilesctl is required; refusing to apply a partial power mode" >&2
            exit 1
        }

        case "$MODE" in
            power_saving) PPD_PROFILE="power-saver" ;;
            balanced)     PPD_PROFILE="balanced" ;;
            performance)  PPD_PROFILE="performance" ;;
        esac
        # Fail before touching device/kernel settings if the requested profile
        # is not exposed by this machine's power-profiles-daemon backend.
        if ! timeout 10s powerprofilesctl set "$PPD_PROFILE"; then
            echo "Unable to activate power profile '$PPD_PROFILE'; check supported profiles and power-profiles-daemon" >&2
            exit 1
        fi
        ACTUAL_PROFILE="$(timeout 5s powerprofilesctl get 2>/dev/null)" || {
            echo "Could not verify the active Power Profiles selection" >&2
            exit 1
        }
        if [ "$ACTUAL_PROFILE" != "$PPD_PROFILE" ]; then
            echo "Power Profiles mismatch: requested $PPD_PROFILE, active $ACTUAL_PROFILE" >&2
            exit 1
        fi

        case "$MODE" in
            power_saving)
                # Leave all Powerdevil idle, suspend, lid and button settings
                # untouched; the desktop power manager owns those actions.
                # Higher swappiness lets zstd ZRAM absorb cold pages instead of
                # waking the SSD, which saves more energy than it costs.
                echo 150  > /proc/sys/vm/swappiness                2>/dev/null || true
                _apply_wifi_power_save on
                echo 5    > /proc/sys/vm/dirty_ratio               2>/dev/null || true
                echo 2    > /proc/sys/vm/dirty_background_ratio    2>/dev/null || true
                # Conservative writeback intervals avoid large dirty-page buildup
                # and long flush bursts while retaining reasonable idle periods.
                echo 5000  > /proc/sys/vm/dirty_writeback_centisecs 2>/dev/null || true
                echo 30000 > /proc/sys/vm/dirty_expire_centisecs    2>/dev/null || true
                # Avoid legacy laptop_mode write deferral on modern NVMe systems.
                echo 0 > /proc/sys/vm/laptop_mode 2>/dev/null || true

                # PPD owns CPU governor, boost, EPP, frequency limits, and
                # firmware platform profile so KDE's battery slider stays live.
                echo never > /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || true

                _apply_pcie_aspm       powersave
                _apply_nvme_power      auto
                _apply_usb_autosuspend 1
                _apply_runtime_pm      auto
                _apply_sata_link_power min_power
                # Power saving: let idle HDA codecs and the controller suspend.
                # PipeWire opens the device again on play, so audio still works;
                # only an idle sound card draws less power.
                _apply_audio_powersave 1
                echo Y > /sys/module/snd_hda_intel/parameters/power_save_controller 2>/dev/null || true

                # Do not wake the CPU for background huge-page compaction or
                # proactive memory compaction while on battery. On-demand
                # compaction still runs if memory really fragments.
                echo 0 > /sys/kernel/mm/transparent_hugepage/khugepaged/defrag 2>/dev/null || true
                echo 0 > /proc/sys/vm/compaction_proactiveness 2>/dev/null || true
                echo 200 > /proc/sys/vm/vfs_cache_pressure 2>/dev/null || true

                # Network device runtime PM: powers down NIC hardware between packets.
                # Does NOT disconnect WiFi, the driver keeps the association alive;
                # only the radio hardware powers down during idle periods.
                _apply_net_runtime_pm auto

                # NetworkManager's normal Wi-Fi power-save default is retained.
                # Users with adapter-specific reconnect/latency problems can opt in
                # to disabling it from Settings → Wi-Fi Compatibility. That workaround
                # is not forced globally because it can reduce laptop battery life.
                # BlueZ continues to own Bluetooth link policy.

                # Display backlight is deliberately NOT touched here. This used to write
                # 50% of max straight into /sys/class/backlight every time the mode was
                # applied (boot, plug/unplug) and never restored it: it overrode the
                # user's chosen brightness, desynced KDE PowerDevil (so the brightness
                # keys and slider acted on a stale value) and left the screen dim after
                # leaving power-saving. PowerDevil already dims on battery per the
                # user's own Plasma power settings.

                ;;

            balanced)
                # ZRAM is fast compressed RAM; allow it to absorb cold pages
                # before the system approaches OOM on low-memory machines.
                echo 150  > /proc/sys/vm/swappiness                2>/dev/null || true
                # Follow the saved preference: off unless the user turned on
                # normal Wi-Fi power saving in Settings > Wi-Fi Compatibility.
                if [ -f "${RAPTOR_NM_CONF_DIR:-/etc/NetworkManager/conf.d}/91-raptor-wifi-powersave.conf" ] && \
                   grep -q 'powersave=3' "${RAPTOR_NM_CONF_DIR:-/etc/NetworkManager/conf.d}/91-raptor-wifi-powersave.conf" 2>/dev/null; then
                    _apply_wifi_power_save on
                else
                    _apply_wifi_power_save off
                fi
                echo 10   > /proc/sys/vm/dirty_ratio               2>/dev/null || true
                echo 5    > /proc/sys/vm/dirty_background_ratio    2>/dev/null || true
                echo 1500 > /proc/sys/vm/dirty_writeback_centisecs 2>/dev/null || true
                echo 1500 > /proc/sys/vm/dirty_expire_centisecs    2>/dev/null || true
                echo 0    > /proc/sys/vm/laptop_mode               2>/dev/null || true

                # PPD owns CPU and firmware policy; Balanced remains its
                # native profile rather than a second set of competing writes.
                echo madvise       > /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || true
                echo defer+madvise > /sys/kernel/mm/transparent_hugepage/defrag  2>/dev/null || true
                echo 1 > /sys/kernel/mm/transparent_hugepage/khugepaged/defrag 2>/dev/null || true
                echo 20 > /proc/sys/vm/compaction_proactiveness 2>/dev/null || true
                echo 200 > /proc/sys/vm/vfs_cache_pressure 2>/dev/null || true

                _apply_pcie_aspm       default
                _apply_nvme_power      auto
                _apply_usb_autosuspend 1
                _apply_runtime_pm      auto
                _apply_sata_link_power medium_power
                # Keep codec and controller awake in Balanced mode to avoid
                # power-state transitions during quiet audio or device wake-up.
                _apply_audio_powersave 0
                echo N > /sys/module/snd_hda_intel/parameters/power_save_controller 2>/dev/null || true
                _apply_net_runtime_pm on

                ;;

            performance)
                # Keep ZRAM available under pressure instead of forcing OOM.
                # Modest dirty-page limits avoid large flush bursts during play.
                # Wi-Fi power save is turned off for the lowest latency and
                # stall-free downloads; Power Saving turns it back on.
                _apply_wifi_power_save off
                echo 100 > /proc/sys/vm/swappiness                 2>/dev/null || true
                echo 10  > /proc/sys/vm/dirty_ratio                2>/dev/null || true
                echo 5   > /proc/sys/vm/dirty_background_ratio     2>/dev/null || true
                echo 500 > /proc/sys/vm/dirty_writeback_centisecs  2>/dev/null || true
                echo 500 > /proc/sys/vm/dirty_expire_centisecs     2>/dev/null || true
                echo 0   > /proc/sys/vm/laptop_mode                2>/dev/null || true

                # PPD owns CPU and firmware policy, including boost and EPP.
                # Restore audio controller and net PM to full power
                echo N > /sys/module/snd_hda_intel/parameters/power_save_controller                     2>/dev/null || true
                _apply_net_runtime_pm on
                echo 500 > /proc/sys/vm/dirty_writeback_centisecs  2>/dev/null || true
                echo 500 > /proc/sys/vm/dirty_expire_centisecs     2>/dev/null || true
                echo 0   > /proc/sys/vm/laptop_mode                2>/dev/null || true

                echo madvise       > /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || true
                echo defer+madvise > /sys/kernel/mm/transparent_hugepage/defrag  2>/dev/null || true
                echo 1 > /sys/kernel/mm/transparent_hugepage/khugepaged/defrag 2>/dev/null || true
                echo 20 > /proc/sys/vm/compaction_proactiveness 2>/dev/null || true
                echo 100 > /proc/sys/vm/vfs_cache_pressure 2>/dev/null || true

                _apply_pcie_aspm       performance
                _apply_nvme_power      on
                _apply_usb_autosuspend 0
                _apply_runtime_pm      on
                _apply_sata_link_power max_performance
                _apply_audio_powersave 0

                # Avoid cache drops and memory compaction on mode switches:
                # both can cause avoidable I/O or CPU spikes during game launch.
                ;;
        esac
        # The battery icon's power profile and Cortex's own buttons go through
        # this same path, so GPU and battery settings always follow the mode.
        _apply_saved_charge_limit
        _apply_gpu_profile "$MODE"
        # Keep Game Mode's optional background trim in step when the profile
        # is changed outside Cortex (for example from the battery icon): pause
        # selected indexers in Performance and resume them when leaving it.
        if [ "$MODE" = "performance" ]; then
            "$0" trim-background >/dev/null 2>&1 || true
        else
            "$0" restore-background >/dev/null 2>&1 || true
        fi
        ;;

    # ── Background trimming for gaming ─────────────────────────────────────
    trim-background)
        # Idempotent: Cortex's button, manual Performance mode and GameMode's
        # start hook can all arrive for the same session. Never overwrite the
        # first session's restore list or a process could remain SIGSTOP'd.
        if [ -f "$GAME_MODE_MARKER" ]; then
            echo "Raptor Game Mode background trim is already active."
            exit 0
        fi
        # Pause only optional indexers selected in the Cortex UI. Never flush
        # caches, compact memory, stop irqbalance, or stop system services.
        touch "$GAME_MODE_MARKER"
        : > "$GAME_MODE_PROCS_FILE"
        for proc in "${BACKGROUND_PROCS[@]}"; do
            if { [ ! -f /etc/raptor/cortex-suspend.conf ] || grep -Fxq "$proc" /etc/raptor/cortex-suspend.conf; } &&
               pgrep -x "$proc" >/dev/null 2>&1; then
                /usr/lib/raptor/safe-signal STOP "$proc"
                printf '%s\n' "$proc" >> "$GAME_MODE_PROCS_FILE"
            fi
        done
        if [ -f /etc/raptor/cortex-suspend.conf ] && grep -Fxq "baloo_file" /etc/raptor/cortex-suspend.conf; then
            if balooctl6 suspend 2>/dev/null || balooctl suspend 2>/dev/null; then
                touch /run/raptor-game-mode-baloo-active
            fi
        fi
        # Only hold the CPU wake-latency constraint on AC; release on restore.
        rm -f /run/raptor-cpu-dma-latency-held
        if _on_ac && [ -w /dev/cpu_dma_latency ]; then
            (
                exec 9<>/dev/cpu_dma_latency
                echo 0x32 >&9
                touch /run/raptor-cpu-dma-latency-held
                while [ -f /run/raptor-cpu-dma-latency-held ] && _on_ac; do sleep 5; done
                rm -f /run/raptor-cpu-dma-latency-held
            ) &>/dev/null &
            disown
        fi
        ;;

    # ── Background restoration after gaming ────────────────────────────────
    wifi-powersave)
        # Adapter-specific compatibility workaround. Keep upstream power-save
        # and scan-MAC defaults unless the user explicitly opts out in Cortex.
        MODE="${2:-}"
        CONF_DIR="${RAPTOR_NM_CONF_DIR:-/etc/NetworkManager/conf.d}"
        CONF="$CONF_DIR/91-raptor-wifi-powersave.conf"
        BACKUP="$(mktemp)"
        HAD_CONFIG=0
        if [ -f "$CONF" ]; then
            cp -a "$CONF" "$BACKUP"
            HAD_CONFIG=1
        fi
        case "$MODE" in
            disable)
                install -d -m 0755 "$CONF_DIR"
                TMP_CONF="$(mktemp "$CONF_DIR/.raptor-wifi-powersave.XXXXXX")"
                printf '[connection]\nwifi.powersave=2\n' > "$TMP_CONF"
                chmod 0644 "$TMP_CONF"
                mv -f "$TMP_CONF" "$CONF"
                ;;
            default)
                # The image now ships wifi.powersave=2 (off) as the global
                # default so Steam downloads and games do not stall. Returning
                # to default power saving writes an explicit 3 here, which sorts
                # after the global file and restores battery-friendly power save.
                install -d -m 0755 "$CONF_DIR"
                TMP_CONF="$(mktemp "$CONF_DIR/.raptor-wifi-powersave.XXXXXX")"
                printf '[connection]\nwifi.powersave=3\n' > "$TMP_CONF"
                chmod 0644 "$TMP_CONF"
                mv -f "$TMP_CONF" "$CONF"
                ;;
            *)
                rm -f "$BACKUP"
                echo "Usage: cortex-helper wifi-powersave <disable|default>" >&2
                exit 2
                ;;
        esac
        if ! timeout 10s nmcli general reload conf; then
            if [ "$HAD_CONFIG" = "1" ]; then
                mv -f "$BACKUP" "$CONF"
            else
                rm -f "$CONF"
            fi
            timeout 10s nmcli general reload conf >/dev/null 2>&1 || true
            rm -f "$BACKUP"
            echo "NetworkManager could not reload its configuration; previous setting restored." >&2
            exit 1
        fi
        rm -f "$BACKUP"
        echo "Wi-Fi power-save preference saved. Reconnect to Wi-Fi for the active connection to adopt it."
        ;;

    restore-background)
        # A mode switch at boot must not send SIGCONT to unrelated processes.
        # Only restore work if this session actually entered Game Mode.
        if [ ! -f "$GAME_MODE_MARKER" ]; then
            rm -f /run/raptor-cpu-dma-latency-held "$GAME_MODE_PROCS_FILE"
            exit 0
        fi
        # Resume only process patterns recorded by this Game Mode session.
        if [ -f "$GAME_MODE_PROCS_FILE" ]; then
            while IFS= read -r proc; do
                [ -n "$proc" ] && /usr/lib/raptor/safe-signal CONT "$proc"
            done < "$GAME_MODE_PROCS_FILE"
            rm -f "$GAME_MODE_PROCS_FILE"
        fi
        if [ -f /run/raptor-game-mode-baloo-active ]; then
            balooctl6 resume 2>/dev/null || balooctl resume 2>/dev/null || true
            rm -f /run/raptor-game-mode-baloo-active
        fi
        # Release the AC-only CPU wake-latency constraint.
        rm -f /run/raptor-cpu-dma-latency-held "$GAME_MODE_MARKER"
        ;;

    charge-limit)
        SUB="${2:-status}"
        case "$SUB" in
            status)
                _charge_limit_status
                ;;
            apply-saved)
                _apply_saved_charge_limit
                ;;
            bypass-on|bypass-off)
                if [ "$SUB" = "bypass-on" ]; then
                    if ! _behaviour_device >/dev/null && \
                       ! _threshold_device >/dev/null && \
                       ! _vendor_device >/dev/null; then
                        echo "Could not change Charger Bypass: this battery exposes no charge control." >&2
                        exit 1
                    fi
                    VALUE=1
                else
                    VALUE=0
                fi
                OLD=$(_charger_bypass_enabled)
                if _charger_bypass_set_enabled "$VALUE" >/dev/null; then
                    if _apply_charger_bypass_policy >/dev/null 2>&1; then
                        echo "Charger Bypass ${SUB#bypass-}."
                        exit 0
                    fi
                    # The battery controller did not accept the change. Put
                    # the old setting back so the window and the config agree.
                    _charger_bypass_set_enabled "$OLD" >/dev/null 2>&1 || true
                    _apply_charger_bypass_policy >/dev/null 2>&1 || true
                    echo "Could not change Charger Bypass: the battery controller did not accept the change." >&2
                    exit 1
                fi
                echo "Could not change Charger Bypass: the setting could not be saved." >&2
                exit 1
                ;;
            *)
                echo "Usage: cortex-helper charge-limit <status|apply-saved|bypass-on|bypass-off>" >&2
                exit 2
                ;;
        esac
        ;;

    *)
        echo "Usage: cortex-helper [CACHE COMPACT ZRAM OOM DEEP SWAP THP CPU] | set-mode <power_saving|balanced|performance> | trim-background | restore-background | wifi-powersave <disable|default> | charge-limit <status|apply-saved|bypass-on|bypass-off>"
        exit 1
        ;;
esac
exit 0
EOF
chmod +x /usr/lib/raptor/cortex-helper

# ── Sudoers ───────────────────────────────────────────────────────────────────
mkdir -p /etc/sudoers.d
cat << 'EOF' > /etc/sudoers.d/raptor-cortex
ALL ALL=(root) NOPASSWD: /usr/lib/raptor/cortex-helper
EOF
chmod 440 /etc/sudoers.d/raptor-cortex || true
if command -v visudo >/dev/null 2>&1; then
    if ! visudo -cf /etc/sudoers.d/raptor-cortex; then
        echo "FATAL: /etc/sudoers.d/raptor-cortex is invalid, refusing to ship a" >&2
        echo "       broken rule set. sudo ignores a malformed drop-in entirely," >&2
        echo "       which would make every cortex-helper call fail for all users." >&2
        exit 1
    fi
else
    echo "WARNING: visudo unavailable, /etc/sudoers.d/raptor-cortex NOT validated" >&2
fi

# ── Apply the persisted mode at boot ──────────────────────────────────────────
# The GUI's "Apply selected mode on every boot" toggle only ever wrote
# ~/.config/raptor-cortex-mode; nothing read it at startup, so the mode was
# lost on every reboot and the CPU governor was instead set by gpu-detect.sh
# according to the *GPU profile*. This applies it.
cat << 'EOF' > /usr/lib/raptor/cortex-apply-boot-mode
#!/bin/bash
# Re-apply the user's persisted Raptor Cortex performance mode at login.
HELPER=${RAPTOR_CORTEX_HELPER:-/usr/lib/raptor/cortex-helper}
MODE_FILE="$HOME/.config/raptor-cortex-mode"
SETTINGS_FILE="$HOME/.config/raptor-cortex-settings.json"

# Respect the user's "apply mode on boot" preference. Default is on, matching
# the GUI's own default. Parsed without a JSON dependency.
if [ -f "$SETTINGS_FILE" ] && grep -q '"auto_apply_mode_on_boot"[[:space:]]*:[[:space:]]*false' "$SETTINGS_FILE"; then
    exit 0
fi

[ -f "$MODE_FILE" ] || exit 0
MODE=$(tr -d '[:space:]' < "$MODE_FILE")

# Only ever pass a known-good value to the helper.
case "$MODE" in
    power_saving|balanced|performance) ;;
    *) exit 0 ;;
esac

[ -x "$HELPER" ] || exit 0
sudo -n "$HELPER" set-mode "$MODE" >/dev/null 2>&1
EOF
chmod +x /usr/lib/raptor/cortex-apply-boot-mode

cat << 'EOF' > /usr/lib/systemd/user/raptor-cortex-mode.service
[Unit]
Description=Raptor Cortex, apply persisted power profile
# power-profiles-daemon is the sole CPU-policy owner; this user unit only
# applies the user's selected PPD profile after the desktop session starts.
After=graphical-session.target

[Service]
Type=oneshot
ExecStart=/usr/lib/raptor/cortex-apply-boot-mode
# A failure must not mark the user's session as failed.
SuccessExitStatus=0 1

[Install]
WantedBy=default.target
EOF

# ── Follow the battery icon / Powerdevil power profile ────────────────────────
# KDE Powerdevil and the battery icon change the active power profile through
# power-profiles-daemon, not through Cortex. This watcher notices every change
# and runs the same helper as Cortex's buttons, so CPU, GPU profile and device
# tuning always move together even when Cortex is closed.
cat << 'EOF' > /usr/lib/raptor/cortex-power-sync
#!/bin/bash
# Keep CPU and GPU profiles in sync with external power-profile changes.
HELPER=${RAPTOR_CORTEX_HELPER:-/usr/lib/raptor/cortex-helper}
SETTINGS_FILE="$HOME/.config/raptor-cortex-settings.json"
INTERVAL=${RAPTOR_POWER_SYNC_INTERVAL:-2}

[ -x "$HELPER" ] || exit 0

_mode_from_profile() {
    case "$1" in
        power-saver|power_saver) echo "power_saving" ;;
        balanced)    echo "balanced" ;;
        performance) echo "performance" ;;
        *) echo "" ;;
    esac
}

_read_profile() {
    local value=""
    if command -v powerprofilesctl >/dev/null 2>&1; then
        value=$(timeout 5s powerprofilesctl get 2>/dev/null || true)
    fi
    if [ -z "$value" ] && command -v busctl >/dev/null 2>&1; then
        value=$(timeout 5s busctl --system get-property net.hadess.PowerProfiles \
            /net/hadess/PowerProfiles net.hadess.PowerProfiles ActiveProfile \
            2>/dev/null | tr -d '"' | awk '{print $NF}' || true)
    fi
    if [ -z "$value" ] && command -v gdbus >/dev/null 2>&1; then
        value=$(timeout 5s gdbus call --system --dest net.hadess.PowerProfiles \
            --object-path /net/hadess/PowerProfiles --method \
            org.freedesktop.DBus.Properties.Get net.hadess.PowerProfiles \
            ActiveProfile 2>/dev/null | grep -oE 'power-saver|balanced|performance' | head -1 || true)
    fi
    printf '%s' "$value"
}

profile=$(_read_profile)
# An empty last mode makes the first pass apply the current profile, so the
# GPU profile is reconciled at login even when the power mode did not change.
last=""

while true; do
    sleep "$INTERVAL"
    profile=$(_read_profile)
    [ -n "$profile" ] || continue
    mode=$(_mode_from_profile "$profile")
    [ -n "$mode" ] || continue
    if [ "$mode" = "$last" ]; then
        continue
    fi
    if timeout 90s sudo -n "$HELPER" set-mode "$mode" >/dev/null 2>&1; then
        last="$mode"
        printf '%s\n' "$mode" > "$HOME/.config/raptor-cortex-mode" 2>/dev/null || true
    else
        # Keep the old mode so the next pass retries instead of leaving a
        # stale GPU/device profile after a transient failure.
        sleep 5
    fi
done
EOF
chmod +x /usr/lib/raptor/cortex-power-sync

cat << 'EOF' > /usr/lib/systemd/user/raptor-cortex-power-sync.service
[Unit]
Description=Raptor Cortex, sync CPU and GPU profiles with the power profile
After=graphical-session.target
PartOf=graphical-session.target

[Service]
Type=simple
ExecStart=/usr/lib/raptor/cortex-power-sync
Restart=on-failure
RestartSec=5

[Install]
WantedBy=default.target
EOF

# ── Built-in Charger Bypass (charge to 100%, then run from the charger) ──────
# Applies the policy on boot, and a timer re-applies it because some laptops
# reset the EC control after resume or after the charger is plugged back in.
# A failed write on unsupported hardware is a harmless no-op.
cat << 'EOF' > /usr/lib/systemd/system/raptor-charge-limiter.service
[Unit]
Description=Raptor OS Charger Bypass (charge to 100%, then run from the charger)
After=multi-user.target suspend.target hibernate.target

[Service]
Type=oneshot
ExecStart=/usr/lib/raptor/cortex-helper charge-limit apply-saved

[Install]
WantedBy=multi-user.target
EOF

cat << 'EOF' > /usr/lib/systemd/system/raptor-charge-limiter.timer
[Unit]
Description=Raptor OS, re-apply Charger Bypass

[Timer]
OnBootSec=30s
OnUnitActiveSec=60s
AccuracySec=10s

[Install]
WantedBy=timers.target
EOF

# ── Cortex suspend config ─────────────────────────────────────────────────────
mkdir -p /etc/raptor
cat << 'EOF' > /etc/raptor/cortex-suspend.conf
# Raptor Cortex, optional background work to pause during gaming.
# This includes indexers, thumbnail generation and KDE crash reporting.
# Audio, networking, Bluetooth, package management, storage maintenance,
# communications, and user applications remain available.
baloo_file
baloo_file_extractor
tracker-miner
tracker-store
tracker3
kio_thumbnail
zeitgeist
tumblerd
updatedb
mlocate
drkonqi
EOF

# -- Safe freeze / unfreeze helpers ---------------------------------------------
# Raptor used to SIGSTOP processes by *substring* name match. That froze things
# every KDE/GTK/Chromium app talks to (kded, kwalletd, kactivitymanagerd, gvfs),
# and froze single-instance apps (Firefox, Discord, Steam...) so that launching
# them again just handed off to the frozen copy: "all apps randomly fail to
# open". These helpers (1) refuse to freeze session-critical processes and
# (2) un-freeze anything left frozen.
mkdir -p /usr/lib/raptor
cat << 'EOF' > /usr/lib/raptor/safe-signal
#!/bin/bash
# usage: safe-signal STOP|CONT name [name]
# Matches the process *name* (comm) by prefix, never by substring or full
# command line. STOP is refused for session-critical processes.
SIG="${1:-}"; shift || true
case "$SIG" in STOP|CONT) ;; *) echo "usage: $0 STOP|CONT name" >&2; exit 2 ;; esac
PROTECTED=(kded kwalletd kactivitymanagerd kglobalaccel kwin plasma ksmserver
           krunner kscreen kio_ gvfs dbus systemd xdg- pipewire wireplumber
           pulseaudio polkit Xwayland sddm gamemode sudo pkexec bwrap flatpak
           steam pressure-vessel srt- raptor- python bash sh login
           firefox chrome chromium brave vivaldi opera msedge vesktop discord
           spotify telegram signal slack element thunderbird)
is_protected() { local p; for p in "${PROTECTED[@]}"; do [[ "$1" == "$p"* ]] && return 0; done; return 1; }
while read -r pid comm; do
    [[ -z "$pid" || "$pid" == "$$" || "$pid" == "$PPID" ]] && continue
    for pat in "$@"; do
        [[ -z "$pat" ]] && continue
        if [[ "$comm" == "${pat:0:15}"* ]]; then
            if [[ "$SIG" == STOP ]] && is_protected "$comm"; then break; fi
            kill -"$SIG" "$pid" 2>/dev/null || true
            break
        fi
    done
done < <(ps -eo pid=,comm=)
exit 0
EOF
chmod +x /usr/lib/raptor/safe-signal

cat << 'EOF' > /usr/lib/raptor/unfreeze
#!/bin/bash
# Resume critical apps immediately, then recover old Raptor freezes once per boot.
PROTECTED=(kded kwalletd kactivitymanagerd kglobalaccel kwin plasma ksmserver
           krunner kscreen gvfs dbus xdg- pipewire wireplumber pulseaudio
           polkit Xwayland firefox chrome chromium brave vivaldi opera msedge
           vesktop discord spotify telegram signal slack element thunderbird
           steam)
KNOWN=(baloo tracker akonadi kdeconnectd zeitgeist tumblerd updatedb mlocate
       snapd evolution gnome-software packagekitd drkonqi obexd pcscd
       cups-browsed colord plasma-geolocation kio_thumbnail)
[ -f /etc/raptor/cortex-suspend.conf ] && while IFS= read -r l; do
    [[ -z "$l" || "${l:0:1}" == "#" ]] || KNOWN+=("$l")
done < /etc/raptor/cortex-suspend.conf

gaming=0
# Do not undo an active Cortex or standalone gaming-trimmer session.
[ -e /run/raptor-game-mode-active ] && gaming=1
[ -e /run/raptor-gaming-trim-active ] && gaming=1
[ -e /run/raptor-cpu-dma-latency-held ] && gaming=1
if command -v gamemoded >/dev/null 2>&1 && gamemoded -s 2>/dev/null | grep -qi "is active"; then
    gaming=1
fi

match() {
    local c="$1" p
    shift
    for p in "$@"; do [[ "$c" == "${p:0:15}"* ]] && return 0; done
    return 1
}

need_root=0
LEGACY_STAMP="/run/raptor-unfreeze-legacy-recovered"
legacy_recovery=0
# Previous releases froze a broader list. Recover those processes once, after
# any active game ends; current Game Mode uses its own exact per-session list.
if [[ "$gaming" -eq 0 && ! -e "$LEGACY_STAMP" ]]; then
    legacy_recovery=1
fi

while read -r pid stat comm uid; do
    [[ "$stat" == T* ]] || continue
    if match "$comm" "${PROTECTED[@]}"; then
        kill -CONT "$pid" 2>/dev/null || true
    elif [[ "$legacy_recovery" -eq 1 ]] && match "$comm" "${KNOWN[@]}"; then
        if [[ "$uid" == "$(id -u)" ]]; then
            kill -CONT "$pid" 2>/dev/null || true
        else
            need_root=1
        fi
    fi
done < <(ps -eo pid=,stat=,comm=,uid=)

[[ "$legacy_recovery" -eq 1 ]] && touch "$LEGACY_STAMP"
[[ "$need_root" -eq 1 ]] && sudo -n /usr/lib/raptor/cortex-helper restore-background >/dev/null 2>&1
exit 0
EOF
chmod +x /usr/lib/raptor/unfreeze

cat << 'EOF' > /usr/lib/systemd/user/raptor-unfreeze.service
[Unit]
Description=Raptor: resume anything left frozen

[Service]
Type=oneshot
ExecStart=/usr/lib/raptor/unfreeze
EOF
cat << 'EOF' > /usr/lib/systemd/user/raptor-unfreeze.timer
[Unit]
Description=Raptor: periodically resume frozen apps and services

[Timer]
OnStartupSec=20
OnUnitActiveSec=2min
AccuracySec=15s

[Install]
WantedBy=timers.target
EOF
systemctl --global enable raptor-unfreeze.timer 2>/dev/null || true

# ── Gamemode hooks ────────────────────────────────────────────────────────────
cat << 'EOF' > /usr/lib/raptor/gamemode-desktop-start
#!/bin/bash
# Keep KDE quiet while a GameMode session is active. These are per-user
# settings and are restored to their exact previous values on gamemode-end.
set -u
# On 4/8 GB systems, close browsers and chat clients so the game gets the RAM.
# Cortex has a switch for this; the helper is a no-op when it is off.
/usr/lib/raptor/resource-game-trim start || true
STATE_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/raptor-game-mode-desktop"
mkdir -p "$STATE_DIR" || exit 0
[ -f "$STATE_DIR/active" ] && exit 0
touch "$STATE_DIR/active"

KREAD="$(command -v kreadconfig6 || command -v kreadconfig5 || true)"
KWRITE="$(command -v kwriteconfig6 || command -v kwriteconfig5 || true)"
QDBUS="$(command -v qdbus6 || command -v qdbus || true)"

if [[ -n "$KREAD" && -n "$KWRITE" ]]; then
    previous="$("$KREAD" --file kdeglobals --group KDE --key AnimationDurationFactor --default __raptor_unset__ 2>/dev/null || printf '__raptor_unset__')"
    printf '%s\n' "$previous" > "$STATE_DIR/animation-factor"
    "$KWRITE" --file kdeglobals --group KDE --key AnimationDurationFactor 0 2>/dev/null || true
    [[ -n "$QDBUS" ]] && "$QDBUS" org.kde.KWin /KWin reconfigure >/dev/null 2>&1 || true
fi

# Xfce: xfwm4 has no per-animation factor, but its compositor can be
# switched off for the game session (less GPU work, no vsync hitches on
# weak GPUs) and restored afterwards. Only runs where xfconf-query
# exists, so this is a no-op on Plasma.
if command -v xfconf-query >/dev/null 2>&1; then
    previous="$(xfconf-query -c xfwm4 -p /general/use_compositing 2>/dev/null || printf '__raptor_unset__')"
    printf '%s\n' "$previous" > "$STATE_DIR/compositing"
    xfconf-query -c xfwm4 -p /general/use_compositing -n -t bool -s false 2>/dev/null || true
fi

# Use the standard freedesktop notification inhibition API. It suppresses
# popups without stopping the notification daemon or discarding notifications.
if [[ -n "$QDBUS" ]]; then
    "$QDBUS" org.freedesktop.Notifications /org/freedesktop/Notifications \
        org.freedesktop.Notifications.Inhibit "Raptor Game Mode" "A game is active" \
        > "$STATE_DIR/notification-cookie" 2>/dev/null || true
fi
if [[ ! -s "$STATE_DIR/notification-cookie" ]] && command -v gdbus >/dev/null 2>&1; then
    gdbus call --session --dest org.freedesktop.Notifications \
        --object-path /org/freedesktop/Notifications \
        --method org.freedesktop.Notifications.Inhibit \
        "Raptor Game Mode" "A game is active" \
        > "$STATE_DIR/notification-cookie" 2>/dev/null || true
fi
exit 0
EOF
chmod +x /usr/lib/raptor/gamemode-desktop-start

cat << 'EOF' > /usr/lib/raptor/gamemode-desktop-end
#!/bin/bash
# Undo only the changes made by gamemode-desktop-start.
set -u
STATE_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/raptor-game-mode-desktop"
[[ -f "$STATE_DIR/active" ]] || exit 0
/usr/lib/raptor/resource-game-trim stop || true

QDBUS="$(command -v qdbus6 || command -v qdbus || true)"
if [[ -s "$STATE_DIR/notification-cookie" ]]; then
    cookie="$(cat "$STATE_DIR/notification-cookie")"
    # qdbus returns the integer directly; gdbus prints a tuple such as (uint32 4,).
    if [[ "$cookie" =~ uint32[[:space:]]+([0-9]+) ]]; then
        cookie="${BASH_REMATCH[1]}"
    else
        cookie="${cookie//[^0-9]/}"
    fi
    if [[ -n "$cookie" && -n "$QDBUS" ]]; then
        "$QDBUS" org.freedesktop.Notifications /org/freedesktop/Notifications \
            org.freedesktop.Notifications.UnInhibit "$cookie" >/dev/null 2>&1 || true
    elif [[ -n "$cookie" ]] && command -v gdbus >/dev/null 2>&1; then
        gdbus call --session --dest org.freedesktop.Notifications \
            --object-path /org/freedesktop/Notifications \
            --method org.freedesktop.Notifications.UnInhibit "$cookie" >/dev/null 2>&1 || true
    fi
fi

KWRITE="$(command -v kwriteconfig6 || command -v kwriteconfig5 || true)"
if [[ -n "$KWRITE" && -f "$STATE_DIR/animation-factor" ]]; then
    previous="$(cat "$STATE_DIR/animation-factor")"
    if [[ "$previous" == "__raptor_unset__" ]]; then
        "$KWRITE" --file kdeglobals --group KDE --key AnimationDurationFactor --delete 2>/dev/null || true
    else
        "$KWRITE" --file kdeglobals --group KDE --key AnimationDurationFactor "$previous" 2>/dev/null || true
    fi
    [[ -n "$QDBUS" ]] && "$QDBUS" org.kde.KWin /KWin reconfigure >/dev/null 2>&1 || true
fi

# Restore the xfwm4 compositor state saved by gamemode-desktop-start.
# Only runs where xfconf-query exists and a state file was written.
if command -v xfconf-query >/dev/null 2>&1 && [[ -f "$STATE_DIR/compositing" ]]; then
    previous="$(cat "$STATE_DIR/compositing")"
    if [[ "$previous" == "__raptor_unset__" ]]; then
        xfconf-query -c xfwm4 -p /general/use_compositing -r 2>/dev/null || true
    else
        xfconf-query -c xfwm4 -p /general/use_compositing -n -t bool -s "$previous" 2>/dev/null || true
    fi
fi
rm -rf "$STATE_DIR"
exit 0
EOF
chmod +x /usr/lib/raptor/gamemode-desktop-end

cat << 'EOF' > /usr/lib/raptor/gamemode-start
#!/bin/bash
# Fast Game Mode entry: keep notifications and desktop animations out of the
# way, save the current power profile, switch to Performance through the same
# Cortex helper as the UI (GPU profile, PCIe/NVMe, background trim), then
# pause only the optional background work selected in Raptor Cortex.
set -u
/usr/lib/raptor/gamemode-desktop-start || true
STATE_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/raptor-game-mode-desktop"
mkdir -p "$STATE_DIR" 2>/dev/null || true
previous=""
if command -v powerprofilesctl >/dev/null 2>&1; then
    previous="$(timeout 5s powerprofilesctl get 2>/dev/null || true)"
fi
if [ -z "$previous" ] && command -v busctl >/dev/null 2>&1; then
    previous="$(timeout 5s busctl --system get-property net.hadess.PowerProfiles \
        /net/hadess/PowerProfiles net.hadess.PowerProfiles ActiveProfile \
        2>/dev/null | tr -d '"' | awk '{print $NF}' || true)"
fi
if [ -z "$previous" ] && command -v gdbus >/dev/null 2>&1; then
    previous="$(timeout 5s gdbus call --system --dest net.hadess.PowerProfiles \
        --object-path /net/hadess/PowerProfiles --method \
        org.freedesktop.DBus.Properties.Get net.hadess.PowerProfiles ActiveProfile \
        2>/dev/null | grep -oE 'power-saver|balanced|performance' | head -1 || true)"
fi
[ -n "$previous" ] && printf '%s\n' "$previous" > "$STATE_DIR/power-profile" 2>/dev/null || true
# Always run the helper: it is idempotent and handles GPU profile, device
# tuning and the selected background trim, even if Performance was already
# the active power profile before the game started.
sudo -n /usr/lib/raptor/cortex-helper set-mode performance >/dev/null 2>&1 || true
exit 0
EOF
chmod +x /usr/lib/raptor/gamemode-start

cat << 'EOF' > /usr/lib/raptor/gamemode-end
#!/bin/bash
# Restore the power profile that was active before the game, the exact process
# set Cortex paused, and the desktop settings saved by gamemode-desktop-start.
set -u
STATE_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/raptor-game-mode-desktop"
previous=""
[ -r "$STATE_DIR/power-profile" ] && previous="$(tr -d '[:space:]' < "$STATE_DIR/power-profile" 2>/dev/null || true)"
restore_mode=""
case "$previous" in
    power-saver|power_saver) restore_mode="power_saving" ;;
    balanced)                 restore_mode="balanced" ;;
    performance)              restore_mode="performance" ;;
esac
if [ -n "$restore_mode" ]; then
    sudo -n /usr/lib/raptor/cortex-helper set-mode "$restore_mode" >/dev/null 2>&1 || true
fi
# set-mode restores background work for non-Performance modes and reapplies
# the trim for Performance. Only fall back to an explicit restore when the
# previous profile was unknown; never resume services while Performance is
# still the active mode.
if [ "$restore_mode" != "performance" ]; then
    sudo -n /usr/lib/raptor/cortex-helper restore-background >/dev/null 2>&1 || true
fi
/usr/lib/raptor/gamemode-desktop-end || true
exit 0
EOF
chmod +x /usr/lib/raptor/gamemode-end

# Enable the boot-mode unit for every user. This is what makes the GUI's
# "Apply selected mode on every boot" toggle actually do something; without
# the enable the unit exists but never runs and the mode resets on reboot.
systemctl --global enable raptor-cortex-mode.service raptor-cortex-power-sync.service 2>/dev/null || true
systemctl enable raptor-charge-limiter.service raptor-charge-limiter.timer 2>/dev/null || true

# GameMode's active configuration and hooks are written by
# raptor-gaming/install.sh to /etc/gamemode.ini. Do not create an unreferenced
# /etc/gamemode.d file that GameMode may never load.

# ── Python GUI ────────────────────────────────────────────────────────────────
cat << 'PYEOF' > /usr/bin/raptor-cortex
#!/usr/bin/env python3
"""Raptor Cortex v4.3, Unified memory & performance management for Raptor OS"""

import gi
gi.require_version("Gtk", "4.0")
gi.require_version("Adw", "1")
from gi.repository import Gtk, Adw, GLib

import shutil
import subprocess
import threading
import os
import sys
import time
import json
import uuid
import re

sys.path.insert(0, "/usr/lib/raptor")

CORTEX_CONFIG  = "/etc/raptor/cortex-suspend.conf"
HELPER         = "/usr/lib/raptor/cortex-helper"
MODE_STATE_FILE = os.path.expanduser("~/.config/raptor-cortex-mode")
CHARGER_BYPASS_CONF = "/etc/raptor/charger-bypass.conf"
CHARGE_FULL_PERCENT = 100
CHARGE_HOLD_PERCENT = 99
CHARGE_RESUME_PERCENT = 95
PLATFORM_DEVICES = "/sys/bus/platform/devices"
THRESHOLD_END_FILES = ("charge_control_end_threshold", "charge_stop_threshold",
                       "stop_charge_threshold")
VENDOR_CHARGE_FILES = {
    "conservation_mode": "battery conservation mode",
    "health_mode": "battery health mode",
    "battery_life_extender": "battery life extender",
}

# The memory policy 1-tap and the scheduled cleanup both apply. There are no
# manual switches any more: Cortex decides these itself so the user never has
# to understand kernel knobs to get a working boost.
#   cache  compact zram oom deep swap thp cpu
# caches: pressure-aware reclaim of the user's own apps only
# compact: skipped, it can stall the desktop with a CPU spike
# zram: bounded recompress of idle pages, no disk writeback
# oom: keep the desktop alive first, browsers last, on low-memory machines
# deep/swap: covered by the bounded pressure-aware reclaim above
AUTO_MEMORY_ARGS = ("1", "0", "1", "1", "0", "0", "0", "0")
# Manual Quick Optimize is allowed to swap cold app pages into zram (up to
# up to 2 GiB, 15% of RAM) and compact memory. Scheduled cleanup stays pressure-aware.
MANUAL_MEMORY_ARGS = ("1", "1", "1", "1", "1", "0", "0", "0")


def run_cortex_helper(*args, timeout=90):
    """Run the privileged helper with bounded wait and a uniform error result."""
    command = ["sudo", HELPER, *[str(arg) for arg in args]]
    try:
        return subprocess.run(command, capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired) as exc:
        return subprocess.CompletedProcess(command, 124, "", str(exc))

ALL_SERVICES = [
    # Only optional indexers, thumbnail generation, and the crash reporter
    # are paused automatically. User-facing apps, audio, networking, Bluetooth,
    # package tools, and device-management services remain available.
    ("Baloo file indexer",       "baloo_file"),
    ("Baloo extractor",          "baloo_file_extractor"),
    ("Tracker miner",            "tracker-miner"),
    ("Tracker store",            "tracker-store"),
    ("Tracker 3",                "tracker3"),
    ("Thumbnail generator",     "kio_thumbnail"),
    ("Zeitgeist daemon",         "zeitgeist"),
    ("Thumbnail service",        "tumblerd"),
    ("Locate database updater",  "updatedb"),
    ("Mlocate indexer",          "mlocate"),
    ("KDE crash handler",        "drkonqi"),
]

PERFORMANCE_MODES = {
    "power_saving": (
        "Power Saving",
        "Selects PPD Power Saver; tunes PCIe ASPM and NVMe for efficiency. KDE battery slider remains authoritative.",
        "battery-low-symbolic",
        "#f5c211",
    ),
    "balanced": (
        "Balanced",
        "Selects PPD Balanced; applies moderate device power tuning without overriding CPU policy.",
        "media-playlist-shuffle-symbolic",
        "#3584e4",
    ),
    "performance": (
        "Performance",
        "Selects PPD Performance; tunes PCIe/NVMe for throughput and enables optional game-mode trimming.",
        "starred-symbolic",
        "#2ec27e",
    ),
}


POWER_PROFILE_MAP = {
    "power-saver": "power_saving",
    "power_saver": "power_saving",
    "balanced": "balanced",
    "performance": "performance",
}


def _dbus_power_profile():
    """Read PPD's ActiveProfile over D-Bus when powerprofilesctl is missing."""
    commands = (
        ["busctl", "--system", "get-property", "net.hadess.PowerProfiles",
         "/net/hadess/PowerProfiles", "net.hadess.PowerProfiles", "ActiveProfile"],
        ["gdbus", "call", "--system", "--dest", "net.hadess.PowerProfiles",
         "--object-path", "/net/hadess/PowerProfiles", "--method",
         "org.freedesktop.DBus.Properties.Get", "net.hadess.PowerProfiles",
         "ActiveProfile"],
    )
    for command in commands:
        try:
            result = subprocess.run(
                command, capture_output=True, text=True, timeout=3, check=False,
            )
        except (OSError, subprocess.TimeoutExpired):
            continue
        if result.returncode != 0:
            continue
        match = re.search(
            r"(power-saver|power_saver|balanced|performance)", result.stdout or ""
        )
        if match:
            return match.group(1)
    return None


def read_power_profile_mode():
    """Return the active PPD profile as a Cortex mode, or None if unavailable.

    powerprofilesctl is preferred because it is the documented interface, but
    KDE's battery icon talks to power-profiles-daemon directly. Falling back
    to the D-Bus ActiveProfile property keeps Cortex in step even when the CLI
    is missing or slow.
    """
    profile = None
    try:
        result = subprocess.run(
            ["powerprofilesctl", "get"], capture_output=True, text=True,
            timeout=3, check=False,
        )
        if result.returncode == 0:
            profile = result.stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        profile = None
    if profile not in POWER_PROFILE_MAP:
        profile = _dbus_power_profile()
    return POWER_PROFILE_MAP.get(profile or "")


def detect_system_mode() -> str:
    """Prefer the live desktop power profile; fall back to saved Cortex state."""
    active = read_power_profile_mode()
    if active in PERFORMANCE_MODES:
        return active
    try:
        with open(MODE_STATE_FILE) as f:
            mode = f.read().strip()
            if mode in PERFORMANCE_MODES:
                return mode
    except Exception:
        pass
    return "balanced"


def persist_mode(mode: str) -> None:
    """Write the current mode to ~/.config/raptor-cortex-mode."""
    try:
        os.makedirs(os.path.dirname(MODE_STATE_FILE), exist_ok=True)
        with open(MODE_STATE_FILE, "w") as f:
            f.write(mode + "\n")
    except Exception as e:
        print(f"[cortex] Could not persist mode: {e}", file=sys.stderr)


def read_meminfo():
    info = {}
    try:
        with open("/proc/meminfo") as f:
            for line in f:
                parts = line.split()
                if len(parts) >= 2:
                    key = parts[0].rstrip(":")
                    info[key] = int(parts[1]) // 1024
    except Exception:
        pass
    return info


def mem_used_mb():
    m = read_meminfo()
    total = m.get("MemTotal", 0)
    avail = m.get("MemAvailable", 0)
    return total - avail, total


def fmt_mb(mb):
    return f"{mb / 1024:.1f} GB" if mb >= 1024 else f"{mb} MB"


def get_zram_usage():
    try:
        if not os.path.exists("/sys/block/zram0"):
            return 0, 0, False
        with open("/sys/block/zram0/disksize") as f:
            total_mb = int(f.read().strip()) // (1024 * 1024)
        try:
            with open("/sys/block/zram0/mm_stat") as f:
                orig_mb = int(f.read().split()[0]) // (1024 * 1024)
        except Exception:
            orig_mb = 0
        return orig_mb, total_mb, total_mb > 0
    except Exception:
        return 0, 0, False


def get_swap_usage():
    m = read_meminfo()
    total = m.get("SwapTotal", 0)
    free  = m.get("SwapFree", 0)
    return total - free, total


def get_cpu_boost():
    try:
        with open("/sys/devices/system/cpu/cpufreq/boost") as f:
            return f.read().strip() == "1"
    except Exception:
        return None


def _read_millidegrees(path):
    """Read a sysfs temperature sensor, returning a sane Celsius integer."""
    try:
        with open(path) as f:
            raw = int(f.read().strip())
        # hwmon and thermal sysfs normally report millidegrees Celsius.
        value = raw / 1000.0 if abs(raw) > 1000 else float(raw)
        if -20.0 < value < 150.0:
            return round(value)
    except (OSError, ValueError):
        pass
    return None


def get_cpu_temp():
    """Return the CPU package temperature in °C, or None if unavailable."""
    # Thermal-zone names vary by kernel and platform. Prefer explicit CPU
    # package/core labels instead of assuming thermal_zone0 is the CPU.
    try:
        zones = sorted(os.listdir("/sys/class/thermal"))
    except OSError:
        zones = []
    preferred = ("x86_pkg_temp", "cpu-thermal", "k10temp", "cpu_thermal",
                 "soc_thermal", "acpitz")
    for wanted in preferred:
        for zone in zones:
            path = f"/sys/class/thermal/{zone}"
            try:
                with open(f"{path}/type") as f:
                    label = f.read().strip().lower()
                if wanted in label:
                    value = _read_millidegrees(f"{path}/temp")
                    if value is not None:
                        return value
            except OSError:
                continue

    # Many systems expose CPU sensors only through hwmon (k10temp,
    # coretemp, zenpower, amd_energy, etc.).
    try:
        for hw in sorted(os.listdir("/sys/class/hwmon")):
            root = f"/sys/class/hwmon/{hw}"
            try:
                with open(f"{root}/name") as f:
                    chip = f.read().strip().lower()
                if not any(token in chip for token in
                           ("k10temp", "coretemp", "zenpower", "cpu_thermal")):
                    continue
                inputs = sorted(x for x in os.listdir(root)
                                if x.startswith("temp") and x.endswith("_input"))
                candidates = []
                for item in inputs:
                    idx = item[4:-6]
                    label = ""
                    try:
                        with open(f"{root}/temp{idx}_label") as f:
                            label = f.read().strip().lower()
                    except OSError:
                        pass
                    value = _read_millidegrees(f"{root}/{item}")
                    if value is not None:
                        priority = 0 if any(x in label for x in
                                            ("package", "tctl", "tdie", "cpu")) else 1
                        candidates.append((priority, value))
                if candidates:
                    candidates.sort(key=lambda item: item[0])
                    return candidates[0][1]
            except OSError:
                continue
    except OSError:
        pass

    # Last resort: use a sane thermal-zone reading only when its type looks
    # CPU-related. Never label an arbitrary battery/GPU/skin sensor as CPU.
    for zone in zones:
        path = f"/sys/class/thermal/{zone}"
        try:
            with open(f"{path}/type") as f:
                label = f.read().strip().lower()
            if any(token in label for token in ("cpu", "package", "x86")):
                value = _read_millidegrees(f"{path}/temp")
                if value is not None:
                    return value
        except OSError:
            continue
    return None


# ── GPU performance profile ──────────────────────────────────────────────────
# The active profile is expressed as a marker file, not as configuration: an
# exact match on /etc/raptor-force-<name> tells gpu-detect.sh which of the
# profile tables to apply, and it rewrites /etc/environment.d/raptor-gpu.conf
# from it on every boot. That indirection is deliberate, it means the profile
# survives a reboot and cannot drift out of sync with the table it came from.
GPU_PROFILE_MARKERS = {
    "extreme":     "/etc/raptor-force-extreme",
    "performance": "/etc/raptor-force-performance",
    "powersave":   "/etc/raptor-force-powersave",
    "balanced":    "/etc/raptor-force-balanced",
}
GPU_PROFILES = (
    ("auto", "Auto Detect", "Picks settings based on your GPU at every boot"),
    ("balanced", "Balanced", "Normal performance, sensible power use, the daily driver"),
    ("performance", "Max Performance", "High power level, larger shader cache, threaded GL"),
    ("extreme", "Extreme", "Maximum power level, DXR raytracing hints, largest shader cache"),
    ("powersave", "Power Saving", "Low power level, for battery or heat"),
)


def get_gpu_profile():
    """Return the active GPU profile name, or 'auto' when none is forced."""
    try:
        for key, path in GPU_PROFILE_MARKERS.items():
            if os.path.exists(path):
                return key
    except Exception:
        pass
    return "auto"


def set_gpu_profile(profile):
    """Apply a GPU profile by rewriting its marker file, then re-running the
    detector so the change takes effect now rather than at the next boot.

    Mirrors the sudoers grant in /etc/sudoers.d/raptor-gpu: touch and rm are
    wildcarded to /etc/raptor-force-*, and gpu-detect.sh is called directly.
    Returns (ok, message).
    """
    if profile not in ("auto",) and profile not in GPU_PROFILE_MARKERS:
        return False, f"Unknown GPU profile '{profile}'"
    try:
        subprocess.run(["sudo", "rm", "-f", "/etc/raptor-force-extreme",
                        "/etc/raptor-force-performance",
                        "/etc/raptor-force-powersave",
                        "/etc/raptor-force-balanced"],
                       capture_output=True, timeout=20, check=True)
        if profile != "auto":
            subprocess.run(["sudo", "touch", GPU_PROFILE_MARKERS[profile]],
                           capture_output=True, timeout=20, check=True)
        # Re-run the detector so the environment file reflects the new profile
        # without waiting for a reboot.
        subprocess.run(["sudo", "/usr/lib/raptor/gpu-detect.sh"],
                       capture_output=True, timeout=120, check=True)
    except subprocess.CalledProcessError as e:
        err = (e.stderr or b"").decode(errors="replace").strip()
        return False, err.splitlines()[-1] if err else "Could not apply the profile"
    except FileNotFoundError as e:
        if "gpu-detect" in str(e):
            return False, "the raptor-gpu-profile package is not installed"
        return False, "sudo is not available"
    except Exception as e:
        return False, str(e)
    return True, "GPU profile applied"


def get_gpu_temp():
    """Return the primary GPU edge/core temperature in °C, or None."""
    # AMD and many Intel GPUs expose labelled hwmon temperature inputs.
    # Prefer edge/core over hotspot/junction to keep the displayed value
    # comparable with the normal GPU temperature shown by vendor tools.
    try:
        for hwmon in sorted(os.listdir("/sys/class/hwmon")):
            root = f"/sys/class/hwmon/{hwmon}"
            try:
                with open(f"{root}/name") as f:
                    chip = f.read().strip().lower()
                if not any(token in chip for token in ("amdgpu", "radeon", "i915", "xe")):
                    continue
                inputs = sorted(x for x in os.listdir(root)
                                if x.startswith("temp") and x.endswith("_input"))
                candidates = []
                for item in inputs:
                    idx = item[4:-6]
                    label = ""
                    try:
                        with open(f"{root}/temp{idx}_label") as f:
                            label = f.read().strip().lower()
                    except OSError:
                        pass
                    value = _read_millidegrees(f"{root}/{item}")
                    if value is not None:
                        # Prefer the conventional edge/core reading. Junction
                        # is the hotspot sensor on many AMD GPUs, even when its
                        # label also contains "GPU", so it must rank last.
                        if any(x in label for x in ("edge", "core")):
                            priority = 0
                        elif any(x in label for x in ("hotspot", "junction")):
                            priority = 3
                        elif "gpu" in label:
                            priority = 1
                        else:
                            priority = 2
                        candidates.append((priority, value))
                if candidates:
                    candidates.sort(key=lambda item: item[0])
                    return candidates[0][1]
            except OSError:
                continue
    except OSError:
        pass

    # NVIDIA supports multiple adapters; report the first GPU rather than
    # failing int() on the multi-line output.
    try:
        r = subprocess.run(
            ["nvidia-smi", "--query-gpu=temperature.gpu",
             "--format=csv,noheader,nounits"],
            capture_output=True, text=True, timeout=2
        )
        if r.returncode == 0:
            values = [line.strip() for line in r.stdout.splitlines()
                      if line.strip().isdigit()]
            if values:
                return int(values[0])
    except (OSError, ValueError, subprocess.TimeoutExpired):
        pass
    return None


# The performance mode picks the GPU profile too, so there is one decision to
# make instead of two that can contradict each other (Power Saving + a forced
# max-performance GPU burns battery for nothing).
MODE_TO_GPU_PROFILE = {
    "power_saving": "powersave",
    "balanced": "balanced",
    "performance": "performance",
}

_GPU_NAME_CACHE = None


def get_gpu_name():
    """Model name(s) of the GPU(s), e.g. 'Phoenix1' or 'GeForce RTX 4060'. Cached."""
    global _GPU_NAME_CACHE
    if _GPU_NAME_CACHE is not None:
        return _GPU_NAME_CACHE
    names = []
    try:
        out = subprocess.run(["lspci"], capture_output=True, text=True, timeout=5).stdout
        for line in out.splitlines():
            if not re.search(r"VGA compatible|3D controller|Display controller", line):
                continue
            desc = line.split(": ", 1)[-1]
            desc = re.sub(r"\s*\(rev [0-9a-f]+\)\s*$", "", desc)
            m = re.search(r"\[([^\]]+)\]\s*$", desc)       # 'NVIDIA [GeForce RTX 4060]'
            if m:
                desc = m.group(1)
            else:                                           # 'Advanced Micro Devices, Inc. [AMD/ATI] Phoenix1'
                desc = re.sub(r"^.*\]\s*", "", desc)
            names.append(desc.strip())
    except Exception:
        pass
    _GPU_NAME_CACHE = " + ".join(dict.fromkeys(n for n in names if n)) or "Unknown GPU"
    return _GPU_NAME_CACHE


def get_gpu_usage(sys_root="/sys"):
    """Return utilization and clock for the best available hardware telemetry source.

    Prefer NVIDIA's vendor interface when present, then AMD sysfs counters,
    then Intel frequency telemetry. This avoids accidentally displaying the
    integrated GPU's clock beside a discrete GPU's name on hybrid laptops.
    """
    drm = os.path.join(sys_root, "class/drm")
    try:
        cards = sorted(d for d in os.listdir(drm) if re.fullmatch(r"card\d+", d))
    except OSError:
        cards = []

    def rd(path):
        try:
            with open(path) as f:
                return f.read().strip()
        except OSError:
            return None

    amd_metrics = None
    intel_metrics = None
    for card in cards:
        dev = os.path.join(drm, card, "device")
        vendor = (rd(os.path.join(dev, "vendor")) or "").lower()
        if vendor == "0x1002" and amd_metrics is None:
            busy = rd(os.path.join(dev, "gpu_busy_percent"))
            clock = None
            sclk = rd(os.path.join(dev, "pp_dpm_sclk"))
            if sclk:
                for line in sclk.splitlines():
                    m = re.search(r"(\d+)\s*[Mm][Hh][Zz]\s*\*", line)
                    if m:
                        clock = int(m.group(1))
                        break
            amd_metrics = (
                int(busy) if busy and busy.isdigit() else None,
                clock,
            )
        elif vendor == "0x8086" and intel_metrics is None:
            clock = None
            for rel in ("gt_cur_freq_mhz", "gt/gt0/rps_cur_freq_mhz"):
                value = rd(os.path.join(dev, rel))
                if value and value.isdigit():
                    clock = int(value)
                    break
            if clock is not None:
                intel_metrics = (None, clock)

    if sys_root == "/sys":
        try:
            r = subprocess.run(
                ["nvidia-smi", "--query-gpu=utilization.gpu,clocks.gr",
                 "--format=csv,noheader,nounits"],
                capture_output=True, text=True, timeout=2)
            if r.returncode == 0:
                rows = []
                for line in r.stdout.splitlines():
                    fields = [x.strip() for x in line.split(",")]
                    if len(fields) >= 2:
                        load = int(fields[0]) if fields[0].isdigit() else None
                        clock = int(fields[1]) if fields[1].isdigit() else None
                        if load is not None or clock is not None:
                            rows.append((load, clock))
                if rows:
                    return rows[0]
        except (OSError, subprocess.TimeoutExpired, ValueError):
            pass

    if amd_metrics and any(value is not None for value in amd_metrics):
        return amd_metrics
    if intel_metrics:
        return intel_metrics
    return None, None


def get_gpu_memory():
    """Return VRAM usage for every supported discrete adapter with exposed counters."""
    rows = []

    # NVIDIA exposes one row per adapter through nvidia-smi.
    try:
        r = subprocess.run(
            ["nvidia-smi", "--query-gpu=memory.used,memory.total",
             "--format=csv,noheader,nounits"],
            capture_output=True, text=True, timeout=2)
        if r.returncode == 0:
            for index, line in enumerate(r.stdout.splitlines()):
                fields = [part.strip() for part in line.split(",")]
                if len(fields) >= 2 and all(x.isdigit() for x in fields[:2]):
                    rows.append(
                        f"NVIDIA GPU {index}: {int(fields[0])} / {int(fields[1])} MB"
                    )
    except (OSError, subprocess.TimeoutExpired):
        pass

    # AMD's dedicated VRAM counters are present only on devices that expose
    # them. Check the PCI vendor ID so unrelated DRM devices are never read
    # as AMD VRAM, and keep all AMD adapters instead of stopping at card0.
    try:
        drm = "/sys/class/drm"
        cards = sorted(x for x in os.listdir(drm) if re.fullmatch(r"card\d+", x))
        for card in cards:
            dev = os.path.join(drm, card, "device")
            try:
                with open(os.path.join(dev, "vendor")) as f:
                    vendor = f.read().strip().lower()
                if vendor != "0x1002":
                    continue
                with open(os.path.join(dev, "mem_info_vram_used")) as f:
                    used = int(f.read().strip())
                with open(os.path.join(dev, "mem_info_vram_total")) as f:
                    total = int(f.read().strip())
                if total > 0:
                    rows.append(
                        f"AMD {card}: {used // (1024 * 1024)} / "
                        f"{total // (1024 * 1024)} MB"
                    )
            except (OSError, ValueError):
                continue
    except OSError:
        pass

    return "; ".join(rows) if rows else None

def get_gpu_summary():
    """Show the detected adapter model, load and clock."""
    busy, clock = get_gpu_usage()
    parts = [get_gpu_name()]
    if busy is not None:
        parts.append(f"Load {busy}%")
    if clock is not None:
        parts.append(f"{clock} MHz")
    return " · ".join(parts)


def _snapshot_telemetry():
    """Capture CPU/GPU temperature and the current CPU frequency for a
    before/after pair.

    Runs in a worker thread, never on the UI thread.
    """
    return {
        "cpu": get_cpu_temp(),
        "gpu": get_gpu_temp(),
        "freq": get_cpu_freq_mhz(),
    }


def _fmt_temp(temp):
    return f"{temp} °C" if temp is not None else "n/a"


def _format_temp_delta(label, before, after):
    """One 'CPU 48 → 52 °C' style fragment, or None when both are unknown."""
    if before is None and after is None:
        return None
    return f"{label} {_fmt_temp(before)} → {_fmt_temp(after)}"


def format_boost_summary(gpu_profile, paused, freed, before, after, shader_freed=0):
    """Build the one-line boost summary: mode, GPU, paused, freed, temps.

    Returns (title, subtitle). `paused` is the number of services actually
    suspended, or None when it could not be counted, the summary says so
    rather than guessing. `before`/`after` are _snapshot_telemetry() dicts.
    """
    mode_label = PERFORMANCE_MODES["performance"][0]
    gpu_labels = {key: title for key, title, _sub in GPU_PROFILES}
    gpu_label = gpu_labels.get(gpu_profile, gpu_profile or "auto")
    title_parts = [mode_label, f"GPU {gpu_label}"]
    if paused is None:
        title_parts.append("services paused")
    else:
        title_parts.append(f"{paused} service{'s' if paused != 1 else ''} paused")
    title_parts.append(f"{fmt_mb(freed)} freed")
    if shader_freed > 0:
        title_parts.append(f"shader cache {fmt_mb(shader_freed)} cleared")
    title = " · ".join(title_parts)

    subtitle_parts = []
    if before is not None and after is not None:
        for label, key in (("CPU", "cpu"), ("GPU", "gpu")):
            fragment = _format_temp_delta(label, before.get(key), after.get(key))
            if fragment:
                subtitle_parts.append(fragment)
        before_freq, after_freq = before.get("freq"), after.get("freq")
        if before_freq and after_freq:
            delta = after_freq - before_freq
            sign = "+" if delta >= 0 else "−"
            subtitle_parts.append(f"CPU clock {before_freq} → {after_freq} MHz "
                                  f"({sign}{abs(delta)} MHz)")
    subtitle_parts.append("Restores when the game exits, Restore Desktop any time")
    return title, " · ".join(subtitle_parts)


# Sampling gap for /proc-based readers (CPU load / top processes). One
# second is enough for process CPU ticks and per-CPU idle ticks to actually
# accumulate; 50ms usually reads 0 and looks broken. These run off the UI
# thread, so the delay is not noticeable.
_CPU_SAMPLE_SECS = 1.0


def get_cpu_load_percent(window=10):
    """Return total CPU utilization over a short sampling window, or None.

    Reads /proc/stat twice a second apart so the result reflects real activity
    (a 50ms gap is usually 0 ticks and reads 0% on an otherwise-busy machine).
    Runs off the UI thread (the glance refresh fans readers out to worker
    threads), so the delay is not noticeable.
    """
    def _snap():
        try:
            with open("/proc/stat") as f:
                parts = f.readline().split()
            values = [int(x) for x in parts[1:]]
            idle = values[3] + (values[4] if len(values) > 4 else 0)
            return sum(values), idle
        except (OSError, ValueError, IndexError):
            return None

    first = _snap()
    if first is None:
        return None
    time.sleep(_CPU_SAMPLE_SECS)
    second = _snap()
    if second is None:
        return None
    total_ticks, idle_ticks = second[0] - first[0], second[1] - first[1]
    if total_ticks <= 0:
        return None
    return round(100.0 * (total_ticks - idle_ticks) / total_ticks)


def get_top_processes(count=8):
    """Return the top `count` processes by CPU usage, most busy first.

    Two /proc/<pid>/stat samples a moment apart keep the figure roughly
    proportional to CPU time consumed rather than a single instant. The
    returned tuples are (name, usage_percent, resident_kb).
    """
    def _snapshot():
        out = {}
        try:
            pids = [p for p in os.listdir("/proc") if p.isdigit()]
        except OSError:
            return None
        for pid in pids:
            try:
                with open(f"/proc/{pid}/stat") as f:
                    raw = f.read()
                # comm may contain spaces/parentheses; strip them via the last
                # ')' so the field positions after it stay stable.
                fields = raw.rsplit(")", 1)[1].split()
                comm = raw[raw.find("(") + 1:raw.rfind(")")]
                utime = int(fields[11])
                stime = int(fields[12])
                starttime = int(fields[19])
                ticks = utime + stime
                try:
                    with open(f"/proc/{pid}/statm") as f:
                        rss_pages = int(f.read().split()[1])
                    page_size = os.sysconf("SC_PAGE_SIZE")
                    rss_kb = rss_pages * page_size // 1024
                except (OSError, ValueError, IndexError):
                    rss_kb = 0
                out[starttime] = (comm, ticks, rss_kb)
            except (OSError, ValueError, IndexError):
                continue
        return out

    first = _snapshot()
    if first is None:
        return []
    # Capture the aggregate CPU counter before the window so the denominator
    # is the CPU time that actually elapsed (not cumulative uptime).
    def _cpu_total_ticks():
        try:
            with open("/proc/stat") as f:
                parts = f.readline().split()
            return sum(int(x) for x in parts[1:])
        except (OSError, ValueError, IndexError):
            return None
    cpu_before = _cpu_total_ticks()
    time.sleep(_CPU_SAMPLE_SECS)
    second = _snapshot()
    cpu_after = _cpu_total_ticks()
    if second is None:
        return []
    totals = {}
    for key, (name, ticks, rss_kb) in second.items():
        old = first.get(key)
        if old is None:
            continue
        total_ticks = ticks - old[1]
        if total_ticks <= 0:
            continue
        totals[name] = (total_ticks, rss_kb)
    if not totals:
        return []
    if cpu_before is None or cpu_after is None or cpu_after <= cpu_before:
        return []
    cpu_window_ticks = cpu_after - cpu_before  # total CPU ticks elapsed
    if cpu_window_ticks <= 0:
        return []
    # Each process's ticks / (total CPU ticks in the window) = its share of
    # one CPU-second per CPU-second across the machine. Multiply by number of
    # CPUs so a process on one of N CPUs shows a realistic per-core-ish load.
    ncpus = os.cpu_count() or 1
    ranked = sorted(totals.items(), key=lambda kv: kv[1][0], reverse=True)[:count]
    return [
        (name, round(100.0 * ticks * ncpus / cpu_window_ticks), rss_kb)
        for name, (ticks, rss_kb) in ranked
    ]


def _count_paused_services():
    """Count the services trim-background actually suspended, or None.

    The helper records every process it SIGSTOPs in
    /run/raptor-game-mode-procs; if that file cannot be read (it is
    written by the privileged helper), the count is unknown, not zero.
    """
    try:
        with open("/run/raptor-game-mode-procs", encoding="utf-8") as f:
            return sum(1 for line in f if line.strip())
    except OSError:
        return None


def get_cpu_freq_mhz():
    """Return current CPU frequency in MHz (core 0), or None."""
    try:
        with open("/sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq") as f:
            return int(f.read().strip()) // 1000
    except Exception:
        return None


def get_available_ram_mb():
    return read_meminfo().get("MemAvailable", 0)


def get_uptime_text():
    try:
        with open("/proc/uptime", encoding="utf-8") as handle:
            seconds = int(float(handle.read().split()[0]))
    except (OSError, ValueError, IndexError):
        return "N/A"
    days, seconds = divmod(seconds, 86400)
    hours, seconds = divmod(seconds, 3600)
    minutes = seconds // 60
    if days:
        return f"{days}d {hours}h {minutes}m"
    if hours:
        return f"{hours}h {minutes}m"
    return f"{minutes}m"


def format_minutes(minutes):
    if minutes is None:
        return None
    hours, mins = divmod(int(minutes), 60)
    return f"{hours}h {mins:02d}m" if hours else f"{mins}m"


def _sysfs_text(path):
    try:
        with open(path, encoding="utf-8") as handle:
            return handle.read().strip()
    except OSError:
        return None


def _sysfs_int(path):
    raw = _sysfs_text(path)
    if raw is None:
        return None
    try:
        return int(raw)
    except ValueError:
        return None


def _threshold_path(battery, names=THRESHOLD_END_FILES):
    for name in names:
        candidate = os.path.join(battery, name)
        if os.path.exists(candidate):
            return candidate
    return None


def _vendor_charge_control():
    """Return (path, label) for a fixed vendor battery-care switch."""
    try:
        names = sorted(os.listdir(PLATFORM_DEVICES))
    except OSError:
        return None, None
    for filename, label in VENDOR_CHARGE_FILES.items():
        for name in names:
            path = os.path.join(PLATFORM_DEVICES, name, filename)
            if os.path.exists(path):
                return path, label
    return None, None


def _battery_path():
    base = "/sys/class/power_supply"
    try:
        names = sorted(os.listdir(base))
    except OSError:
        return None
    # Prefer the supply whose type is really Battery. This also finds
    # MacBook supplies such as macsmc-battery instead of requiring a BAT* name.
    # With several batteries, prefer the one with a bypass or threshold
    # control so the window reports the same battery that the helper controls.
    first = None
    behaviour_control = None
    threshold_control = None
    fallback = None
    for name in names:
        path = os.path.join(base, name)
        ptype = (_sysfs_text(os.path.join(path, "type")) or "").lower()
        if ptype == "battery":
            if first is None:
                first = path
            behaviour = os.path.join(path, "charge_behaviour")
            if behaviour_control is None and os.path.exists(behaviour):
                _, supported = _behaviour_state(behaviour)
                if supported:
                    behaviour_control = path
            if threshold_control is None and _threshold_path(path):
                threshold_control = path
        elif (fallback is None and ptype == ""
              and (name.startswith("BAT") or name == "battery")):
            fallback = path
    return behaviour_control or threshold_control or first or fallback


def _ac_online():
    """True on mains/USB power, False on battery, None when not reported."""
    base = "/sys/class/power_supply"
    try:
        names = sorted(os.listdir(base))
    except OSError:
        return None
    seen = False
    for name in names:
        path = os.path.join(base, name)
        ptype = (_sysfs_text(os.path.join(path, "type")) or "").lower()
        is_ac_type = ptype in (
            "mains", "usb", "usb_c", "usb_pd", "usb_pd_drp",
            "usb_dcp", "usb_cdp", "usb_aca", "wireless")
        if not is_ac_type and not name.upper().startswith(("AC", "ADP", "ACAD")):
            continue
        online = _sysfs_int(os.path.join(path, "online"))
        if online is None:
            continue
        seen = True
        if online == 1:
            return True
    return False if seen else None


def _charger_bypass_enabled():
    """Read the Charger Bypass setting; a missing config means on."""
    try:
        with open(CHARGER_BYPASS_CONF, encoding="utf-8") as handle:
            for line in handle:
                key, sep, value = line.partition("=")
                if sep and key.strip() == "enabled" and value.strip() == "0":
                    return False
    except OSError:
        pass
    return True


def _behaviour_state(path):
    """Return (active value, supports charge stop) for charge_behaviour."""
    active = None
    supported = False
    for token in (_sysfs_text(path) or "").split():
        value = token.strip("[]").lower()
        if token.startswith("["):
            active = value
        if value in ("inhibit-charge", "inhibit-charge-awake"):
            supported = True
    return active, supported


def get_battery_info():
    """Read the battery and Charger Bypass status from sysfs.

    Returns None on a desktop with no battery. Every value is optional
    because many laptops hide health, cycles or temperature from sysfs.
    """
    path = _battery_path()
    if path is None:
        return None
    capacity = _sysfs_int(os.path.join(path, "capacity"))
    status = _sysfs_text(os.path.join(path, "status")) or "Unknown"
    power_uw = _sysfs_int(os.path.join(path, "power_now"))
    if power_uw is None:
        current_ua = _sysfs_int(os.path.join(path, "current_now"))
        voltage_uv = _sysfs_int(os.path.join(path, "voltage_now"))
        if current_ua is not None and voltage_uv is not None:
            # uA * uV = pW; convert to uW to match power_now.
            power_uw = abs(current_ua) * abs(voltage_uv) / 1_000_000.0
    power_w = abs(power_uw) / 1_000_000.0 if power_uw is not None else None
    temp_c = None
    raw_temp = _sysfs_int(os.path.join(path, "temp"))
    if raw_temp is not None:
        value = raw_temp / 10.0
        if -20.0 <= value <= 100.0:
            temp_c = value
    cycles = _sysfs_int(os.path.join(path, "cycle_count"))
    if cycles is not None and cycles <= 0:
        cycles = None
    energy_now = _sysfs_int(os.path.join(path, "energy_now"))
    energy_full = _sysfs_int(os.path.join(path, "energy_full"))
    energy_design = _sysfs_int(os.path.join(path, "energy_full_design"))
    charge_full = _sysfs_int(os.path.join(path, "charge_full"))
    charge_design = _sysfs_int(os.path.join(path, "charge_full_design"))
    voltage_min = _sysfs_int(os.path.join(path, "voltage_min_design"))
    voltage_now = _sysfs_int(os.path.join(path, "voltage_now"))
    health_pct = None
    full_wh = None
    design_wh = None
    if energy_full is not None and energy_design:
        health_pct = energy_full / energy_design * 100.0
        full_wh = energy_full / 1_000_000.0
        design_wh = energy_design / 1_000_000.0
    elif charge_full is not None and charge_design:
        health_pct = charge_full / charge_design * 100.0
        volts = voltage_min or voltage_now
        if volts:
            full_wh = charge_full / 1_000_000.0 * volts / 1_000_000.0
            design_wh = charge_design / 1_000_000.0 * volts / 1_000_000.0
    minutes = None
    if status.lower() == "charging":
        raw_seconds = _sysfs_int(os.path.join(path, "time_to_full_now"))
        if raw_seconds is not None and raw_seconds > 0:
            minutes = raw_seconds // 60
        elif (power_uw and power_uw > 0 and energy_full is not None
              and energy_now is not None):
            minutes = int(round(max(0, energy_full - energy_now) / power_uw * 60))
    elif status.lower() == "discharging":
        raw_seconds = _sysfs_int(os.path.join(path, "time_to_empty_now"))
        if raw_seconds is not None and raw_seconds > 0:
            minutes = raw_seconds // 60
        elif power_uw and power_uw > 0 and energy_now is not None:
            minutes = int(round(energy_now / power_uw * 60))
    if minutes is not None and minutes <= 0:
        minutes = None
    limit_path = _threshold_path(path)
    limit_value = _sysfs_int(limit_path) if limit_path else None

    # Charger Bypass charges to 100%, then stops charging and runs from the
    # charger. It uses charge_behaviour where available, then a percentage
    # charge threshold, then a fixed Lenovo/Acer/Samsung battery-care mode
    # that is turned on at 100% and off again at 95% or below.
    behaviour_path = os.path.join(path, "charge_behaviour")
    behaviour_active = None
    behaviour_supported = False
    if os.path.exists(behaviour_path):
        behaviour_active, behaviour_supported = _behaviour_state(behaviour_path)
    behaviour_inhibited = behaviour_active in (
        "inhibit-charge", "inhibit-charge-awake")
    vendor_path, vendor_label = _vendor_charge_control()
    vendor_enabled = (_sysfs_text(vendor_path) == "1") if vendor_path else False
    bypass_enabled = _charger_bypass_enabled()
    on_ac = _ac_online()
    status_l = status.lower()
    full = ((capacity is not None and capacity >= CHARGE_FULL_PERCENT)
            or (status_l in ("full", "not charging")
                and (capacity is None or capacity >= CHARGE_HOLD_PERCENT)))
    if behaviour_supported:
        bypass_control = "behaviour"
    elif limit_path is not None:
        bypass_control = "threshold"
    elif vendor_path is not None:
        bypass_control = "vendor"
    else:
        bypass_control = "none"
    if bypass_control == "behaviour":
        if not bypass_enabled:
            # A failed stop must not hide behind the saved Off setting.
            bypass_state = ("off_stuck"
                            if (behaviour_inhibited and on_ac is True)
                            else "disabled")
        elif on_ac is False:
            bypass_state = "battery"
        elif behaviour_inhibited:
            bypass_state = ("draining" if status_l == "discharging"
                            else "active")
        elif on_ac is None:
            bypass_state = "unknown"
        elif full:
            bypass_state = "holding"
        else:
            bypass_state = "charging"
    elif bypass_control == "threshold":
        if not bypass_enabled:
            bypass_state = ("off_stuck"
                            if (on_ac is True and limit_value is not None
                                and limit_value < CHARGE_FULL_PERCENT)
                            else "disabled")
        elif on_ac is False:
            bypass_state = "battery"
        elif on_ac is None or limit_value is None:
            bypass_state = "unknown"
        elif full and limit_value < CHARGE_FULL_PERCENT:
            bypass_state = ("draining" if status_l == "discharging"
                            else "active")
        elif full:
            bypass_state = "holding"
        elif limit_value < CHARGE_FULL_PERCENT:
            if limit_value != CHARGE_HOLD_PERCENT:
                bypass_state = "on_stuck"
            elif status_l == "discharging":
                bypass_state = "draining"
            elif (status_l == "charging"
                  or (capacity is not None
                      and capacity <= CHARGE_RESUME_PERCENT)):
                bypass_state = "charging"
            else:
                bypass_state = "active"
        else:
            bypass_state = "charging"
    elif bypass_control == "vendor":
        if not bypass_enabled:
            bypass_state = ("off_stuck"
                            if (on_ac is True and vendor_enabled
                                and not full)
                            else "disabled")
        elif on_ac is False:
            bypass_state = "battery"
        elif on_ac is None:
            bypass_state = "unknown"
        elif full:
            if not vendor_enabled:
                bypass_state = "holding"
            elif status_l == "discharging":
                bypass_state = "draining"
            else:
                bypass_state = "active"
        elif vendor_enabled:
            if (status_l == "charging"
                    or (capacity is not None
                        and capacity <= CHARGE_RESUME_PERCENT)):
                bypass_state = "charging"
            elif status_l == "discharging":
                bypass_state = "draining"
            else:
                bypass_state = "active"
        else:
            bypass_state = "charging"
    else:
        bypass_state = "unsupported"
    return {
        "name": os.path.basename(path),
        "capacity": capacity,
        "status": status,
        "power_w": power_w,
        "temp_c": temp_c,
        "cycles": cycles,
        "health_pct": health_pct,
        "full_wh": full_wh,
        "design_wh": design_wh,
        "minutes": minutes,
        "limit_supported": limit_path is not None,
        "limit_value": limit_value,
        "limit_target": CHARGE_FULL_PERCENT,
        "on_ac": on_ac,
        "bypass_state": bypass_state,
        "bypass_enabled": bypass_enabled,
        "bypass_control": bypass_control,
        "bypass_vendor": vendor_label if bypass_control == "vendor" else None,
    }


def format_relative_time(timestamp):
    """Convert a unix epoch timestamp into a short human-readable relative
    string, "Just now", "5 minutes ago", "2 hours ago", etc. Falls back to
    an absolute date once it's more than a week old, since "9 days ago" is
    less useful at that point than the actual date."""
    if timestamp is None:
        return "Never"
    delta = time.time() - timestamp
    if delta < 0:
        delta = 0
    if delta < 10:
        return "Just now"
    if delta < 60:
        n = int(delta)
        return f"{n} second{'s' if n != 1 else ''} ago"
    if delta < 3600:
        n = int(delta // 60)
        return f"{n} minute{'s' if n != 1 else ''} ago"
    if delta < 86400:
        n = int(delta // 3600)
        return f"{n} hour{'s' if n != 1 else ''} ago"
    if delta < 604800:
        n = int(delta // 86400)
        return f"{n} day{'s' if n != 1 else ''} ago"
    return time.strftime("%b %-d, %Y", time.localtime(timestamp))


GAMES_CONFIG_FILE = os.path.expanduser("~/.config/raptor-cortex-games.json")


_STEAM_ROOTS = (
    "~/.local/share/Steam",
    "~/.steam/steam",
    "~/.steam/root",
    "~/.var/app/com.valvesoftware.Steam/.local/share/Steam",
    "~/.var/app/com.valvesoftware.Steam/data/Steam",
)
# Steam stores tools as "apps" too; they are not games.
_STEAM_NOT_GAMES = ("proton", "steam linux runtime", "steamworks common")


def scan_steam_libraries(extra_globs=()):
    """Return installed Steam games as [{"appid": str, "name": str}], sorted by name.

    Reads every library Steam knows about (libraryfolders.vdf), including drives
    added later, the Flatpak Steam location, and common external-drive mounts.
    The old version stripped the quotes off each line before testing for
    '"appid"', so it never matched anything and always reported "No Steam games
    found"."""
    import glob
    import re
    libs = {}

    def add_lib(path):
        sa = os.path.join(path, "steamapps")
        if os.path.isdir(sa):
            libs[os.path.realpath(sa)] = True

    for root in _STEAM_ROOTS:
        root = os.path.expanduser(root)
        add_lib(root)
        try:
            with open(os.path.join(root, "steamapps", "libraryfolders.vdf"),
                      encoding="utf-8", errors="replace") as f:
                text = f.read()
        except OSError:
            continue
        for m in re.finditer(r'"path"\s+"([^"]+)"', text):
            add_lib(m.group(1).replace("\\\\", "\\"))
    for pat in ("/mnt/*/SteamLibrary", "/media/*/SteamLibrary",
                "/run/media/*/SteamLibrary", "/run/media/*/*/SteamLibrary", *extra_globs):
        for path in glob.glob(pat):
            add_lib(path)

    games = {}
    for sa in libs:
        for manifest in glob.glob(os.path.join(sa, "appmanifest_*.acf")):
            try:
                with open(manifest, encoding="utf-8", errors="replace") as f:
                    text = f.read()
            except OSError:
                continue
            m_id = re.search(r'"appid"\s+"(\d+)"', text)
            m_name = re.search(r'"name"\s+"([^"]*)"', text)
            if not (m_id and m_name):
                continue
            name = m_name.group(1).strip()
            if not name or name.lower().startswith(_STEAM_NOT_GAMES):
                continue
            games[m_id.group(1)] = name
    return [{"appid": a, "name": n}
            for a, n in sorted(games.items(), key=lambda kv: kv[1].lower())]


def load_game_library():
    try:
        with open(GAMES_CONFIG_FILE) as f:
            data = json.load(f)
        return data.get("games", [])
    except Exception:
        return []


def save_game_library(games: list):
    try:
        os.makedirs(os.path.dirname(GAMES_CONFIG_FILE), exist_ok=True)
        with open(GAMES_CONFIG_FILE, "w") as f:
            json.dump({"games": games}, f, indent=2)
    except Exception as e:
        print(f"[cortex] Could not save game library: {e}", file=sys.stderr)


def _read_proc_stat(pid):
    """Return (utime_ticks, stime_ticks) for a PID, or None if it's gone."""
    try:
        # comm field (index 1) is in parens and may itself contain spaces,
        # so locate the closing ')' and split only what comes after it to
        # stay correctly positioned regardless of the process name's contents.
        with open(f"/proc/{pid}/stat") as f:
            raw = f.read()
        after = raw[raw.rfind(")") + 2:].split()
        utime = int(after[11])
        stime = int(after[12])
        return (utime, stime)
    except Exception:
        return None


def _read_proc_rss_mb(pid):
    try:
        with open(f"/proc/{pid}/status") as f:
            for line in f:
                if line.startswith("VmRSS:"):
                    kb = int(line.split()[1])
                    return kb / 1024
    except Exception:
        pass
    return 0.0


def is_pid_alive(pid):
    return os.path.exists(f"/proc/{pid}")


def find_child_pids(parent_pid):
    """Direct children only, good enough for a resource-usage estimate
    without walking the full process tree."""
    children = []
    try:
        for pid_str in os.listdir("/proc"):
            if not pid_str.isdigit():
                continue
            try:
                with open(f"/proc/{pid_str}/stat") as f:
                    raw = f.read()
                after = raw[raw.rfind(")") + 2:].split()
                ppid = int(after[1])
                if ppid == parent_pid:
                    children.append(int(pid_str))
            except Exception:
                continue
    except Exception:
        pass
    return children


class ProcessMonitor:
    """Tracks CPU% and RAM for a PID (plus its direct children) across ticks.
    CPU% requires two time-separated samples, this holds the previous
    sample so each tick only needs one /proc read per process."""

    def __init__(self, pid):
        self.pid = pid
        self._prev_ticks = None
        self._prev_time = None
        self._clk_tck = os.sysconf("SC_CLK_TCK")

    def alive(self):
        return is_pid_alive(self.pid)

    def sample(self):
        """Returns (cpu_percent, rss_mb) summed across the tracked PID and
        its direct children. Returns (0.0, 0.0) if the process is gone."""
        if not self.alive():
            return (0.0, 0.0)

        pids = [self.pid] + find_child_pids(self.pid)
        total_ticks = 0
        total_rss = 0.0
        now = time.time()

        for pid in pids:
            stat = _read_proc_stat(pid)
            if stat is not None:
                total_ticks += stat[0] + stat[1]
            total_rss += _read_proc_rss_mb(pid)

        cpu_pct = 0.0
        if self._prev_ticks is not None and self._prev_time is not None:
            elapsed = now - self._prev_time
            if elapsed > 0:
                delta_ticks = total_ticks - self._prev_ticks
                cpu_pct = 100.0 * (delta_ticks / self._clk_tck) / elapsed

        self._prev_ticks = total_ticks
        self._prev_time = now
        return (max(0.0, cpu_pct), total_rss)


def find_new_process_after_launch(exclude_pids: set, hint_exclude_names=("steam", "steamwebhelper", "reaper"),
                                   timeout_sec=20, poll_interval=1.5):
    """Best-effort detection of a newly-launched game process, for launchers
    (Steam) that don't hand back a direct PID. Polls /proc for new PIDs that
    weren't running before launch and don't look like launcher infrastructure,
    picking the one using the most RAM as the likely game process, actual
    games are almost always the largest new process, launcher helpers are not.
    This is inherently heuristic; it can fail to find the right process,
    especially for games that spawn many worker processes."""
    deadline = time.time() + timeout_sec
    best_pid = None
    best_rss = 0.0

    while time.time() < deadline:
        try:
            current_pids = {int(p) for p in os.listdir("/proc") if p.isdigit()}
        except Exception:
            current_pids = set()
        new_pids = current_pids - exclude_pids

        for pid in new_pids:
            try:
                with open(f"/proc/{pid}/comm") as f:
                    comm = f.read().strip().lower()
            except Exception:
                continue
            if any(h in comm for h in hint_exclude_names):
                continue
            rss = _read_proc_rss_mb(pid)
            if rss > best_rss:
                best_rss = rss
                best_pid = pid

        # Require a minimum RSS before trusting the guess, avoids locking
        # onto a tiny short-lived helper process that happens to appear first.
        if best_pid is not None and best_rss > 150:
            return best_pid

        time.sleep(poll_interval)

    return best_pid  # may be None, or a low-confidence guess


# ── Optional backup permissions (owned by /usr/lib/raptor/backup-helper) ──────
BACKUP_HELPER = "/usr/lib/raptor/backup-helper"
GAMES_BACKUP_KEYS = ("steam_games", "steam_config")
BACKUP_CATEGORY_LABELS = {
    "steam_games": "Steam game backups",
    "steam_config": "Steam saves and settings",
}


def _fmt_backup_size(value):
    try:
        size = float(max(0, int(value)))
    except (TypeError, ValueError):
        size = 0.0
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if size < 1024 or unit == "TiB":
            return f"{int(size)} B" if unit == "B" else f"{size:.1f} {unit}"
        size /= 1024.0
    return f"{size:.1f} TiB"


def resource_config_path():
    """Shared resource mode file used by resource-tune, resource-guard and game trim."""
    return (os.environ.get("RAPTOR_RESOURCE_CONFIG")
            or os.path.expanduser("~/.config/raptor-resource-mode.json"))


def read_resource_tier_facts():
    """Read RAM/GPU tiers written by raptor-resource-detect at boot."""
    facts = {"ram_tier": "medium", "gpu_tier": "low", "gpu_kind": "unknown", "ram_mb": 0}
    data = ""
    try:
        with open("/run/raptor/resource-tier", encoding="utf-8") as handle:
            data = handle.read()
    except OSError:
        data = ""
    if not data and os.path.isfile("/usr/lib/raptor/resource-tier"):
        try:
            proc = subprocess.run(
                ["/usr/lib/raptor/resource-tier"], capture_output=True, text=True, timeout=8)
            data = proc.stdout or ""
        except Exception:
            data = ""
    for line in data.splitlines():
        key, sep, value = line.partition("=")
        if not sep:
            continue
        key, value = key.strip(), value.strip()
        if key == "ram_tier" and value in ("low", "medium", "high"):
            facts["ram_tier"] = value
        elif key == "gpu_tier" and value in ("low", "high"):
            facts["gpu_tier"] = value
        elif key == "gpu_kind":
            facts["gpu_kind"] = value
        elif key == "ram_mb":
            try:
                facts["ram_mb"] = int(value)
            except ValueError:
                pass
    return facts


def load_resource_settings(tier=None):
    """Load resource-aware limits, defaulting heavy-app closing by RAM tier."""
    if not isinstance(tier, dict):
        tier = read_resource_tier_facts()
    settings = {
        "memory_guard_enabled": True,
        "close_heavy_apps_on_game": tier.get("ram_tier", "medium") != "high",
    }
    try:
        with open(resource_config_path(), encoding="utf-8") as handle:
            loaded = json.load(handle)
        if isinstance(loaded, dict):
            if "memory_guard_enabled" in loaded:
                settings["memory_guard_enabled"] = bool(loaded["memory_guard_enabled"])
            if "close_heavy_apps_on_game" in loaded:
                settings["close_heavy_apps_on_game"] = bool(loaded["close_heavy_apps_on_game"])
    except Exception:
        pass
    return settings


def save_resource_settings(settings):
    """Save resource-aware limits, keeping any unrelated keys in the file."""
    path = resource_config_path()
    try:
        data = {}
        try:
            with open(path, encoding="utf-8") as handle:
                loaded = json.load(handle)
            if isinstance(loaded, dict):
                data = loaded
        except Exception:
            pass
        data["memory_guard_enabled"] = bool(settings.get("memory_guard_enabled", True))
        data["close_heavy_apps_on_game"] = bool(settings.get("close_heavy_apps_on_game", True))
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as handle:
            json.dump(data, handle, indent=2, sort_keys=True)
            handle.write("\n")
        os.replace(tmp, path)
    except Exception as exc:
        print(f"[cortex] Could not save resource settings: {exc}", file=sys.stderr)


def load_persistent_settings():
    """Load persistent Cortex settings from ~/.config/raptor-cortex-settings.json."""
    defaults = {
        "auto_apply_mode_on_boot": True,
        "auto_restore_after_game": True,
        "clear_shaders_with_boost": False,
        "sched_cleanup_enabled": False,
        "sched_cleanup_interval_min": 30,
        "last_optimize_timestamp": None,
    }
    settings_file = os.path.expanduser("~/.config/raptor-cortex-settings.json")
    try:
        with open(settings_file) as f:
            loaded = json.load(f)
        defaults.update(loaded)
    except Exception:
        pass
    # GPU profiles always follow the power mode; drop the retired opt-out.
    defaults.pop("gpu_follows_mode", None)
    return defaults


def save_persistent_settings(settings: dict):
    """Save persistent Cortex settings."""
    settings_file = os.path.expanduser("~/.config/raptor-cortex-settings.json")
    try:
        os.makedirs(os.path.dirname(settings_file), exist_ok=True)
        with open(settings_file, "w") as f:
            json.dump(settings, f, indent=2)
    except Exception as e:
        print(f"[cortex] Could not save settings: {e}", file=sys.stderr)


def load_cortex_config():
    patterns = set()
    try:
        with open(CORTEX_CONFIG) as f:
            for line in f:
                line = line.strip()
                if line and not line.startswith("#"):
                    patterns.add(line)
    except Exception:
        pass
    # First-run defaults are restricted to optional indexers and thumbnailers.
    # Existing config entries are filtered by the helper's safe process allowlist.
    if not patterns:
        defaults = {
            "baloo_file",
            "baloo_file_extractor",
            "tracker-miner",
            "tracker-store",
            "tracker3",
            "kio_thumbnail",
            "zeitgeist",
            "tumblerd",
            "updatedb",
            "mlocate",
        }
        patterns.update(defaults)
        # Persist the defaults so they survive reboots
        threading.Thread(target=save_cortex_config, args=(patterns,), daemon=True).start()
    return patterns


def save_cortex_config(patterns):
    try:
        lines = [
            "# Raptor Cortex, services to suspend during gaming\n",
            "# This file is managed by the Raptor Cortex GUI.\n",
        ]
        for _, pattern in ALL_SERVICES:
            if pattern in patterns:
                lines.append(pattern + "\n")
        with open(CORTEX_CONFIG, "w") as f:
            f.writelines(lines)
    except Exception as e:
        print(f"[cortex] Could not save config: {e}", file=sys.stderr)


class RaptorCortexApp(Adw.Application):
    def __init__(self):
        super().__init__(application_id="io.github.cerberus9dev.RaptorCortex")
        self.connect("activate", self.on_activate)

    def on_activate(self, app):
        self.win = RaptorCortexWindow(application=app)
        self.win.present()


class RaptorCortexWindow(Adw.ApplicationWindow):
    def __init__(self, **kwargs):
        super().__init__(**kwargs)
        self.set_title("Raptor Cortex")
        self.set_default_size(1040, 760)
        self._running = False
        self._destroyed = False
        self.connect("close-request", self._on_close_request)
        self._suspended_now = []
        self._cortex_patterns = load_cortex_config()
        # Read the persisted mode and persistent settings
        self._current_mode = detect_system_mode()
        self._settings = load_persistent_settings()
        self._sched_cleanup_id = None   # GLib timer handle
        # Last values for the compact At-a-glance rows. Each is replaced as
        # its worker returns, so a slow GPU or fan read never holds up the
        # processor and memory readings.
        self._glance_cpu_temp = None
        self._glance_freq = None
        self._glance_cpu_load = None
        self._glance_boost = None
        self._glance_gpu_temp = None
        self._glance_gpu_info = ""
        self._glance_mem = None
        self._glance_battery = None
        self._mode_btns = {}
        self._toast_overlay = None
        self._build_ui()
        # Live telemetry: readings refresh every 2 seconds while the window is
        # open, and each slow sensor runs on its own worker thread.
        GLib.timeout_add_seconds(2, self._refresh_stats)
        # First reading happens after the window is on screen (on a worker thread).
        GLib.idle_add(lambda: (self._refresh_stats(), False)[1])

    def _on_close_request(self, *_args):
        # Workers finish after the window is gone; their idle callbacks must
        # not touch destroyed GTK widgets.
        self._destroyed = True
        return False

    def _build_ui(self):
        root = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        self.set_content(root)

        # A real multi-page control center: overview, graphics, games,
        # optimization and settings. ViewStack keeps each page lightweight and
        # avoids one extremely long preferences screen.
        self._view_stack = Adw.ViewStack()
        self._view_stack.set_vexpand(True)
        switcher = Adw.ViewSwitcher()
        switcher.set_stack(self._view_stack)
        switcher.set_policy(Adw.ViewSwitcherPolicy.WIDE)
        header = Adw.HeaderBar()
        header.set_title_widget(switcher)
        root.append(header)

        self._toast_overlay = Adw.ToastOverlay()
        self._toast_overlay.set_vexpand(True)
        root.append(self._toast_overlay)
        self._toast_overlay.set_child(self._view_stack)

        def add_page(name, title, icon_name):
            page_scroll = Gtk.ScrolledWindow()
            page_scroll.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
            page_scroll.set_vexpand(True)
            page_content = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=16)
            page_content.set_margin_top(20)
            page_content.set_margin_bottom(20)
            page_content.set_margin_start(20)
            page_content.set_margin_end(20)
            page_content.set_valign(Gtk.Align.START)
            # Keep the control center readable on wide monitors instead of
            # stretching a handful of rows across the whole window.
            clamp = Adw.Clamp()
            clamp.set_maximum_size(960)
            clamp.set_tightening_threshold(760)
            clamp.set_child(page_content)
            page_scroll.set_child(clamp)
            page = self._view_stack.add_titled(page_scroll, name, title)
            # Use the Raptor tab icons installed with Cortex instead of stock
            # symbolic names, which show as red missing-icon placeholders on
            # images without the Adwaita action icons.
            page.set_icon_name(icon_name)
            return page_content

        content = add_page(
            "overview", "Overview", "raptor-tab-overview-symbolic")
        graphics_content = add_page(
            "graphics", "Graphics", "raptor-tab-graphics-symbolic")
        games_content = add_page(
            "games", "Games", "raptor-tab-games-symbolic")
        memory_content = add_page(
            "optimize", "Optimize", "raptor-tab-optimize-symbolic")
        storage_content = add_page(
            "storage", "Storage", "raptor-tab-storage-symbolic")
        settings_content = add_page(
            "settings", "Settings", "raptor-tab-settings-symbolic")

        self.mode_banner = Adw.Banner()
        self.mode_banner.set_revealed(True)
        self._update_mode_banner()
        content.append(self.mode_banner)

        # A compact front page for the control center. The detailed groups
        # below keep every existing control; this header answers "what is the
        # machine doing right now?" without making the user read the whole
        # page first.
        hero = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=14)
        hero.add_css_class("card")
        hero.set_margin_top(2)
        hero.set_margin_bottom(2)
        hero_text = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=3)
        hero_text.set_hexpand(True)
        hero_text.set_margin_top(12)
        hero_text.set_margin_bottom(12)
        hero_text.set_margin_start(16)
        hero_title = Gtk.Label(label="System control center", xalign=0)
        hero_title.add_css_class("title-3")
        hero_text.append(hero_title)
        self.hero_status = Gtk.Label(
            label="Live CPU, GPU, memory readings below.", xalign=0)
        self.hero_status.add_css_class("dim-label")
        self.hero_status.set_wrap(True)
        hero_text.append(self.hero_status)
        hero.append(hero_text)

        hero_actions = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        hero_actions.set_valign(Gtk.Align.CENTER)
        hero_actions.set_margin_end(16)
        hero_boost = Gtk.Button(label="Boost")
        hero_boost.add_css_class("suggested-action")
        hero_boost.add_css_class("pill")
        hero_boost.set_tooltip_text("Apply Performance mode and the saved one-tap settings")
        hero_boost.connect("clicked", self._on_pregame_boost)
        hero_actions.append(hero_boost)
        hero_restore = Gtk.Button(label="Restore Desktop")
        hero_restore.add_css_class("pill")
        hero_restore.set_tooltip_text("Return to Balanced mode and resume suspended services")
        hero_restore.connect("clicked", self._on_restore_desktop)
        hero_actions.append(hero_restore)
        hero_refresh = Gtk.Button.new_from_icon_name("view-refresh-symbolic")
        hero_refresh.add_css_class("flat")
        hero_refresh.set_tooltip_text("Refresh every live reading now")
        hero_refresh.connect("clicked", lambda _b: self._refresh_stats())
        hero_actions.append(hero_refresh)
        hero.append(hero_actions)
        content.append(hero)

        glance_group = Adw.PreferencesGroup(title="At a glance")
        self.glance_rows = {}
        for key, title in (
            ("cpu", "Processor"),
            ("gpu", "Graphics"),
            ("memory", "Memory"),
            ("battery", "Battery"),
            ("cpu_load", "CPU Load"),
            ("procs", "Top Processes"),
        ):
            row = Adw.ActionRow(title=title)
            label = Gtk.Label(label="")
            label.add_css_class("dim-label")
            label.set_xalign(1.0)
            label.set_wrap(True)
            label.set_justify(Gtk.Justification.RIGHT)
            row.add_suffix(label)
            glance_group.add(row)
            self.glance_rows[key] = label
        content.append(glance_group)

        # Charger Bypass is built into the OS and on by default: the battery
        # charges to 100%, then charging stops and the laptop runs from the
        # charger. raptor-charge-limiter.timer re-applies it. The switch turns
        # it off (normal charging) or on.
        battery_group = Adw.PreferencesGroup(title="Battery Care")
        battery_group.set_description(
            "Charger Bypass charges the battery to 100%, then stops charging "
            "and runs from the charger. On laptops with only a fixed "
            "battery-care mode (Lenovo conservation mode, Acer health mode "
            "or Samsung battery life extender), Raptor OS turns that mode on "
            "at 100% and off again at 95% or below, so the battery does not "
            "stop at the mode's lower limit. Raptor OS checks every minute. "
            "Some laptops do not expose charge control to Linux.")
        content.append(battery_group)

        battery_charge_row = Adw.ActionRow(title="Battery Charge")
        battery_charge_row.set_subtitle("Current charge and charging state")
        self.battery_bar = Gtk.LevelBar()
        self.battery_bar.set_min_value(0)
        self.battery_bar.set_max_value(1)
        self.battery_bar.set_size_request(160, -1)
        self.battery_bar.set_valign(Gtk.Align.CENTER)
        self.battery_charge_label = Gtk.Label(label="Reading")
        self.battery_charge_label.add_css_class("dim-label")
        self.battery_charge_label.set_xalign(1.0)
        battery_charge_row.add_suffix(self.battery_charge_label)
        battery_charge_row.add_suffix(self.battery_bar)
        battery_group.add(battery_charge_row)

        self.battery_bypass_switch = Adw.SwitchRow()
        self.battery_bypass_switch.set_title("Charger Bypass")
        self.battery_bypass_switch.set_subtitle(
            "Reading the battery controls…")
        self.battery_bypass_switch.set_active(True)
        self.battery_bypass_switch.set_sensitive(False)
        self.battery_bypass_switch.connect("notify::active", self._on_bypass_toggle)
        battery_group.add(self.battery_bypass_switch)
        self._bypass_syncing = False
        self._bypass_busy = False

        self.battery_labels = {}
        for key, title, subtitle in (
            ("health", "Battery Health",
             "Full-charge capacity compared with the design capacity"),
            ("cycles", "Cycle Count", "Charge cycles reported by the battery controller"),
            ("power", "Power Draw", "Current charge or discharge power"),
            ("temp", "Battery Temperature", "Pack temperature when the controller reports it"),
            ("time", "Time", "Estimated time to full or empty"),
        ):
            row = Adw.ActionRow(title=title)
            row.set_subtitle(subtitle)
            label = Gtk.Label(label="Reading")
            label.add_css_class("dim-label")
            label.set_xalign(1.0)
            row.add_suffix(label)
            battery_group.add(row)
            self.battery_labels[key] = label

        stats_group = Adw.PreferencesGroup(title="System Memory")
        content.append(stats_group)

        gpu_telemetry_group = Adw.PreferencesGroup(
            title="GPU telemetry",
            description="Live readings from the graphics driver. Unsupported sensors are simply omitted.")
        graphics_content.append(gpu_telemetry_group)

        ram_row = Adw.ActionRow(title="RAM Usage")
        self.ram_bar = Gtk.LevelBar()
        self.ram_bar.set_min_value(0)
        self.ram_bar.set_max_value(1)
        self.ram_bar.set_size_request(200, -1)
        self.ram_bar.set_valign(Gtk.Align.CENTER)
        self.ram_label = Gtk.Label(label="")
        self.ram_label.add_css_class("dim-label")
        ram_row.add_suffix(self.ram_label)
        ram_row.add_suffix(self.ram_bar)
        stats_group.add(ram_row)

        avail_ram_row = Adw.ActionRow(title="Available RAM")
        avail_ram_row.set_subtitle("Memory the system can hand out without swapping")
        self.avail_ram_label = Gtk.Label(label="")
        self.avail_ram_label.add_css_class("dim-label")
        avail_ram_row.add_suffix(self.avail_ram_label)
        stats_group.add(avail_ram_row)

        self.swap_row = Adw.ActionRow(title="Swap / zram")
        self.swap_label = Gtk.Label(label="")
        self.swap_label.add_css_class("dim-label")
        self.swap_row.add_suffix(self.swap_label)
        stats_group.add(self.swap_row)

        self.zram_row = Adw.ActionRow(title="zram compression")
        self.zram_label = Gtk.Label(label="")
        self.zram_label.add_css_class("dim-label")
        self.zram_row.add_suffix(self.zram_label)
        stats_group.add(self.zram_row)

        self.boost_row = Adw.ActionRow(title="CPU Boost")
        self.boost_label = Gtk.Label(label="")
        self.boost_label.add_css_class("dim-label")
        self.boost_row.add_suffix(self.boost_label)
        stats_group.add(self.boost_row)

        self.cpu_temp_row = Adw.ActionRow(title="CPU Temperature")
        self.cpu_temp_label = Gtk.Label(label="")
        self.cpu_temp_label.add_css_class("dim-label")
        self.cpu_temp_row.add_suffix(self.cpu_temp_label)
        stats_group.add(self.cpu_temp_row)


        self.gpu_temp_row = Adw.ActionRow(title="GPU Temperature")
        self.gpu_temp_label = Gtk.Label(label="")
        self.gpu_temp_label.add_css_class("dim-label")
        self.gpu_temp_row.add_suffix(self.gpu_temp_label)
        gpu_telemetry_group.add(self.gpu_temp_row)

        self.gpu_info_row = Adw.ActionRow(title="Graphics Processor")
        self.gpu_info_row.set_subtitle("Model, utilization, clock and dedicated memory when exposed by the driver")
        self.gpu_info_label = Gtk.Label(label="")
        self.gpu_info_label.add_css_class("dim-label")
        self.gpu_info_label.set_wrap(True)
        self.gpu_info_label.set_justify(Gtk.Justification.RIGHT)
        self.gpu_info_row.add_suffix(self.gpu_info_label)
        gpu_telemetry_group.add(self.gpu_info_row)

        self.gpu_mem_row = Adw.ActionRow(title="GPU Memory")
        self.gpu_mem_row.set_subtitle("Dedicated VRAM in use when the driver exposes it")
        self.gpu_mem_label = Gtk.Label(label="")
        self.gpu_mem_label.add_css_class("dim-label")
        self.gpu_mem_label.set_xalign(1.0)
        self.gpu_mem_label.set_wrap(True)
        self.gpu_mem_label.set_justify(Gtk.Justification.RIGHT)
        self.gpu_mem_row.add_suffix(self.gpu_mem_label)
        gpu_telemetry_group.add(self.gpu_mem_row)

        self.cpu_freq_row = Adw.ActionRow(title="CPU Frequency")
        self.cpu_freq_label = Gtk.Label(label="")
        self.cpu_freq_label.add_css_class("dim-label")
        self.cpu_freq_row.add_suffix(self.cpu_freq_label)
        stats_group.add(self.cpu_freq_row)

        uptime_row = Adw.ActionRow(title="Uptime")
        uptime_row.set_subtitle("Time since the last boot")
        self.uptime_label = Gtk.Label(label="")
        self.uptime_label.add_css_class("dim-label")
        uptime_row.add_suffix(self.uptime_label)
        stats_group.add(uptime_row)

        self.last_optimize_row = Adw.ActionRow(title="Last Optimization")
        self.last_optimize_label = Gtk.Label(label="")
        self.last_optimize_label.add_css_class("dim-label")
        self.last_optimize_row.add_suffix(self.last_optimize_label)
        stats_group.add(self.last_optimize_row)

        mode_group = Adw.PreferencesGroup(title="Performance Mode")
        mode_group.set_description(
            "Selects the matching system power profile through power-profiles-daemon, then tunes "
            "independent device power settings. KDE retains control of CPU policy and the battery slider.")
        content.append(mode_group)

        ICON_FALLBACKS = {
            "power_saving": "battery-low-symbolic",
            "balanced":     "media-playlist-shuffle-symbolic",
            "performance":  "starred-symbolic",
        }

        for key, (label, desc, _, color) in PERFORMANCE_MODES.items():
            icon = Gtk.Image.new_from_icon_name(ICON_FALLBACKS[key])
            icon.set_pixel_size(20)
            icon.set_valign(Gtk.Align.CENTER)
            icon.set_margin_end(4)

            check = Gtk.Image.new_from_icon_name("object-select-symbolic")
            check.set_pixel_size(16)
            check.set_valign(Gtk.Align.CENTER)

            row = Adw.ActionRow(title=label)
            row.set_subtitle(desc)
            row.set_activatable(True)
            row.connect("activated", self._on_mode_switch, key)
            row.add_prefix(icon)
            row.add_suffix(check)
            mode_group.add(row)

            self._mode_btns[key] = (row, icon, check)

        self._refresh_mode_buttons()

        # ── Graphics ────────────────────────────────────────────────────────────
        # GPU performance profile. This used to be a separate app called Raptor
        # GPU Profiler; it lives here now alongside system power modes, avoiding
        # two windows and two launchers for related performance controls.
        gfx_group = Adw.PreferencesGroup(
            title="Graphics",
            description="Tuning for your GPU. Applies immediately and survives reboot. "
                        "It always follows the power mode above, with no extra switch.")

        # Show the active power mode here too. The Overview buttons and the
        # battery icon both change power-profiles-daemon, so this row mirrors
        # the same state instead of leaving Graphics with no mode indication.
        self.gfx_mode_row = Adw.ActionRow(title="Power mode")
        self.gfx_mode_row.set_subtitle(
            "Follows the battery icon and the Performance Mode buttons on Overview.")
        self.gfx_mode_icon = Gtk.Image.new_from_icon_name("battery-low-symbolic")
        self.gfx_mode_icon.set_pixel_size(20)
        self.gfx_mode_row.add_prefix(self.gfx_mode_icon)
        self.gfx_mode_value = Gtk.Label(label="")
        self.gfx_mode_value.add_css_class("accent")
        self.gfx_mode_value.set_valign(Gtk.Align.CENTER)
        self.gfx_mode_row.add_suffix(self.gfx_mode_value)
        gfx_group.add(self.gfx_mode_row)

        if not os.path.exists("/usr/lib/raptor/gpu-detect.sh"):
            # gpu-detect.sh ships in the raptor-gpu-profile package. If that
            # package is not installed there is nothing to switch, so say so
            # rather than offering buttons that quietly do nothing.
            row = Adw.ActionRow(title="GPU profiles unavailable")
            row.set_subtitle(
                "Install the raptor-gpu-profile package to select a GPU "
                "performance profile.")
            gfx_group.add(row)
        else:
            follow_row = Adw.ActionRow(title="Automatic: GPU follows the power mode")
            follow_row.set_subtitle(
                "Power Saving, Balanced and Performance above always set the matching "
                "GPU profile, including battery icon changes. Picking a profile below "
                "applies it until the next power mode change.")
            gfx_group.add(follow_row)
            self._gfx_rows = {}
            for key, title, subtitle in GPU_PROFILES:
                check = Gtk.CheckButton(valign=Gtk.Align.CENTER)
                row = Adw.ActionRow(title=title, subtitle=subtitle)
                row.set_activatable(True)
                row_icon = Gtk.Image.new_from_icon_name("raptor-tab-graphics-symbolic")
                row_icon.set_pixel_size(16)
                row.add_prefix(row_icon)
                row.add_suffix(check)
                row.connect("activated", self._on_gpu_profile, key)
                gfx_group.add(row)
                self._gfx_rows[key] = (row, check)
            self._refresh_gpu_profile()

        graphics_content.append(gfx_group)

        # ── Game Library ─────────────────────────────────────────────────────────
        # The primary, front-and-centre feature: add a game once, then launch
        # it directly from Cortex. Launching automatically applies the game's
        # boost mode and tracks its CPU/RAM live while it runs, no manual
        # mode-switching or optimize-clicking needed for games in the library.
        game_group = Adw.PreferencesGroup(title="Game Library")
        game_group.set_description(
            "Launch a game here to boost automatically and monitor it live.")
        games_content.append(game_group)
        self._game_group = game_group
        self._game_rows = {}       # game id -> (Adw.ActionRow, monitor_labels dict)
        self._active_monitor = None  # ProcessMonitor for the currently-running tracked game
        self._active_game_id = None
        self._monitor_timer_id = None
        self._pre_launch_mode = None  # mode to restore to when the game exits

        self._games = load_game_library()
        self._rebuild_game_rows()

        add_game_row = Adw.ActionRow(title="Add a Game")
        add_game_row.set_subtitle("Point at a game executable, or launch by Steam App ID")
        add_game_row.set_activatable(True)
        add_icon = Gtk.Image.new_from_icon_name("list-add-symbolic")
        add_icon.set_pixel_size(18)
        add_game_row.add_prefix(add_icon)
        add_game_row.connect("activated", self._on_add_game_clicked)
        game_group.add(add_game_row)

        # Steam auto-detection
        scan_row = Adw.ActionRow(title="Scan for Steam Games")
        scan_row.set_subtitle("Auto-detect installed Steam games and add them to the library")
        scan_row.set_activatable(True)
        scan_icon = Gtk.Image.new_from_icon_name("view-refresh-symbolic")
        scan_icon.set_pixel_size(18)
        scan_row.add_prefix(scan_icon)
        scan_row.connect("activated", self._on_scan_steam_games)
        game_group.add(scan_row)

        # ── Simplified optimization ─────────────────────────────────────────────
        # One preset button for the common case, with the previous 6 raw
        # toggles moved into a collapsed "Advanced" row for anyone who wants
        # fine control, most people just want "make it faster" without
        # reading through 6 technical checkboxes first.
        opts_group = Adw.PreferencesGroup(title="Optimize Memory")
        opts_group.set_description(
            "One tap covers the common case, Performance mode, the matching GPU profile, "
            "pausing the services you picked, and reclaiming memory only under real pressure. "
            "The details live under \"What 1-tap does\" below; the switches under Advanced "
            "options change the manual run, not the one-tap boost.")
        memory_content.append(opts_group)

        # Quick Optimize, pressure-aware and deliberately non-disruptive
        quick_row = Adw.ActionRow(title="One-Click Boost")
        quick_row.set_subtitle(
            "Apply Performance mode, tune the GPU, pause the services you picked, "
            "swap up to 2 GiB of cold app memory into zram and compact memory. "
            "Restores when the game exits, use Restore Desktop any time.")
        quick_row.set_activatable(True)
        quick_icon = Gtk.Image.new_from_icon_name("system-run-symbolic")
        quick_icon.set_pixel_size(18)
        quick_row.add_prefix(quick_icon)
        quick_row.connect("activated", self._on_pregame_boost)
        opts_group.add(quick_row)

        # Optional and off by default: clear shader caches as part of the
        # one-tap boost. Reuses the same cleanup as the Quick Actions row.
        self.clear_shaders_row = self._switch_row(
            "Clear shader cache with 1-tap",
            "Also delete Mesa, DXVK and Steam shader caches during the boost, "
            "off by default, shaders rebuild on the next launch",
            self._settings.get("clear_shaders_with_boost", False))
        self.clear_shaders_row.connect(
            "notify::active", self._on_setting_toggle, "clear_shaders_with_boost")
        opts_group.add(self.clear_shaders_row)

        # What the one tap actually does, using the saved defaults, the
        # service list from /etc/raptor/cortex-suspend.conf and the
        # "Match GPU to performance mode" setting. Nothing here is a
        # prerequisite to pick again before boosting.
        what_expander = Adw.ExpanderRow(title="What 1-tap does")
        what_expander.set_subtitle("The saved defaults behind the button above")
        opts_group.add(what_expander)
        _paused_count = len(self._cortex_patterns)
        for _title, _sub in (
            ("Performance mode",
             "Switches to the Performance power profile"),
            ("GPU follows mode",
             "Sets the GPU profile to Max Performance automatically, "
             "using the matching profile for every power mode"),
            (f"Pause {_paused_count} optional service{'s' if _paused_count != 1 else ''}",
             "Suspends the indexers, thumbnailers and crash reporter picked on "
             "the Games page, paused, never killed, and resumed on exit"),
            ("Manual memory reclaim",
             "Swaps up to 2 GiB (15% of RAM) of cold pages from your own apps "
             "into zram and compacts memory; scheduled cleanup still runs only under pressure"),
            ("zram recompress",
             "Recompresses a bounded number of idle zram pages when supported, "
             "no disk writeback and no cache flush"),
            ("Protect the desktop from OOM",
             "Keeps the desktop and window manager alive first and lets "
             "browsers give up memory before they do on low-RAM machines"),
            ("Restores itself",
             "Services resume when the game exits, or use Restore Desktop any time"),
        ):
            _what_row = Adw.ActionRow(title=_title)
            _what_row.set_subtitle(_sub)
            what_expander.add_row(_what_row)

        # There used to be a collapsed expander with six manual memory
        # switches and a separate run button. That put kernel
        # tuning decisions on the user and made the same page behave two
        # different ways. Cortex now picks the safe policy itself (see
        # AUTO_MEMORY_ARGS) and every control on this page is one tap.

        # ── Resource-aware limits (shared with raptor-resources) ─────────────
        resource_tier = read_resource_tier_facts()
        resource_settings = load_resource_settings(resource_tier)
        ram_tier = resource_tier.get("ram_tier", "medium")
        gpu_tier = resource_tier.get("gpu_tier", "low")
        ram_mb = resource_tier.get("ram_mb", 0)
        ram_text = f"{ram_mb / 1024:.1f} GB" if ram_mb else "unknown RAM"
        if gpu_tier == "low":
            gpu_text = "integrated or old GPU"
        else:
            gpu_text = f"{resource_tier.get('gpu_kind', 'discrete')} GPU"
        resource_group = Adw.PreferencesGroup(title="Resource-aware limits")
        resource_group.set_description(
            f"This computer: {ram_tier} memory tier ({ram_text}), {gpu_text}. "
            "Raptor OS tunes browsers, chat and media apps, Steam and desktop "
            "effects to match. 4 GB systems get the strictest limits."
        )
        memory_content.append(resource_group)

        self.resource_guard_row = self._switch_row(
            "Memory guard",
            "Reclaim memory from browsers, chat apps and Steam only when free RAM is low",
            bool(resource_settings.get("memory_guard_enabled", True)))
        self.resource_guard_row.connect(
            "notify::active", self._on_resource_setting_toggle, "memory_guard_enabled")
        resource_group.add(self.resource_guard_row)

        self.resource_game_trim_row = self._switch_row(
            "Close heavy apps when a game starts",
            "On 4 GB and 8 GB systems, close browsers, chat, mail and media apps to give the game their RAM",
            bool(resource_settings.get("close_heavy_apps_on_game", ram_tier != "high")))
        self.resource_game_trim_row.connect(
            "notify::active", self._on_resource_setting_toggle, "close_heavy_apps_on_game")
        resource_group.add(self.resource_game_trim_row)

        guard_row = Adw.ActionRow(title="Run memory guard now")
        guard_row.set_subtitle(
            "Reclaim memory now if RAM is under pressure; otherwise nothing changes")
        run_guard_btn = Gtk.Button(label="Run Now")
        run_guard_btn.add_css_class("pill")
        run_guard_btn.set_valign(Gtk.Align.CENTER)
        run_guard_btn.connect("clicked", self._on_run_resource_guard)
        guard_row.add_suffix(run_guard_btn)
        resource_group.add(guard_row)
        self._resource_settings = resource_settings

        cortex_group = Adw.PreferencesGroup(title="Raptor Cortex, Game Mode")
        cortex_group.set_description(
            "Selected services are suspended when any game launches and resumed when it exits. "
            "These are the saved defaults 1-tap uses, no need to pick them again before boosting.")
        games_content.append(cortex_group)

        self._service_switches = {}
        for name, pattern in ALL_SERVICES:
            row = Adw.SwitchRow()
            row.set_title(name)
            row.set_subtitle(f"pgrep: {pattern}")
            row.set_active(pattern in self._cortex_patterns)
            row.connect("notify::active", self._on_cortex_toggle, pattern)
            cortex_group.add(row)
            self._service_switches[pattern] = row

        self.result_group = Adw.PreferencesGroup(title="Last Optimization")
        self.result_group.set_visible(False)
        memory_content.append(self.result_group)

        self.result_row = Adw.ActionRow()
        self.result_row.set_title("Freed")
        self.result_icon = Gtk.Image.new_from_icon_name("emblem-ok-symbolic")
        self.result_icon.add_css_class("success")
        self.result_row.add_prefix(self.result_icon)
        self.result_group.add(self.result_row)

        self.sus_group = Adw.PreferencesGroup(title="Currently Suspended")
        self.sus_group.set_visible(False)
        games_content.append(self.sus_group)

        self.sus_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=4)
        self.sus_group.add(self.sus_box)

        # ── Quick Actions ──────────────────────────────────────────────────────
        quick_group = Adw.PreferencesGroup(title="Quick Actions")
        quick_group.set_description(
            "One-click presets for common scenarios. Effects are immediate.")
        content.append(quick_group)

        boost_row = Adw.ActionRow(title="Pre-Game Boost")
        boost_row.set_subtitle(
            "Switch to Performance mode and pause the services you picked; reclaim memory only if RAM pressure is high. "
            "Restores when the game exits, use Restore Desktop any time")
        boost_row.set_activatable(True)
        boost_row.connect("activated", self._on_pregame_boost)
        boost_icon = Gtk.Image.new_from_icon_name("media-playback-start-symbolic")
        boost_icon.set_pixel_size(18)
        boost_row.add_prefix(boost_icon)
        quick_group.add(boost_row)

        restore_row = Adw.ActionRow(title="Restore Desktop")
        restore_row.set_subtitle(
            "Switch back to Balanced, resume all suspended services")
        restore_row.set_activatable(True)
        restore_row.connect("activated", self._on_restore_desktop)
        rest_icon = Gtk.Image.new_from_icon_name("go-home-symbolic")
        rest_icon.set_pixel_size(18)
        restore_row.add_prefix(rest_icon)
        quick_group.add(restore_row)

        shader_row = Adw.ActionRow(title="Clear Shader Cache")
        shader_row.set_subtitle(
            "Delete Mesa, DXVK, and Steam shader caches, fixes visual glitches, "
            "frees disk space (shaders rebuild on next game launch)")
        shader_row.set_activatable(True)
        shader_row.connect("activated", self._on_clear_shaders)
        shader_icon = Gtk.Image.new_from_icon_name("edit-clear-all-symbolic")
        shader_icon.set_pixel_size(18)
        shader_row.add_prefix(shader_icon)
        quick_group.add(shader_row)

        # ── Persistent Settings ────────────────────────────────────────────────
        persist_group = Adw.PreferencesGroup(title="Persistent Settings")
        persist_group.set_description(
            "These settings survive reboots and are applied automatically.")
        settings_content.append(persist_group)

        self.boot_mode_row = Adw.SwitchRow()
        self.boot_mode_row.set_title("Apply selected mode on every boot")
        self.boot_mode_row.set_subtitle(
            "Restores the Performance/Balanced/Power Saving mode after each reboot")
        self.boot_mode_row.set_active(self._settings.get("auto_apply_mode_on_boot", True))
        self.boot_mode_row.connect("notify::active", self._on_setting_toggle, "auto_apply_mode_on_boot")
        persist_group.add(self.boot_mode_row)

        self.auto_restore_row = Adw.SwitchRow()
        self.auto_restore_row.set_title("Auto-restore mode when a game closes")
        self.auto_restore_row.set_subtitle(
            "Applies to games launched from your Game Library, switches back to your previous mode when the game exits")
        self.auto_restore_row.set_active(self._settings.get("auto_restore_after_game", True))
        self.auto_restore_row.connect("notify::active", self._on_setting_toggle, "auto_restore_after_game")
        persist_group.add(self.auto_restore_row)

        # ── Network compatibility ──────────────────────────────────────────────
        network_group = Adw.PreferencesGroup(title="Wi-Fi Compatibility")
        network_group.set_description(
            "Raptor turns Wi-Fi power saving off by default so downloads and games do not stall, "
            "and Performance mode keeps it off. Turn on normal power saving here if battery life matters more.")
        settings_content.append(network_group)

        # The image ships wifi.powersave=2 (power saving off) globally, so the
        # switch starts On unless the saved drop-in explicitly enables it (3).
        wifi_powersave_disabled = True
        try:
            with open("/etc/NetworkManager/conf.d/91-raptor-wifi-powersave.conf",
                      encoding="utf-8") as wifi_conf:
                wifi_text = wifi_conf.read().replace(" ", "")
            if "powersave=3" in wifi_text and "powersave=2" not in wifi_text:
                wifi_powersave_disabled = False
        except OSError:
            pass
        self.wifi_powersave_row = Adw.SwitchRow()
        self.wifi_powersave_row.set_title("Disable Wi-Fi power saving")
        self.wifi_powersave_row.set_subtitle(
            "Compatibility mode for adapters that stall or block downloads. May reduce battery life; "
            "reconnect to Wi-Fi after changing.")
        self.wifi_powersave_row.set_active(wifi_powersave_disabled)
        self.wifi_powersave_row.connect("notify::active", self._on_wifi_powersave_toggle)
        network_group.add(self.wifi_powersave_row)

        # ── Scheduled Cleanup ─────────────────────────────────────────────────
        sched_group = Adw.PreferencesGroup(title="Scheduled Memory Cleanup")
        sched_group.set_description(
            "Automatically run memory optimization in the background on a timer. "
            "Useful for long gaming sessions where browser memory grows over time.")
        settings_content.append(sched_group)

        self.sched_enable_row = Adw.SwitchRow()
        self.sched_enable_row.set_title("Enable scheduled cleanup")
        self.sched_enable_row.set_subtitle("Runs the enabled optimization options above on a timer")
        self.sched_enable_row.set_active(self._settings.get("sched_cleanup_enabled", False))
        self.sched_enable_row.connect("notify::active", self._on_sched_toggle)
        sched_group.add(self.sched_enable_row)

        self.sched_interval_row = Adw.SpinRow.new_with_range(5, 120, 5)
        self.sched_interval_row.set_title("Cleanup interval (minutes)")
        self.sched_interval_row.set_subtitle("How often to run the automatic cleanup")
        self.sched_interval_row.set_value(self._settings.get("sched_cleanup_interval_min", 30))
        self.sched_interval_row.set_sensitive(self._settings.get("sched_cleanup_enabled", False))
        self.sched_interval_row.connect("changed", self._on_sched_interval_changed)
        sched_group.add(self.sched_interval_row)

        self.sched_status_row = Adw.ActionRow(title="Next cleanup")
        self.sched_status_label = Gtk.Label(label="Disabled")
        self.sched_status_label.add_css_class("dim-label")
        self.sched_status_row.add_suffix(self.sched_status_label)
        sched_group.add(self.sched_status_row)

        # Start timer if it was enabled last session
        if self._settings.get("sched_cleanup_enabled", False):
            self._start_sched_cleanup()

        btn_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=12)
        btn_box.set_halign(Gtk.Align.CENTER)
        memory_content.append(btn_box)

        self.run_btn = Gtk.Button(label="Quick Optimize")
        self.run_btn.add_css_class("suggested-action")
        self.run_btn.add_css_class("pill")
        self.run_btn.connect("clicked", self._on_pregame_boost)
        btn_box.append(self.run_btn)

        self.resume_btn = Gtk.Button(label="Resume All Services")
        self.resume_btn.add_css_class("pill")
        self.resume_btn.set_sensitive(False)
        self.resume_btn.connect("clicked", self.on_resume)
        btn_box.append(self.resume_btn)

        self.spinner = Gtk.Spinner()
        btn_box.append(self.spinner)

        self._build_storage_page(storage_content)
        self._view_stack.connect("notify::visible-child", self._on_view_switched)

    # ── Storage & optional backup handlers ─────────────────────────────────────

    def _build_storage_page(self, page):
        """Build the Storage page: Steam game backups, live usage and links."""
        self._storage_status = {}
        self._storage_status_busy = False
        self._storage_reload_queued = False
        self._storage_status_generation = 0
        self._storage_switch_guard = False
        self._storage_pending = set()
        self._storage_live_visible = False
        self._storage_live_timer = None
        self._steam_repair_running = False
        self._backup_switches = {}
        self._storage_usage_rows = {}
        self._storage_delete_btns = {}
        self._games_dialog = None
        self._games_scan_data = {}
        self._games_scan_busy = False
        self._games_saved_busy = False
        self._games_job_running = False
        self._games_selected = set()
        self._games_selection_loaded = False
        self._games_populating = False
        self._games_checks = {}
        self._games_scan_rows = []
        self._games_saved_rows = []
        self._games_saves_rows = []
        self._games_saved = {"steam_games": [], "steam_config": []}
        self._backup_base_subtitles = {
            "steam_games": "Optional. Copies selected installed Steam games into Steam's own backups folder.",
            "steam_config": "Optional. Copies Steam saves, user data and settings.",
        }

        backup_group = Adw.PreferencesGroup()
        backup_group.set_title("Games backups")
        backup_group.set_description(
            "Steam game backups and Steam saves/settings are bunched here under Games. "
            "Both are off by default and use no space until you start a backup. "
            "Turn a switch off to stop all future backups of that type; existing backups stay "
            "until you delete them. System image and application backups stay in Raptor Update Manager.")
        disable_all_btn = Gtk.Button(label="Turn Off All")
        disable_all_btn.add_css_class("flat")
        disable_all_btn.set_valign(Gtk.Align.CENTER)
        disable_all_btn.set_tooltip_text("Stop all future Steam game and save backups")
        disable_all_btn.connect("clicked", self._on_disable_all_backups_clicked)
        backup_group.set_header_suffix(disable_all_btn)
        page.append(backup_group)

        for key in GAMES_BACKUP_KEYS:
            row = Adw.SwitchRow()
            row.set_title(BACKUP_CATEGORY_LABELS[key])
            row.set_subtitle(self._backup_base_subtitles[key])
            row.connect("notify::active", self._on_backup_switch_toggled, key)
            backup_group.add(row)
            self._backup_switches[key] = row

        storage_group = Adw.PreferencesGroup()
        storage_group.set_title("Game backup storage")
        storage_group.set_description(
            "Live backup space, refreshed every few seconds while this page is open. "
            "Fast delete clears the list at once and frees the space in the background.")
        page.append(storage_group)

        self.storage_total_row = Adw.ActionRow()
        self.storage_total_row.set_title("Total game backup storage")
        self.storage_total_row.set_subtitle("Checking backup folders...")
        self.storage_refresh_btn = Gtk.Button.new_from_icon_name("view-refresh-symbolic")
        self.storage_refresh_btn.add_css_class("flat")
        self.storage_refresh_btn.set_tooltip_text("Refresh backup sizes now")
        self.storage_refresh_btn.set_valign(Gtk.Align.CENTER)
        self.storage_refresh_btn.connect(
            "clicked", lambda _button: self._load_storage_status_async(force=True))
        self.storage_total_row.add_suffix(self.storage_refresh_btn)
        storage_group.add(self.storage_total_row)

        for key in GAMES_BACKUP_KEYS:
            row = Adw.ActionRow()
            row.set_title(BACKUP_CATEGORY_LABELS[key])
            row.set_subtitle("Off")
            delete_btn = Gtk.Button(label="Delete All")
            delete_btn.add_css_class("pill")
            delete_btn.set_valign(Gtk.Align.CENTER)
            delete_btn.set_sensitive(False)
            delete_btn.set_tooltip_text(
                f"Instantly delete all saved {BACKUP_CATEGORY_LABELS[key].lower()}")
            delete_btn.connect("clicked", self._on_storage_delete_clicked, key)
            row.add_suffix(delete_btn)
            self._storage_delete_btns[key] = delete_btn
            self._storage_usage_rows[key] = row
            storage_group.add(row)

        manage_group = Adw.PreferencesGroup()
        manage_group.set_title("Steam backups")
        manage_group.set_description(
            "Pick installed games to back up, restore a backup, or open Steam's own backup window. "
            "Game backups are saved in Steam's official backups folder so Steam detects them.")
        page.append(manage_group)

        games_row = Adw.ActionRow()
        games_row.set_title("Manage Steam games and saves")
        games_row.set_subtitle(
            "Select games, back up, restore or delete. Fast delete frees space in the background.")
        games_button = Gtk.Button(label="Manage Games")
        games_button.add_css_class("pill")
        games_button.set_valign(Gtk.Align.CENTER)
        games_button.connect("clicked", self._on_open_games_backup)
        games_row.add_suffix(games_button)
        manage_group.add(games_row)

        self.games_dest_row = Adw.ActionRow(
            title="Saved game backups", subtitle="Steam's official backups folder")
        manage_group.add(self.games_dest_row)

        update_row = Adw.ActionRow()
        update_row.set_title("System and app backups")
        update_row.set_subtitle(
            "System image backups and all application backups are managed in Raptor Update Manager.")
        update_button = Gtk.Button(label="Open Update Manager")
        update_button.add_css_class("pill")
        update_button.set_valign(Gtk.Align.CENTER)
        update_button.connect("clicked", self._on_open_backup_manager)
        update_row.add_suffix(update_button)
        manage_group.add(update_row)

        tools_group = Adw.PreferencesGroup()
        tools_group.set_title("Storage tools")
        tools_group.set_description(
            "Helpers that clean broken download data without touching installed games or saves.")
        page.append(tools_group)
        repair_row = Adw.ActionRow()
        repair_row.set_title("Repair Steam downloads")
        repair_row.set_subtitle(
            "Close Steam first. Removes old download overrides, partial download files "
            "and stale DNS entries, so Steam can fetch them again.")
        repair_button = Gtk.Button(label="Repair")
        repair_button.add_css_class("pill")
        repair_button.set_valign(Gtk.Align.CENTER)
        repair_button.connect("clicked", self._on_repair_steam_clicked)
        repair_row.add_suffix(repair_button)
        tools_group.add(repair_row)

        self._load_storage_status_async()

    def _on_view_switched(self, stack, _pspec):
        try:
            active = stack.get_visible_child_name()
        except Exception:
            return
        if active != "storage":
            self._storage_live_visible = False
            return
        self._storage_live_visible = True
        self._load_storage_status_async(force=True)
        if getattr(self, "_storage_live_timer", None) is None:
            # Five seconds is live enough for a storage total and avoids
            # spawning backup-helper constantly while a large backup exists.
            self._storage_live_timer = GLib.timeout_add_seconds(5, self._storage_live_tick)

    def _storage_live_tick(self):
        if getattr(self, "_destroyed", False) or not getattr(self, "_storage_live_visible", False):
            self._storage_live_timer = None
            return False
        self._load_storage_status_async()
        return True

    def _load_storage_status_async(self, force=False):
        """Read fast game backup state from backup-helper off the UI thread."""
        if self._storage_status_busy:
            if force:
                self._storage_reload_queued = True
            return
        self._storage_status_busy = True
        self._storage_reload_queued = False
        try:
            self.storage_refresh_btn.set_sensitive(False)
        except Exception:
            pass
        if not self._storage_status:
            self.storage_total_row.set_subtitle("Checking backup folders...")
        generation = self._storage_status_generation

        def worker():
            data = None
            error = ""
            try:
                proc = subprocess.run(
                    [BACKUP_HELPER, "user-status"], capture_output=True, text=True, timeout=20)
                if proc.returncode == 0 and (proc.stdout or "").strip():
                    parsed = json.loads(proc.stdout)
                    if isinstance(parsed, dict):
                        data = parsed
                    else:
                        error = "Backup status returned an unexpected answer."
                else:
                    error = ((proc.stderr or proc.stdout or "").strip()
                             or f"Backup status failed with exit code {proc.returncode}.")
            except Exception as exc:
                error = str(exc)
            GLib.idle_add(self._finish_storage_status, data, error, generation)

        threading.Thread(target=worker, daemon=True).start()

    def _finish_storage_status(self, data, error, generation):
        self._storage_status_busy = False
        if getattr(self, "_destroyed", False):
            return False
        try:
            self.storage_refresh_btn.set_sensitive(True)
        except Exception:
            pass
        if generation != self._storage_status_generation:
            self._storage_reload_queued = True
        elif error or not isinstance(data, dict):
            if not self._storage_status:
                self.storage_total_row.set_subtitle("Could not read backup folders")
                self._show_toast(f"Backup status: {error or 'unavailable'}")
        else:
            self._apply_storage_status(data)
        if self._storage_reload_queued:
            self._storage_reload_queued = False
            self._load_storage_status_async(force=True)
        return False

    def _refresh_storage_total(self):
        data = self._storage_status
        games = data.get("games") if isinstance(data.get("games"), dict) else {}
        enabled_count = sum(
            1 for key in GAMES_BACKUP_KEYS
            if isinstance(data.get(key), dict) and data[key].get("enabled"))
        total = str(games.get("bytes_text") or data.get("user_total_bytes_text") or "0 B")
        self.storage_total_row.set_subtitle(
            f"{total} used · {enabled_count} of 2 game backup types turned on · live")
        official = str(games.get("official_steam_backup_folder") or "")
        steam_games = data.get("steam_games") if isinstance(data.get("steam_games"), dict) else {}
        destination = str(steam_games.get("destination") or official or "")
        if destination:
            suffix = " (Steam's official backups folder)" if destination == official else ""
            self.games_dest_row.set_subtitle(destination + suffix)

    def _apply_storage_status(self, data):
        self._storage_status = data
        self._refresh_storage_total()
        self._storage_switch_guard = True
        try:
            for key, row in self._backup_switches.items():
                if key in self._storage_pending:
                    continue
                section = data.get(key)
                row.set_active(
                    bool(section.get("enabled", False)) if isinstance(section, dict) else False)
        finally:
            self._storage_switch_guard = False
        for key in GAMES_BACKUP_KEYS:
            self._apply_usage_row(key)
        self._refresh_storage_subtitles()
        if getattr(self, "_games_dialog", None) is not None:
            self._update_games_controls()

    def _apply_usage_row(self, key):
        section = self._storage_status.get(key)
        if not isinstance(section, dict):
            section = {}
        row = self._storage_usage_rows.get(key)
        if row is None:
            return
        backups = section.get("backups")
        count = len(backups) if isinstance(backups, list) else 0
        parts = [f"{count} {'backup' if count == 1 else 'backups'}",
                 str(section.get("bytes_text") or "0 B")]
        destination = str(section.get("destination") or "")
        if destination:
            parts.append(destination)
            if section.get("destination_exists") is False:
                parts.append("folder not created yet")
        row.set_subtitle(" · ".join(parts))
        button = getattr(self, "_storage_delete_btns", {}).get(key)
        if button is not None:
            button.set_sensitive(count > 0)
            button.set_tooltip_text(
                f"Instantly delete all {count} saved {BACKUP_CATEGORY_LABELS[key].lower()} "
                f"backup{'' if count == 1 else 's'}" if count > 0
                else f"No {BACKUP_CATEGORY_LABELS[key].lower()} backups to delete")

    def _on_storage_delete_clicked(self, _button, key):
        if getattr(self, "_destroyed", False):
            return
        section = self._storage_status.get(key)
        if not isinstance(section, dict):
            section = {}
        backups = section.get("backups")
        backups = backups if isinstance(backups, list) else []
        if not backups:
            self._show_toast("There are no backups to delete.")
            return
        label = BACKUP_CATEGORY_LABELS[key].lower()
        count = len(backups)
        heading = f"Delete all {label}?"
        body = (
            f"This instantly deletes {count} saved backup{'' if count == 1 else 's'} "
            f"and frees {section.get('bytes_text') or '0 B'} in the background. "
            "This cannot be undone.")
        def handle(_dialog, response):
            if response != "delete":
                return
            button = getattr(self, "_storage_delete_btns", {}).get(key)
            if button is not None:
                button.set_sensitive(False)
            threading.Thread(
                target=self._delete_storage_backups_worker, args=(key, count), daemon=True).start()
        try:
            dialog = Adw.AlertDialog(heading=heading, body=body)
            dialog.add_response("cancel", "Cancel")
            dialog.add_response("delete", "Delete All")
            dialog.set_response_appearance("delete", Adw.ResponseAppearance.DESTRUCTIVE)
            dialog.set_close_response("cancel")
            dialog.connect("response", handle)
            dialog.present(self)
        except Exception as exc:
            self._show_toast(f"Could not open the delete dialog: {exc}")

    def _delete_storage_backups_worker(self, key, expected):
        deleted = expected
        error = ""
        try:
            proc = subprocess.run(
                [BACKUP_HELPER, "user-delete-all", "--category", key, "--confirm"],
                capture_output=True, text=True, timeout=120)
            if proc.returncode != 0:
                error = ((proc.stderr or proc.stdout or "").strip()
                         or f"Backup helper failed with exit code {proc.returncode}.")
            else:
                try:
                    result = json.loads((proc.stdout or "").strip() or "{}")
                    deleted = int((result.get(key) or {}).get("deleted", expected))
                except (ValueError, TypeError):
                    pass
        except Exception as exc:
            error = str(exc)
        GLib.idle_add(self._finish_storage_delete, key, deleted, error)

    def _finish_storage_delete(self, key, deleted, error):
        if getattr(self, "_destroyed", False):
            return False
        label = BACKUP_CATEGORY_LABELS.get(key, "Backup")
        if error:
            self._show_toast(f"Could not delete {label}: {error[:180]}")
        else:
            self._show_toast(
                f"Deleted {deleted} {label} backup{'' if deleted == 1 else 's'}. "
                "Space is freed in the background.")
            section = self._storage_status.get(key)
            if isinstance(section, dict):
                section["backups"] = []
                section["bytes"] = 0
                section["bytes_text"] = "0 B"
                self._apply_usage_row(key)
                self._refresh_storage_subtitles()
                self._refresh_storage_total()
        self._storage_status_generation += 1
        self._load_storage_status_async(force=True)
        if getattr(self, "_games_dialog", None) is not None:
            self._games_refresh_saved_async()
        return False

    def _refresh_storage_subtitles(self):
        for key, row in self._backup_switches.items():
            section = self._storage_status.get(key)
            if not isinstance(section, dict):
                section = {}
            backups = section.get("backups")
            count = len(backups) if isinstance(backups, list) else 0
            size = str(section.get("bytes_text") or "0 B")
            enabled = bool(section.get("enabled", False))
            row.set_subtitle(
                f"{self._backup_base_subtitles[key]} {'On' if enabled else 'Off'} · "
                f"{count} saved · {size}.")

    def _on_disable_all_backups_clicked(self, _button=None):
        if self._storage_pending:
            # A switch is still saving. Turn Off All runs again as soon as
            # that request finishes so a pending On cannot win.
            self._pending_disable_all = True
            self._show_toast(
                "Finishing the current backup change, then turning all backups off.")
            return
        changed = False
        for key, row in self._backup_switches.items():
            if row.get_active():
                row.set_active(False)
                changed = True
        if not changed:
            self._show_toast("All Steam backups are already off.")

    def _on_backup_switch_toggled(self, row, _pspec, key):
        if self._storage_switch_guard:
            return
        enabled = bool(row.get_active())
        if key in self._storage_pending:
            self._storage_switch_guard = True
            try:
                row.set_active(not enabled)
            finally:
                self._storage_switch_guard = False
            return
        self._storage_pending.add(key)
        row.set_sensitive(False)

        def worker():
            ok, detail = False, ""
            try:
                proc = subprocess.run(
                    [BACKUP_HELPER, "set-user-permission", key,
                     "--enabled", "on" if enabled else "off"],
                    capture_output=True, text=True, timeout=60)
                if proc.returncode == 0:
                    ok = True
                else:
                    detail = ((proc.stderr or proc.stdout or "").strip()
                              or f"Backup helper failed with exit code {proc.returncode}.")
            except Exception as exc:
                detail = str(exc)
            GLib.idle_add(self._finish_backup_switch, key, enabled, ok, detail)

        threading.Thread(target=worker, daemon=True).start()

    def _finish_backup_switch(self, key, enabled, ok, detail):
        self._storage_pending.discard(key)
        if getattr(self, "_destroyed", False):
            return False
        row = self._backup_switches.get(key)
        if row is not None:
            row.set_sensitive(True)
            if not ok:
                self._storage_switch_guard = True
                try:
                    row.set_active(not enabled)
                finally:
                    self._storage_switch_guard = False
        if ok:
            section = self._storage_status.get(key)
            if not isinstance(section, dict):
                section = {}
                self._storage_status[key] = section
            section["enabled"] = enabled
            self._storage_status_generation += 1
            label = BACKUP_CATEGORY_LABELS[key]
            if enabled:
                self._show_toast(f"{label} turned on. Open Manage Games to choose what to back up.")
            else:
                self._show_toast(f"{label} turned off. Existing backups were kept.")
            self._apply_usage_row(key)
            self._refresh_storage_subtitles()
            self._refresh_storage_total()
            self._load_storage_status_async(force=True)
            if getattr(self, "_games_dialog", None) is not None:
                self._update_games_controls()
        else:
            detail_text = (detail or "").strip()
            self._show_toast(
                f"Could not save the {BACKUP_CATEGORY_LABELS[key].lower()} setting: "
                f"{detail_text or 'permission denied'}")
        if getattr(self, "_pending_disable_all", False):
            if not ok:
                self._pending_disable_all = False
            elif not self._storage_pending:
                self._pending_disable_all = False
                GLib.idle_add(self._on_disable_all_backups_clicked)
        return False

    def _on_repair_steam_clicked(self, _button=None):
        if self._steam_repair_running:
            self._show_toast("Steam repair is already running.")
            return
        try:
            dialog = Adw.AlertDialog(
                heading="Repair Steam downloads?",
                body=("Close Steam completely first. Raptor OS will remove old download "
                      "overrides, partial download files and stale DNS entries. Installed "
                      "games and saves stay. You may need to start the download again."))
            dialog.add_response("cancel", "Cancel")
            dialog.add_response("repair", "Repair downloads")
            dialog.set_response_appearance("repair", Adw.ResponseAppearance.SUGGESTED)
            dialog.set_default_response("cancel")
            dialog.set_close_response("cancel")
            dialog.connect("response", self._on_repair_steam_response)
            dialog.present(self)
        except Exception as exc:
            self._show_toast(f"Could not open the Steam repair dialog: {exc}")

    def _on_repair_steam_response(self, _dialog, response):
        if response != "repair" or self._steam_repair_running:
            return
        self._steam_repair_running = True
        self._show_toast("Checking Steam and repairing downloads...")

        def worker():
            ok = False
            detail = ""
            try:
                proc = subprocess.run(
                    ["/usr/lib/raptor/steam-config-repair", "--repair-downloads"],
                    capture_output=True, text=True, timeout=120)
                output = ((proc.stdout or "") + "\n" + (proc.stderr or "")).strip()
                if proc.returncode == 0:
                    ok = True
                    detail = output
                elif proc.returncode == 2:
                    detail = output or "Close Steam completely, then try again."
                else:
                    detail = output or f"Steam repair failed with exit code {proc.returncode}."
            except Exception as exc:
                detail = str(exc)
            GLib.idle_add(self._finish_steam_repair, ok, detail)

        threading.Thread(target=worker, daemon=True).start()

    def _finish_steam_repair(self, ok, detail):
        self._steam_repair_running = False
        if getattr(self, "_destroyed", False):
            return False
        fallback = ("Start Steam and resume the download." if ok
                    else "Close Steam completely, then try again.")
        try:
            dialog = Adw.AlertDialog(
                heading="Steam downloads repaired" if ok else "Steam downloads were not repaired",
                body=detail or fallback)
            dialog.add_response("ok", "OK")
            dialog.set_default_response("ok")
            dialog.set_close_response("ok")
            dialog.present(self)
        except Exception:
            self._show_toast(detail or fallback)
        return False

    def _on_open_backup_manager(self, _button=None):
        launcher = "/usr/bin/raptor-update-launcher"
        command = [launcher if os.path.exists(launcher) else "/usr/bin/raptor-update", "--backups"]
        try:
            subprocess.Popen(
                command, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL, start_new_session=True)
        except OSError as exc:
            self._show_toast(f"Could not open Update Manager: {exc}")

    # ── Steam games backup dialog ───────────────────────────────────────────────

    def _on_open_games_backup(self, _button=None):
        if getattr(self, "_games_dialog", None) is not None:
            try:
                self._games_dialog.present()
            except Exception:
                self._games_dialog = None
            else:
                self._games_scan_async()
                self._games_refresh_saved_async()
                return
        self._games_scan_data = {}
        self._games_selected = set()
        self._games_selection_loaded = False
        self._games_checks = {}
        self._games_scan_rows = []
        self._games_saved = {"steam_games": [], "steam_config": []}

        window = Adw.Window(transient_for=self, modal=False)
        window.set_title("Steam Game Backups")
        window.set_default_size(780, 660)
        root = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        header = Adw.HeaderBar()
        refresh_btn = Gtk.Button.new_from_icon_name("view-refresh-symbolic")
        refresh_btn.set_tooltip_text("Scan Steam and refresh saved backups")
        refresh_btn.connect(
            "clicked", lambda _b: (self._games_scan_async(), self._games_refresh_saved_async()))
        header.pack_end(refresh_btn)
        root.append(header)
        page = Adw.PreferencesPage()
        page.set_vexpand(True)
        root.append(page)
        window.set_content(root)
        window.connect("close-request", self._on_games_dialog_closed)
        self._games_dialog = window

        info_group = Adw.PreferencesGroup(title="Steam backups")
        info_group.set_description(
            "Backups are stored in Steam's official backups folder. Restoring puts the game "
            "and its app manifest back into your Steam library so Steam detects it.")
        page.append(info_group)

        self._games_status_row = Adw.ActionRow(title="Steam", subtitle="Scanning...")
        info_group.add(self._games_status_row)

        self._games_dest_row = Adw.ActionRow(
            title="Backup folder", subtitle="Steam's official backups folder")
        info_group.add(self._games_dest_row)

        self._games_backup_games_row = Adw.ActionRow(
            title="Back up selected games",
            subtitle="Scan Steam, then select games below.")
        self._games_backup_games_btn = Gtk.Button(label="Back Up Selected")
        self._games_backup_games_btn.add_css_class("suggested-action")
        self._games_backup_games_btn.add_css_class("pill")
        self._games_backup_games_btn.set_valign(Gtk.Align.CENTER)
        self._games_backup_games_btn.set_sensitive(False)
        self._games_backup_games_btn.connect("clicked", self._on_games_backup_clicked)
        self._games_backup_games_row.add_suffix(self._games_backup_games_btn)
        info_group.add(self._games_backup_games_row)

        self._games_backup_saves_row = Adw.ActionRow(
            title="Back up Steam saves and settings",
            subtitle="Copies saves, user data and configuration. Game files are not included.")
        self._games_backup_saves_btn = Gtk.Button(label="Back Up Saves")
        self._games_backup_saves_btn.add_css_class("pill")
        self._games_backup_saves_btn.set_valign(Gtk.Align.CENTER)
        self._games_backup_saves_btn.connect("clicked", self._on_games_backup_saves_clicked)
        self._games_backup_saves_row.add_suffix(self._games_backup_saves_btn)
        info_group.add(self._games_backup_saves_row)

        self._games_official_row = Adw.ActionRow(
            title="Steam's own backup window",
            subtitle="Opens Steam's built-in backup for the first selected game (needs Steam running).")
        self._games_official_btn = Gtk.Button(label="Open in Steam")
        self._games_official_btn.add_css_class("pill")
        self._games_official_btn.set_valign(Gtk.Align.CENTER)
        self._games_official_btn.set_sensitive(False)
        self._games_official_btn.connect("clicked", self._on_games_open_official_clicked)
        self._games_official_row.add_suffix(self._games_official_btn)
        info_group.add(self._games_official_row)

        self._games_scan_group = Adw.PreferencesGroup(title="Installed Steam games")
        self._games_scan_group.set_description(
            "Select the games to back up. Large games can take a while; the backup is verified when done.")
        scan_buttons = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        select_all = Gtk.Button(label="Select All")
        select_all.add_css_class("pill")
        select_all.connect("clicked", lambda _b: self._set_games_selection(True))
        select_none = Gtk.Button(label="Select None")
        select_none.add_css_class("pill")
        select_none.connect("clicked", lambda _b: self._set_games_selection(False))
        scan_buttons.append(select_all)
        scan_buttons.append(select_none)
        self._games_scan_group.set_header_suffix(scan_buttons)
        page.append(self._games_scan_group)
        placeholder = Adw.ActionRow(
            title="Scanning Steam...", subtitle="Looking for installed games.")
        self._games_scan_group.add(placeholder)
        self._games_scan_rows.append(placeholder)

        self._games_saved_group = Adw.PreferencesGroup(title="Saved game backups")
        self._games_saved_group.set_description(
            "Restore puts the game files back and asks before replacing newer files. "
            "Delete clears the backup instantly and frees the space in the background.")
        page.append(self._games_saved_group)
        self._add_games_placeholder(
            self._games_saved_group, self._games_saved_rows, "No saved game backups yet.")

        self._games_saves_group = Adw.PreferencesGroup(title="Saved saves and settings")
        page.append(self._games_saves_group)
        self._add_games_placeholder(
            self._games_saves_group, self._games_saves_rows, "No saved saves backup yet.")

        window.present()
        self._games_scan_async()
        self._games_refresh_saved_async()

    def _on_games_dialog_closed(self, _window):
        self._games_dialog = None
        return False

    def _add_games_placeholder(self, group, store, title):
        row = Adw.ActionRow(title=title)
        icon = Gtk.Image.new_from_icon_name("drive-harddisk-symbolic")
        icon.add_css_class("dim-label")
        row.add_prefix(icon)
        group.add(row)
        store.append(row)

    def _set_games_selection(self, active):
        self._games_populating = True
        try:
            for appid, check in self._games_checks.items():
                check.set_active(bool(active))
                if active:
                    self._games_selected.add(appid)
                else:
                    self._games_selected.discard(appid)
        finally:
            self._games_populating = False
        self._update_games_controls()
        self._save_games_selection()

    def _on_game_check_toggled(self, check, appid):
        if getattr(self, "_games_populating", False):
            return
        if check.get_active():
            self._games_selected.add(appid)
        else:
            self._games_selected.discard(appid)
        self._update_games_controls()
        self._save_games_selection()

    def _save_games_selection(self):
        payload = json.dumps({"backup_steam_selected_games": sorted(self._games_selected)})
        def worker():
            try:
                subprocess.run(
                    [BACKUP_HELPER, "update-user-settings"], input=payload,
                    capture_output=True, text=True, timeout=30)
            except Exception:
                pass
        threading.Thread(target=worker, daemon=True).start()

    def _games_meta(self):
        return {
            str(game.get("appid")): game
            for game in ((getattr(self, "_games_scan_data", {}) or {}).get("games") or [])
            if isinstance(game, dict)
        }

    def _games_scan_async(self):
        if getattr(self, "_games_scan_busy", False):
            return
        self._games_scan_busy = True
        try:
            self._games_status_row.set_subtitle("Scanning Steam libraries and installed games...")
        except Exception:
            pass
        def worker():
            data = None
            error = ""
            settings = {}
            try:
                proc = subprocess.run(
                    [BACKUP_HELPER, "steam-scan"], capture_output=True, text=True, timeout=180)
                if proc.returncode == 0 and (proc.stdout or "").strip():
                    data = json.loads(proc.stdout)
                else:
                    error = ((proc.stderr or proc.stdout or "").strip()
                             or f"exit {proc.returncode}")
                if not error:
                    prefs = subprocess.run(
                        [BACKUP_HELPER, "user-settings"],
                        capture_output=True, text=True, timeout=30)
                    if prefs.returncode == 0 and (prefs.stdout or "").strip():
                        loaded = json.loads(prefs.stdout)
                        if isinstance(loaded, dict):
                            settings = loaded
            except Exception as exc:
                error = str(exc)
            GLib.idle_add(self._finish_games_scan, data, error, settings)
        threading.Thread(target=worker, daemon=True).start()

    def _finish_games_scan(self, data, error, user_settings=None):
        self._games_scan_busy = False
        if getattr(self, "_destroyed", False) or getattr(self, "_games_dialog", None) is None:
            return False
        if error or not isinstance(data, dict):
            self._games_status_row.set_subtitle(f"Could not scan Steam: {error or 'unavailable'}")
            return False
        self._games_scan_data = data
        games = data.get("games") or []
        root = str(data.get("steam_root") or "")
        dest = str(data.get("destination") or "")
        saves_dest = str(data.get("saves_destination") or "")
        if root:
            self._games_status_row.set_subtitle(
                f"{len(games)} installed game{'' if len(games) == 1 else 's'} · Steam folder: {root}")
        else:
            self._games_status_row.set_subtitle(
                "Steam was not found. Install Steam and start it once.")
        self._games_dest_row.set_subtitle(
            f"Games: {dest or 'Steam backups folder'}"
            + (f" · Saves: {saves_dest}" if saves_dest else ""))
        installed = {str(game.get("appid")) for game in games if isinstance(game, dict)}
        if not self._games_selection_loaded and isinstance(user_settings, dict):
            saved = user_settings.get("backup_steam_selected_games") or []
            self._games_selected = {str(item) for item in saved if str(item) in installed}
            self._games_selection_loaded = True
        self._games_selected = {appid for appid in self._games_selected if appid in installed}
        self._populate_games_scan(games)
        self._update_games_controls()
        return False

    def _populate_games_scan(self, games):
        group = getattr(self, "_games_scan_group", None)
        if group is None:
            return
        for row in list(getattr(self, "_games_scan_rows", [])):
            try:
                group.remove(row)
            except Exception:
                pass
        self._games_scan_rows = []
        self._games_checks = {}
        self._games_populating = True
        try:
            if not games:
                row = Adw.ActionRow(
                    title="No Steam games found",
                    subtitle="Steam was not found, or no installed games have an app manifest.")
                group.add(row)
                self._games_scan_rows.append(row)
                return
            for game in games:
                if not isinstance(game, dict):
                    continue
                appid = str(game.get("appid") or "")
                if not appid:
                    continue
                check = Gtk.CheckButton()
                check.set_active(appid in self._games_selected)
                check.connect("toggled", self._on_game_check_toggled, appid)
                row = Adw.ActionRow(title=str(game.get("name") or f"Steam game {appid}"))
                row.set_subtitle(
                    f"App ID {appid} · {_fmt_backup_size(game.get('bytes', 0))} · "
                    f"{game.get('file_count', 0)} files · {game.get('install_dir', '')}")
                row.add_prefix(check)
                row.set_activatable_widget(check)
                group.add(row)
                self._games_checks[appid] = check
                self._games_scan_rows.append(row)
        finally:
            self._games_populating = False

    def _update_games_controls(self):
        if getattr(self, "_games_dialog", None) is None:
            return
        running = bool(getattr(self, "_games_job_running", False))
        status = self._storage_status if isinstance(getattr(self, "_storage_status", None), dict) else {}
        games_section = status.get("steam_games") if isinstance(status.get("steam_games"), dict) else {}
        saves_section = status.get("steam_config") if isinstance(status.get("steam_config"), dict) else {}
        games_enabled = bool(games_section.get("enabled"))
        saves_enabled = bool(saves_section.get("enabled"))
        scan = getattr(self, "_games_scan_data", {}) or {}
        saves_info = scan.get("saves") if isinstance(scan.get("saves"), dict) else {}
        selected = sorted(getattr(self, "_games_selected", ()))
        meta = self._games_meta()
        estimated = sum(int((meta.get(appid) or {}).get("bytes") or 0) for appid in selected)
        try:
            self._games_backup_games_btn.set_sensitive(
                not running and games_enabled and bool(selected) and bool(scan))
            self._games_official_btn.set_sensitive(
                not running and bool(selected) and bool(scan.get("steam_found")))
            self._games_backup_saves_btn.set_sensitive(
                not running and saves_enabled and bool(saves_info.get("available")))
            if not games_enabled:
                self._games_backup_games_row.set_subtitle(
                    "Turn on Steam game backups on the Storage page first.")
            elif selected:
                self._games_backup_games_row.set_subtitle(
                    f"{len(selected)} selected · {_fmt_backup_size(estimated)} estimated.")
            else:
                self._games_backup_games_row.set_subtitle("Select one or more installed games below.")
            if not saves_enabled:
                self._games_backup_saves_row.set_subtitle(
                    "Turn on Steam saves and settings backups on the Storage page first.")
            elif saves_info.get("available"):
                self._games_backup_saves_row.set_subtitle(
                    f"Ready · {saves_info.get('file_count', 0)} files · "
                    f"{_fmt_backup_size(saves_info.get('bytes', 0))}.")
            else:
                self._games_backup_saves_row.set_subtitle(
                    "No Steam saves or configuration were found yet.")
        except Exception:
            pass

    def _games_refresh_saved_async(self):
        if getattr(self, "_games_saved_busy", False):
            return
        self._games_saved_busy = True
        def worker():
            data = None
            error = ""
            try:
                proc = subprocess.run(
                    [BACKUP_HELPER, "user-status"], capture_output=True, text=True, timeout=30)
                if proc.returncode == 0 and (proc.stdout or "").strip():
                    data = json.loads(proc.stdout)
                else:
                    error = ((proc.stderr or proc.stdout or "").strip()
                             or f"exit {proc.returncode}")
            except Exception as exc:
                error = str(exc)
            GLib.idle_add(self._finish_games_saved, data, error)
        threading.Thread(target=worker, daemon=True).start()

    def _finish_games_saved(self, data, error):
        self._games_saved_busy = False
        if getattr(self, "_destroyed", False):
            return False
        if error or not isinstance(data, dict):
            return False
        if not self._storage_status:
            self._storage_status = data
            self._refresh_storage_total()
        games_section = data.get("steam_games") if isinstance(data.get("steam_games"), dict) else {}
        saves_section = data.get("steam_config") if isinstance(data.get("steam_config"), dict) else {}
        self._games_saved = {
            "steam_games": list(games_section.get("backups") or []),
            "steam_config": list(saves_section.get("backups") or []),
        }
        if getattr(self, "_games_dialog", None) is not None:
            self._populate_games_saved()
            self._update_games_controls()
        return False

    def _populate_games_saved(self):
        running = bool(getattr(self, "_games_job_running", False))
        group = getattr(self, "_games_saved_group", None)
        if group is not None:
            for row in list(getattr(self, "_games_saved_rows", [])):
                try:
                    group.remove(row)
                except Exception:
                    pass
            self._games_saved_rows = []
            backups = self._games_saved.get("steam_games") or []
            if not backups:
                self._add_games_placeholder(group, self._games_saved_rows, "No saved game backups yet.")
            else:
                for item in backups:
                    if not isinstance(item, dict):
                        continue
                    backup_id = str(item.get("id") or "")
                    name = str(item.get("name") or item.get("appid") or "Steam game")
                    row = Adw.ActionRow(title=name)
                    row.set_subtitle(
                        f"App ID {item.get('appid', '')} · {item.get('created_at') or 'unknown date'} · "
                        f"{_fmt_backup_size(item.get('size_bytes', 0))} · "
                        f"{item.get('file_count', 0)} files")
                    row.add_prefix(Gtk.Image.new_from_icon_name("drive-harddisk-symbolic"))
                    box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
                    restore_btn = Gtk.Button(label="Restore")
                    restore_btn.add_css_class("pill")
                    restore_btn.set_sensitive(not running)
                    restore_btn.connect(
                        "clicked", lambda _b, bid=backup_id, label=name:
                        self._confirm_games_restore(bid, label, False))
                    delete_btn = Gtk.Button(label="Delete")
                    delete_btn.add_css_class("destructive-action")
                    delete_btn.set_sensitive(not running)
                    delete_btn.connect(
                        "clicked", lambda _b, bid=backup_id, label=name:
                        self._confirm_games_delete(bid, label))
                    box.append(restore_btn)
                    box.append(delete_btn)
                    row.add_suffix(box)
                    group.add(row)
                    self._games_saved_rows.append(row)
        saves_group = getattr(self, "_games_saves_group", None)
        if saves_group is not None:
            for row in list(getattr(self, "_games_saves_rows", [])):
                try:
                    saves_group.remove(row)
                except Exception:
                    pass
            self._games_saves_rows = []
            saves = self._games_saved.get("steam_config") or []
            if not saves:
                self._add_games_placeholder(
                    saves_group, self._games_saves_rows, "No saved saves backup yet.")
            else:
                for item in saves:
                    if not isinstance(item, dict):
                        continue
                    backup_id = str(item.get("id") or "saves-config")
                    row = Adw.ActionRow(title="Steam saves and settings")
                    row.set_subtitle(
                        f"{item.get('created_at') or 'unknown date'} · "
                        f"{_fmt_backup_size(item.get('size_bytes', 0))} · "
                        f"{item.get('file_count', 0)} files")
                    row.add_prefix(Gtk.Image.new_from_icon_name("drive-harddisk-symbolic"))
                    box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
                    restore_btn = Gtk.Button(label="Restore")
                    restore_btn.add_css_class("pill")
                    restore_btn.set_sensitive(not running)
                    restore_btn.connect(
                        "clicked", lambda _b, bid=backup_id:
                        self._confirm_games_restore(bid, "Steam saves and settings", True))
                    delete_btn = Gtk.Button(label="Delete")
                    delete_btn.add_css_class("destructive-action")
                    delete_btn.set_sensitive(not running)
                    delete_btn.connect(
                        "clicked", lambda _b, bid=backup_id:
                        self._confirm_games_delete(bid, "Steam saves and settings"))
                    box.append(restore_btn)
                    box.append(delete_btn)
                    row.add_suffix(box)
                    saves_group.add(row)
                    self._games_saves_rows.append(row)

    def _on_games_backup_clicked(self, _button=None):
        if getattr(self, "_games_job_running", False):
            self._show_toast("Wait for the current Steam backup task to finish.")
            return
        selected = sorted(getattr(self, "_games_selected", ()))
        if not selected:
            self._show_toast("Select at least one installed game first.")
            return
        meta = self._games_meta()
        names = ", ".join(str((meta.get(appid) or {}).get("name") or appid) for appid in selected[:8])
        if len(selected) > 8:
            names += " and more"
        heading = f"Back up {len(selected)} game{'' if len(selected) == 1 else 's'}?"
        body = (f"Selected: {names}.\n\nBackups are saved in Steam's official backups folder. "
                "Large games can take several minutes.")
        def start(_dialog, response):
            if response == "backup":
                self._run_games_job(
                    "Back up selected games",
                    ["steam-backup-games", "--appids", ",".join(selected), "--confirm"],
                    timeout=14400)
        try:
            dialog = Adw.AlertDialog(heading=heading, body=body)
            dialog.add_response("cancel", "Cancel")
            dialog.add_response("backup", "Back Up")
            dialog.set_response_appearance("backup", Adw.ResponseAppearance.SUGGESTED)
            dialog.set_default_response("backup")
            dialog.set_close_response("cancel")
            dialog.connect("response", start)
            dialog.present(self)
        except Exception as exc:
            self._show_toast(f"Could not open the backup dialog: {exc}")

    def _on_games_backup_saves_clicked(self, _button=None):
        self._run_games_job(
            "Back up Steam saves and settings", ["steam-backup-saves", "--confirm"], timeout=1800)

    def _run_games_job(self, label, args, timeout=7200):
        if getattr(self, "_games_job_running", False):
            self._show_toast("Wait for the current Steam backup task to finish.")
            return
        self._games_job_running = True
        self._update_games_controls()
        try:
            self._games_status_row.set_subtitle(f"{label}...")
        except Exception:
            pass
        def worker():
            ok = False
            detail = ""
            try:
                proc = subprocess.run(
                    [BACKUP_HELPER] + list(args), capture_output=True, text=True, timeout=timeout)
                ok = proc.returncode == 0
                detail = ((proc.stderr or proc.stdout or "").strip() or f"exit {proc.returncode}")
            except Exception as exc:
                ok, detail = False, str(exc)
            GLib.idle_add(self._finish_games_job, ok, label, detail)
        threading.Thread(target=worker, daemon=True).start()

    def _finish_games_job(self, ok, label, detail):
        self._games_job_running = False
        if getattr(self, "_destroyed", False):
            return False
        lines = [line.strip() for line in (detail or "").splitlines() if line.strip()]
        last = lines[-1] if lines else ""
        if ok:
            self._show_toast(
                f"{label} finished." + (f" {last}" if 0 < len(last) < 110 else ""))
        else:
            self._show_toast(f"{label} failed: {(last or 'unknown error')[:180]}")
            try:
                dialog = Adw.AlertDialog(
                    heading=f"{label} failed", body=detail or "Unknown error")
                dialog.add_response("ok", "OK")
                dialog.set_default_response("ok")
                dialog.set_close_response("ok")
                dialog.present(self)
            except Exception:
                pass
        self._update_games_controls()
        self._games_refresh_saved_async()
        self._load_storage_status_async(force=True)
        return False

    def _confirm_games_restore(self, backup_id, label, is_saves):
        heading = f"Restore {label}?"
        body = ("Raptor checks the backup and restores it into your Steam library. "
                "If game files already exist, you will be asked before they are replaced.")
        def handle(_dialog, response):
            if response == "restore":
                self._start_games_restore(backup_id, label, is_saves)
        try:
            dialog = Adw.AlertDialog(heading=heading, body=body)
            dialog.add_response("cancel", "Cancel")
            dialog.add_response("restore", "Restore")
            dialog.set_response_appearance("restore", Adw.ResponseAppearance.SUGGESTED)
            dialog.set_default_response("restore")
            dialog.set_close_response("cancel")
            dialog.connect("response", handle)
            dialog.present(self)
        except Exception as exc:
            self._show_toast(f"Could not open the restore dialog: {exc}")

    def _start_games_restore(self, backup_id, label, is_saves, overwrite=False):
        if getattr(self, "_games_job_running", False):
            self._show_toast("Wait for the current Steam backup task to finish.")
            return
        self._games_job_running = True
        self._update_games_controls()
        try:
            self._games_status_row.set_subtitle(f"Restoring {label}...")
        except Exception:
            pass
        base = ["steam-restore-saves"] if is_saves else ["steam-restore-game", "--id", backup_id]
        def worker():
            if not overwrite:
                try:
                    proc = subprocess.run(
                        [BACKUP_HELPER] + base + ["--dry-run"],
                        capture_output=True, text=True, timeout=300)
                except Exception as exc:
                    GLib.idle_add(self._finish_games_job, False, f"Restore {label}", str(exc))
                    return
                if proc.returncode != 0:
                    detail = (proc.stderr or proc.stdout or "").strip() or f"exit {proc.returncode}"
                    GLib.idle_add(self._finish_games_job, False, f"Restore {label}", detail)
                    return
                try:
                    summary = json.loads((proc.stdout or "").strip() or "{}")
                except ValueError:
                    summary = {}
                if summary.get("needs_overwrite"):
                    self._games_job_running = False
                    GLib.idle_add(self._ask_games_overwrite, backup_id, label, is_saves)
                    return
            args = [BACKUP_HELPER] + base + ["--confirm"]
            if overwrite:
                args.append("--overwrite")
            try:
                proc = subprocess.run(args, capture_output=True, text=True, timeout=7200)
                ok = proc.returncode == 0
                detail = (proc.stderr or proc.stdout or "").strip() or f"exit {proc.returncode}"
            except Exception as exc:
                ok, detail = False, str(exc)
            GLib.idle_add(self._finish_games_job, ok, f"Restore {label}", detail)
        threading.Thread(target=worker, daemon=True).start()

    def _ask_games_overwrite(self, backup_id, label, is_saves):
        if getattr(self, "_destroyed", False):
            return False
        def handle(_dialog, response):
            if response == "replace":
                self._start_games_restore(backup_id, label, is_saves, overwrite=True)
        body = (f"Existing files in your Steam folder will be replaced with the backup for {label}. "
                "Newer files can be lost.")
        try:
            dialog = Adw.AlertDialog(heading="Replace existing files?", body=body)
            dialog.add_response("cancel", "Cancel")
            dialog.add_response("replace", "Replace and Restore")
            dialog.set_response_appearance("replace", Adw.ResponseAppearance.DESTRUCTIVE)
            dialog.set_default_response("cancel")
            dialog.set_close_response("cancel")
            dialog.connect("response", handle)
            dialog.present(self)
        except Exception as exc:
            self._show_toast(f"Could not open the overwrite dialog: {exc}")
        return False

    def _confirm_games_delete(self, backup_id, label):
        heading = f"Delete backup of {label}?"
        body = ("This instantly deletes the saved backup. Space is freed in the background. "
                "This cannot be undone.")
        def handle(_dialog, response):
            if response == "delete":
                self._run_games_job(
                    f"Delete {label}", ["steam-delete", "--id", backup_id, "--confirm"], timeout=60)
        try:
            dialog = Adw.AlertDialog(heading=heading, body=body)
            dialog.add_response("cancel", "Cancel")
            dialog.add_response("delete", "Delete")
            dialog.set_response_appearance("delete", Adw.ResponseAppearance.DESTRUCTIVE)
            dialog.set_close_response("cancel")
            dialog.connect("response", handle)
            dialog.present(self)
        except Exception as exc:
            self._show_toast(f"Could not open the delete dialog: {exc}")

    def _on_games_open_official_clicked(self, _button=None):
        selected = sorted(getattr(self, "_games_selected", ()))
        if not selected:
            self._show_toast("Select a game first.")
            return
        appid = selected[0]
        def worker():
            try:
                proc = subprocess.run(
                    [BACKUP_HELPER, "steam-open-official-backup", "--appid", appid],
                    capture_output=True, text=True, timeout=30)
                ok = proc.returncode == 0
                detail = (proc.stderr or proc.stdout or "").strip()
            except Exception as exc:
                ok, detail = False, str(exc)
            GLib.idle_add(self._finish_games_official, ok, detail)
        threading.Thread(target=worker, daemon=True).start()

    def _finish_games_official(self, ok, detail):
        if getattr(self, "_destroyed", False):
            return False
        self._show_toast(detail or ("Steam backup opened." if ok else "Could not open Steam backup."))
        return False

    # ── Quick Action handlers ──────────────────────────────────────────────────

    def _on_pregame_boost(self, row):
        """One-button boost: apply the profile, then safe memory/process tuning.

        The single entry point for every 1-tap control, the One-Click Boost
        row, the Pre-Game Boost row and the Quick Optimize button all land
        here. Telemetry is snapshotted in the worker thread, not here, so
        a slow sensor read can never stall the UI.
        """
        if self._running:
            self._toast_error("Cortex is already running an optimization")
            return
        self._running = True
        self.run_btn.set_sensitive(False)
        self.spinner.start()
        before, total = mem_used_mb()
        clear_shaders = self.clear_shaders_row.get_active()
        threading.Thread(
            target=self._do_one_click_boost, args=(before, total, clear_shaders),
            daemon=True
        ).start()

    def _do_one_click_boost(self, before, total, clear_shaders=False):
        # Run in strict order: never claim success before each requested stage
        # has completed. CPU policy stays with power-profiles-daemon.
        # Snapshot first, in this worker thread, so the summary can show
        # temperatures before and after the boost.
        before_telemetry = _snapshot_telemetry()

        def _fail(message):
            GLib.idle_add(self._one_click_boost_done, False, before, total, 0,
                          message, before_telemetry, _snapshot_telemetry(),
                          None, get_gpu_profile(), 0)

        mode = run_cortex_helper("set-mode", "performance")
        if mode.returncode != 0:
            err = (mode.stderr or mode.stdout or "Power profile failed").strip()
            _fail(f"Performance mode failed: {err[:220]}")
            return

        # Verify the profile actually took effect (PPD can be overridden by a
        # stray power-profiles configuration or a competing daemon) and say so
        # in the summary instead of assuming the boost did something.
        profile_note = ""
        try:
            applied = read_power_profile_mode()
        except Exception:
            applied = None
        if applied and applied != "performance":
            profile_note = f" (power profile is '{applied}', not performance)"

        # Manual Quick Optimize: force a capped reclaim of this user's cold
        # pages into zram and compact memory. Scheduled cleanup stays
        # pressure-aware and uses AUTO_MEMORY_ARGS.
        memory = run_cortex_helper(*MANUAL_MEMORY_ARGS, timeout=120)
        if memory.returncode != 0:
            err = (memory.stderr or memory.stdout or "Memory reclaim failed").strip()
            run_cortex_helper("set-mode", "balanced")
            _fail(f"Memory optimization failed; reverted to Balanced: {err[:160]}")
            return

        game = run_cortex_helper("trim-background")
        if game.returncode != 0:
            err = (game.stderr or game.stdout or "Game Mode setup failed").strip()
            run_cortex_helper("restore-background")
            run_cortex_helper("set-mode", "balanced")
            _fail(f"Game Mode failed; reverted to Balanced: {err[:160]}")
            return

        gpu_note = ""
        if os.path.exists("/usr/lib/raptor/gpu-detect.sh"):
            profile = MODE_TO_GPU_PROFILE.get("performance")
            if profile and get_gpu_profile() != profile:
                gpu_ok, _ = set_gpu_profile(profile)
                gpu_note = " GPU profile updated." if gpu_ok else " GPU profile unchanged."

        time.sleep(0.3)
        after, _ = mem_used_mb()
        freed = max(0, before - after)

        # Verify PPD actually applied the profile rather than silently keeping
        # the previous one (or falling back to power-saver on some hardware).
        actual_mode = read_power_profile_mode()
        if actual_mode != "performance":
            gpu_note += (f" Note: power-profiles-daemon reports "
                         f"'{actual_mode}' instead of 'performance'.")
        # Shader cleanup is disk space, not RAM, so it is counted separately
        # and never folded into the freed-memory figure. A failure here does
        # not fail the boost, the mode, GPU and Game Mode work already done
        # still stands.
        shader_freed = 0
        if clear_shaders:
            try:
                shader_freed, _removed = self._clear_shader_caches()
            except Exception:
                shader_freed = 0
        GLib.idle_add(self._one_click_boost_done, True, before, total, freed,
                      "Performance mode and Game Mode are active. Optional indexers paused; "
                      "cold app memory was swapped to zram and memory was compacted."
                      + gpu_note + profile_note,
                      before_telemetry, _snapshot_telemetry(),
                      _count_paused_services(), get_gpu_profile(), shader_freed)

    def _one_click_boost_done(self, ok, before, total, freed, message,
                              before_telemetry=None, after_telemetry=None,
                              paused=None, gpu_profile=None, shader_freed=0):
        self._running = False
        self.run_btn.set_sensitive(True)
        self.spinner.stop()
        if ok:
            self._settings["last_optimize_timestamp"] = time.time()
            threading.Thread(
                target=save_persistent_settings, args=(self._settings,), daemon=True
            ).start()
            self._current_mode = "performance"
            persist_mode("performance")
        else:
            # Failure paths may have reverted PPD to Balanced. Query the daemon
            # off the GTK thread; the callback updates the visible mode safely.
            self._profile_sync_busy = True
            threading.Thread(
                target=self._sync_external_power_mode, daemon=True
            ).start()
        self._refresh_mode_buttons()
        self._update_mode_banner()
        self._refresh_stats()
        self.result_group.set_visible(True)
        if ok:
            title, subtitle = format_boost_summary(
                gpu_profile or get_gpu_profile(), paused, freed,
                before_telemetry, after_telemetry, shader_freed)
            self.result_row.set_title(title)
            self.result_row.set_subtitle(
                f"{subtitle}, Before: {fmt_mb(before)} / {fmt_mb(total)}; "
                f"after: {fmt_mb(mem_used_mb()[0])} / {fmt_mb(total)}")
            self._toast_ok(message)
            self.resume_btn.set_sensitive(True)
        else:
            self.result_row.set_title("Boost failed")
            self.result_row.set_subtitle(message)
            self._toast_error(message)
        return False

    def _on_restore_desktop(self, row):
        """Switch to Balanced + resume all suspended services."""
        self._on_mode_switch(None, "balanced")
        threading.Thread(target=self._resume_services, daemon=True).start()

    def _resume_services(self):
        self._run_restore_background()
        GLib.idle_add(self.resume_btn.set_sensitive, False)

    def _run_restore_background(self):
        """Resume suspended background services, reporting any failure.

        Both "Restore Desktop" and "Resume All Services" funnel through here
        so a failed restore can never be reported to the user as a success.
        """
        proc = subprocess.run(["sudo", HELPER, "restore-background"],
                              capture_output=True)
        if proc.returncode != 0:
            err = (proc.stderr or b"").decode(errors="replace").strip()
            GLib.idle_add(self._toast_error,
                          "Restore failed, services may stay suspended")
            sys.stderr.write(f"cortex: restore-background failed "
                             f"(rc={proc.returncode}): {err}\n")
        else:
            GLib.idle_add(self._toast_ok, "All services resumed")

    def _toast_error(self, message):
        toast = Adw.Toast.new(message)
        toast.set_timeout(5)
        self._toast_overlay.add_toast(toast)

    def _toast_ok(self, message):
        toast = Adw.Toast.new(message)
        toast.set_timeout(3)
        self._toast_overlay.add_toast(toast)

    def _clear_shader_caches(self):
        """Delete Mesa, DXVK, and Steam shader caches; return (freed_mb, removed).

        Shared by the standalone Clear Shader Cache row and the optional
        1-tap shader step, so both clear exactly the same locations.
        """
        import glob
        home = os.path.expanduser("~")
        targets = [
            f"{home}/.cache/mesa_shader_cache",
            f"{home}/.cache/mesa_shader_cache_db",
            f"{home}/.cache/radv_cache",
            f"{home}/.cache/amdvlk",
            f"{home}/.local/share/vulkan/implicit_layer.d",
        ]
        # DXVK state caches
        targets += glob.glob(f"{home}/.local/share/Steam/steamapps/shadercache/**/*",
                             recursive=True)
        freed_mb = 0
        removed = 0
        for t in targets:
            try:
                if os.path.isdir(t):
                    size = sum(
                        os.path.getsize(os.path.join(dp, f))
                        for dp, _, fns in os.walk(t) for f in fns
                    ) // (1024 * 1024)
                    shutil.rmtree(t, ignore_errors=True)
                    freed_mb += size
                    removed += 1
                elif os.path.isfile(t):
                    freed_mb += os.path.getsize(t) // (1024 * 1024)
                    os.remove(t)
                    removed += 1
            except Exception:
                pass
        return freed_mb, removed

    def _on_clear_shaders(self, row):
        """Clear Mesa, DXVK, and Steam shader caches."""
        freed_mb, removed = self._clear_shader_caches()
        msg = f"Shader cache cleared, {freed_mb} MB freed ({removed} directories removed)"
        GLib.idle_add(self._show_toast, msg)

    def _show_toast(self, msg):
        toast = Adw.Toast.new(msg)
        toast.set_timeout(4)
        self._toast_overlay.add_toast(toast)

    # ── Resource-aware limits handlers ────────────────────────────────────────

    def _on_resource_setting_toggle(self, row, _param, key):
        settings = getattr(self, "_resource_settings", None)
        if not isinstance(settings, dict):
            settings = load_resource_settings()
        settings[key] = bool(row.get_active())
        self._resource_settings = settings
        threading.Thread(
            target=save_resource_settings, args=(settings,), daemon=True).start()

    def _on_run_resource_guard(self, _button):
        guard = "/usr/lib/raptor/resource-guard"
        if not os.path.isfile(guard):
            self._show_toast("Resource guard is not installed on this system.")
            return

        def worker():
            try:
                proc = subprocess.run(
                    [guard], capture_output=True, text=True, timeout=30)
                ok = proc.returncode == 0
                detail = (proc.stdout or proc.stderr or "").strip()
            except Exception as exc:
                ok, detail = False, str(exc)
            GLib.idle_add(self._finish_resource_guard, ok, detail)

        threading.Thread(target=worker, daemon=True).start()

    def _finish_resource_guard(self, ok, detail):
        if getattr(self, "_destroyed", False):
            return False
        if ok:
            self._show_toast(
                "Memory guard checked this system. Memory was reclaimed only if RAM was low.")
        else:
            self._show_toast(f"Memory guard could not run: {detail[:160]}")
        return False

    # ── Persistent Settings handlers ───────────────────────────────────────────

    def _on_setting_toggle(self, row, _param, key):
        self._settings[key] = row.get_active()
        threading.Thread(
            target=save_persistent_settings, args=(self._settings,), daemon=True
        ).start()

    def _on_wifi_powersave_toggle(self, row, _param):
        if getattr(self, "_wifi_powersave_busy", False):
            return
        active = row.get_active()
        row.set_sensitive(False)
        self._wifi_powersave_busy = True

        def worker():
            mode = "disable" if active else "default"
            proc = run_cortex_helper("wifi-powersave", mode, timeout=15)
            if proc.returncode == 0:
                message = ("Wi-Fi power saving disabled. Reconnect to apply; battery life may decrease."
                           if active else "Wi-Fi power saving enabled. Reconnect to apply.")
                GLib.idle_add(self._finish_wifi_powersave_toggle, row, active, True, message)
            else:
                detail = (proc.stderr or proc.stdout or "Unknown error").strip()
                GLib.idle_add(self._finish_wifi_powersave_toggle, row, active, False,
                              "Could not change Wi-Fi power saving: " + detail[:220])

        threading.Thread(target=worker, daemon=True).start()

    def _finish_wifi_powersave_toggle(self, row, active, ok, message):
        row.set_sensitive(True)
        self._wifi_powersave_busy = False
        if not ok:
            self._wifi_powersave_busy = True
            row.set_active(not active)
            self._wifi_powersave_busy = False
        self._show_toast(message)
        return False

    # ── Scheduled Cleanup handlers ─────────────────────────────────────────────

    def _on_sched_toggle(self, row, _param):
        enabled = row.get_active()
        self._settings["sched_cleanup_enabled"] = enabled
        self.sched_interval_row.set_sensitive(enabled)
        threading.Thread(
            target=save_persistent_settings, args=(self._settings,), daemon=True
        ).start()
        if enabled:
            self._start_sched_cleanup()
        else:
            self._stop_sched_cleanup()
            GLib.idle_add(self.sched_status_label.set_text, "Disabled")

    def _on_sched_interval_changed(self, row):
        interval = int(row.get_value())
        self._settings["sched_cleanup_interval_min"] = interval
        threading.Thread(
            target=save_persistent_settings, args=(self._settings,), daemon=True
        ).start()
        if self._settings.get("sched_cleanup_enabled", False):
            self._stop_sched_cleanup()
            self._start_sched_cleanup()

    def _start_sched_cleanup(self):
        self._stop_sched_cleanup()
        interval_min = self._settings.get("sched_cleanup_interval_min", 30)
        interval_ms  = interval_min * 60 * 1000
        self._sched_cleanup_id = GLib.timeout_add(interval_ms, self._run_sched_cleanup)
        GLib.idle_add(
            self.sched_status_label.set_text,
            f"Every {interval_min} min, next in {interval_min} min"
        )

    def _stop_sched_cleanup(self):
        if self._sched_cleanup_id is not None:
            GLib.source_remove(self._sched_cleanup_id)
            self._sched_cleanup_id = None

    def _run_sched_cleanup(self):
        """Called by GLib timer, apply the same automatic memory policy as 1-tap."""
        before, total = mem_used_mb()
        threading.Thread(
            target=self._do_optimize, args=(before, total), daemon=True
        ).start()
        interval_min = self._settings.get("sched_cleanup_interval_min", 30)
        GLib.idle_add(
            self.sched_status_label.set_text,
            f"Every {interval_min} min, running now"
        )
        # Re-schedule (return True keeps the timer alive)
        return True

    # ── Game Library ──────────────────────────────────────────────────────────

    def _rebuild_game_rows(self):
        """Clear and redraw every row in the Game Library group from
        self._games. Called after add/edit/remove."""
        for game_id, (row, _labels) in list(self._game_rows.items()):
            self._game_group.remove(row)
        self._game_rows.clear()

        for game in self._games:
            row = self._build_game_row(game)
            # Insert before the "Add a Game" row, which is always last.
            # PreferencesGroup doesn't expose insert-at-index, so remove and
            # re-add "Add a Game" isn't needed since new rows always append
            # above it as long as we build games first at startup. For rows
            # added after the fact, the group naturally appends to the end;
            # this is a minor cosmetic ordering quirk, not a functional one.
            self._game_group.add(row)
            self._game_rows[game["id"]] = (row, {})

    def _build_game_row(self, game: dict) -> Adw.ActionRow:
        row = Adw.ActionRow(title=game["name"])
        row.set_subtitle("Not running")

        icon = Gtk.Image.new_from_icon_name("input-gaming-symbolic")
        icon.set_pixel_size(20)
        row.add_prefix(icon)

        play_btn = Gtk.Button()
        play_btn.set_child(Gtk.Image.new_from_icon_name("media-playback-start-symbolic"))
        play_btn.add_css_class("flat")
        play_btn.set_valign(Gtk.Align.CENTER)
        play_btn.set_tooltip_text(f"Launch {game['name']}")
        play_btn.connect("clicked", lambda _b, g=game: self._on_play_button_clicked(g))
        row.add_suffix(play_btn)
        row._raptor_play_btn = play_btn  # stash for later state updates

        menu_btn = Gtk.MenuButton()
        menu_btn.set_icon_name("view-more-symbolic")
        menu_btn.add_css_class("flat")
        menu_btn.set_valign(Gtk.Align.CENTER)
        popover = Gtk.Popover()
        menu_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2)
        menu_box.set_margin_top(6)
        menu_box.set_margin_bottom(6)
        menu_box.set_margin_start(6)
        menu_box.set_margin_end(6)
        edit_btn = Gtk.Button(label="Edit")
        edit_btn.add_css_class("flat")
        edit_btn.connect("clicked", lambda _b, g=game, p=popover: (p.popdown(), self._on_edit_game_clicked(g)))
        remove_btn = Gtk.Button(label="Remove")
        remove_btn.add_css_class("flat")
        remove_btn.add_css_class("destructive-action")
        remove_btn.connect("clicked", lambda _b, g=game, p=popover: (p.popdown(), self._on_remove_game(g)))
        menu_box.append(edit_btn)
        menu_box.append(remove_btn)
        popover.set_child(menu_box)
        menu_btn.set_popover(popover)
        row.add_suffix(menu_btn)

        return row

    def _on_play_button_clicked(self, game):
        if self._active_game_id == game["id"]:
            self._on_stop_monitoring_only(game)
        else:
            self._on_launch_game(game)

    def _on_add_game_clicked(self, _row):
        dialog = GameEditDialog(self, game=None, on_save=self._on_game_saved)
        dialog.present()

    def _on_edit_game_clicked(self, game):
        dialog = GameEditDialog(self, game=game, on_save=self._on_game_saved)
        dialog.present()

    def _on_game_saved(self, game: dict):
        existing_ids = {g["id"] for g in self._games}
        if game["id"] in existing_ids:
            self._games = [game if g["id"] == game["id"] else g for g in self._games]
        else:
            self._games.append(game)
        save_game_library(self._games)
        self._rebuild_game_rows()

    def _on_remove_game(self, game):
        self._games = [g for g in self._games if g["id"] != game["id"]]
        save_game_library(self._games)
        self._rebuild_game_rows()

    def _on_scan_steam_games(self, _row):
        """Scan for installed Steam games and add them to the library."""
        self._toast_ok("Scanning Steam library folders")
        threading.Thread(target=self._scan_steam_worker, daemon=True).start()

    def _scan_steam_worker(self):
        """Worker thread to scan Steam library folders and appmanifest files."""
        steam_games = scan_steam_libraries()

        if not steam_games:
            GLib.idle_add(self._toast_ok, "No Steam games found")
            return

        # Add games that aren't already in the library
        existing_ids = {g["id"] for g in self._games}
        added = 0
        for sg in steam_games:
            gid = f"steam_{sg['appid']}"
            if gid not in existing_ids:
                self._games.append({
                    "id": gid,
                    "name": sg["name"],
                    "launch_type": "steam",
                    "target": sg["appid"],
                    "boost_mode": "performance",
                })
                added += 1

        if added > 0:
            GLib.idle_add(save_game_library, self._games)
            GLib.idle_add(self._rebuild_game_rows)
            GLib.idle_add(self._toast_ok, f"Added {added} Steam game(s) to library")
        else:
            GLib.idle_add(self._toast_ok, "No new Steam games found (already in library)")

    def _on_launch_game(self, game: dict):
        if self._active_monitor is not None:
            toast = Adw.Toast.new("A game is already being monitored, stop it first")
            toast.set_timeout(3)
            self._toast_overlay.add_toast(toast)
            return

        # Remember the current mode so we can restore it on exit
        self._pre_launch_mode = self._current_mode

        # Apply the game's configured boost mode before launching
        boost_mode = game.get("boost_mode", "performance")
        self._on_mode_switch(None, boost_mode)

        row, _ = self._game_rows.get(game["id"], (None, None))
        if row is not None:
            row.set_subtitle("Starting")

        threading.Thread(target=self._launch_and_track, args=(game,), daemon=True).start()

    def _resource_game_trim(self, action):
        """Close or release heavy apps around a Cortex Game Library launch."""
        helper = "/usr/lib/raptor/resource-game-trim"
        if not os.path.isfile(helper):
            return
        try:
            subprocess.run(
                [helper, action], stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL, timeout=15, check=False)
        except Exception:
            pass

    def _launch_and_track(self, game: dict):
        launch_type = game.get("launch_type", "direct")
        pid = None

        # Runs on the worker thread before the game starts, so browsers and
        # chat clients release RAM before the game needs it.
        self._resource_game_trim("start")
        try:
            if launch_type == "steam":
                appid = game.get("target", "")
                before_pids = {int(p) for p in os.listdir("/proc") if p.isdigit()}
                subprocess.Popen(
                    ["steam", "-applaunch", appid],
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                )
                GLib.idle_add(self._set_game_subtitle, game["id"], "Detecting game process")
                pid = find_new_process_after_launch(before_pids)
            else:
                exec_path = game.get("target", "")
                proc = subprocess.Popen(
                    [exec_path],
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                )
                pid = proc.pid
        except Exception as e:
            GLib.idle_add(self._on_launch_failed, game, str(e))
            return

        if pid is None:
            GLib.idle_add(self._on_launch_failed, game,
                           "Couldn't detect the game process, boost is still active, but live monitoring isn't available for this session.")
            return

        GLib.idle_add(self._start_monitoring, game, pid)

    def _on_launch_failed(self, game, err_msg):
        self._resource_game_trim("stop")
        row, _ = self._game_rows.get(game["id"], (None, None))
        if row is not None:
            row.set_subtitle("Not running")
        toast = Adw.Toast.new(f"{game['name']}: {err_msg}")
        toast.set_timeout(5)
        self._toast_overlay.add_toast(toast)

    def _start_monitoring(self, game, pid):
        self._active_monitor = ProcessMonitor(pid)
        self._active_game_id = game["id"]

        row, _ = self._game_rows.get(game["id"], (None, None))
        if row is not None:
            row.set_subtitle("Running, 0:00, 0% CPU, 0 MB")
            row._raptor_play_btn.set_child(Gtk.Image.new_from_icon_name("media-playback-stop-symbolic"))
            row._raptor_play_btn.set_tooltip_text(f"Stop monitoring {game['name']}")

        self._monitor_start_time = time.time()
        self._monitor_timer_id = GLib.timeout_add_seconds(2, self._game_monitor_tick, game)

        toast = Adw.Toast.new(f"{game['name']} launched, boost active, now monitoring")
        toast.set_timeout(3)
        self._toast_overlay.add_toast(toast)

    def _set_game_subtitle(self, game_id, text):
        row, _ = self._game_rows.get(game_id, (None, None))
        if row is not None:
            row.set_subtitle(text)

    def _game_monitor_tick(self, game):
        if self._active_monitor is None:
            return False

        if not self._active_monitor.alive():
            self._on_game_exited(game)
            return False

        cpu, rss = self._active_monitor.sample()
        elapsed = int(time.time() - self._monitor_start_time)
        mins, secs = divmod(elapsed, 60)

        row, _ = self._game_rows.get(game["id"], (None, None))
        if row is not None:
            row.set_subtitle(f"Running, {mins}:{secs:02d}, {cpu:.0f}% CPU, {rss:.0f} MB")

        return True  # keep the timer running

    def _on_game_exited(self, game):
        self._resource_game_trim("stop")
        row, _ = self._game_rows.get(game["id"], (None, None))
        if row is not None:
            row.set_subtitle("Not running")
            row._raptor_play_btn.set_child(Gtk.Image.new_from_icon_name("media-playback-start-symbolic"))
            row._raptor_play_btn.set_tooltip_text(f"Launch {game['name']}")

        self._active_monitor = None
        self._active_game_id = None

        if self._settings.get("auto_restore_after_game", True) and self._pre_launch_mode:
            self._on_mode_switch(None, self._pre_launch_mode)
            toast_msg = f"{game['name']} closed, restored {self._pre_launch_mode.title()} mode"
        else:
            toast_msg = f"{game['name']} closed"

        toast = Adw.Toast.new(toast_msg)
        toast.set_timeout(3)
        self._toast_overlay.add_toast(toast)
        self._pre_launch_mode = None

    def _on_stop_monitoring_only(self, game):
        """Stop watching a game without killing it, used when the user
        clicks the stop icon rather than actually closing the game."""
        if self._monitor_timer_id is not None:
            GLib.source_remove(self._monitor_timer_id)
            self._monitor_timer_id = None
        self._on_game_exited(game)

    def _update_mode_banner(self):
        label, desc, _, _ = PERFORMANCE_MODES[self._current_mode]
        self.mode_banner.set_title(f"Active mode: {label}, {desc}")

    def _refresh_mode_buttons(self):
        for key, (row, icon, check) in self._mode_btns.items():
            is_active = (key == self._current_mode)
            # Active row: show checkmark, full opacity, not clickable (already selected)
            check.set_visible(is_active)
            icon.set_opacity(1.0 if is_active else 0.4)
            icon.set_css_classes(["accent"] if is_active else [])
            row.set_opacity(1.0 if is_active else 0.65)
            # Sensitive=False on the active row prevents re-selecting same mode,
            # but ALL inactive rows remain fully clickable.
            row.set_sensitive(not is_active)
        gfx_row = getattr(self, "gfx_mode_row", None)
        if gfx_row is not None and self._current_mode in PERFORMANCE_MODES:
            label, _desc, icon_name, _color = PERFORMANCE_MODES[self._current_mode]
            self.gfx_mode_value.set_text(label)
            self.gfx_mode_icon.set_from_icon_name(icon_name)
        return False

    def _switch_row(self, title, subtitle, default):
        row = Adw.SwitchRow()
        row.set_title(title)
        row.set_subtitle(subtitle)
        row.set_active(default)
        return row

    def _on_cortex_toggle(self, row, _param, pattern):
        if row.get_active():
            self._cortex_patterns.add(pattern)
        else:
            self._cortex_patterns.discard(pattern)
        threading.Thread(target=save_cortex_config, args=(self._cortex_patterns,), daemon=True).start()

    def _on_mode_switch(self, row, mode_key):
        # Do not display or persist a profile until the system confirms it.
        if getattr(self, "_mode_change_pending", False):
            return
        if mode_key == self._current_mode:
            return
        self._mode_change_pending = True
        for key, (mode_row, _icon, _check) in self._mode_btns.items():
            mode_row.set_sensitive(False)
        threading.Thread(target=self._apply_mode, args=(mode_key,), daemon=True).start()

    def _apply_mode(self, mode_key):
        result = run_cortex_helper("set-mode", mode_key)
        applied = result.returncode == 0
        detail = (result.stderr or result.stdout or "").strip()

        gpu_note = ""
        if applied:
            # set-mode applies the matching GPU profile and background trim.
            gpu_profile = MODE_TO_GPU_PROFILE.get(mode_key)
            if gpu_profile and os.path.exists("/usr/lib/raptor/gpu-detect.sh"):
                gpu_note = (" + GPU profile" if get_gpu_profile() == gpu_profile
                            else " (GPU profile not changed)")
            GLib.idle_add(self._refresh_gpu_profile)

        label = PERFORMANCE_MODES[mode_key][0]
        if not applied:
            msg = f"{label} was not applied; previous mode remains active. {detail[:180]}"
        else:
            msg = f"Mode set to {label}{gpu_note}"

        GLib.idle_add(self._on_mode_applied, mode_key, applied, msg)

    def _refresh_gpu_profile(self):
        """Tick the row matching the active profile on disk."""
        current = get_gpu_profile()
        for key, (row, check) in getattr(self, "_gfx_rows", {}).items():
            check.set_active(key == current)

    def _on_gpu_profile(self, row, profile):
        if get_gpu_profile() == profile:
            return
        # Picking a profile by hand applies it now. The next power mode change
        # sets the matching GPU profile again.
        def work():
            ok, msg = set_gpu_profile(profile)
            GLib.idle_add(self._on_gpu_profile_done, ok, profile, msg)
        threading.Thread(target=work, daemon=True).start()

    def _on_gpu_profile_done(self, ok, profile, msg):
        if not ok:
            self._toast_error(f"GPU profile change refused: {msg}")
            self._refresh_gpu_profile()
            return False
        self._refresh_gpu_profile()
        title = next((t for k, t, _ in GPU_PROFILES if k == profile), profile)
        self._toast_ok(f"GPU profile set to {title}")
        return False

    def _on_mode_applied(self, mode_key, applied, message):
        self._mode_change_pending = False
        if applied:
            self._current_mode = mode_key
            persist_mode(mode_key)
            self._update_mode_banner()
        self._refresh_mode_buttons()
        for key, (mode_row, _icon, _check) in self._mode_btns.items():
            mode_row.set_sensitive(key != self._current_mode)
        toast = Adw.Toast.new(message)
        toast.set_timeout(5 if not applied else 3)
        self._toast_overlay.add_toast(toast)
        self._refresh_stats()
        return False

    def _refresh_glance_labels(self):
        """Compose the compact overview rows from the latest worker results."""
        if not hasattr(self, "glance_rows"):
            return
        cpu_parts = []
        if self._glance_cpu_temp is not None:
            cpu_parts.append(f"{self._glance_cpu_temp} °C")
        if self._glance_freq:
            cpu_parts.append(f"{self._glance_freq / 1000:.2f} GHz")
        if self._glance_boost is True:
            cpu_parts.append("Boost on")
        elif self._glance_boost is False:
            cpu_parts.append("Boost off")
        self.glance_rows["cpu"].set_text(" · ".join(cpu_parts) or "Reading")

        gpu_parts = []
        if self._glance_gpu_temp is not None:
            gpu_parts.append(f"{self._glance_gpu_temp} °C")
        if self._glance_gpu_info:
            gpu_parts.append(self._glance_gpu_info)
        self.glance_rows["gpu"].set_text(" · ".join(gpu_parts) or "Reading")

        if self._glance_mem is not None:
            used, total = self._glance_mem
            self.glance_rows["memory"].set_text(
                f"{fmt_mb(used)} / {fmt_mb(total)}" if total > 0 else "Reading")
        else:
            self.glance_rows["memory"].set_text("Reading")

        battery = getattr(self, "_glance_battery", None)
        if battery is None:
            self.glance_rows["battery"].set_text("No battery")
        elif battery.get("capacity") is None:
            self.glance_rows["battery"].set_text(
                battery.get("status") or "Battery present")
        else:
            self.glance_rows["battery"].set_text(
                f"{battery['capacity']}% · {battery.get('status') or 'Unknown'}")

        if hasattr(self, "hero_status"):
            live = []
            if self._glance_cpu_temp is not None:
                live.append(f"CPU {self._glance_cpu_temp} °C")
            if self._glance_gpu_temp is not None:
                live.append(f"GPU {self._glance_gpu_temp} °C")
            if self._glance_mem is not None:
                used, total = self._glance_mem
                if total > 0:
                    live.append(f"RAM {fmt_mb(used)} / {fmt_mb(total)}")
            self.hero_status.set_text(
                (" · ".join(live) + " · updated " + time.strftime("%H:%M:%S"))
                if live else "Live CPU, GPU, memory readings below.")

    def _refresh_stats(self):
        """Start one worker per reading; each updates its own label when it finishes.

        Reading sysfs, hwmon, lspci or nvidia-smi can block for seconds on some hardware
        (ACPI thermal zones, a sleeping GPU, a slow EC). This used to run on the UI thread,
        before the window was even shown, so one slow sensor meant Cortex never opened and
        printed nothing. Now nothing here can block the UI, and a slow sensor delays only
        its own label."""
        # KDE Powerdevil can change the active profile independently of
        # Cortex. Poll PPD off the UI thread so the Cortex banner/buttons follow
        # the battery slider instead of showing a stale cached mode.
        if (not getattr(self, "_mode_change_pending", False)
                and not getattr(self, "_profile_sync_busy", False)):
            self._profile_sync_busy = True
            threading.Thread(target=self._sync_external_power_mode, daemon=True).start()

        # Cheap file check; also reflects profiles set by cortex-power-sync.
        self._refresh_gpu_profile()

        readers = {
            "mem": (mem_used_mb, (0, 0)),
            "swap": (get_swap_usage, (0, 0)),
            "zram": (get_zram_usage, (0, 0, False)),
            "boost": (get_cpu_boost, None),
            "cpu_t": (get_cpu_temp, None),
            "freq": (get_cpu_freq_mhz, None),
            "gpu_t": (get_gpu_temp, None),
            "gpu_info": (get_gpu_summary, "Telemetry unavailable, check the graphics driver"),
            "cpu_load": (get_cpu_load_percent, None),
            "procs": (get_top_processes, []),
            "battery": (get_battery_info, None),
            "avail": (get_available_ram_mb, 0),
            "uptime": (get_uptime_text, "N/A"),
            "gpu_mem": (get_gpu_memory, None),
        }
        # Heavy readers (two /proc scans, lspci/nvidia-smi) run less often so
        # the 2 s live refresh stays cheap on low-end systems.
        intervals = {"cpu_load": 2, "procs": 2, "gpu_info": 3, "gpu_mem": 3, "battery": 2}
        tick = getattr(self, "_stats_tick", 0) + 1
        self._stats_tick = tick
        busy = self.__dict__.setdefault("_stats_busy", set())
        for key, (fn, default) in readers.items():
            interval = intervals.get(key, 1)
            if interval > 1 and (tick - 1) % interval:
                continue                      # heavy reading: skip this tick
            if key in busy:
                continue                      # previous reading still running: skip this tick
            busy.add(key)

            def work(key=key, fn=fn, default=default):
                try:
                    value = fn()
                except Exception:
                    value = default
                GLib.idle_add(self._apply_stats, {key: value})

            threading.Thread(target=work, daemon=True).start()
        return True

    def _sync_external_power_mode(self):
        mode = read_power_profile_mode()
        GLib.idle_add(self._apply_external_power_mode, mode)

    def _apply_external_power_mode(self, mode):
        self._profile_sync_busy = False
        if getattr(self, "_destroyed", False):
            return False
        if mode in PERFORMANCE_MODES:
            should_tune = False
            if not getattr(self, "_startup_mode_synced", False):
                # Reconcile the GPU profile with the current PPD profile on
                # launch, even when the profile has not changed recently.
                self._startup_mode_synced = True
                should_tune = True
            if (not getattr(self, "_mode_change_pending", False)
                    and mode != self._current_mode):
                self._current_mode = mode
                persist_mode(mode)
                self._refresh_mode_buttons()
                self._update_mode_banner()
                self._refresh_gpu_profile()
                should_tune = True
            # The battery icon changed PPD directly, or Cortex just started.
            # Apply the matching GPU and device tuning now even when the
            # background power-sync service is not running; the helper is
            # idempotent and runs off the UI thread.
            if should_tune:
                threading.Thread(
                    target=self._apply_external_mode_tuning, args=(mode,),
                    daemon=True,
                ).start()
        return False

    def _apply_external_mode_tuning(self, mode):
        result = run_cortex_helper("set-mode", mode, timeout=90)
        if result.returncode == 0:
            GLib.idle_add(self._after_external_mode_tuning)
        return False

    def _after_external_mode_tuning(self):
        if getattr(self, "_destroyed", False):
            return False
        self._refresh_gpu_profile()
        self._refresh_mode_buttons()
        return False

    def _on_bypass_toggle(self, row, _param):
        if getattr(self, "_bypass_syncing", False):
            return
        if getattr(self, "_bypass_busy", False):
            return
        active = row.get_active()
        self._bypass_busy = True
        row.set_sensitive(False)

        def worker():
            arg = "bypass-on" if active else "bypass-off"
            proc = run_cortex_helper("charge-limit", arg, timeout=30)
            ok = proc.returncode == 0
            if ok:
                message = "Charger Bypass on." if active else "Charger Bypass off."
            else:
                message = (proc.stderr or proc.stdout
                           or "Could not change Charger Bypass.").strip()[:220]
            GLib.idle_add(self._finish_bypass_toggle, row, active, ok, message)

        threading.Thread(target=worker, daemon=True).start()

    def _finish_bypass_toggle(self, row, active, ok, message):
        if getattr(self, "_destroyed", False):
            return False
        self._bypass_busy = False
        if not ok:
            self._bypass_syncing = True
            row.set_active(not active)
            self._bypass_syncing = False
        self._show_toast(message)
        try:
            info = get_battery_info()
        except (OSError, ValueError, TypeError):
            info = None
        if info is not None:
            self._apply_battery_info(info)
        return False

    def _apply_battery_info(self, info):
        if not hasattr(self, "battery_charge_label"):
            return
        if info is None:
            self.battery_charge_label.set_text("No battery detected")
            self.battery_bar.set_value(0)
            if hasattr(self, "battery_bypass_switch"):
                self._bypass_syncing = True
                self.battery_bypass_switch.set_title("Charger Bypass")
                self.battery_bypass_switch.set_active(False)
                self.battery_bypass_switch.set_sensitive(False)
                self.battery_bypass_switch.set_subtitle(
                    "No battery was found on this computer.")
                self._bypass_syncing = False
            for label in self.battery_labels.values():
                label.set_text("Not applicable")
            return
        capacity = info.get("capacity")
        status = info.get("status") or "Unknown"
        if capacity is None:
            self.battery_charge_label.set_text(status)
            self.battery_bar.set_value(0)
        else:
            self.battery_charge_label.set_text(f"{capacity}% · {status}")
            self.battery_bar.set_value(max(0.0, min(1.0, capacity / 100.0)))
            if capacity <= 10 and status.lower() != "charging":
                self.battery_bar.set_css_classes(["error"])
            elif capacity <= 20 and status.lower() != "charging":
                self.battery_bar.set_css_classes(["warning"])
            else:
                self.battery_bar.set_css_classes(["success"])
        target = info.get("limit_target", 100)
        control = info.get("bypass_control") or "none"
        bypass_enabled = bool(info.get("bypass_enabled", True))
        switch = getattr(self, "battery_bypass_switch", None)
        if switch is not None:
            self._bypass_syncing = True
            try:
                busy = getattr(self, "_bypass_busy", False)
                if control in ("behaviour", "threshold", "vendor"):
                    switch.set_sensitive(not busy)
                    if not busy:
                        switch.set_active(bypass_enabled)
                        state = info.get("bypass_state") or "unknown"
                        if control in ("behaviour", "threshold"):
                            switch.set_title("Charger Bypass")
                            subtitles = {
                                "active": ("On · running from the charger, "
                                           "not the battery."),
                                "holding": (f"On · at {target}%, waiting to "
                                            "switch to the charger."),
                                "charging": f"On · charging to {target}%.",
                                "draining": ("On · charging stopped, but the "
                                             "battery is still draining."),
                                "battery": "On · on battery power.",
                                "disabled": "Off · charges normally.",
                                "off_stuck": ("Off requested, but the laptop "
                                              "still limits charging."),
                                "on_stuck": (f"On requested, but the laptop "
                                             f"still limits charging below "
                                             f"{target}%."),
                            }
                            switch.set_subtitle(subtitles.get(
                                state,
                                f"On · charges to {target}%, then runs from "
                                "the charger."
                                if bypass_enabled else "Off · charges normally."))
                        else:
                            vendor = (info.get("bypass_vendor")
                                      or "battery limit mode")
                            switch.set_title(f"Use {vendor}")
                            subtitles = {
                                "active": (f"On · {vendor} stopped charging "
                                           "at full; the charger powers the "
                                           "laptop."),
                                "holding": (f"On · at {target}%, waiting to "
                                            "stop charging."),
                                "charging": f"On · charging to {target}%.",
                                "draining": ("On · charging stopped, but the "
                                             "battery is still draining."),
                                "battery": "On · on battery power.",
                                "disabled": "Off · charges normally.",
                                "off_stuck": (f"Off requested, but {vendor} "
                                              "is still active."),
                            }
                            switch.set_subtitle(subtitles.get(
                                state,
                                f"On · charges to {target}%, then stops "
                                "charging and runs from the charger."
                                if bypass_enabled else "Off · charges normally."))
                else:
                    switch.set_title("Charger Bypass")
                    switch.set_sensitive(False)
                    switch.set_active(False)
                    switch.set_subtitle(
                        "This battery exposes no charge control.")
            finally:
                self._bypass_syncing = False
        health = info.get("health_pct")
        full_wh = info.get("full_wh")
        design_wh = info.get("design_wh")
        if health is not None and full_wh and design_wh:
            self.battery_labels["health"].set_text(
                f"{health:.0f}% · {full_wh:.1f} / {design_wh:.1f} Wh")
        elif health is not None:
            self.battery_labels["health"].set_text(f"{health:.0f}%")
        else:
            self.battery_labels["health"].set_text("Not reported")
        cycles = info.get("cycles")
        self.battery_labels["cycles"].set_text(
            f"{cycles} cycles" if cycles is not None else "Not reported")
        power_w = info.get("power_w")
        self.battery_labels["power"].set_text(
            f"{power_w:.1f} W · {status}" if power_w is not None else status)
        temp_c = info.get("temp_c")
        self.battery_labels["temp"].set_text(
            f"{temp_c:.1f} °C" if temp_c is not None else "Not reported")
        minutes = format_minutes(info.get("minutes"))
        status_lower = status.lower()
        if minutes and status_lower == "charging":
            self.battery_labels["time"].set_text(f"{minutes} to full")
        elif minutes and status_lower == "discharging":
            self.battery_labels["time"].set_text(f"{minutes} remaining")
        elif status_lower == "full":
            self.battery_labels["time"].set_text("Full")
        elif status_lower == "not charging":
            self.battery_labels["time"].set_text("Not charging")
        else:
            self.battery_labels["time"].set_text("Calculating")

    def _apply_stats(self, d):
        busy = self.__dict__.setdefault("_stats_busy", set())
        for k in d:
            busy.discard(k)
        if "avail" in d:
            self.avail_ram_label.set_text(fmt_mb(d["avail"]))
        if "uptime" in d:
            self.uptime_label.set_text(d["uptime"] or "N/A")
        if "battery" in d:
            self._glance_battery = d["battery"]
            self._apply_battery_info(d["battery"])
        if "gpu_mem" in d:
            self.gpu_mem_label.set_text(
                d["gpu_mem"] or "Not exposed by this driver")
        if "mem" in d:
            used, total = d["mem"]
            self._glance_mem = (used, total)
            if total > 0:
                ratio = used / total
                self.ram_bar.set_value(ratio)
                self.ram_label.set_text(f"{fmt_mb(used)} / {fmt_mb(total)}")
                if ratio > 0.85:
                    self.ram_bar.remove_css_class("success")
                    self.ram_bar.add_css_class("error")
                elif ratio > 0.65:
                    self.ram_bar.remove_css_class("error")
                    self.ram_bar.add_css_class("warning")
                else:
                    self.ram_bar.remove_css_class("error")
                    self.ram_bar.remove_css_class("warning")

        if "swap" in d:
            swap_used, swap_total = d["swap"]
            self.swap_label.set_text(
                f"{fmt_mb(swap_used)} / {fmt_mb(swap_total)}" if swap_total > 0 else "No swap")

        if "zram" in d:
            zram_orig, zram_total, zram_active = d["zram"]
            if zram_active:
                if zram_orig > 0:
                    ratio = zram_orig / max(zram_total, 1)
                    self.zram_label.set_text(f"{fmt_mb(zram_orig)} → {fmt_mb(zram_total)} ({ratio:.1f}x)")
                else:
                    self.zram_label.set_text(f"{fmt_mb(zram_total)} slot, idle")
            else:
                self.zram_label.set_text("Not active")

        if "boost" in d:
            boost = d["boost"]
            self._glance_boost = boost
            self.boost_label.set_text("Enabled ✓" if boost else "Disabled" if boost is not None else "N/A")

        if "cpu_t" in d:
            cpu_t = d["cpu_t"]
            self._glance_cpu_temp = cpu_t
            self.cpu_temp_label.set_text(f"{cpu_t} °C" if cpu_t is not None else "N/A")
            self.cpu_temp_label.set_css_classes(
                ["error"] if cpu_t and cpu_t > 90
                else ["warning"] if cpu_t and cpu_t > 75
                else ["dim-label"])

        if "gpu_t" in d:
            gpu_t = d["gpu_t"]
            self._glance_gpu_temp = gpu_t
            self.gpu_temp_label.set_text(f"{gpu_t} °C" if gpu_t is not None else "N/A")
            self.gpu_temp_label.set_css_classes(
                ["error"] if gpu_t and gpu_t > 95
                else ["warning"] if gpu_t and gpu_t > 80
                else ["dim-label"])

        if "gpu_info" in d:
            self._glance_gpu_info = d["gpu_info"]
            self.gpu_info_label.set_text(d["gpu_info"])
        if "freq" in d:
            freq = d["freq"]
            self._glance_freq = freq
            self.cpu_freq_label.set_text(
                f"{freq} MHz ({freq/1000:.2f} GHz)" if freq else "N/A")

        if "cpu_load" in d:
            load = d["cpu_load"]
            self._glance_cpu_load = load
            if load is None:
                self.glance_rows["cpu_load"].set_text("N/A")
            else:
                self.glance_rows["cpu_load"].set_text(f"{load}%")
                css = "error" if load >= 90 else "warning" if load >= 70 else "dim-label"
                self.glance_rows["cpu_load"].set_css_classes([css])

        if "procs" in d:
            procs = d["procs"] or []
            if not procs:
                self.glance_rows["procs"].set_text("Unavailable")
                return
            parts = [f"{name} {usage:.1f}%" for name, usage, _kb in procs[:6]]
            self.glance_rows["procs"].set_text(" · ".join(parts))

        self._refresh_glance_labels()

        self.last_optimize_label.set_text(
            format_relative_time(self._settings.get("last_optimize_timestamp")))
        return False

    def _do_optimize(self, before_used, before_total):
        # Automatic memory-only run used by the scheduled cleanup. It applies
        # the same policy as 1-tap; there are no manual switches any more.
        # Telemetry is snapshotted here in the worker thread for the
        # before/after line.
        before_telemetry = _snapshot_telemetry()
        result = run_cortex_helper(*AUTO_MEMORY_ARGS)

        # Memory cleanup must never freeze desktop services. Game Mode owns
        # suspension through trim-background/restore-background exclusively.
        suspended = []
        self._suspended_now = []
        after_used, _ = mem_used_mb()
        freed = max(0, before_used - after_used)
        detail = (result.stderr or result.stdout or "").strip()
        GLib.idle_add(
            self._show_result, before_used, before_total, after_used, freed,
            suspended, result.returncode == 0, detail,
            before_telemetry, _snapshot_telemetry()
        )

    def _show_result(self, before, total, after, freed, suspended, ok, detail,
                     before_telemetry=None, after_telemetry=None):
        self._running = False
        self.run_btn.set_sensitive(True)
        self.spinner.stop()

        if ok:
            # Record only successful runs; failed helper calls must not look
            # like completed optimization work in the dashboard.
            self._settings["last_optimize_timestamp"] = time.time()
            threading.Thread(
                target=save_persistent_settings, args=(self._settings,), daemon=True
            ).start()

        self._refresh_stats()

        self.result_group.set_visible(True)
        temp_bits = []
        if before_telemetry is not None and after_telemetry is not None:
            for label, key in (("CPU", "cpu"), ("GPU", "gpu")):
                fragment = _format_temp_delta(
                    label, before_telemetry.get(key), after_telemetry.get(key))
                if fragment:
                    temp_bits.append(fragment)
        temp_line = " · ".join(temp_bits)
        if ok:
            title = f"Freed {fmt_mb(freed)}"
            if temp_line:
                title += f" · {temp_line}"
            self.result_row.set_title(title)
            self.result_row.set_subtitle(
                f"Before: {fmt_mb(before)} / {fmt_mb(total)}   After: {fmt_mb(after)} / {fmt_mb(total)}"
                "   Manual optimize, mode and GPU profile unchanged.")
        else:
            self.result_row.set_title("Optimization failed")
            self.result_row.set_subtitle(
                f"Before: {fmt_mb(before)} / {fmt_mb(total)}   After: {fmt_mb(after)} / {fmt_mb(total)}"
                + f"   {detail[:180] or 'Check sudo and the system journal.'}")
        if ok:
            self._toast_ok("Memory optimization completed")
        else:
            self._toast_error("Memory optimization failed; no success was recorded")

        if suspended:
            self.resume_btn.set_sensitive(True)
            self.sus_group.set_visible(True)
            child = self.sus_box.get_first_child()
            while child:
                nxt = child.get_next_sibling()
                self.sus_box.remove(child)
                child = nxt
            for name in suspended:
                lbl = Gtk.Label(label=f"  • {name}", xalign=0)
                lbl.add_css_class("dim-label")
                self.sus_box.append(lbl)
        else:
            self.sus_group.set_visible(False)

    def on_resume(self, btn):
        for _, pattern in ALL_SERVICES:
            if pattern in self._cortex_patterns:
                subprocess.run(["/usr/lib/raptor/safe-signal", "CONT", pattern], capture_output=True)
        self._suspended_now.clear()
        self.resume_btn.set_sensitive(False)
        self.sus_group.set_visible(False)
        threading.Thread(target=self._run_restore_background, daemon=True).start()


class GameEditDialog(Adw.Window):
    """Add or edit a single Game Library entry."""

    BOOST_MODES = [("performance", "Performance"), ("balanced", "Balanced"), ("power_saving", "Power Saving")]

    def __init__(self, parent, game: dict | None, on_save):
        super().__init__(transient_for=parent, modal=True)
        self._on_save = on_save
        self._editing = game is not None
        self._game = dict(game) if game else {
            "id": None, "name": "", "launch_type": "direct",
            "target": "", "boost_mode": "performance",
        }
        self.set_title("Edit Game" if self._editing else "Add a Game")
        self.set_default_size(420, 340)
        self._build_ui()

    def _build_ui(self):
        root = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        self.set_content(root)

        hb = Adw.HeaderBar()
        root.append(hb)

        content = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=16)
        content.set_margin_top(20)
        content.set_margin_bottom(20)
        content.set_margin_start(20)
        content.set_margin_end(20)
        root.append(content)

        group = Adw.PreferencesGroup()
        content.append(group)

        self.name_row = Adw.EntryRow(title="Game name")
        self.name_row.set_text(self._game.get("name", ""))
        group.add(self.name_row)

        self.launch_type_row = Adw.ComboRow(title="Launch method")
        launch_model = Gtk.StringList.new(["Direct executable", "Steam App ID"])
        self.launch_type_row.set_model(launch_model)
        self.launch_type_row.set_selected(0 if self._game.get("launch_type", "direct") == "direct" else 1)
        self.launch_type_row.connect("notify::selected", self._on_launch_type_changed)
        group.add(self.launch_type_row)

        self.target_row = Adw.EntryRow(title="Executable path")
        self.target_row.set_text(self._game.get("target", ""))
        group.add(self.target_row)

        browse_btn = Gtk.Button()
        browse_btn.set_child(Gtk.Image.new_from_icon_name("folder-open-symbolic"))
        browse_btn.add_css_class("flat")
        browse_btn.set_valign(Gtk.Align.CENTER)
        browse_btn.connect("clicked", self._on_browse_clicked)
        self.target_row.add_suffix(browse_btn)
        self._browse_btn = browse_btn

        self.boost_row = Adw.ComboRow(title="Boost mode on launch")
        self.boost_row.set_subtitle("Mode Cortex switches to when you launch this game")
        boost_model = Gtk.StringList.new([label for _key, label in self.BOOST_MODES])
        self.boost_row.set_model(boost_model)
        current_boost = self._game.get("boost_mode", "performance")
        idx = next((i for i, (k, _l) in enumerate(self.BOOST_MODES) if k == current_boost), 0)
        self.boost_row.set_selected(idx)
        group.add(self.boost_row)

        self._update_target_row_label()

        btn_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=12)
        btn_box.set_halign(Gtk.Align.END)
        btn_box.set_margin_top(8)
        content.append(btn_box)

        cancel_btn = Gtk.Button(label="Cancel")
        cancel_btn.connect("clicked", lambda _b: self.close())
        btn_box.append(cancel_btn)

        save_btn = Gtk.Button(label="Save")
        save_btn.add_css_class("suggested-action")
        save_btn.connect("clicked", self._on_save_clicked)
        btn_box.append(save_btn)

    def _update_target_row_label(self):
        is_direct = self.launch_type_row.get_selected() == 0
        self.target_row.set_title("Executable path" if is_direct else "Steam App ID")
        self._browse_btn.set_visible(is_direct)

    def _on_launch_type_changed(self, _row, _param):
        self._update_target_row_label()

    def _on_browse_clicked(self, _btn):
        dialog = Gtk.FileChooserDialog(
            title="Select Game Executable",
            transient_for=self,
            action=Gtk.FileChooserAction.OPEN,
        )
        dialog.add_buttons("Cancel", Gtk.ResponseType.CANCEL, "Select", Gtk.ResponseType.OK)
        dialog.connect("response", self._on_file_chosen)
        dialog.present()

    def _on_file_chosen(self, dialog, response):
        if response == Gtk.ResponseType.OK:
            file = dialog.get_file()
            if file:
                self.target_row.set_text(file.get_path())
        dialog.close()

    def _on_save_clicked(self, _btn):
        name = self.name_row.get_text().strip()
        target = self.target_row.get_text().strip()
        if not name or not target:
            toast = Adw.Toast.new("Name and target are both required")
            toast.set_timeout(3)
            # Best effort, this dialog has no toast overlay of its own,
            # so surface it as a simple inline title change instead.
            self.set_title("Name and target are required")
            return

        is_direct = self.launch_type_row.get_selected() == 0
        boost_key, _label = self.BOOST_MODES[self.boost_row.get_selected()]

        game_id = self._game.get("id") or str(uuid.uuid4())
        result = {
            "id": game_id,
            "name": name,
            "launch_type": "direct" if is_direct else "steam",
            "target": target,
            "boost_mode": boost_key,
        }
        self._on_save(result)
        self.close()


if __name__ == "__main__":
    app = RaptorCortexApp()
    sys.exit(app.run(sys.argv))
PYEOF
chmod +x /usr/bin/raptor-cortex

# ── Launcher wrapper ──────────────────────────────────────────────────────────
cat << 'EOF' > /usr/bin/raptor-cortex-launcher
#!/bin/bash
# Starts Raptor Cortex. Everything it prints goes to ~/.cache/raptor-cortex.log, and if
# it fails to start a window says why, instead of the menu entry silently doing nothing.
export ADW_DISABLE_PORTAL=1
LOG="${XDG_CACHE_HOME:-$HOME/.cache}/raptor-cortex.log"
mkdir -p "$(dirname "$LOG")" 2>/dev/null
echo "== $(date '+%F %T')  Raptor Cortex starting  ($(python3 -V 2>&1), session: ${XDG_SESSION_TYPE:-unknown}) ==" > "$LOG"
/usr/bin/raptor-cortex "$@" >> "$LOG" 2>&1
rc=$?
if [ "$rc" -ne 0 ] && command -v zenity >/dev/null 2>&1; then
    zenity --error --no-markup --width=620 --title="Raptor Cortex could not start" \
        --text="Raptor Cortex stopped with an error (exit code $rc):\n\n$(tail -n 14 "$LOG")\n\nFull log: $LOG" 2>/dev/null
fi
exit $rc
EOF
chmod +x /usr/bin/raptor-cortex-launcher

# ── .desktop entry ────────────────────────────────────────────────────────────
mkdir -p /usr/share/applications
# The desktop filename matches the application ID so Wayland, KDE and Xfce
# associate the running window with this launcher and its icon.
cat << 'EOF' > /usr/share/applications/io.github.cerberus9dev.RaptorCortex.desktop
[Desktop Entry]
Version=1.1
Type=Application
Name=Raptor Cortex
GenericName=Memory & Performance Manager
Comment=Unified RAM optimization, performance mode switching, and game mode, no password required
Exec=/usr/bin/raptor-cortex-launcher
Icon=raptor-cortex
Terminal=false
Categories=X-RaptorOS;System;Settings;
Keywords=cortex;memory;ram;optimize;performance;gaming;
StartupNotify=true
StartupWMClass=io.github.cerberus9dev.RaptorCortex
X-KDE-SubstituteUID=false
EOF

# ── Self-check ────────────────────────────────────────────────────────────────
# This installer writes its real payload through heredocs, so a malformed
# heredoc can silently install a truncated or missing file, and the app then
# simply does not open on the user's machine, with an empty build log to
# explain it. Verify each artifact actually landed and is non-empty, and fail
# the build if not.
RAPTOR_EXPECTED_PAYLOAD="
/usr/bin/raptor-cortex
/usr/bin/raptor-cortex-launcher
/usr/share/icons/hicolor/scalable/apps/raptor-cortex.svg
/usr/lib/systemd/system/raptor-charge-limiter.service
/usr/lib/systemd/system/raptor-charge-limiter.timer
/usr/lib/raptor/cortex-helper
/usr/lib/raptor/cortex-apply-boot-mode
/usr/lib/raptor/cortex-power-sync
/usr/lib/raptor/safe-signal
/usr/lib/raptor/unfreeze
/usr/lib/raptor/gamemode-start
/usr/lib/raptor/gamemode-end
/usr/lib/raptor/gamemode-desktop-start
/usr/lib/raptor/gamemode-desktop-end
/usr/share/icons/hicolor/scalable/actions/raptor-tab-overview-symbolic.svg
/usr/share/icons/hicolor/scalable/actions/raptor-tab-graphics-symbolic.svg
/usr/share/icons/hicolor/scalable/actions/raptor-tab-games-symbolic.svg
/usr/share/icons/hicolor/scalable/actions/raptor-tab-optimize-symbolic.svg
/usr/share/icons/hicolor/scalable/actions/raptor-tab-storage-symbolic.svg
/usr/share/icons/hicolor/scalable/actions/raptor-tab-settings-symbolic.svg
/usr/share/applications/io.github.cerberus9dev.RaptorCortex.desktop
"
raptor_missing=""
for raptor_f in $RAPTOR_EXPECTED_PAYLOAD; do
    [ -s "$raptor_f" ] || raptor_missing="$raptor_missing $raptor_f"
done
if [ -n "$raptor_missing" ]; then
    echo "CORTEX_PAYLOAD_MISSING:$raptor_missing" >&2
    exit 1
fi
# Validate generated programs, not merely their existence. This catches
# malformed heredocs before they can ship in an otherwise successful image.
for raptor_shell in \
    /usr/bin/raptor-cortex-launcher \
    /usr/lib/raptor/cortex-helper \
    /usr/lib/raptor/cortex-apply-boot-mode \
    /usr/lib/raptor/cortex-power-sync \
    /usr/lib/raptor/safe-signal \
    /usr/lib/raptor/unfreeze \
    /usr/lib/raptor/gamemode-start \
    /usr/lib/raptor/gamemode-end \
    /usr/lib/raptor/gamemode-desktop-start \
    /usr/lib/raptor/gamemode-desktop-end; do
    :
    if ! bash -n "$raptor_shell"; then
        echo "CORTEX_SHELL_SYNTAX_ERROR:$raptor_shell" >&2
        exit 1
    fi
done
if ! python3 - <<'PY'
import ast
with open("/usr/bin/raptor-cortex", encoding="utf-8") as source:
    ast.parse(source.read(), filename="/usr/bin/raptor-cortex")
PY
then
    echo "CORTEX_PYTHON_SYNTAX_ERROR:/usr/bin/raptor-cortex" >&2
    exit 1
fi
echo "CORTEX_READY payload=$(echo $RAPTOR_EXPECTED_PAYLOAD | wc -w | tr -d ' ') files verified"
