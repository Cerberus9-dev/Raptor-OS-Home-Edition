#!/bin/bash
set -e

# =============================================================================
# Raptor Cortex v4.3 — system performance and hardware controls
# • CPU/GPU telemetry and power-profile controls
# • Pressure-aware memory reclaim
# • Optional Game Mode suspend/resume
# • PCIe and NVMe power settings where supported
# • KDE Powerdevil and power-profiles-daemon retain CPU policy
# • Read-only fan readings with thermal, ThinkPad and sensors fallbacks
# • One-tap boost with a before/after summary
# =============================================================================

# ── Motherboard fan sensors ───────────────────────────────────────────────────
# Most desktop motherboards expose fan RPM through a Super I/O chip
# (Nuvoton NCT67xx, ITE IT87xx) or, on ASUS boards, the embedded controller.
# Those are kernel modules, and on a stock Fedora/Bazzite install they are
# often not loaded, so /sys/class/hwmon has no fan*_input at all and Cortex
# has nothing to read. Load them at boot. A module that does not match the
# hardware simply binds to nothing; it never changes fan speed or curves.
# The companion kernel argument acpi_enforce_resources=lax (set in both
# recipes) is what lets these drivers claim the ACPI-declared I/O region —
# without it nct6775 refuses with a resource conflict and fans stay hidden.
mkdir -p /etc/modules-load.d
cat << 'EOF' > /etc/modules-load.d/raptor-hwmon.conf
# Raptor OS: fan/temperature sensors for Raptor Cortex and lm-sensors.
nct6775
nct6683
it87
asus_ec_sensors
dell_smm_hwmon
EOF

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
    # usbhid (USB keyboards/mice/HID), or snd-usb-audio (USB audio devices —
    # this covers wireless headset/gaming dongles, which almost always
    # enumerate as a USB audio device regardless of the RF protocol they use
    # internally). The previous version only excluded btusb/usbhid, missing
    # this class entirely — applying autosuspend to a USB audio device mid-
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
    # This powers down the NIC hardware when idle — does NOT disconnect WiFi.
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
    # Reclaim only when the machine is genuinely under memory pressure.
    # One write at user.slice covers descendants; repeated nested writes can
    # multiply reclaim and evict active applications unnecessarily.
    local amount="${1:-268435456}"  # 256 MiB maximum request
    local total_kb available_kb threshold_kb
    total_kb=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null)
    available_kb=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo 2>/dev/null)
    [[ "$total_kb" =~ ^[0-9]+$ && "$available_kb" =~ ^[0-9]+$ ]] || return 0
    threshold_kb=$(( total_kb / 10 ))
    [ "$threshold_kb" -lt 524288 ] && threshold_kb=524288
    [ "$available_kb" -ge "$threshold_kb" ] && return 0

    local f
    for f in /sys/fs/cgroup/user.slice/memory.reclaim \
             /sys/fs/cgroup/user.slice/user-*.slice/memory.reclaim; do
        if [ -w "$f" ]; then
            echo "$amount" > "$f" 2>/dev/null || true
            break
        fi
    done
    return 0
}

# FIX: clear Powerdevil session action so switching to power-saver
# doesn't trigger a logout/suspend. Patches every user's config and
# tells the running daemon to reload.
# Powerdevil owns lid, idle, suspend and button actions. Cortex must never
# rewrite a user's power-management configuration or disable their sleep policy.

case "$ACTION" in
    load-fan-modules)
        # Read-only sensor drivers. They bind to the Super I/O chip or the
        # embedded controller and expose fan tachometers/PWM inputs; this
        # never writes a fan speed or a curve.
        loaded=0
        for module in nct6775 nct6683 it87 asus_ec_sensors dell_smm_hwmon; do
            if /usr/sbin/modprobe "$module" >/dev/null 2>&1 || \
               /sbin/modprobe "$module" >/dev/null 2>&1; then
                loaded=1
            fi
        done
        # Let udev create the hwmon nodes, then only report success when a
        # fan input actually appeared. A module can load and still bind no
        # sensor; the old code called that success and left the user with an
        # empty Cooling group. The boot-only acpi_enforce_resources=lax
        # argument still requires a reboot on boards that need it.
        sleep 1
        # A GPU hwmon fan is not the motherboard sensor this action is for.
        board_fan=0
        for hw in /sys/class/hwmon/hwmon*; do
            [ -d "$hw" ] || continue
            hw_name=$(cat "$hw/name" 2>/dev/null || true)
            case "$hw_name" in
                amdgpu|radeon|nvidia|nouveau|i915|xe) continue ;;
            esac
            if compgen -G "$hw/fan*_input" >/dev/null; then
                board_fan=1
                break
            fi
        done
        if [ "$board_fan" -eq 1 ]; then
            exit 0
        fi
        if [ "$loaded" -eq 1 ]; then
            echo "Sensor driver(s) loaded but no fan input appeared; a reboot may be required." >&2
            exit 4
        fi
        exit 3
        ;;
    # ── RAM optimization flags ─────────────────────────────────────────────
    0|1|2|3|4|5|6|7|8)
        DO_CACHE="${1:-0}";  DO_COMPACT="${2:-0}"; DO_ZRAM="${3:-0}"
        DO_OOM="${4:-0}";    DO_DEEP="${5:-0}";    DO_SWAP="${6:-0}"
        DO_THP="${7:-0}";    DO_CPU="${8:-0}"

        if [ "$DO_CACHE" = "1" ]; then
            # Keep useful file/game caches; reclaim only under real pressure.
            _reclaim_user_slice 268435456
        fi
        [ "$DO_COMPACT" = "1" ] && echo 1 > /proc/sys/vm/compact_memory 2>/dev/null || true
        if [ "$DO_ZRAM" = "1" ] && [ -w /sys/block/zram0/recompress ]; then
            # Recompress a bounded number of idle pages only. No backing device
            # is configured, so writeback is deliberately never requested.
            echo all > /sys/block/zram0/idle 2>/dev/null || true
            echo "type=idle max_pages=128" > /sys/block/zram0/recompress 2>/dev/null || true
        fi
        if [ "$DO_OOM" = "1" ]; then
            for proc in plasmashell kwin_wayland kwin_x11 ksmserver kded6; do
                for pid in $(pgrep -x "$proc" 2>/dev/null || true); do
                    echo -800 > /proc/$pid/oom_score_adj 2>/dev/null || true
                done
            done
            for proc in chrome chromium brave firefox; do
                for pid in $(pgrep -x "$proc" 2>/dev/null || true); do
                    echo 300 > /proc/$pid/oom_score_adj 2>/dev/null || true
                done
            done
        fi
        if [ "$DO_DEEP" = "1" ]; then
            # Deep reclaim remains pressure-aware and capped. Do not toggle THP,
            # NUMA balancing, or discard useful page cache as a "cleanup".
            _reclaim_user_slice 536870912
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
                echo 100  > /proc/sys/vm/swappiness                2>/dev/null || true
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
                # Keep audio codec power-save disabled in Balanced mode to avoid
                # wake-up clicks, delayed audio, and device transition glitches.
                _apply_audio_powersave 0

                # Keep the HDA controller awake as well; audio reliability takes
                # priority over the small idle-power saving in this profile.
                echo N > /sys/module/snd_hda_intel/parameters/power_save_controller 2>/dev/null || true

                # Network device runtime PM: powers down NIC hardware between packets.
                # Does NOT disconnect WiFi — the driver keeps the association alive;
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
                echo 100  > /proc/sys/vm/swappiness                2>/dev/null || true
                echo 10   > /proc/sys/vm/dirty_ratio               2>/dev/null || true
                echo 5    > /proc/sys/vm/dirty_background_ratio    2>/dev/null || true
                echo 1500 > /proc/sys/vm/dirty_writeback_centisecs 2>/dev/null || true
                echo 1500 > /proc/sys/vm/dirty_expire_centisecs    2>/dev/null || true
                echo 0    > /proc/sys/vm/laptop_mode               2>/dev/null || true

                # PPD owns CPU and firmware policy; Balanced remains its
                # native profile rather than a second set of competing writes.
                echo madvise       > /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || true
                echo defer+madvise > /sys/kernel/mm/transparent_hugepage/defrag  2>/dev/null || true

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
                echo 80  > /proc/sys/vm/swappiness                 2>/dev/null || true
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
                rm -f "$CONF"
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

    *)
        echo "Usage: cortex-helper [CACHE COMPACT ZRAM OOM DEEP SWAP THP CPU] | set-mode <power_saving|balanced|performance> | trim-background | restore-background | load-fan-modules"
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
        echo "FATAL: /etc/sudoers.d/raptor-cortex is invalid — refusing to ship a" >&2
        echo "       broken rule set. sudo ignores a malformed drop-in entirely," >&2
        echo "       which would make every cortex-helper call fail for all users." >&2
        exit 1
    fi
