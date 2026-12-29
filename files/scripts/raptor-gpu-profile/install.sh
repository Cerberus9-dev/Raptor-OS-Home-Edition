#!/bin/bash
set -euo pipefail

# =============================================================================
# Raptor OS, GPU Profile Detection & Configuration  v3.0
#
# BUILD-TIME: writes static config files, the runtime detection script,
#             and the systemd service that runs it on boot.
#
# RUNTIME:    /usr/lib/raptor/gpu-detect.sh runs via raptor-gpu-profile.service
#             after sysinit, where lspci/sysfs/kernel modules are available.
# =============================================================================

mkdir -p /etc/environment.d \
         /etc/sysctl.d \
         /usr/lib/raptor \
         /usr/lib/systemd/system \
         /etc/polkit-1/rules.d \
         /etc/sudoers.d \
         /etc/raptor

cat << 'ENVEOF' > /etc/environment.d/raptor-gpu.conf
# Raptor OS: GPU profile, applied at boot by raptor-gpu-profile.service.
# This file is the safe fallback written at image build time.
# It will be replaced on first boot once the GPU is detected.
MESA_SHADER_CACHE_DISABLE=false
MESA_SHADER_CACHE_MAX_SIZE=1G
__GL_SHADER_DISK_CACHE=1
__GL_SHADER_DISK_CACHE_SIZE=1073741824
WINE_LARGE_ADDRESS_AWARE=1
PROTON_FORCE_LARGE_ADDRESS_AWARE=1
# WINE_FULLSCREEN_FSR and DXVK_ASYNC are intentionally NOT set globally.
# They cause flickering/lighting glitches in OpenGL games like Project Zomboid.
# Set per-game in Steam: right-click game → Properties → Launch Options:
#   WINE_FULLSCREEN_FSR=1 DXVK_ASYNC=1 %command%
STAGING_SHARED_MEMORY=1
PROTON_NO_ESYNC=0
PROTON_NO_FSYNC=0
ENVEOF

# ── Gaming sysctl: only retain broadly compatible limits ─────────────────────
# Memory policy belongs to raptor-gaming.conf / Raptor Cortex. Avoid hard-coded
# scheduler granularity and disabling split-lock mitigation on every CPU.
cat << 'SYSCTL' > /etc/sysctl.d/raptor-gaming.conf
kernel.sched_autogroup_enabled=1
# Disable the periodic NMI watchdog timer: fewer idle wakeups on battery and
# one less timer interrupt competing with games and audio.
kernel.nmi_watchdog=0
fs.inotify.max_user_watches=524288
fs.inotify.max_user_instances=256
SYSCTL

# ── Runtime detection + apply script ─────────────────────────────────────────
cat << 'DETECT' > /usr/lib/raptor/gpu-detect.sh
#!/bin/bash
set -euo pipefail

# ── GPU detection (runs at boot where lspci/sysfs are available) ──────────────
GPU_VENDOR="unknown"
GPU_MODEL=""

# Probe PCI display devices once. Repeated lspci calls (including a verbose
# full-device scan) were unnecessary work on the boot-critical path.
GPU_PCI_INFO="$(timeout 3s lspci -nn 2>/dev/null || true)"
DISPLAY_LINES="$(printf '%s\n' "$GPU_PCI_INFO" | grep -Ei 'VGA|3D|Display' || true)"

if printf '%s\n' "$DISPLAY_LINES" | grep -qi "nvidia"; then
    GPU_VENDOR="nvidia"
    GPU_MODEL="$(printf '%s\n' "$DISPLAY_LINES" | grep -i "nvidia" | sed 's/.*\[//;s/\].*//' | head -1)"
elif printf '%s\n' "$DISPLAY_LINES" | grep -Eqi "amd|radeon|ati"; then
    GPU_VENDOR="amd"
    GPU_MODEL="$(printf '%s\n' "$DISPLAY_LINES" | grep -Ei "amd|radeon|ati" | sed 's/.*\[//;s/\].*//' | head -1)"
elif printf '%s\n' "$DISPLAY_LINES" | grep -qi "intel"; then
    GPU_VENDOR="intel"
    GPU_MODEL="$(printf '%s\n' "$DISPLAY_LINES" | grep -i "intel" | sed 's/.*\[//;s/\].*//' | head -1)"