else
    echo "WARNING: visudo unavailable — /etc/sudoers.d/raptor-cortex NOT validated" >&2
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
Description=Raptor Cortex — apply persisted power profile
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

# ── Cortex suspend config ─────────────────────────────────────────────────────
mkdir -p /etc/raptor
cat << 'EOF' > /etc/raptor/cortex-suspend.conf
# Raptor Cortex — optional background work to pause during gaming.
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
# usage: safe-signal STOP|CONT name [name...]
# Matches the process *name* (comm) by prefix, never by substring or full
# command line. STOP is refused for session-critical processes.
SIG="${1:-}"; shift || true
case "$SIG" in STOP|CONT) ;; *) echo "usage: $0 STOP|CONT name..." >&2; exit 2 ;; esac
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
# Keep notifications and desktop animations out of the way, then pause only
# the optional background work selected in Raptor Cortex.
/usr/lib/raptor/gamemode-desktop-start || true
exec sudo -n /usr/lib/raptor/cortex-helper trim-background
EOF
chmod +x /usr/lib/raptor/gamemode-start

cat << 'EOF' > /usr/lib/raptor/gamemode-end
#!/bin/bash
# Resume the exact process set Cortex paused, then restore desktop settings.
sudo -n /usr/lib/raptor/cortex-helper restore-background || true
/usr/lib/raptor/gamemode-desktop-end || true
EOF
chmod +x /usr/lib/raptor/gamemode-end

# Enable the boot-mode unit for every user. This is what makes the GUI's
# "Apply selected mode on every boot" toggle actually do something; without
# the enable the unit exists but never runs and the mode resets on reboot.
systemctl --global enable raptor-cortex-mode.service 2>/dev/null || true

# GameMode's active configuration and hooks are written by
# raptor-gaming/install.sh to /etc/gamemode.ini. Do not create an unreferenced
# /etc/gamemode.d file that GameMode may never load.

# ── Python GUI ────────────────────────────────────────────────────────────────
cat << 'PYEOF' > /usr/bin/raptor-cortex
#!/usr/bin/env python3
"""Raptor Cortex v4.3 — Unified memory & performance management for Raptor OS"""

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

CORTEX_CONFIG  = "/etc/raptor/cortex-suspend.conf"
HELPER         = "/usr/lib/raptor/cortex-helper"
MODE_STATE_FILE = os.path.expanduser("~/.config/raptor-cortex-mode")

# The memory policy 1-tap and the scheduled cleanup both apply. There are no
# manual switches any more: Cortex decides these itself so the user never has
# to understand kernel knobs to get a working boost.
#   cache  compact zram oom deep swap thp cpu
# caches: pressure-aware reclaim of the user's own apps only
# compact: skipped — it can stall the desktop with a CPU spike
# zram: bounded recompress of idle pages, no disk writeback
# oom: keep the desktop alive first, browsers last, on low-memory machines
# deep/swap: covered by the bounded pressure-aware reclaim above
AUTO_MEMORY_ARGS = ("1", "0", "1", "1", "0", "0", "0", "0")


def run_cortex_helper(*args, timeout=30):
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


def read_power_profile_mode():
    """Return the active PPD profile as a Cortex mode, or None if unavailable."""
    try:
        result = subprocess.run(
            ["powerprofilesctl", "get"], capture_output=True, text=True, timeout=3
        )
        if result.returncode != 0:
            return None
        return {
            "power-saver": "power_saving",
            "balanced": "balanced",
            "performance": "performance",
        }.get(result.stdout.strip())
    except (OSError, subprocess.TimeoutExpired):
        return None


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
# from it on every boot. That indirection is deliberate — it means the profile
# survives a reboot and cannot drift out of sync with the table it came from.
GPU_PROFILE_MARKERS = {
    "extreme":     "/etc/raptor-force-extreme",
    "performance": "/etc/raptor-force-performance",
    "powersave":   "/etc/raptor-force-powersave",
    "balanced":    "/etc/raptor-force-balanced",
}
GPU_PROFILES = (
    ("auto", "Auto Detect", "Picks settings based on your GPU at every boot"),
    ("balanced", "Balanced", "Normal performance, sensible power use — the daily driver"),
    ("performance", "Max Performance", "High power level, larger shader cache, threaded GL"),
    ("extreme", "Extreme", "Maximum power level, DXR raytracing hints, largest shader cache"),
    ("powersave", "Power Saving", "Low power level — for battery or heat"),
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
            m = re.search(r"\[([^\]]+)\]\s*$", desc)       # 'NVIDIA ... [GeForce RTX 4060]'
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
    """Show the detected adapter model and every metric the driver exposes."""
    busy, clock = get_gpu_usage()
    parts = [get_gpu_name()]
    if busy is not None:
        parts.append(f"Load {busy}%")
    if clock is not None:
        parts.append(f"{clock} MHz")
    memory = get_gpu_memory()
    if memory:
        parts.append(f"VRAM {memory}")
    return " · ".join(parts)


def _read_int_file(path):
    """Return an integer read from a sysfs/proc file, or None."""
    try:
        with open(path, encoding="utf-8") as f:
            return int(f.read().strip())
    except (OSError, ValueError):
        return None


def _get_thermal_fan_info(thermal_root="/sys/class/thermal"):
    """Read fan-type thermal cooling devices (read-only).

    Returns (fans, devices_seen, fan_devices). Only devices whose type
    mentions a fan are reported — a "Processor" cooling device is CPU
    throttling, not a fan, so it is counted in devices_seen but never
    shown as one. cur_state/max_state is a cooling level, not a speed,
    so it is labelled as a level and never as RPM. See the kernel's
    Generic Thermal Sysfs documentation: cooling_device type,
    cur_state and max_state under /sys/class/thermal/cooling_device*.
    """
    fans = []
    devices_seen = 0
    fan_devices = 0
    try:
        entries = sorted(os.listdir(thermal_root))
    except OSError:
        return fans, devices_seen, fan_devices
    for ent in entries:
        if not re.fullmatch(r"cooling_device\d+", ent):
            continue
        d = os.path.join(thermal_root, ent)
        try:
            with open(os.path.join(d, "type"), encoding="utf-8") as f:
                cdev_type = f.read().strip()
        except OSError:
            continue
        devices_seen += 1
        if "fan" not in cdev_type.lower():
            continue
        cur = _read_int_file(os.path.join(d, "cur_state"))
        max_state = _read_int_file(os.path.join(d, "max_state"))
        if cur is None or max_state is None or max_state <= 0:
            continue
        fan_devices += 1
        name = cdev_type if cdev_type.lower() != "fan" else "Thermal fan"
        fans.append((name, f"level {cur}/{max_state} (cooling level, not RPM)"))
    return fans, devices_seen, fan_devices


def _get_ibm_fan_info(ibm_fan_path="/proc/acpi/ibm/fan"):
    """Read a ThinkPad fan through thinkpad-acpi (read-only).

    /proc/acpi/ibm/fan reports lines like "status: enabled",
    "level: auto" and "speed: 4219" (RPM). This only reads the file —
    writing a level or speed there would change the fan, and Cortex
    never does that. Returns (fans, present).
    """
    fans = []
    present = False
    try:
        with open(ibm_fan_path, encoding="utf-8") as f:
            fields = {}
            for line in f:
                if ":" in line:
                    key, _, value = line.partition(":")
                    fields[key.strip().lower()] = value.strip()
    except OSError:
        return fans, present
    present = True
    speed = None
    try:
        speed = int(fields.get("speed", ""))
    except ValueError:
        speed = None
    if speed is None:
        return fans, present
    level = fields.get("level", "")
    suffix = f" (level {level})" if level else ""
    if speed > 0:
        fans.append(("ThinkPad fan", f"{speed} RPM{suffix}"))
    else:
        # thinkpad-acpi reports 0 when the fan is stopped, and on some EC
        # revisions also when the tachometer cannot be read. Say both instead
        # of claiming a state the file does not prove.
        fans.append(("ThinkPad fan", f"0 RPM · not reporting or stopped{suffix}"))
    return fans, present


def _get_sensors_fan_info():
    """Last-resort fan readings from `sensors -j` (lm_sensors), read-only.

    Only used when nothing else found a fan, and only if the command is
    installed — Cortex never runs sensors-detect or writes any config.
    lm-sensors can print ERROR lines into its stdout when a subfeature
    cannot be read, which makes the JSON invalid, so those lines are
    stripped before parsing and a failed parse just means no readings.
    Returns (fans, sensors_found).
    """
    fans = []
    if shutil.which("sensors") is None:
        return fans, False
    try:
        r = subprocess.run(["sensors", "-j"], capture_output=True,
                           text=True, timeout=5)
    except (OSError, subprocess.TimeoutExpired):
        return fans, True
    text = "\n".join(line for line in r.stdout.splitlines()
                     if not line.lstrip().startswith("ERROR"))
    try:
        data = json.loads(text)
    except ValueError:
        start = text.find("{")
        end = text.rfind("}")
        if start < 0 or end <= start:
            return fans, True
        try:
            data = json.loads(text[start:end + 1])
        except ValueError:
            return fans, True
    if not isinstance(data, dict):
        return fans, True
    for chip in sorted(data):
        features = data[chip]
        if not isinstance(features, dict):
            continue
        for feature in sorted(features):
            values = features[feature]
            if not isinstance(values, dict):
                continue
            for key, value in sorted(values.items()):
                if not re.fullmatch(r"fan\d+_input", key):
                    continue
                try:
                    rpm = float(value)
                except (TypeError, ValueError):
                    continue
                if rpm < 0:
                    continue
                shown = int(rpm) if float(rpm).is_integer() else rpm
                fans.append((f"{chip} {feature}",
                             f"{shown} RPM" if rpm > 0
                             else "0 RPM · not reporting or stopped"))
    return fans, True


def get_fan_info_detailed(hwmon_root="/sys/class/hwmon",
                          thermal_root="/sys/class/thermal",
                          ibm_fan_path="/proc/acpi/ibm/fan"):
    """Return (fans, diagnostics) for read-only fan telemetry.

    Sources are tried in order and each later one is only a fallback:
    hwmon RPM, then hwmon PWM duty, then nvidia-smi (also when an hwmon
    NVIDIA fan reads 0, since some drivers report a stopped fan while
    the card is actually spinning), then thermal cooling devices, then
    the ThinkPad fan file, then `sensors -j`. Nothing here writes
    anything — fan speed and curves stay with the kernel and firmware.

    The diagnostics include one structured entry per reading so the UI can
    show where a number came from. A PWM percentage is never labelled RPM,
    a thermal cooling level is never labelled a speed, and an unavailable
    source is reported as unavailable instead of being guessed.
    """
    fans = []
    readings = []
    diag = {
        "hwmon_chips": 0,
        "hwmon_fans": 0,
        "hwmon_pwm": 0,
        "fan_inputs_seen": 0,
        "fan_inputs_zero": 0,
        "fan_inputs_unreadable": 0,
        "thermal_devices": 0,
        "thermal_fans": 0,
        "ibm_fan": False,
        "nvidia_smi_found": shutil.which("nvidia-smi") is not None,
        "nvidia_fans": 0,
        "sensors_found": False,
        "ipmi_found": shutil.which("ipmitool") is not None,
        "ipmi_fans": 0,
        "amd_gpu_fans": 0,
        "intel_gpu_fans": 0,
        "hwmon_driver_loaded": any(
            os.path.exists(f"/sys/module/{name}")
            for name in ("nct6775", "nct6683", "it87", "asus_ec_sensors",
                         "dell_smm_hwmon")),
    }
    def _is_zero(value):
        """True for a tachometer, PWM or percent reading that is exactly zero.

        A zero tachometer row proves only that the sensor reported zero. It
        must not be treated as a live reading, because that would skip the
        lm-sensors and NVIDIA fallbacks that can still find a real value.
        """
        return bool(re.match(r"^\s*0(?:\.0+)?\s*(?:RPM|%)", str(value),
                             re.IGNORECASE))

    try:
        hwmons = sorted(os.listdir(hwmon_root))
    except OSError:
        hwmons = []
    diag["hwmon_chips"] = len(hwmons)

    for hw in hwmons:
        d = os.path.join(hwmon_root, hw)
        try:
            with open(os.path.join(d, "name"), encoding="utf-8") as f:
                chip = f.read().strip() or hw
        except OSError:
            chip = hw
        try:
            entries = set(os.listdir(d))
        except OSError:
            continue

        rpm_indices = set()
        for ent in sorted(x for x in entries if re.fullmatch(r"fan(\d+)_input", x)):
            idx = ent[3:-6]
            diag["fan_inputs_seen"] += 1
            try:
                with open(os.path.join(d, ent), encoding="utf-8") as f:
                    rpm = int(f.read().strip())
                if rpm < 0:
                    diag["fan_inputs_unreadable"] += 1
                    continue
            except (OSError, ValueError):
                # The sensor node exists but its value is unreadable. That is
                # a different state from "this board exposes no fan at all",
                # and describe_fan_absence() reports it as such.
                diag["fan_inputs_unreadable"] += 1
                continue

            label = None
            try:
                with open(os.path.join(d, f"fan{idx}_label"), encoding="utf-8") as f:
                    label = f.read().strip()
            except OSError:
                pass
            name = f"{chip} {label}" if label else f"{chip} fan{idx}"
            # A zero tachometer reading proves only that the sensor reported
            # zero. Do not turn that into "the fan is idle" or invent a speed.
            value = f"{rpm} RPM" if rpm > 0 else "0 RPM · not reporting or stopped"
            fans.append((name, value))
            readings.append({"name": name, "value": value, "kind": "rpm",
                             "source": f"hwmon · {chip}"})
            diag["hwmon_fans"] += 1
            if rpm == 0:
                diag["fan_inputs_zero"] += 1
            rpm_indices.add(idx)

        # Some GPU and embedded-controller drivers expose PWM duty but no
        # tachometer. It is not a speed reading, so label it clearly and only
        # use the kernel hwmon ABI's documented 0-255 range.
        for ent in sorted(x for x in entries if re.fullmatch(r"pwm\d+", x)):
            idx = ent[3:]
            if idx in rpm_indices:
                continue
            try:
                with open(os.path.join(d, ent), encoding="utf-8") as f:
                    duty = int(f.read().strip())
                if not 0 <= duty <= 255:
                    continue
            except (OSError, ValueError):
                continue
            label = None
            try:
                with open(os.path.join(d, f"fan{idx}_label"), encoding="utf-8") as f:
                    label = f.read().strip()
            except OSError:
                pass
            name = f"{chip} {label} PWM" if label else f"{chip} fan{idx} PWM"
            value = f"{round(duty * 100 / 255)}% PWM duty"
            fans.append((name, value))
            readings.append({"name": name, "value": value, "kind": "pwm",
                             "source": f"hwmon · {chip}"})
            diag["hwmon_pwm"] += 1

    # A live NVIDIA fan reading from hwmon is trusted; a stopped one is
    # not — ask the driver directly before giving up on the GPU fan.
    nvidia_live = any("nvidia" in n.lower() and not _is_zero(t)
                      for n, t in fans)
    if not nvidia_live and diag["nvidia_smi_found"]:
        try:
            r = subprocess.run(
                ["nvidia-smi", "--query-gpu=fan.speed", "--format=csv,noheader,nounits"],
                capture_output=True, text=True, timeout=2)
            if r.returncode == 0:
                for i, line in enumerate(r.stdout.splitlines()):
                    match = re.fullmatch(r"\s*(\d+(?:\.\d+)?)\s*%?\s*", line)
                    if match:
                        speed = float(match.group(1))
                        if 0 <= speed <= 100:
                            shown = int(speed) if speed.is_integer() else speed
                            name = f"NVIDIA GPU {i}"
                            value = f"{shown}%"
                            fans.append((name, value))
                            readings.append({"name": name, "value": value,
                                             "kind": "percent",
                                             "source": "NVIDIA driver"})
                            diag["nvidia_fans"] += 1
                if any(n.startswith("NVIDIA GPU") for n, _ in fans):
                    # The driver disagrees with hwmon's stopped reading;
                    # keep the live value and drop the stale one.
                    fans = [(n, t) for n, t in fans
                            if not ("nvidia" in n.lower() and _is_zero(t))]
                    readings = [row for row in readings
                                if not ("nvidia" in row["name"].lower()
                                        and _is_zero(row["value"]))]
        except (OSError, subprocess.TimeoutExpired, ValueError):
            pass

    # IPMI: servers and workstations with a BMC expose fans through
    # ipmitool. This is read-only: only "sdr type Fan" is parsed, nothing is
    # written to the controller.
    if not fans and diag["ipmi_found"]:
        try:
            r = subprocess.run(
                ["ipmitool", "sdr", "type", "Fan"],
                capture_output=True, text=True, timeout=3)
            if r.returncode == 0:
                for line in r.stdout.splitlines():
                    match = re.search(r"\|\s*(\d+(?:\.\d+)?)\s*(?:RPM|degrees C)\s*\|", line)
                    if match:
                        speed = float(match.group(1))
                        diag["ipmi_fans"] += 1
                        name = f"BMC fan {diag['ipmi_fans']}"
                        value = f"{int(speed)} RPM" if speed > 0 else "0 RPM · not reporting"
                        fans.append((name, value))
                        readings.append({"name": name, "value": value,
                                         "kind": "rpm", "source": "IPMI BMC"})
        except (OSError, subprocess.TimeoutExpired, ValueError):
            pass

    if not fans:
        thermal_fans, devices_seen, fan_devices = _get_thermal_fan_info(thermal_root)
        diag["thermal_devices"] = devices_seen
        diag["thermal_fans"] = fan_devices
        for name, value in thermal_fans:
            readings.append({"name": name, "value": value, "kind": "level",
                             "source": "Thermal cooling device"})
        fans.extend(thermal_fans)

    if not fans:
        ibm_fans, ibm_present = _get_ibm_fan_info(ibm_fan_path)
        diag["ibm_fan"] = ibm_present
        for name, value in ibm_fans:
            readings.append({"name": name, "value": value, "kind": "rpm",
                             "source": "thinkpad-acpi"})
        fans.extend(ibm_fans)

    # AMD GPU fans through the DRM hwmon interface (read-only).
    drm_root = "/sys/class/drm"
    try:
        for card in sorted(os.listdir(drm_root)):
            device_dir = os.path.join(drm_root, card, "device")
            if not os.path.isdir(device_dir):
                continue
            vendor = ""
            try:
                with open(os.path.join(device_dir, "vendor"), encoding="utf-8") as f:
                    vendor = f.read().strip().lower()
            except OSError:
                pass
            if vendor not in ("0x1002",):
                continue
            hwmon_dir = os.path.join(device_dir, "hwmon")
            try:
                hwmons = [d for d in os.listdir(hwmon_dir) if os.path.isdir(os.path.join(hwmon_dir, d))]
            except OSError:
                continue
            for hwm in hwmons:
                hwm_d = os.path.join(hwmon_dir, hwm)
                for ent in sorted(os.listdir(hwm_d)):
                    if not re.fullmatch(r"fan\d+_input", ent):
                        continue
                    idx = ent[3:-6]
                    try:
                        with open(os.path.join(hwm_d, ent), encoding="utf-8") as f:
                            rpm = int(f.read().strip())
                    except (OSError, ValueError):
                        continue
                    if rpm < 0:
                        continue
                    diag["amd_gpu_fans"] += 1
                    label = ""
                    try:
                        with open(os.path.join(hwm_d, f"fan{idx}_label"), encoding="utf-8") as f:
                            label = f.read().strip()
                    except OSError:
                        pass
                    name = f"AMD GPU fan{idx}{f' ({label})' if label else ''}"
                    value = f"{rpm} RPM" if rpm > 0 else "0 RPM · not reporting or stopped"
                    fans.append((name, value))
                    readings.append({"name": name, "value": value, "kind": "rpm",
                                     "source": f"AMD GPU DRM hwmon"})
    except OSError:
        pass

    # Intel GPU fans through the i915 DRM interface (read-only).
    try:
        intel_dir = "/sys/class/drm/card0/device"
        if os.path.isdir(intel_dir):
            vendor = ""
            try:
                with open(os.path.join(intel_dir, "vendor"), encoding="utf-8") as f:
                    vendor = f.read().strip().lower()
            except OSError:
                pass
            if vendor == "0x8086":
                intel_hwmon = os.path.join(intel_dir, "hwmon")
                try:
                    intel_hwms = [d for d in os.listdir(intel_hwmon) if os.path.isdir(os.path.join(intel_hwmon, d))]
                except OSError:
                    intel_hwms = []
                for hwm in intel_hwms:
                    hwm_d = os.path.join(intel_hwmon, hwm)
                    for ent in sorted(os.listdir(hwm_d)):
                        if not re.fullmatch(r"fan\d+_input", ent):
                            continue
                        idx = ent[3:-6]
                        try:
                            with open(os.path.join(hwm_d, ent), encoding="utf-8") as f:
                                rpm = int(f.read().strip())
                        except (OSError, ValueError):
                            continue
                        if rpm < 0:
                            continue
                        diag["intel_gpu_fans"] += 1
                        label = ""
                        try:
                            with open(os.path.join(hwm_d, f"fan{idx}_label"), encoding="utf-8") as f:
                                label = f.read().strip()
                        except OSError:
                            pass
                        name = f"Intel GPU fan{idx}{f' ({label})' if label else ''}"
                        value = f"{rpm} RPM" if rpm > 0 else "0 RPM · not reporting or stopped"
                        fans.append((name, value))
                        readings.append({"name": name, "value": value, "kind": "rpm",
                                         "source": "Intel GPU DRM hwmon"})
    except OSError:
        pass

    # If hwmon only exposed PWM duty or an NVIDIA percentage, still ask
    # lm-sensors for a real tachometer instead of treating the first answer
    # as the complete fan list.
    if not fans or not any(
            row.get("kind") == "rpm" and not _is_zero(row.get("value"))
            for row in readings):
        sensors_fans, sensors_found = _get_sensors_fan_info()
        diag["sensors_found"] = sensors_found
        # lm-sensors reads the same chips hwmon does. Do not add a second row
        # that repeats a reading already collected from hwmon.
        already = {(row["name"], row["value"]) for row in readings}
        for name, value in sensors_fans:
            if (name, value) in already:
                continue
            readings.append({"name": name, "value": value, "kind": "rpm",
                             "source": "lm-sensors"})
            fans.append((name, value))

    diag["readings"] = readings
    diag["fan_count"] = len(fans)
    diag["live_fan_count"] = sum(
        1 for row in readings if not _is_zero(row.get("value")))
    # Recount after the NVIDIA fallback may have removed a stale hwmon row.
    diag["hwmon_fans"] = sum(
        1 for row in readings
        if row["source"].startswith("hwmon") and row["kind"] == "rpm")
    diag["hwmon_pwm"] = sum(
        1 for row in readings
        if row["source"].startswith("hwmon") and row["kind"] == "pwm")
    diag["nvidia_fans"] = sum(
        1 for row in readings if row["source"] == "NVIDIA driver")
    diag["sources"] = [
        label for label, present in (
            ("hwmon", diag["hwmon_fans"] > 0 or diag["hwmon_pwm"] > 0),
            ("NVIDIA driver", diag["nvidia_fans"] > 0),
            ("IPMI BMC", diag["ipmi_fans"] > 0),
            ("AMD GPU DRM hwmon", diag["amd_gpu_fans"] > 0),
            ("Intel GPU DRM hwmon", diag["intel_gpu_fans"] > 0),
            ("thermal cooling devices", diag["thermal_fans"] > 0),
            ("thinkpad-acpi", diag["ibm_fan"]),
            ("lm-sensors", diag["sensors_found"]),
        ) if present
    ]
    return fans, diag


def get_fan_info(hwmon_root="/sys/class/hwmon"):
    """Return read-only fan telemetry from hwmon and NVIDIA's driver interface.

    RPM is preferred. If a driver exposes only a standard 0-255 PWM duty value,
    report that explicitly as duty (not RPM). This function never writes controls.
    See get_fan_info_detailed() for the full fallback chain and diagnostics.
    """
    fans, _diag = get_fan_info_detailed(hwmon_root=hwmon_root)
    return fans


def describe_fan_absence(diag):
    """Explain, in plain terms, what was checked when no fan was found.

    Names the sources that came up empty and the tools that were not
    installed, so the message is a diagnosis rather than a dead end.
    """
    checked = [f"{diag.get('hwmon_chips', 0)} hwmon chip(s)"]
    checked.append(f"{diag.get('thermal_devices', 0)} thermal cooling device(s)")
    checked.append("the ThinkPad fan file" if diag.get("ibm_fan") else "the ThinkPad fan file (not present)")
    checked.append("IPMI BMC (ipmitool)" if diag.get("ipmi_found") else "IPMI BMC (ipmitool not installed)")
    checked.append("AMD GPU DRM hwmon" if diag.get("amd_gpu_fans") >= 0 else "AMD GPU DRM hwmon")
    checked.append("Intel GPU DRM hwmon" if diag.get("intel_gpu_fans") >= 0 else "Intel GPU DRM hwmon")
    zero = diag.get("fan_inputs_zero", 0)
    unreadable = diag.get("fan_inputs_unreadable", 0)
    missing = []
    if zero:
        missing.append(
            f"{zero} fan input(s) report 0 RPM (stopped, unconnected or no tachometer)")
    if unreadable:
        missing.append(
            f"{unreadable} fan input(s) exist but their value could not be read "
            "(permission or driver error)")
    if not diag.get("hwmon_driver_loaded", True):
        missing.append("no motherboard fan driver is loaded (nct6775/it87/asus_ec_sensors)")
    if not diag.get("nvidia_smi_found"):
        missing.append("nvidia-smi is not installed")
    if not diag.get("ipmi_found"):
        missing.append("ipmitool is not installed (server/workstation BMC fans)")
    if not diag.get("sensors_found"):
        missing.append("`sensors` is not installed (lm_sensors)")
    checked_text = ", ".join(checked)
    detail = (
        f"Checked {checked_text}. "
        f"No fan tachometer, PWM duty or thermal cooling level was readable."
    )
    if missing:
        detail += " " + "; ".join(missing) + "."
    detail += (
        " On a desktop, the board's Super I/O driver may need a reboot after "
        "the kernel module is loaded; laptop fans are usually controlled by "
        "the embedded controller and expose no tachometer to Linux. "
        "Fan control remains with the firmware."
    )
    return detail


def summarize_fan_glance(readings):
    """One compact, honest fan line for the overview.

    RPM values are grouped into a range; a sensor that reported zero is
    shown as not reporting rather than as a speed. PWM duty, NVIDIA percent
    and thermal cooling levels keep their own units. Returns "No fan
    sensor" when the machine exposes nothing readable, which is a diagnosis
    the overview can show without inventing a number.
    """
    if not readings:
        return "No fan sensor"
    rpms = []
    other = []
    for row in readings:
        value = str(row.get("value", ""))
        kind = str(row.get("kind", "reading"))
        match = re.match(r"^(\d+(?:\.\d+)?)\s*RPM", value)
        if kind == "rpm" and match:
            rpms.append(float(match.group(1)))
        elif kind == "pwm":
            # hwmon already formats duty as "NN% PWM duty"; the overview keeps
            # the unit but drops the redundant word.
            other.append(value.replace(" PWM duty", " PWM"))
        elif kind == "percent":
            other.append(value)
        elif kind == "level":
            other.append(value)
        elif value:
            other.append(value)
    parts = []
    if rpms:
        live = [value for value in rpms if value > 0]
        if live:
            low, high = int(min(live)), int(max(live))
            speed = f"{low} RPM" if low == high else f"{low}–{high} RPM"
        else:
            speed = "0 RPM · not reporting"
        count = len(rpms)
        parts.append((f"{count} fans · " if count > 1 else "") + speed)
    if other:
        parts.append(other[0])
    return " · ".join(parts) if parts else "No fan sensor"


def _snapshot_telemetry():
    """Capture CPU/GPU temperature and the fan line for a before/after pair.

    Runs in a worker thread (get_fan_info can spawn nvidia-smi/sensors),
    never on the UI thread.
    """
    fans = get_fan_info()
    return {
        "cpu": get_cpu_temp(),
        "gpu": get_gpu_temp(),
        "fans": "; ".join(f"{n}: {t}" for n, t in fans) if fans else "no fan sensor",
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
    suspended, or None when it could not be counted — the summary says so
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
        before_fans = before.get("fans", "no fan sensor")
        after_fans = after.get("fans", "no fan sensor")
        if before_fans == after_fans:
            subtitle_parts.append(f"Fans: {before_fans}")
        else:
            subtitle_parts.append(f"Fans: {before_fans} → {after_fans}")
    subtitle_parts.append("Restores when the game exits — Restore Desktop any time")
    return title, " · ".join(subtitle_parts)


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


def format_relative_time(timestamp):
    """Convert a unix epoch timestamp into a short human-readable relative
    string — "Just now", "5 minutes ago", "2 hours ago", etc. Falls back to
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
        # stay correctly aligned regardless of the process name's contents.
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
    """Direct children only — good enough for a resource-usage estimate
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
    CPU% requires two time-separated samples — this holds the previous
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
    picking the one using the most RAM as the likely game process — actual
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

        # Require a minimum RSS before trusting the guess — avoids locking
        # onto a tiny short-lived helper process that happens to appear first.
        if best_pid is not None and best_rss > 150:
            return best_pid

        time.sleep(poll_interval)

    return best_pid  # may be None, or a low-confidence guess


def load_persistent_settings():
    """Load persistent Cortex settings from ~/.config/raptor-cortex-settings.json."""
    defaults = {
        "auto_apply_mode_on_boot": True,
        "gpu_follows_mode": True,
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
            "# Raptor Cortex — services to suspend during gaming\n",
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
        self._glance_boost = None
        self._glance_gpu_temp = None
        self._glance_gpu_info = ""
        self._glance_mem = None
        self._glance_fans = None
        self._mode_btns = {}
        self._toast_overlay = None
        self._build_ui()
        GLib.timeout_add_seconds(15, self._refresh_stats)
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

        def add_page(name, title):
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
            self._view_stack.add_titled(page_scroll, name, title)
            return page_content

        content = add_page("overview", "Overview")
        graphics_content = add_page("graphics", "Graphics")
        games_content = add_page("games", "Games")
        memory_content = add_page("optimize", "Optimize")
        settings_content = add_page("settings", "Settings")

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
            label="Live CPU, GPU, memory and cooling readings below.", xalign=0)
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
            ("fan", "Cooling"),
        ):
            row = Adw.ActionRow(title=title)
            label = Gtk.Label(label="…")
            label.add_css_class("dim-label")
            label.set_xalign(1.0)
            label.set_wrap(True)
            label.set_justify(Gtk.Justification.RIGHT)
            row.add_suffix(label)
            glance_group.add(row)
            self.glance_rows[key] = label
            if key == "fan":
                self.fan_glance_row = row
                row.set_subtitle("Read-only fan speed, PWM duty or cooling level")
        content.append(glance_group)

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
        self.ram_label = Gtk.Label(label="…")
        self.ram_label.add_css_class("dim-label")
        ram_row.add_suffix(self.ram_label)
        ram_row.add_suffix(self.ram_bar)
        stats_group.add(ram_row)

        self.swap_row = Adw.ActionRow(title="Swap / zram")
        self.swap_label = Gtk.Label(label="…")
        self.swap_label.add_css_class("dim-label")
        self.swap_row.add_suffix(self.swap_label)
        stats_group.add(self.swap_row)

        self.zram_row = Adw.ActionRow(title="zram compression")
        self.zram_label = Gtk.Label(label="…")
        self.zram_label.add_css_class("dim-label")
        self.zram_row.add_suffix(self.zram_label)
        stats_group.add(self.zram_row)

        self.boost_row = Adw.ActionRow(title="CPU Boost")
        self.boost_label = Gtk.Label(label="…")
        self.boost_label.add_css_class("dim-label")
        self.boost_row.add_suffix(self.boost_label)
        stats_group.add(self.boost_row)

        self.cpu_temp_row = Adw.ActionRow(title="CPU Temperature")
        self.cpu_temp_label = Gtk.Label(label="…")
        self.cpu_temp_label.add_css_class("dim-label")
        self.cpu_temp_row.add_suffix(self.cpu_temp_label)
        stats_group.add(self.cpu_temp_row)

        # Cooling has its own group instead of a single suffix label on the
        # memory row. Each fan gets a row with its value and source, and an
        # empty result becomes a diagnosis rather than a blank row.
        self.fan_group = Adw.PreferencesGroup(
            title="Cooling",
            description="Read-only fan telemetry from hwmon, the NVIDIA driver, "
                        "thermal cooling devices and lm-sensors. Cortex never writes "
                        "fan speed, PWM or curves.")
        self._fan_rows = {}
        self._fan_actions = {}
        self.fan_summary_row = Adw.ActionRow(title="Fan sensors")
        self.fan_summary_row.set_subtitle("Refreshes with the rest of the live readings")
        self.fan_summary_label = Gtk.Label(label="Reading sensors…")
        self.fan_summary_label.add_css_class("dim-label")
        self.fan_summary_label.set_xalign(1.0)
        self.fan_summary_label.set_wrap(True)
        self.fan_summary_label.set_justify(Gtk.Justification.RIGHT)
        self.fan_summary_row.add_suffix(self.fan_summary_label)
        self.fan_group.add(self.fan_summary_row)

        self.fan_detail_row = Adw.ActionRow(title="Sensor sources")
        self.fan_detail_label = Gtk.Label(label="…")
        self.fan_detail_label.add_css_class("dim-label")
        self.fan_detail_label.set_xalign(1.0)
        self.fan_detail_label.set_wrap(True)
        self.fan_detail_label.set_justify(Gtk.Justification.RIGHT)
        self.fan_detail_label.set_max_width_chars(58)
        self.fan_detail_row.add_suffix(self.fan_detail_label)
        self.fan_group.add(self.fan_detail_row)

        self.fan_refresh_row = Adw.ActionRow(title="Refresh fan readings")
        self.fan_refresh_row.set_subtitle(
            "Reads the sensors again without changing any fan setting")
        fan_refresh_btn = Gtk.Button(label="Refresh")
        fan_refresh_btn.add_css_class("flat")
        fan_refresh_btn.set_valign(Gtk.Align.CENTER)
        fan_refresh_btn.connect("clicked", lambda _b: self._refresh_fans())
        self.fan_refresh_row.add_suffix(fan_refresh_btn)
        self.fan_group.add(self.fan_refresh_row)

        self.fan_load_row = Adw.ActionRow(title="Motherboard fan sensors")
        self.fan_load_row.set_subtitle(
            "No live motherboard fan input; load the sensor drivers to check again")
        fan_load_btn = Gtk.Button(label="Load sensors")
        fan_load_btn.add_css_class("flat")
        fan_load_btn.set_valign(Gtk.Align.CENTER)
        fan_load_btn.connect("clicked", lambda _b: self._load_fan_modules())
        self.fan_load_row.add_suffix(fan_load_btn)
        self.fan_group.add(self.fan_load_row)
        self.fan_load_row.set_visible(False)
        content.append(self.fan_group)

        self.gpu_temp_row = Adw.ActionRow(title="GPU Temperature")
        self.gpu_temp_label = Gtk.Label(label="…")
        self.gpu_temp_label.add_css_class("dim-label")
        self.gpu_temp_row.add_suffix(self.gpu_temp_label)
        gpu_telemetry_group.add(self.gpu_temp_row)

        self.gpu_info_row = Adw.ActionRow(title="Graphics Processor")
        self.gpu_info_row.set_subtitle("Model, utilization, clock and dedicated memory when exposed by the driver")
        self.gpu_info_label = Gtk.Label(label="…")
        self.gpu_info_label.add_css_class("dim-label")
        self.gpu_info_label.set_wrap(True)
        self.gpu_info_label.set_justify(Gtk.Justification.RIGHT)
        self.gpu_info_row.add_suffix(self.gpu_info_label)
        gpu_telemetry_group.add(self.gpu_info_row)

        self.cpu_freq_row = Adw.ActionRow(title="CPU Frequency")
        self.cpu_freq_label = Gtk.Label(label="…")
        self.cpu_freq_label.add_css_class("dim-label")
        self.cpu_freq_row.add_suffix(self.cpu_freq_label)
        stats_group.add(self.cpu_freq_row)

        self.last_optimize_row = Adw.ActionRow(title="Last Optimization")
        self.last_optimize_label = Gtk.Label(label="…")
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
                        "By default it follows the performance mode above.")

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
            self.gfx_follow_row = self._switch_row(
                "Match GPU to performance mode",
                "Power Saving, Balanced and Performance above also set the GPU profile, "
                "so you only choose once. Pick a profile below to override.",
                self._settings.get("gpu_follows_mode", True))
            self.gfx_follow_row.connect("notify::active", self._on_gpu_follow_toggle)
            gfx_group.add(self.gfx_follow_row)
            self._gfx_rows = {}
            for key, title, subtitle in GPU_PROFILES:
                check = Gtk.CheckButton(valign=Gtk.Align.CENTER)
                row = Adw.ActionRow(title=title, subtitle=subtitle)
                row.set_activatable(True)
                row.add_prefix(Gtk.Image.new_from_icon_name(
                    "preferences-desktop-display-symbolic"))
                row.add_suffix(check)
                row.connect("activated", self._on_gpu_profile, key)
                gfx_group.add(row)
                self._gfx_rows[key] = (row, check)
            self._refresh_gpu_profile()

        graphics_content.append(gfx_group)

        # ── Game Library ─────────────────────────────────────────────────────────
        # The primary, front-and-centre feature: add a game once, then launch
        # it directly from Cortex. Launching automatically applies the game's
        # boost mode and tracks its CPU/RAM live while it runs — no manual
        # mode-switching or optimize-clicking needed for games in the library.
        game_group = Adw.PreferencesGroup(title="Game Library")
        game_group.set_description(
            "Launch a game from here to boost automatically and monitor it live.")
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
        # fine control — most people just want "make it faster" without
        # reading through 6 technical checkboxes first.
        opts_group = Adw.PreferencesGroup(title="Optimize Memory")
        opts_group.set_description(
            "One tap covers the common case — Performance mode, the matching GPU profile, "
            "pausing the services you picked, and reclaiming memory only under real pressure. "
            "The details live under \"What 1-tap does\" below; the switches under Advanced "
            "options change the manual run, not the one-tap boost.")
        memory_content.append(opts_group)

        # Quick Optimize — pressure-aware and deliberately non-disruptive
        quick_row = Adw.ActionRow(title="One-Click Boost")
        quick_row.set_subtitle(
            "Apply Performance mode, tune the GPU when supported, pause the services you picked, "
            "and reclaim memory only under real pressure. Restores when the game exits — "
            "use Restore Desktop any time.")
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
            "Also delete Mesa, DXVK and Steam shader caches during the boost — "
            "off by default, shaders rebuild on the next launch",
            self._settings.get("clear_shaders_with_boost", False))
        self.clear_shaders_row.connect(
            "notify::active", self._on_setting_toggle, "clear_shaders_with_boost")
        opts_group.add(self.clear_shaders_row)

        # What the one tap actually does, using the saved defaults — the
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
             "Sets the GPU profile to Max Performance while \"Match GPU to "
             "performance mode\" is on in Graphics"),
            (f"Pause {_paused_count} optional service{'s' if _paused_count != 1 else ''}",
             "Suspends the indexers, thumbnailers and crash reporter picked on "
             "the Games page — paused, never killed, and resumed on exit"),
            ("Memory reclaim, only under pressure",
             "Reclaims up to 256 MiB from your own apps when RAM is actually "
             "low; useful file and game caches stay put"),
            ("zram recompress",
             "Recompresses a bounded number of idle zram pages when supported — "
             "no disk writeback and no cache flush"),
            ("Protect the desktop from OOM",
             "Keeps the desktop and window manager alive first and lets "
             "browsers give up memory before they do on low-RAM machines"),
            ("Restores itself",
             "Services resume when the game exits — or use Restore Desktop any time"),
        ):
            _what_row = Adw.ActionRow(title=_title)
            _what_row.set_subtitle(_sub)
            what_expander.add_row(_what_row)

        # There used to be a collapsed expander with six manual memory
        # switches and a separate run button. That put kernel
        # tuning decisions on the user and made the same page behave two
        # different ways. Cortex now picks the safe policy itself (see
        # AUTO_MEMORY_ARGS) and every control on this page is one tap.

        cortex_group = Adw.PreferencesGroup(title="Raptor Cortex — Game Mode")
        cortex_group.set_description(
            "Selected services are suspended when any game launches and resumed when it exits. "
            "These are the saved defaults 1-tap uses — no need to pick them again before boosting.")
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
            "Restores when the game exits — use Restore Desktop any time")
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
            "Delete Mesa, DXVK, and Steam shader caches — fixes visual glitches, "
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
            "Applies to games launched from your Game Library — switches back to your previous mode when the game exits")
        self.auto_restore_row.set_active(self._settings.get("auto_restore_after_game", True))
        self.auto_restore_row.connect("notify::active", self._on_setting_toggle, "auto_restore_after_game")
        persist_group.add(self.auto_restore_row)

        # ── Network compatibility ──────────────────────────────────────────────
        network_group = Adw.PreferencesGroup(title="Wi-Fi Compatibility")
        network_group.set_description(
            "Leave adapter power management at its normal default unless a specific Wi-Fi adapter has reconnect or latency problems.")
        settings_content.append(network_group)

        self.wifi_powersave_row = Adw.SwitchRow()
        self.wifi_powersave_row.set_title("Disable Wi-Fi power saving")
        self.wifi_powersave_row.set_subtitle(
            "Compatibility workaround for affected adapters. May reduce battery life; reconnect to Wi-Fi after changing.")
        self.wifi_powersave_row.set_active(
            os.path.isfile("/etc/NetworkManager/conf.d/91-raptor-wifi-powersave.conf"))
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

    # ── Quick Action handlers ──────────────────────────────────────────────────

    def _on_pregame_boost(self, row):
        """One-button boost: apply the profile, then safe memory/process tuning.

        The single entry point for every 1-tap control — the One-Click Boost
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
        # temperatures and fans before and after the boost.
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

        # Reclaim only the current user's cgroup, and only when MemAvailable
        # is genuinely low. Useful file/game caches and system services remain.
        memory = run_cortex_helper(*AUTO_MEMORY_ARGS)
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
        if (self._settings.get("gpu_follows_mode", True)
                and os.path.exists("/usr/lib/raptor/gpu-detect.sh")):
            profile = MODE_TO_GPU_PROFILE.get("performance")
            if profile and get_gpu_profile() != profile:
                gpu_ok, _ = set_gpu_profile(profile)
                gpu_note = " GPU profile updated." if gpu_ok else " GPU profile unchanged."

        after, _ = mem_used_mb()
        freed = max(0, before - after)
        # Shader cleanup is disk space, not RAM, so it is counted separately
        # and never folded into the freed-memory figure. A failure here does
        # not fail the boost — the mode, GPU and Game Mode work already done
        # still stands.
        shader_freed = 0
        if clear_shaders:
            try:
                shader_freed, _removed = self._clear_shader_caches()
            except Exception:
                shader_freed = 0
        GLib.idle_add(self._one_click_boost_done, True, before, total, freed,
                      "Performance mode and Game Mode are active. Optional indexers paused; "
                      "memory reclaim was applied only if RAM pressure was high." + gpu_note,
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
                f"{subtitle} — Before: {fmt_mb(before)} / {fmt_mb(total)}; "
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
                          "Restore failed — services may stay suspended")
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
        msg = f"Shader cache cleared — {freed_mb} MB freed ({removed} directories removed)"
        GLib.idle_add(self._show_toast, msg)

    def _show_toast(self, msg):
        toast = Adw.Toast.new(msg)
        toast.set_timeout(4)
        self._toast_overlay.add_toast(toast)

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
                           if active else "Wi-Fi power saving returned to the NetworkManager default.")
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
            f"Every {interval_min} min — next in {interval_min} min"
        )

    def _stop_sched_cleanup(self):
        if self._sched_cleanup_id is not None:
            GLib.source_remove(self._sched_cleanup_id)
            self._sched_cleanup_id = None

    def _run_sched_cleanup(self):
        """Called by GLib timer — apply the same automatic memory policy as 1-tap."""
        before, total = mem_used_mb()
        threading.Thread(
            target=self._do_optimize, args=(before, total), daemon=True
        ).start()
        interval_min = self._settings.get("sched_cleanup_interval_min", 30)
        GLib.idle_add(
            self.sched_status_label.set_text,
            f"Every {interval_min} min — running now…"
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
            # Insert before the "Add a Game" row, which is always last —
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
        self._toast_ok("Scanning Steam library folders…")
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
            toast = Adw.Toast.new("A game is already being monitored — stop it first")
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
            row.set_subtitle("Starting…")

        threading.Thread(target=self._launch_and_track, args=(game,), daemon=True).start()

    def _launch_and_track(self, game: dict):
        launch_type = game.get("launch_type", "direct")
        pid = None

        try:
            if launch_type == "steam":
                appid = game.get("target", "")
                before_pids = {int(p) for p in os.listdir("/proc") if p.isdigit()}
                subprocess.Popen(
                    ["steam", "-applaunch", appid],
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                )
                GLib.idle_add(self._set_game_subtitle, game["id"], "Detecting game process…")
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
                           "Couldn't detect the game process — boost is still active, but live monitoring isn't available for this session.")
            return

        GLib.idle_add(self._start_monitoring, game, pid)

    def _on_launch_failed(self, game, err_msg):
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
            row.set_subtitle("Running — 0:00, 0% CPU, 0 MB")
            row._raptor_play_btn.set_child(Gtk.Image.new_from_icon_name("media-playback-stop-symbolic"))
            row._raptor_play_btn.set_tooltip_text(f"Stop monitoring {game['name']}")

        self._monitor_start_time = time.time()
        self._monitor_timer_id = GLib.timeout_add_seconds(2, self._game_monitor_tick, game)

        toast = Adw.Toast.new(f"{game['name']} launched — boost active, now monitoring")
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
            row.set_subtitle(f"Running — {mins}:{secs:02d}, {cpu:.0f}% CPU, {rss:.0f} MB")

        return True  # keep the timer running

    def _on_game_exited(self, game):
        row, _ = self._game_rows.get(game["id"], (None, None))
        if row is not None:
            row.set_subtitle("Not running")
            row._raptor_play_btn.set_child(Gtk.Image.new_from_icon_name("media-playback-start-symbolic"))
            row._raptor_play_btn.set_tooltip_text(f"Launch {game['name']}")

        self._active_monitor = None
        self._active_game_id = None

        if self._settings.get("auto_restore_after_game", True) and self._pre_launch_mode:
            self._on_mode_switch(None, self._pre_launch_mode)
            toast_msg = f"{game['name']} closed — restored {self._pre_launch_mode.title()} mode"
        else:
            toast_msg = f"{game['name']} closed"

        toast = Adw.Toast.new(toast_msg)
        toast.set_timeout(3)
        self._toast_overlay.add_toast(toast)
        self._pre_launch_mode = None

    def _on_stop_monitoring_only(self, game):
        """Stop watching a game without killing it — used when the user
        clicks the stop icon rather than actually closing the game."""
        if self._monitor_timer_id is not None:
            GLib.source_remove(self._monitor_timer_id)
            self._monitor_timer_id = None
        self._on_game_exited(game)

    def _update_mode_banner(self):
        label, desc, _, _ = PERFORMANCE_MODES[self._current_mode]
        self.mode_banner.set_title(f"Active mode: {label} — {desc}")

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

        background_ok = True
        if applied and mode_key == "performance":
            # Pause only the optional process set selected in Cortex.
            game = run_cortex_helper("trim-background")
            background_ok = game.returncode == 0
            if not background_ok:
                detail = (game.stderr or game.stdout or "Game Mode setup failed").strip()
        elif applied:
            restore = run_cortex_helper("restore-background")
            background_ok = restore.returncode == 0
            if not background_ok:
                detail = (restore.stderr or restore.stdout or "Background restore failed").strip()

        gpu_note = ""
        if applied and self._settings.get("gpu_follows_mode", True):
            if os.path.exists("/usr/lib/raptor/gpu-detect.sh"):
                gpu_profile = MODE_TO_GPU_PROFILE.get(mode_key)
                if gpu_profile and get_gpu_profile() != gpu_profile:
                    gpu_ok, _gmsg = set_gpu_profile(gpu_profile)
                    gpu_note = " + GPU profile" if gpu_ok else " (GPU profile not changed)"
                    GLib.idle_add(self._refresh_gpu_profile)

        label = PERFORMANCE_MODES[mode_key][0]
        if not applied:
            msg = f"{label} was not applied; previous mode remains active. {detail[:180]}"
        elif not background_ok:
            msg = f"{label} power profile applied, but Game Mode/background handling failed: {detail[:180]}"
        else:
            msg = f"Mode set to {label}{gpu_note}"

        GLib.idle_add(self._on_mode_applied, mode_key, applied, msg)

    def _refresh_gpu_profile(self):
        """Tick the row matching the active profile on disk."""
        current = get_gpu_profile()
        for key, (row, check) in getattr(self, "_gfx_rows", {}).items():
            check.set_active(key == current)

    def _on_gpu_follow_toggle(self, row, _param):
        self._settings["gpu_follows_mode"] = row.get_active()
        threading.Thread(
            target=save_persistent_settings, args=(self._settings,), daemon=True
        ).start()
        if row.get_active():
            profile = MODE_TO_GPU_PROFILE.get(self._current_mode)
            if profile and get_gpu_profile() != profile:
                def work():
                    ok, msg = set_gpu_profile(profile)
                    GLib.idle_add(self._on_gpu_profile_done, ok, profile, msg)
                threading.Thread(target=work, daemon=True).start()

    def _on_gpu_profile(self, row, profile):
        if get_gpu_profile() == profile:
            return
        # Picking a profile by hand is an override: stop following the mode.
        follow = getattr(self, "gfx_follow_row", None)
        if follow is not None and follow.get_active():
            follow.set_active(False)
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

    def _refresh_fans(self):
        """Re-run the fan readers now instead of waiting for the next tick."""
        self.fan_summary_label.set_text("Refreshing sensors…")
        self._refresh_stats()
        return False

    def _load_fan_modules(self):
        """Ask the privileged helper to bind the read-only sensor drivers."""
        self.fan_load_row.set_subtitle("Loading sensor drivers…")

        def work():
            result = run_cortex_helper("load-fan-modules", timeout=20)
            GLib.idle_add(self._on_fan_modules_loaded, result.returncode)

        threading.Thread(target=work, daemon=True).start()

    def _on_fan_modules_loaded(self, returncode):
        if self._destroyed:
            return
        if returncode == 0:
            message = "Sensor drivers loaded; reading fans again."
            self.fan_load_row.set_subtitle(
                "Sensor drivers loaded. Reading fans again; a second Refresh may be needed.")
        else:
            message = "Fan sensors still did not appear; a reboot may be needed."
            self.fan_load_row.set_subtitle(
                "Fan sensors still did not appear. Some boards only expose fans after a reboot with acpi_enforce_resources=lax.")
        # The next sensor refresh rewrites the row subtitle, so show the result
        # in a toast as well instead of letting it disappear immediately.
        if getattr(self, "_toast_overlay", None) is not None:
            toast = Adw.Toast.new(message)
            toast.set_timeout(5)
            self._toast_overlay.add_toast(toast)
        self._refresh_fans()
        return False

    def _render_fan_rows(self, fans, diag):
        """Show one row per fan reading, with its source and unit.

        Rebuilding only changed rows keeps the group stable while the 15-second
        refresh runs. An empty result is a diagnosis, not a blank label.
        """
        readings = diag.get("readings") or [
            {"name": name, "value": value, "kind": "reading",
             "source": "system"}
            for name, value in fans
        ]
        # A real tachometer reading is the most useful row, so it comes first
        # even when hwmon enumerated a PWM or cooling-level entry before it.
        order = {"rpm": 0, "percent": 1, "pwm": 2, "level": 3}
        readings = sorted(
            readings, key=lambda row: order.get(str(row.get("kind")), 4)
        )

        def _is_zero(value):
            return bool(re.match(r"^\s*0(?:\.0+)?\s*(?:RPM|%)", str(value),
                                 re.IGNORECASE))

        live = [row for row in readings if not _is_zero(row.get("value"))]

        def _board_hwmon(row):
            source = str(row.get("source", "")).lower()
            return (source.startswith("hwmon")
                    and not any(token in source for token in (
                        "amdgpu", "radeon", "nvidia", "nouveau", "i915", "xe")))

        hwmon_live = any(
            _board_hwmon(row) and not _is_zero(row.get("value"))
            for row in readings)
        if not hasattr(self, "fan_group"):
            return
        seen = set()
        for reading in readings:
            name = str(reading.get("name", "Fan sensor"))
            value = str(reading.get("value", "—"))
            source = str(reading.get("source", "system"))
            kind = str(reading.get("kind", "reading"))
            key = (name, source)
            seen.add(key)
            if key in self._fan_rows:
                self._fan_rows[key].set_text(value)
                continue
            row = Adw.ActionRow(title=name)
            row.set_subtitle(f"{source} · {kind.upper()}")
            label = Gtk.Label(label=value)
            label.set_xalign(1.0)
            label.set_valign(Gtk.Align.CENTER)
            label.set_selectable(False)
            row.add_suffix(label)
            self.fan_group.add(row)
            self._fan_actions[key] = row
            self._fan_rows[key] = label
        for key, row in list(self._fan_actions.items()):
            if key not in seen:
                self.fan_group.remove(row)
                self._fan_actions.pop(key, None)
                self._fan_rows.pop(key, None)

        if live:
            # Lead with the reading itself (for example "1420 RPM") instead
            # of a bare count, so the group answers the question at a glance.
            self.fan_summary_label.set_text(
                f"{summarize_fan_glance(readings)}"
                f" · updated {time.strftime('%H:%M:%S')}")
            sources = diag.get("sources") or []
            driver = ("loaded" if diag.get("hwmon_driver_loaded") else "not loaded")
            self.fan_detail_label.set_text(
                "Sources: " + (", ".join(sources) if sources else "system sensors")
                + f". Motherboard fan driver {driver}. "
                + "Read-only; fan curves stay with firmware.")
        elif readings:
            # A sensor that exists and reports zero is a different state from
            # a board with no sensor. Keep the honest zero reading, explain
            # what it can mean, and keep the driver-load action available.
            self.fan_summary_label.set_text(summarize_fan_glance(readings))
            zero = diag.get("fan_inputs_zero", 0)
            if zero:
                detail = (
                    f"{zero} fan input(s) report 0 RPM. The fan may be stopped, "
                    "the tachometer may not be wired, or the driver has no live "
                    "reading. Try Load sensors; fan curves stay with firmware.")
            else:
                detail = (
                    "Fan sensors are present but report no live value. "
                    "Try Load sensors; fan curves stay with firmware.")
            self.fan_detail_label.set_text(detail)
        else:
            self.fan_summary_label.set_text("No readable fan sensor")
            self.fan_detail_label.set_text(describe_fan_absence(diag))
        if hasattr(self, "fan_load_row"):
            # This row is specifically for the motherboard Super I/O driver.
            # Keep it available when a GPU fan is readable but the board's
            # fans are not, and when the only board readings are 0 RPM.
            self.fan_load_row.set_visible(not hwmon_live)
            if not hwmon_live:
                self.fan_load_row.set_subtitle(
                    "No live motherboard fan input. Try loading the sensor "
                    "drivers; no fan setting is changed.")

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
        self.glance_rows["cpu"].set_text(" · ".join(cpu_parts) or "Reading…")

        gpu_parts = []
        if self._glance_gpu_temp is not None:
            gpu_parts.append(f"{self._glance_gpu_temp} °C")
        if self._glance_gpu_info:
            gpu_parts.append(self._glance_gpu_info)
        self.glance_rows["gpu"].set_text(" · ".join(gpu_parts) or "Reading…")

        if self._glance_mem is not None:
            used, total = self._glance_mem
            self.glance_rows["memory"].set_text(
                f"{fmt_mb(used)} / {fmt_mb(total)}" if total > 0 else "Reading…")
        else:
            self.glance_rows["memory"].set_text("Reading…")

        if "fan" in self.glance_rows:
            if self._glance_fans is None:
                self.glance_rows["fan"].set_text("Reading…")
            else:
                fans, diag = self._glance_fans
                if not isinstance(diag, dict):
                    diag = {}
                readings = diag.get("readings")
                if not readings:
                    readings = [
                        {"name": name, "value": value, "kind": "reading"}
                        for name, value in fans
                    ]
                self.glance_rows["fan"].set_text(summarize_fan_glance(readings))
                if hasattr(self, "fan_glance_row"):
                    self.fan_glance_row.set_tooltip_text(
                        "Fan telemetry is read-only and refreshed with the "
                        "other live readings every 15 seconds. "
                        + describe_fan_absence(diag)
                        if not readings else
                        "Read-only fan telemetry from hwmon, the NVIDIA "
                        "driver, thermal cooling devices and lm-sensors."
                    )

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
                if live else "Live CPU, GPU, memory and cooling readings below.")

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

        readers = {
            "mem": (mem_used_mb, (0, 0)),
            "swap": (get_swap_usage, (0, 0)),
            "zram": (get_zram_usage, (0, 0, False)),
            "boost": (get_cpu_boost, None),
            "cpu_t": (get_cpu_temp, None),
            "freq": (get_cpu_freq_mhz, None),
            "gpu_t": (get_gpu_temp, None),
            "gpu_info": (get_gpu_summary, "Telemetry unavailable — check the graphics driver"),
            "fans": (get_fan_info_detailed, ([], {})),
        }
        busy = self.__dict__.setdefault("_stats_busy", set())
        for key, (fn, default) in readers.items():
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
        if (mode in PERFORMANCE_MODES
                and not getattr(self, "_mode_change_pending", False)
                and mode != self._current_mode):
            self._current_mode = mode
            persist_mode(mode)
            self._refresh_mode_buttons()
            self._update_mode_banner()
        return False

    def _apply_stats(self, d):
        busy = self.__dict__.setdefault("_stats_busy", set())
        for k in d:
            busy.discard(k)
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
        if "fans" in d:
            fans, diag = d["fans"]
            self._glance_fans = (fans, diag)
            self._render_fan_rows(fans, diag)

        if "freq" in d:
            freq = d["freq"]
            self._glance_freq = freq
            self.cpu_freq_label.set_text(
                f"{freq} MHz ({freq/1000:.2f} GHz)" if freq else "N/A")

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
                "   Manual optimize — mode and GPU profile unchanged.")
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
            # Best effort — this dialog has no toast overlay of its own,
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
cat << 'EOF' > /usr/share/applications/raptor-cortex.desktop
[Desktop Entry]
Version=1.1
Type=Application
Name=Raptor Cortex
GenericName=Memory & Performance Manager
Comment=Unified RAM optimization, performance mode switching, and game mode — no password required
Exec=/usr/bin/raptor-cortex-launcher
Icon=raptor-cortex
Terminal=false
Categories=X-RaptorOS;System;Settings;
Keywords=cortex;memory;ram;optimize;performance;gaming;
StartupNotify=true
X-KDE-SubstituteUID=false
EOF

# ── Self-check ────────────────────────────────────────────────────────────────
# This installer writes its real payload through heredocs, so a malformed
# heredoc can silently install a truncated or missing file — and the app then
# simply does not open on the user's machine, with an empty build log to
# explain it. Verify each artifact actually landed and is non-empty, and fail
# the build if not.
RAPTOR_EXPECTED_PAYLOAD="
/usr/bin/raptor-cortex
/usr/bin/raptor-cortex-launcher
/usr/lib/raptor/cortex-helper
/usr/lib/raptor/cortex-apply-boot-mode
/usr/lib/raptor/safe-signal
/usr/lib/raptor/unfreeze
/usr/lib/raptor/gamemode-start
/usr/lib/raptor/gamemode-end
/usr/lib/raptor/gamemode-desktop-start
/usr/lib/raptor/gamemode-desktop-end
/usr/share/applications/raptor-cortex.desktop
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
    /usr/lib/raptor/safe-signal \
    /usr/lib/raptor/unfreeze \
    /usr/lib/raptor/gamemode-start \
    /usr/lib/raptor/gamemode-end \
    /usr/lib/raptor/gamemode-desktop-start \
    /usr/lib/raptor/gamemode-desktop-end; do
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