fi
echo "Detected GPU vendor: $GPU_VENDOR  model: ${GPU_MODEL:-unknown}"

# Do not mistake an Intel iGPU for an AMD iGPU on Intel+AMD hybrid laptops.
IS_IGPU=false
IS_HYBRID=false
if [ "$GPU_VENDOR" = "intel" ]; then
    IS_IGPU=true
elif [ "$GPU_VENDOR" = "amd" ] && ! printf '%s\n' "$DISPLAY_LINES" | grep -qi "intel"; then
    AMD_VERBOSE="$(timeout 3s lspci -v 2>/dev/null || true)"
    if printf '%s\n' "$AMD_VERBOSE" | grep -Ei 'VGA|3D|Display' -A5 | grep -Eqi 'subsystem.*apu|integrated|cezanne|renoir|lucienne|rembrandt|mendocino|phoenix|hawk point'; then
        IS_IGPU=true
    fi
fi
DISPLAY_DEVS="$(printf '%s\n' "$DISPLAY_LINES" | grep -c . || true)"
if [[ "$DISPLAY_DEVS" =~ ^[0-9]+$ ]] && [ "$DISPLAY_DEVS" -ge 2 ]; then
    IS_HYBRID=true
fi

# ── AMD Southern Islands / Sea Islands: hand the card to amdgpu ─────────────
# GCN 1.0 (SI) and GCN 1.1 (CIK) cards are claimed by the legacy radeon driver
# unless amdgpu is told to take them. The ID lists below are the discrete GPUs
# plus the CIK APUs, verified against the kernel amdgpu PCI table
# (see amd-si-cik-pci-ids.md): 72 SI IDs, 78 CIK IDs.
#   SI  (GCN 1.0): Tahiti 13, Pitcairn 12, Verde 24, Oland 17, Hainan 6
#   CIK (GCN 1.1): Bonaire 12, Hawaii 12, Kaveri 22, Kabini 16, Mullins 16
# Deliberately NOT listed: 0x684c (Pitcairn), amdgpu refuses it outright.
# and Tonga/Topaz (R9 380/380X, R7 350; GCN 3), which are not SI/CIK.
# CIK APUs are included because the kernel gates them on cik_support exactly
# like the discrete cards (docs.kernel.org/gpu/amdgpu/module-parameters.html:
# "By default, CIK dedicated GPUs and APUs are supported by amdgpu").
# The matching radeon.*_support=0 karg goes with the amdgpu one: radeon
# probes first by default, so enabling amdgpu alone would not switch the
# driver (kernel docs: radeon.si_support "should be disabled when
# amdgpu.si_support is enabled, and vice versa").
AMD_SI_IDS="6780 6784 6788 678a 6790 6791 6792 6798 6799 679a 679b 679e 679f 6800 6801 6802 6806 6808 6809 6810 6811 6816 6817 6818 6819 6820 6821 6822 6823 6824 6825 6826 6827 6828 6829 682a 682b 682c 682d 682f 6830 6831 6835 6837 6838 6839 683b 683d 683f 6600 6601 6602 6603 6604 6605 6606 6607 6608 6610 6611 6613 6617 6620 6621 6623 6631 6660 6663 6664 6665 6667 666f"
AMD_CIK_IDS="6640 6641 6646 6647 6649 664d 6650 6651 6658 665c 665d 665f 67a0 67a1 67a2 67a8 67a9 67aa 67b0 67b1 67b8 67b9 67ba 67be 1304 1305 1306 1307 1309 130a 130b 130c 130d 130e 130f 1310 1311 1312 1313 1315 1316 1317 1318 131b 131c 131d 9830 9831 9832 9833 9834 9835 9836 9837 9838 9839 983a 983b 983c 983d 983e 983f 9850 9851 9852 9853 9854 9855 9856 9857 9858 9859 985a 985b 985c 985d 985e 985f"

# Append kernel args only if they are not already there. Checks the running
# kernel's cmdline first (cheap) and the pending deployment's kargs second, so
# a karg staged by an earlier run but not yet booted into is not re-applied.
# --append-if-missing is the final guard: re-running this script never
# duplicates a karg. Takes effect on the next boot; this script never reboots.
_apply_kargs_if_missing() {
    local karg current_kargs=""
    [ -r /proc/cmdline ] && current_kargs="$(cat /proc/cmdline 2>/dev/null || true)"
    if command -v rpm-ostree >/dev/null 2>&1; then
        current_kargs="$current_kargs $(rpm-ostree kargs 2>/dev/null || true)"
    fi
    for karg in "$@"; do
        case " $current_kargs " in
            *" $karg "*) ;;
            *)
                if command -v rpm-ostree >/dev/null 2>&1; then
                    if rpm-ostree kargs --append-if-missing="$karg" 2>/dev/null; then
                        echo "Applied kernel arg $karg (takes effect after reboot)"
                    else
                        echo "WARNING: failed to apply kernel arg $karg" >&2
                    fi
                else
                    echo "WARNING: rpm-ostree not found, cannot apply kernel arg $karg" >&2
                fi
                ;;
        esac
    done
}

if [ "$GPU_VENDOR" = "amd" ]; then
    AMD_DEVIDS="$(printf '%s\n' "$DISPLAY_LINES" | grep -oiE '1002:[0-9a-f]{4}' | cut -d: -f2 | tr '[:upper:]' '[:lower:]' | sort -u || true)"
    AMD_NEEDS_SI=false
    AMD_NEEDS_CIK=false
    for _devid in $AMD_DEVIDS; do
        case " $AMD_SI_IDS " in *" $_devid "*) AMD_NEEDS_SI=true ;; esac
        case " $AMD_CIK_IDS " in *" $_devid "*) AMD_NEEDS_CIK=true ;; esac
    done
    if [ "$AMD_NEEDS_SI" = true ]; then
        echo "Detected AMD Southern Islands (GCN 1.0) GPU, enabling amdgpu SI support"
        _apply_kargs_if_missing amdgpu.si_support=1 radeon.si_support=0
    fi
    if [ "$AMD_NEEDS_CIK" = true ]; then
        echo "Detected AMD Sea Islands (GCN 1.1) GPU, enabling amdgpu CIK support"
        _apply_kargs_if_missing amdgpu.cik_support=1 radeon.cik_support=0
    fi
fi

# ── Active profile flag ───────────────────────────────────────────────────────
PROFILE="auto"
[ -f /etc/raptor-force-extreme ]     && PROFILE="extreme"
[ -f /etc/raptor-force-performance ] && PROFILE="performance"
[ -f /etc/raptor-force-powersave ]   && PROFILE="powersave"
[ -f /etc/raptor-force-balanced ]    && PROFILE="balanced"
echo "Active profile: $PROFILE"

# Hardware-specific GPU power controls. Always restore the driver's advertised
# defaults when leaving Power Saving; never guess clock or wattage values.
_set_intel_gpu_power_mode() {
    local mode="$1" card rpmin rpmax
    for card in /sys/class/drm/card*/; do
        [ -d "$card" ] || continue
        [ -w "${card}gt_min_freq_mhz" ] && [ -w "${card}gt_max_freq_mhz" ] || continue
        rpmin=$(cat "${card}gt_RPn_freq_mhz" 2>/dev/null || true)
        rpmax=$(cat "${card}gt_RP0_freq_mhz" 2>/dev/null || true)
        [[ "$rpmin" =~ ^[0-9]+$ && "$rpmax" =~ ^[0-9]+$ ]] || continue
        if [ "$mode" = "powersave" ]; then
            echo "$rpmax" > "${card}gt_max_freq_mhz" 2>/dev/null || true
            echo "$rpmin" > "${card}gt_min_freq_mhz" 2>/dev/null || true
            echo "$rpmin" > "${card}gt_max_freq_mhz" 2>/dev/null || true
        else
            echo "$rpmax" > "${card}gt_max_freq_mhz" 2>/dev/null || true
            echo "$rpmin" > "${card}gt_min_freq_mhz" 2>/dev/null || true
        fi
    done
}

_restore_nvidia_power_limit() {
    command -v nvidia-smi >/dev/null 2>&1 || return 0
    local default_limit
    default_limit=$(timeout 3s nvidia-smi --query-gpu=power.default_limit --format=csv,noheader,nounits 2>/dev/null | head -1 | tr -d ' ' || true)
    if [[ "$default_limit" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
        timeout 3s nvidia-smi -pl "${default_limit%.*}" >/dev/null 2>&1 || true
    fi
}

_set_amd_gpu_power_mode() {
    local dpm="$1" profile="$2" f
    for f in /sys/class/drm/card*/device/power_dpm_force_performance_level; do
        [ -w "$f" ] && echo "$dpm" > "$f" 2>/dev/null || true
    done
    for f in /sys/class/drm/card*/device/pp_power_profile_mode; do
        [ -w "$f" ] && echo "$profile" > "$f" 2>/dev/null || true
    done
}

# ── Common env vars ───────────────────────────────────────────────────────────
NVAPI_VAR=""
if [ "$GPU_VENDOR" = "nvidia" ]; then
    NVAPI_VAR="PROTON_ENABLE_NVAPI=1"
fi

COMMON_VARS="WINE_LARGE_ADDRESS_AWARE=1
PROTON_FORCE_LARGE_ADDRESS_AWARE=1
# WINE_FULLSCREEN_FSR and DXVK_ASYNC are intentionally NOT set globally.
# They cause flickering/lighting glitches in OpenGL games like Project Zomboid.
# Set per-game in Steam: right-click game → Properties → Launch Options:
#   WINE_FULLSCREEN_FSR=1 DXVK_ASYNC=1 %command%
STAGING_SHARED_MEMORY=1
PROTON_NO_ESYNC=0
PROTON_NO_FSYNC=0
$NVAPI_VAR"

# ── Profile → env file ────────────────────────────────────────────────────────
case "$PROFILE" in

  extreme)
    cat << ENVEOF > /etc/environment.d/raptor-gpu.conf
# ── Raptor OS: EXTREME PERFORMANCE profile ───────────────────────────────────
MESA_SHADER_CACHE_DISABLE=false
MESA_SHADER_CACHE_MAX_SIZE=4G
__GL_SHADER_DISK_CACHE=1
# DXVK_ASYNC=1  ← set per-game, not globally (causes shader flicker)
$COMMON_VARS
ENVEOF
    if [ "$GPU_VENDOR" = "amd" ]; then _set_amd_gpu_power_mode high 1; fi
    if [ "$GPU_VENDOR" = "intel" ]; then _set_intel_gpu_power_mode performance; fi
    if [ "$GPU_VENDOR" = "nvidia" ]; then
        _restore_nvidia_power_limit
        timeout 3s nvidia-smi -pm 1 > /dev/null 2>&1 || true
    fi
    ;;

  performance)
    cat << ENVEOF > /etc/environment.d/raptor-gpu.conf
# ── Raptor OS: MAX PERFORMANCE profile ───────────────────────────────────────
MESA_SHADER_CACHE_DISABLE=false
MESA_SHADER_CACHE_MAX_SIZE=2G
__GL_SHADER_DISK_CACHE=1
# DXVK_ASYNC=1  ← set per-game, not globally (causes shader flicker)
$COMMON_VARS
ENVEOF
    if [ "$GPU_VENDOR" = "amd" ]; then _set_amd_gpu_power_mode high 1; fi
    if [ "$GPU_VENDOR" = "intel" ]; then _set_intel_gpu_power_mode performance; fi
    if [ "$GPU_VENDOR" = "nvidia" ]; then
        _restore_nvidia_power_limit
        timeout 3s nvidia-smi -pm 1 > /dev/null 2>&1 || true
    fi
    ;;

  balanced)
    cat << ENVEOF > /etc/environment.d/raptor-gpu.conf
# ── Raptor OS: BALANCED profile ───────────────────────────────────────────────
# Keep shader caches bounded so they cannot grow without limit on small disks.
MESA_SHADER_CACHE_DISABLE=false
MESA_SHADER_CACHE_MAX_SIZE=1G
__GL_SHADER_DISK_CACHE=1
__GL_SHADER_DISK_CACHE_SIZE=1073741824
$COMMON_VARS
ENVEOF
    if [ "$GPU_VENDOR" = "amd" ]; then _set_amd_gpu_power_mode auto 0; fi
    if [ "$GPU_VENDOR" = "intel" ]; then _set_intel_gpu_power_mode balanced; fi
    if [ "$GPU_VENDOR" = "nvidia" ]; then
        _restore_nvidia_power_limit
        timeout 3s nvidia-smi -pm 0 > /dev/null 2>&1 || true
    fi
    ;;

  powersave)
    cat << ENVEOF > /etc/environment.d/raptor-gpu.conf
# ── Raptor OS: POWER SAVING profile ──────────────────────────────────────────
# Shader cache stays ENABLED. It used to be disabled to save disk writes, but
# recompiling shaders on every launch costs far more CPU/GPU energy than the
# occasional cache write saves.
MESA_SHADER_CACHE_DISABLE=false
MESA_SHADER_CACHE_MAX_SIZE=512M
__GL_SHADER_DISK_CACHE=1
__GL_SHADER_DISK_CACHE_SIZE=536870912
$COMMON_VARS
ENVEOF
    if [ "$GPU_VENDOR" = "amd" ]; then
        # Use the driver's low-power DPM and Power Saving workload profile.
        # Avoid manual overdrive clock caps that can remain after profile changes.
        _set_amd_gpu_power_mode low 2
        for f in /sys/kernel/debug/dri/*/amdgpu_gfxoff; do
            echo 1 > "$f" 2>/dev/null || true
        done
    fi
    if [ "$GPU_VENDOR" = "intel" ]; then
        _set_intel_gpu_power_mode powersave
        # Preserve the existing Intel Panel Self Refresh power-saving feature.
        echo 1 > /sys/module/i915/parameters/enable_psr 2>/dev/null || true
    fi
    if [ "$GPU_VENDOR" = "nvidia" ]; then
        # Let the GPU power down at idle and apply a conservative 80% TDP cap.
        # Other profiles restore the firmware default power limit.
        timeout 3s nvidia-smi -pm 0 > /dev/null 2>&1 || true
        MAX_PL=$(timeout 3s nvidia-smi --query-gpu=power.default_limit --format=csv,noheader,nounits 2>/dev/null | head -1 | tr -d ' ' || true)
        if [[ "$MAX_PL" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
            TARGET=$(awk -v limit="$MAX_PL" 'BEGIN { printf "%d", limit * 0.8 }')
            [ "$TARGET" -gt 0 ] && timeout 3s nvidia-smi -pl "$TARGET" > /dev/null 2>&1 || true
        fi
    fi
    ;;

  auto|*)
    if [ "$GPU_VENDOR" = "nvidia" ]; then
        cat << ENVEOF > /etc/environment.d/raptor-gpu.conf
# ── Raptor OS: NVIDIA auto profile ────────────────────────────────────────────
__GL_SHADER_DISK_CACHE=1
# DXVK_ASYNC=1  ← set per-game, not globally (causes shader flicker)
$COMMON_VARS
ENVEOF
    elif [ "$GPU_VENDOR" = "amd" ] && [ "$IS_IGPU" = true ]; then
        cat << ENVEOF > /etc/environment.d/raptor-gpu.conf
# ── Raptor OS: AMD iGPU auto profile ──────────────────────────────────────────
MESA_SHADER_CACHE_DISABLE=false
MESA_SHADER_CACHE_MAX_SIZE=512M
$COMMON_VARS
ENVEOF
    elif [ "$GPU_VENDOR" = "amd" ]; then
        cat << ENVEOF > /etc/environment.d/raptor-gpu.conf
# ── Raptor OS: AMD dGPU auto profile ──────────────────────────────────────────
MESA_SHADER_CACHE_DISABLE=false
MESA_SHADER_CACHE_MAX_SIZE=2G
__GL_SHADER_DISK_CACHE=1
# DXVK_ASYNC=1  ← set per-game, not globally (causes shader flicker)
$COMMON_VARS
ENVEOF
    elif [ "$GPU_VENDOR" = "intel" ]; then
        cat << ENVEOF > /etc/environment.d/raptor-gpu.conf
# ── Raptor OS: Intel auto profile ─────────────────────────────────────────────
MESA_SHADER_CACHE_DISABLE=false
MESA_SHADER_CACHE_MAX_SIZE=512M
$COMMON_VARS
ENVEOF
    else
        cat << ENVEOF > /etc/environment.d/raptor-gpu.conf
# ── Raptor OS: fallback profile ───────────────────────────────────────────────
MESA_SHADER_CACHE_DISABLE=false
MESA_SHADER_CACHE_MAX_SIZE=1G
$COMMON_VARS
ENVEOF
    fi
    # Auto restores firmware/driver defaults after a manually selected profile.
    if [ "$GPU_VENDOR" = "amd" ]; then _set_amd_gpu_power_mode auto 0; fi
    if [ "$GPU_VENDOR" = "intel" ]; then _set_intel_gpu_power_mode balanced; fi
    if [ "$GPU_VENDOR" = "nvidia" ]; then
        _restore_nvidia_power_limit
        timeout 3s nvidia-smi -pm 0 > /dev/null 2>&1 || true
    fi
    ;;
esac

# CPU policy is managed exclusively by power-profiles-daemon so it remains
# the single authority on CPU policy. GPU profile changes must not write CPU policy.

# ── Apply env vars to any already-running user sessions ──────────────────────
ENVFILE=/etc/environment.d/raptor-gpu.conf
if [ -f "$ENVFILE" ]; then
    LIVE_VARS=()
    while IFS= read -r line; do
        [[ "$line" =~ ^#.*$ ]] && continue
        [[ -z "$line" ]]       && continue
        LIVE_VARS+=("$line")
    done < "$ENVFILE"

    if [ ${#LIVE_VARS[@]} -gt 0 ]; then
        for uid in $(timeout 2s loginctl list-users --no-legend 2>/dev/null | awk '{print $1}' || true); do
            RUNTIME_DIR="/run/user/$uid"
            if [ -d "$RUNTIME_DIR" ]; then
                DBUS="unix:path=$RUNTIME_DIR/bus"
                # set-environment accepts KEY=VALUE pairs directly (import-environment
                # only accepts names already present in the environment, which is not the case here).
                sudo -u "#$uid" \
                     DBUS_SESSION_BUS_ADDRESS="$DBUS" \
                     timeout 2s systemctl --user set-environment "${LIVE_VARS[@]}" \
                     2>/dev/null || true
                USER_ENVDIR="$(getent passwd "$uid" | cut -d: -f6)/.config/environment.d"
                mkdir -p "$USER_ENVDIR" 2>/dev/null || true
                cp "$ENVFILE" "$USER_ENVDIR/raptor-gpu.conf" 2>/dev/null || true
            fi
        done
    fi
fi

echo "GPU_PROFILE_READY  profile=$PROFILE  vendor=$GPU_VENDOR  igpu=$IS_IGPU  hybrid=$IS_HYBRID"
DETECT
chmod +x /usr/lib/raptor/gpu-detect.sh

# ── /etc/drirc: system-wide Mesa driver configuration ─────────────────────────
# mesa_glthread=true: offloads GL API calls to a background thread, giving the
# game's render thread more CPU time. ~10-20% perf gain on CPU-bound GL games
# (Project Zomboid, older titles). Applied per-device to avoid issues with apps
# that are incompatible (browsers, which use their own GL thread management).
# dri3=true: use DRI3 for X11 (lower latency, better tearing prevention on X11).
# throttle_cpu_to_gpu=false: don't stall the CPU waiting for GPU, lets the game
# pre-generate more draw calls.
mkdir -p /etc/drirc.d
cat << 'DRIRC' > /etc/drirc.d/99-raptor-mesa.conf
<driconf>
   <!-- Wine/Proton: opt in to threaded GL where supported. Keep native
        applications on driver defaults for maximum compatibility. -->
   <application name="Wine" executable="wine">
      <option name="mesa_glthread" value="true" />
   </application>
   <application name="Wine64" executable="wine64">
      <option name="mesa_glthread" value="true" />
   </application>
   <application name="Wine preloader" executable="wine-preloader">
      <option name="mesa_glthread" value="true" />
   </application>
   <application name="Wine64 preloader" executable="wine64-preloader">
      <option name="mesa_glthread" value="true" />
   </application>

</driconf>
DRIRC

# ── systemd service (runs gpu-detect.sh at boot) ──────────────────────────────
cat << 'SVCEOF' > /usr/lib/systemd/system/raptor-gpu-profile.service
[Unit]
Description=Raptor OS, GPU Profile Detection & Configuration
After=sysinit.target
Before=display-manager.service

[Service]
Type=oneshot
ExecStart=/usr/lib/raptor/gpu-detect.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
SVCEOF

# Enable the unit here, this installer owns the service. It used to be enabled
# by raptor-hud.sh, which also defined a competing copy of the unit; the copy in
# hud.sh was discarded (gpu-profile.sh runs later) but the `systemctl enable`
# was not, so removing the duplicate without moving this line would have left
# the unit installed but never started, silently killing boot-time GPU
# detection and leaving the fallback env file in place forever.
systemctl enable raptor-gpu-profile.service 2>/dev/null || true

# ── polkit rule ───────────────────────────────────────────────────────────────
# Lets the desktop prompt once instead of asking for a password every time a
# profile is switched from Raptor Cortex. Only gpu-detect.sh is matched: the
# touch/rm of the marker files are already covered by the sudoers drop-in below.
cat << 'POLKIT' > /etc/polkit-1/rules.d/49-raptor-gpu.rules
polkit.addRule(function(action, subject) {
    var allowedActions = ["org.freedesktop.policykit.exec"];
    if (allowedActions.indexOf(action.id) >= 0 &&
        action.lookup("program") &&
        action.lookup("program").indexOf("gpu-detect.sh") !== -1 &&
        subject.active && subject.local) {
        return polkit.Result.YES;
    }
});
POLKIT

# ── sudoers drop-in ───────────────────────────────────────────────────────────
cat << 'SUDOERS' > /etc/sudoers.d/raptor-gpu
# Raptor OS: allow any user to switch GPU profiles without a password
ALL ALL=(root) NOPASSWD: /usr/lib/raptor/gpu-detect.sh
ALL ALL=(root) NOPASSWD: /usr/bin/touch /etc/raptor-force-*
ALL ALL=(root) NOPASSWD: /usr/bin/rm -f /etc/raptor-force-*
SUDOERS
chmod 440 /etc/sudoers.d/raptor-gpu
if command -v visudo >/dev/null 2>&1; then
    if ! visudo -cf /etc/sudoers.d/raptor-gpu; then
        echo "FATAL: /etc/sudoers.d/raptor-gpu is invalid, refusing to ship a" >&2
        echo "       broken rule set. sudo ignores a malformed drop-in entirely," >&2
        echo "       which would make every GPU profile switch fail for all users." >&2
        exit 1
    fi
else
    echo "WARNING: visudo unavailable, /etc/sudoers.d/raptor-gpu NOT validated" >&2
fi



# ── Self-check ────────────────────────────────────────────────────────────────
# A malformed heredoc here can install a truncated gpu-detect.sh, and the
# profile then silently never applies, with an empty build log.
# Verify each artifact landed and is non-empty; fail the build if not.
#
# The GTK UI that used to ship here is gone. GPU profile selection now lives in
# Raptor Cortex, so this package ships only the profile machinery it drives.
RAPTOR_EXPECTED_PAYLOAD="
/usr/lib/raptor/gpu-detect.sh
"
raptor_missing=""
for raptor_f in $RAPTOR_EXPECTED_PAYLOAD; do
    [ -s "$raptor_f" ] || raptor_missing="$raptor_missing $raptor_f"
done
if [ -n "$raptor_missing" ]; then
    echo "GPU_PROFILE_PAYLOAD_MISSING:$raptor_missing" >&2
    exit 1
fi
if ! bash -n /usr/lib/raptor/gpu-detect.sh; then
    echo "GPU_PROFILE_SHELL_SYNTAX_ERROR:/usr/lib/raptor/gpu-detect.sh" >&2
    exit 1
fi
echo "GPU_PROFILE_READY payload=$(echo $RAPTOR_EXPECTED_PAYLOAD | wc -w | tr -d ' ') files verified"
