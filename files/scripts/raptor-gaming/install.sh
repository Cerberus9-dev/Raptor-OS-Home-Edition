#!/bin/bash
set -euo pipefail

# ═════════════════════════════════════════════════════════════════[...]
# Raptor OS, Gaming & System Optimization  v2.6
# Covers: app launcher configs (Lutris, Steam), browser hardening (Firefox,
#         Brave), background process trimmer, I/O scheduler tuning, MangoHud
#         theme, gamemode.ini, input udev rules, fastfetch config, network
#         sysctl, DNS, journald caps, and systemd
#         cgroup memory caps for background services.
# ════════════════════════════════════════════════════════════════��[...]

# ── Ensure required directories exist ─────────────────────────────────────────
mkdir -p /usr/local/bin \
         /etc/raptor \
         /usr/lib/raptor \
         /usr/lib/systemd/system

# ── Lutris ────────────────────────────────────────────────────────────[...]
mkdir -p /etc/skel/.config/lutris
cat << 'EOF' > /etc/skel/.config/lutris/lutris.conf
[lutris]
prefer-system-libraries=true
reset-desktop-on-quit=false
game-show-logs=false
disable-runtime=false
library-view-sorting=name
library-view-sorting-ascending=true
EOF

# Steam retains its own defaults. Avoid globally forcing undocumented
# download, HTTP/2, or shader-cache settings across different networks.

# ── ulimits ───────────────────────────────────────────────────────────��[...]
cat << 'EOF' > /etc/security/limits.d/raptor-gaming.conf
# Raptor OS gaming ulimits
# Large open-file limit (Unity asset streaming, shader caches)
*    soft    nofile    1048576
*    hard    nofile    1048576
# memlock: high but bounded, unlimited breaks Flatpak sandboxing
*    soft    memlock   16777216
*    hard    memlock   16777216
# Real-time scheduling for audio (pipewire/pulse latency)
@audio soft rtprio 95
@audio hard rtprio 95
*     soft rtprio 5
*     hard rtprio 5
# Let GameMode raise a running game's CPU priority slightly (nice -5)
*     soft nice -5
*     hard nice -5
# Stack size, some large Unity games overflow the default 8MB
*    soft    stack     65536
*    hard    stack     65536
EOF

# ── I/O Scheduler tuning ───────────────────────────────────────────────────────
cat << 'EOF' > /usr/lib/udev/rules.d/60-raptor-iosched.rules
# Raptor OS I/O scheduler rules
# NVMe generally performs best with the blk-mq "none" scheduler; avoid
# imposing a deep software queue that can increase latency.
ACTION=="add|change", KERNEL=="nvme[0-9]*", ATTR{queue/scheduler}="none"
ACTION=="add|change", KERNEL=="nvme[0-9]*", ATTR{queue/nr_requests}="256"
# SATA SSD: mq-deadline; rotational HDD: BFQ for fair interactive I/O.
ACTION=="add|change", KERNEL=="sd[a-z]", ATTR{queue/rotational}=="0", ATTR{queue/scheduler}="mq-deadline"
ACTION=="add|change", KERNEL=="sd[a-z]", ATTR{queue/rotational}=="1", ATTR{queue/scheduler}="bfq"
ACTION=="add|change", KERNEL=="sd[a-z]", ATTR{queue/rotational}=="1", ATTR{queue/read_ahead_kb}="2048"
ACTION=="add|change", KERNEL=="sd[a-z]", ATTR{queue/rotational}=="0", ATTR{queue/read_ahead_kb}="256"
EOF
udevadm control --reload-rules 2>/dev/null || true

# ── ZRAM swap ───────────────────────────────────────────────────────────[...]
# ZRAM is configured via /etc/systemd/zram-generator.conf (installed by the
# files module in recipe.yml). systemd-zram-generator handles device creation
# automatically at boot, no separate service or script is needed here.
# A manual teardown helper is kept for Cortex / emergency use.
cat << 'TEARDOWN' > /usr/bin/raptor-zram-teardown.sh
#!/bin/bash
for dev in $(zramctl --noheadings --output NAME 2>/dev/null); do
    swapoff "$dev" 2>/dev/null || true
    zramctl --reset "$dev" 2>/dev/null || true
done
TEARDOWN
chmod +x /usr/bin/raptor-zram-teardown.sh

# ── Firefox system-wide defaults (policies.json) ──────────────────────────────
# policies.json is read before any user profile, the cleanest way to set
# memory-management defaults without overwriting user settings permanently.
mkdir -p /etc/firefox/policies
cat << 'POLICIES' > /etc/firefox/policies/policies.json
{
  "policies": {
    "Preferences": {
      "browser.cache.memory.capacity": {
        "Value": 32768,
        "Status": "user"
      },
      "browser.sessionhistory.max_total_viewers": {
        "Value": 2,
        "Status": "user"
      },
      "dom.ipc.processCount": {
        "Value": 2,
        "Status": "user"
      },
      "dom.ipc.processCount.webIsolated": {
        "Value": 1,
        "Status": "user"
      },
      "browser.tabs.unloadOnLowMemory": {
        "Value": true,
        "Status": "user"
      },
      "media.memory_cache_max_size": {
        "Value": 16384,
        "Status": "user"
      },
      "browser.sessionstore.interval": {
        "Value": 45000,
        "Status": "user"
      },
      "browser.sessionstore.max_serialize_back": {
        "Value": 5,
        "Status": "user"
      },
      "browser.sessionstore.max_serialize_forward": {
        "Value": 3,
        "Status": "user"
      },
      "config.trim_on_minimize": {
        "Value": true,
        "Status": "user"
      }
    },
    "DisableTelemetry": true,
    "DisableFirefoxStudies": true,
    "OverrideFirstRunPage": "",
    "DontCheckDefaultBrowser": true
  }
}
POLICIES

# ── Firefox user.js (rendering + privacy; written to skel for new users) ───────
setup_firefox_optimizations() {
    local PROFILE_DIR="$1"
    mkdir -p "$PROFILE_DIR"
    cat << 'FFJS' > "$PROFILE_DIR/user.js"
// ── Raptor OS: Firefox Rendering, Privacy & Memory Hardening ─────────────────
// These profile-local defaults also work with the Firefox Flatpak, which
// cannot read the host's /etc/firefox/policies.json through its sandbox.
// Users can override these defaults in about:config or their user.js.

// ── GPU / WebRender ────────────────────────────────────────────────────────�[...]
user_pref("layers.acceleration.enabled", true);
user_pref("gfx.webrender.all", true);
user_pref("gfx.webrender.compositor", true);
user_pref("gfx.webrender.compositor.force-enabled", true);
user_pref("gfx.webrender.program-binary-disk", true);
user_pref("media.hardware-video-decoding.enabled", true);
user_pref("media.hardware-video-decoding.force-enabled", true);
user_pref("media.ffmpeg.vaapi.enabled", true);
user_pref("layers.offmainthreadcomposition.enabled", true);
user_pref("dom.webgpu.enabled", true);
// Canvas2D GPU acceleration, Firefox's own GPU auto-detection occasionally
// blacklists working GPUs unnecessarily; force it on explicitly rather than
// relying on that detection. Matters for web games and canvas-heavy sites.
user_pref("gfx.canvas.accelerated", true);

// ── JavaScript GC tuning ──────────────────────────────────────────────────────
// Shorter GC slices: reduces janky pauses while maintaining low heap
user_pref("javascript.options.mem.gc_incremental_slice_ms", 10);
user_pref("javascript.options.mem.high_water_mark", 48);
user_pref("javascript.options.mem.gc_high_frequency_time_limit_ms", 500);

// ── Low-memory process and cache defaults ────────────────────────────────────
user_pref("browser.cache.memory.capacity", 32768);
user_pref("dom.ipc.processCount", 2);
user_pref("dom.ipc.processCount.webIsolated", 1);
user_pref("browser.tabs.unloadOnLowMemory", true);
user_pref("media.memory_cache_max_size", 16384);

// ── Disk cache (use disk, not memory, for media/page content) ─────────────────
user_pref("browser.cache.disk.enable", true);
user_pref("browser.cache.disk.capacity", 524288);
user_pref("browser.cache.memory.enable", true);

// ── Network ───────────────────────────────────────────────────────────[...]
// HTTP/2 + QUIC (HTTP/3), pipelining was removed in Firefox 83, do not set it
user_pref("network.http.max-connections", 900);
user_pref("network.http.max-connections-per-server", 32);
user_pref("network.http.max-persistent-connections-per-server", 10);
user_pref("network.http.http2.enabled", true);
user_pref("network.http.http3.enable", true);
// Speculative prefetching disabled, Firefox pre-resolves DNS and preloads
// links you might click, using background bandwidth and CPU. On a gaming
// OS this competes with game traffic for the same network path; every other
// network optimisation in Raptor OS (BBR, CAKE, socket busy-polling) is
// aimed at minimising exactly this kind of background contention, so this
// is the same philosophy applied inside the browser. Trade-off: slightly
// less snappy link navigation in exchange for less background noise.
user_pref("network.prefetch-next", false);
user_pref("network.dns.disablePrefetch", true);
user_pref("network.predictor.enabled", false);
// Respect the operating system's active per-network DNS resolver.
// This preserves captive-portal and managed-network DNS behavior; Raptor's
// system resolver already has a network-aware fallback policy.
user_pref("network.trr.mode", 5);

// ── Telemetry & bloat OFF ─────────────────────────────────────────────────────
user_pref("toolkit.telemetry.enabled", false);
user_pref("toolkit.telemetry.unified", false);
user_pref("toolkit.telemetry.server", "");
user_pref("datareporting.healthreport.uploadEnabled", false);
user_pref("datareporting.policy.dataSubmissionEnabled", false);
user_pref("app.shield.optoutstudies.enabled", false);
user_pref("extensions.shield-recipe-client.enabled", false);
user_pref("browser.newtabpage.activity-stream.feeds.telemetry", false);
user_pref("browser.newtabpage.activity-stream.telemetry", false);
user_pref("extensions.pocket.enabled", false);
user_pref("browser.newtabpage.activity-stream.showSponsored", false);
user_pref("browser.newtabpage.activity-stream.showSponsoredTopSites", false);
user_pref("breakpad.reportURL", "");
user_pref("browser.tabs.crashReporting.sendReport", false);

// ── Scroll smoothness ───────────────────────────────────────────────────────��[...]
user_pref("apz.allow_zooming", true);
user_pref("general.smoothScroll", true);
user_pref("general.smoothScroll.mouseWheel.durationMinMS", 80);
user_pref("general.smoothScroll.mouseWheel.durationMaxMS", 200);
user_pref("mousewheel.system_scroll_override.enabled", true);
FFJS
}

for profdir in /home/*/.mozilla/firefox/*.default* \
               /home/*/.mozilla/firefox/*.default-release \
               /root/.mozilla/firefox/*.default* \
               /home/*/.var/app/org.mozilla.firefox/.mozilla/firefox/*.default* \
               /home/*/.var/app/org.mozilla.firefox/.mozilla/firefox/*.default-release; do
    if [ -d "$profdir" ]; then
        setup_firefox_optimizations "$profdir"
        echo "Firefox optimizations applied: $profdir"
    fi
done

mkdir -p /etc/skel/.mozilla/firefox/raptor-default
setup_firefox_optimizations "/etc/skel/.mozilla/firefox/raptor-default"
mkdir -p /etc/skel/.var/app/org.mozilla.firefox/.mozilla/firefox/raptor-default
setup_firefox_optimizations "/etc/skel/.var/app/org.mozilla.firefox/.mozilla/firefox/raptor-default"

# ── Brave optimization ───────────────────────────────────────────────────────��[...]
setup_brave_optimizations() {
    local BRAVE_CONFIG_DIR="$1"
    mkdir -p "$BRAVE_CONFIG_DIR"

    cat << 'BRAVEFLAGS' > "$BRAVE_CONFIG_DIR/raptor-brave-flags.conf"
# Raptor OS: Brave / Chromium performance flags
# Note: --use-gl=desktop is intentionally absent, it conflicts with
# --enable-features=UseOzonePlatform on Wayland and causes rendering issues.
# Flags updated 2026, removed deprecated entries:
#   CanvasOopRasterization (removed Chromium ~v112)
#   OverlayScrollbar       (removed Chromium ~v108)
#   LightweightNoStatePrefetch (deprecated ~v116)
--enable-features=VaapiVideoDecoder,VaapiVideoEncoder,UseOzonePlatform,WebRTCPipeWireCapturer,Vulkan,DefaultANGLEVulkan,VulkanFromANGLE,ParallelDownloading,BackForwardCache
--disable-features=UseChromeOSDirectVideoDecoder
--enable-accelerated-video-decode
--enable-accelerated-video-encode
--enable-gpu-rasterization
--enable-zero-copy
--enable-oop-rasterization
--enable-raw-draw
--enable-hardware-overlays=single-fullscreen
# Raster threads and renderer count are selected by brave-optimized at
# launch based on installed RAM, keeping low-memory machines responsive.
--disk-cache-size=536870912
--memory-model=low
--enable-quic
--enable-tcp-fast-open
--reduce-user-agent-minor-version
BRAVEFLAGS

    if [ ! -f "$BRAVE_CONFIG_DIR/Preferences" ]; then
        cat << 'BRAVEPREFS' > "$BRAVE_CONFIG_DIR/Preferences"
{
  "hardware_acceleration_mode": {"enabled": true},
  "browser": {
    "clear_data": {"cache": false, "cookies_on_exit": false},
    "smooth_scrolling": true,
    "enable_spellchecking": false
  },
  "profile": {
    "managed_user_id": "",
    "background_apps": false
  },
  "brave": {
    "stats": {"enabled": false},
    "p3a": {"enabled": false},
    "crash_reports_daily_limit": 0
  }
}
BRAVEPREFS
    fi
}

for bravedir in /home/*/.config/BraveSoftware/Brave-Browser/Default \
                /root/.config/BraveSoftware/Brave-Browser/Default \
                /home/*/.var/app/com.brave.Browser/config/BraveSoftware/Brave-Browser/Default; do
    if [ -d "$(dirname "$bravedir")" ]; then
        setup_brave_optimizations "$bravedir"
        echo "Brave optimizations applied: $bravedir"
    fi
done
mkdir -p /etc/skel/.config/BraveSoftware/Brave-Browser/Default
setup_brave_optimizations "/etc/skel/.config/BraveSoftware/Brave-Browser/Default"
mkdir -p /etc/skel/.var/app/com.brave.Browser/config/BraveSoftware/Brave-Browser/Default
setup_brave_optimizations "/etc/skel/.var/app/com.brave.Browser/config/BraveSoftware/Brave-Browser/Default"

# Brave launcher wrapper, must live in /usr/bin, not /usr/local/bin
# (/usr/local is reset on OSTree layer deployments)
cat << 'BRAVELAUNCHER' > /usr/bin/brave-optimized
#!/bin/bash
set -euo pipefail

FLAGS_FILE="$HOME/.config/BraveSoftware/Brave-Browser/Default/raptor-brave-flags.conf"
FLATPAK_FLAGS_FILE="$HOME/.var/app/com.brave.Browser/config/BraveSoftware/Brave-Browser/Default/raptor-brave-flags.conf"
if [ -f "$FLATPAK_FLAGS_FILE" ]; then
    FLAGS_FILE="$FLATPAK_FLAGS_FILE"
fi

# Keep each configured Chromium flag as one array element. Avoid unquoted
# command substitution: it breaks on spaces and makes shell syntax fragile.
EXTRA_FLAGS=()
if [ -f "$FLAGS_FILE" ]; then
    while IFS= read -r flag || [ -n "$flag" ]; do
        [[ -z "$flag" || "${flag:0:1}" == "#" ]] && continue
        EXTRA_FLAGS+=("$flag")
    done < "$FLAGS_FILE"
fi

# Scale worker caps to installed RAM without weakening Chromium site isolation.
TOTAL_KB=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)
if [[ "$TOTAL_KB" =~ ^[0-9]+$ ]] && [ "$TOTAL_KB" -le 8388608 ]; then
    EXTRA_FLAGS+=(--num-raster-threads=2)
else
    EXTRA_FLAGS+=(--num-raster-threads=4)
fi

if command -v brave-browser >/dev/null 2>&1; then
    exec brave-browser "${EXTRA_FLAGS[@]}" "$@"
elif command -v brave >/dev/null 2>&1; then
    exec brave "${EXTRA_FLAGS[@]}" "$@"
elif command -v flatpak >/dev/null 2>&1 && flatpak info com.brave.Browser >/dev/null 2>&1; then
    exec flatpak run com.brave.Browser "${EXTRA_FLAGS[@]}" "$@"
else
    echo "Brave is not installed. Install the native or Flatpak Brave package first." >&2
    exit 127
fi
BRAVELAUNCHER
chmod +x /usr/bin/brave-optimized

# ── Background process trimmer ─────────────────────────────────────────────────
cat << 'TRIMMER' > /usr/bin/raptor-trim-background.sh
#!/bin/bash
set -euo pipefail
MARKER="/run/raptor-gaming-trim-active"
PROCS_FILE="/run/raptor-gaming-trim-procs"
BALOO_MARKER="/run/raptor-gaming-trim-baloo-active"
if [ -f "$MARKER" ]; then
    echo "Raptor Game Mode background trim is already active."
    exit 0
fi
touch "$MARKER"
: > "$PROCS_FILE"
echo "=== Raptor Background Trimmer ==="

# Pause optional indexing/thumbnail work only. Never flush page caches,
# compact memory, freeze package managers, stop storage maintenance, or
# suspend communication/audio/user applications.
BACKGROUND_PROCS=(
    tracker-miner tracker-store tracker3
    baloo_file baloo_file_extractor kio_thumbnail
    zeitgeist tumblerd updatedb mlocate
)
for proc in "${BACKGROUND_PROCS[@]}"; do
    if pgrep -x "$proc" >/dev/null 2>&1; then
        /usr/lib/raptor/safe-signal STOP "$proc" || true
        printf '%s\n' "$proc" >> "$PROCS_FILE"
    fi
done
if balooctl6 suspend 2>/dev/null || balooctl suspend 2>/dev/null; then
    touch "$BALOO_MARKER"
fi
echo "=== Optional indexers paused. Run raptor-restore-background.sh after gaming. ==="
TRIMMER
chmod +x /usr/bin/raptor-trim-background.sh

cat << 'RESTORE' > /usr/bin/raptor-restore-background.sh
#!/bin/bash
set -euo pipefail
MARKER="/run/raptor-gaming-trim-active"
PROCS_FILE="/run/raptor-gaming-trim-procs"
BALOO_MARKER="/run/raptor-gaming-trim-baloo-active"
if [ ! -f "$MARKER" ]; then
    echo "No Raptor Game Mode background trim is active."
    exit 0
fi
echo "=== Raptor: Restoring background indexers ==="
if [ -f "$PROCS_FILE" ]; then
    while IFS= read -r proc; do
        [ -n "$proc" ] && /usr/lib/raptor/safe-signal CONT "$proc" || true
    done < "$PROCS_FILE"
fi
if [ -f "$BALOO_MARKER" ]; then
    balooctl6 resume 2>/dev/null || balooctl resume 2>/dev/null || true
fi
rm -f "$MARKER" "$PROCS_FILE" "$BALOO_MARKER"
echo "=== Optional indexers restored; system services and user apps were left untouched. ==="
RESTORE
chmod +x /usr/bin/raptor-restore-background.sh

# sudoers: allow passwordless background trim/restore
# NOTE: this file is also written (truncated) by raptor-gpu-profile.sh earlier in
# the build. Because we append rather than replace, the result must be validated
# AFTER the append, a malformed line here corrupts the GPU profile rules too.
cat << 'SUDOERS' >> /etc/sudoers.d/raptor-gpu
ALL ALL=(root) NOPASSWD: /usr/bin/raptor-trim-background.sh
ALL ALL=(root) NOPASSWD: /usr/bin/raptor-restore-background.sh
ALL ALL=(root) NOPASSWD: /usr/bin/raptor-zram-teardown.sh
SUDOERS
chmod 440 /etc/sudoers.d/raptor-gpu
if command -v visudo >/dev/null 2>&1; then
    if ! visudo -cf /etc/sudoers.d/raptor-gpu; then
        echo "FATAL: /etc/sudoers.d/raptor-gpu is invalid after appending the" >&2
        echo "       background-trim rules. sudo ignores a malformed drop-in" >&2
        echo "       entirely, which would break both the trim scripts and the" >&2
        echo "       GPU profile switching." >&2
        exit 1
    fi
else
    echo "WARNING: visudo unavailable, /etc/sudoers.d/raptor-gpu NOT validated" >&2
fi

# ── Vesktop: system-level Flatpak overrides ────────────────────────────────────
# Run on the build image so every user gets Wayland-native Vesktop out of the box.
# No global V8 heap or renderer caps are applied. The per-user app
# chooser keeps safe Wayland integration flags; Chromium manages its own
# renderer and memory behavior.
# Xfce image check: this runs after the Xfce packages are installed, so
# /usr/share/xsessions/xfce.desktop exists on the Xfce image and nowhere
# else. The Xfce image is X11-only, forcing the Wayland Ozone backend
# there would leave Vesktop with no display to connect to, so skip the
# override there and let Electron auto-select X11.
if command -v flatpak &>/dev/null; then
    if [[ -f /usr/share/xsessions/xfce.desktop ]]; then
        echo "Vesktop: Xfce image, skipping Wayland override (X11 session, Electron auto-selects)"
    else
        flatpak override --system dev.vencord.Vesktop \
            --env=OZONE_PLATFORM=wayland \
            --env=ELECTRON_OZONE_PLATFORM_HINT=auto \
            2>/dev/null || true
        echo "Vesktop: system-level Flatpak overrides applied (Wayland-native)"
    fi
fi

# ── Baseline sysctl: low-memory-safe defaults ─────────────────────────────────
# Raptor Cortex applies per-mode overrides after login. Keep boot-time values
# compatible with compressed ZRAM and avoid reserving excessive RAM.
cat << 'SYSCTL' > /etc/sysctl.d/90-raptor-memory.conf
# Raptor OS: baseline memory tuning
# ZRAM is the primary swap device; allow the kernel to use it under pressure.
vm.swappiness = 100
# Keep normal VFS cache reclaim behaviour instead of retaining extra cache on
# 4 GB systems where every reserved MiB matters.
vm.vfs_cache_pressure = 100
vm.dirty_ratio = 10
vm.dirty_background_ratio = 3
vm.dirty_writeback_centisecs = 1500
vm.dirty_expire_centisecs = 3000
vm.oom_kill_allocating_task = 0
vm.panic_on_oom = 0
vm.max_map_count = 2147483642
# 32 MiB reserve is more proportionate for 4 GB-class systems than 128 MiB.
vm.min_free_kbytes = 32768
# Read one compressed ZRAM page at a time to avoid wasted decompression.
vm.page-cluster = 0
kernel.sched_autogroup_enabled = 1
SYSCTL

# ── Soft memory pressure guard for the file indexer ──────────────────────────
# Use MemoryHigh only: it asks systemd to reclaim/throttle this optional indexer
# under pressure without imposing a hard MemoryMax that could kill it mid-index.
# KDE 6 ships the indexer as the user unit kde-baloo.service (with
# kde-baloo-idle-monitor.service). The old baloo_file.service name was never
# matched, so the cap did nothing. Keep the drop-in on the real unit; it
# applies if a user unmasks Baloo to turn indexing on.
rm -f /etc/systemd/user/baloo_file.service.d/raptor-memcap.conf
rmdir /etc/systemd/user/baloo_file.service.d 2>/dev/null || true
mkdir -p /etc/systemd/user/kde-baloo.service.d
cat << 'DROP' > /etc/systemd/user/kde-baloo.service.d/raptor-memcap.conf
[Service]
MemoryHigh=192M
DROP
echo "Soft memory pressure guard installed for kde-baloo.service."

# ── PowerDevil: KDE power management profiles ─────────────────────────────────
# Written to /etc/skel so every new user gets sensible battery/AC defaults.
# Without this, KDE's default is "never dim, never suspend" on all profiles,
# which is a large battery drain on laptops.
# Users can override in System Settings → Power Management.
mkdir -p /etc/skel/.config
cat << 'PDEOF' > /etc/skel/.config/powermanagementprofilesrc
[AC]
[AC][Display]
dimDisplayIdleTime=300
dimDisplayWhenIdle=true
displayBrightnessValue=100
turnOffDisplayIdleTime=600
turnOffDisplayWhenIdle=true

[AC][SuspendSession]
idleTime=0
inhibitLidActionExternalMonitor=true
lidAction=0
powerButtonAction=28
suspendThenHibernate=false
whenSleepingEnter=standby then memory then disk
whenLaptopLidClosed=0

[Battery]
[Battery][Display]
# Dim display after 60 s idle on battery
dimDisplayIdleTime=60
dimDisplayWhenIdle=true
# Brightness on battery: 70% saves meaningful power vs 100%
displayBrightnessValue=70
# Turn off display after 2 min idle
turnOffDisplayIdleTime=120
turnOffDisplayWhenIdle=true

[Battery][SuspendSession]
# Suspend after 10 min idle on battery (600000 ms)
idleTime=600000
inhibitLidActionExternalMonitor=false
# Lid close: suspend (1)
lidAction=1
# Power button: suspend (1)
powerButtonAction=1
suspendThenHibernate=false
whenSleepingEnter=standby then memory then disk
whenLaptopLidClosed=1

[LowBattery]
[LowBattery][Display]
dimDisplayIdleTime=30
dimDisplayWhenIdle=true
displayBrightnessValue=30
turnOffDisplayIdleTime=60
turnOffDisplayWhenIdle=true

[LowBattery][SuspendSession]
# Suspend after 5 min idle when battery is low
idleTime=300000
inhibitLidActionExternalMonitor=false
lidAction=1
powerButtonAction=1
suspendThenHibernate=true
whenSleepingEnter=standby then memory then disk
whenLaptopLidClosed=1
PDEOF

echo "PowerDevil battery profiles written to /etc/skel."

# ── journald: cap in-memory/disk usage ────────────────────────────────────────
# journald keeps a chunk of recent logs in a tmpfs-backed runtime journal
# (/run/log/journal), this is RAM. Default limits scale with disk/RAM size
# and can reach several hundred MB. Capping both runtime (RAM) and persistent
# (disk) journals keeps logging from quietly eating into available memory.
mkdir -p /etc/systemd/journald.conf.d
cat << 'JOURNALD' > /etc/systemd/journald.conf.d/raptor-memory.conf
[Journal]
# Runtime journal lives in /run (tmpfs = RAM). Cap it small.
RuntimeMaxUse=64M
# Persistent journal on disk, generous enough for troubleshooting,
# small enough not to matter on any modern SSD.
SystemMaxUse=200M
JOURNALD

# Keep ModemManager available for laptops and Chromebooks with WWAN
# hardware. Its small potential idle-memory saving is not worth breaking
# cellular connectivity on devices that actually have a modem.

# ── Game launch option hints ───────────────────────────────────────────────────
# The image runs on 4 GB and larger machines, so the heap caps cannot be baked
# in at build time. This generator runs at boot after RAM tier detection (from
# raptor-resource-detect) and writes the hint files for this machine.
cat > /usr/lib/raptor/game-launch-options <<'EOF'
#!/bin/bash
# Write /etc/raptor/*-launch-options.txt with heap caps scaled to this
# machine's RAM tier. Safe to run by hand; it rewrites the same files.
set -u

TIER_FILE="${RAPTOR_TIER_FILE:-/run/raptor/resource-tier}"
TIER_BIN="${RAPTOR_RESOURCE_TIER_BIN:-/usr/lib/raptor/resource-tier}"
OUT_DIR="${RAPTOR_LAUNCH_OPTIONS_DIR:-/etc/raptor}"

ram_tier=""

load_tier() {
    local src="$1" key value
    while IFS='=' read -r key value || [ -n "$key" ]; do
        case "$key" in
            ram_tier) ram_tier="$value" ;;
        esac
    done < "$src"
}

if [ -r "$TIER_FILE" ]; then
    load_tier "$TIER_FILE"
fi
if [ "$ram_tier" != "low" ] && [ "$ram_tier" != "medium" ] && [ "$ram_tier" != "high" ]; then
    # One owner for the RAM thresholds: reuse the resource detector when the
    # boot service has not written the tier file yet. If it is also missing,
    # fall back to the middle tier so no machine gets a 4 GB heap by default.
    ram_tier="medium"
    if [ -x "$TIER_BIN" ]; then
        tier_tmp="$(mktemp 2>/dev/null || true)"
        if [ -n "$tier_tmp" ]; then
            if "$TIER_BIN" > "$tier_tmp" 2>/dev/null; then
                load_tier "$tier_tmp"
            fi
            rm -f "$tier_tmp"
        fi
    fi
fi
case "$ram_tier" in
    low|medium|high) ;;
    *) ram_tier="medium" ;;
esac

# Java heap for Project Zomboid and the Unity GC reservation for Unturned:
# leave room for the desktop, ZRAM and the JVM/engine native memory.
case "$ram_tier" in
    low)
        tier_note="4 GB class"
        zombie_xmx=1536
        unturned_gc=128
        ;;
    medium)
        tier_note="8 GB class"
        zombie_xmx=3072
        unturned_gc=256
        ;;
    *)
        tier_note="more than 8 GB"
        zombie_xmx=4096
        unturned_gc=512
        ;;
esac

write_hint() {
    local name="$1" tmp
    tmp="$OUT_DIR/.$name.tmp.$$"
    if ! cat > "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    chmod 0644 "$tmp" 2>/dev/null || true
    if [ -f "$OUT_DIR/$name" ] && cmp -s "$tmp" "$OUT_DIR/$name"; then
        rm -f "$tmp"
        return 0
    fi
    mv -f "$tmp" "$OUT_DIR/$name"
}

mkdir -p "$OUT_DIR" 2>/dev/null || true

write_hint unturned-launch-options.txt <<HINT || exit 1
Recommended Steam launch options for Unturned (Unity, RAM tier: ${ram_tier}, ${tier_note}):

  PROTON_FORCE_LARGE_ADDRESS_AWARE=1 STAGING_SHARED_MEMORY=1 \\
  WINE_LARGE_ADDRESS_AWARE=1 DXVK_ASYNC=1 %command% \\
    -gc.maxreserved ${unturned_gc} \\
    -force-gfx-jobs native \\
    -disable-gpu-skinning \\
    -no-sandbox \\
    -force-vulkan

Notes:
  -gc.maxreserved ${unturned_gc}     Cap Unity's reserved GC heap to ${unturned_gc} MB for this RAM tier
  -force-gfx-jobs native  Native threads for graphics jobs
  -disable-gpu-skinning   Moves skinning to CPU (frees iGPU VRAM)
  -no-sandbox             Removes Chromium sandbox (~40 MB address space savings)
  -force-vulkan           Use Vulkan renderer (better on Mesa/RADV)
  DXVK_ASYNC=1            Async shader compilation (reduces stutter)
  After a RAM change, run: sudo /usr/lib/raptor/game-launch-options
HINT

write_hint zomboid-launch-options.txt <<HINT || exit 1
Recommended Steam launch options for Project Zomboid (RAM tier: ${ram_tier}, ${tier_note}):

  PROTON_FORCE_LARGE_ADDRESS_AWARE=1 STAGING_SHARED_MEMORY=1 \\
  WINE_LARGE_ADDRESS_AWARE=1 %command% \\
    -Xmx${zombie_xmx}m \\
    -Xms512m \\
    -XX:+UseG1GC \\
    -XX:MaxGCPauseMillis=20

Notes:
  -Xmx${zombie_xmx}m     Cap Java heap at ${zombie_xmx} MB for this RAM tier
  -Xms512m      Start JVM heap small
  -XX:+UseG1GC  G1 GC, fewer long pauses vs default collector
  The heap cap leaves memory for the desktop, ZRAM and the JVM's non-heap
  memory. After a RAM change, run: sudo /usr/lib/raptor/game-launch-options
HINT
EOF
chmod 0755 /usr/lib/raptor/game-launch-options

# ── MangoHud: Raptor OS themed HUD config ─────────────────────────────────────
mkdir -p /etc/mangohud
cat << 'MANGOCFG' > /etc/mangohud/MangoHud.conf
# ── Raptor OS MangoHud, F-22 HUD palette ─────────────────────────────────────
# Toggle overlay:  Shift_R + F12
# Toggle FPS cap:  Shift_R + F1
# Log metrics:     Shift_R + F2

toggle_hud=Shift_R+F12
toggle_fps_limit=Shift_R+F1
toggle_logging=Shift_R+F2
reload_cfg=Shift_R+F4

# ── Layout ───────────────────────────���───────────────────────────────��[...]
position=top-left
legacy_layout=false
hud_compact=false
round_corners=4
table_columns=3
font_size=18
font_size_text=14
font_file=/usr/share/fonts/jetbrains-mono/JetBrainsMono-Regular.ttf
text_outline=true
text_outline_thickness=1

# ── GPU metrics ──────────────────────────────────────────────────────────[...]
gpu_stats
gpu_temp
gpu_junction_temp
gpu_core_clock
gpu_mem_clock
gpu_mem_used
gpu_power
gpu_load_change
throttling_status
vram

# ── CPU metrics ──────────────────────────────────────────────────────────[...]
cpu_stats
cpu_temp
cpu_mhz
cpu_power

# ── System ───────────────────────────────────────────────────────────��[...]
ram
swap
io_read
io_write
gamemode
wine
vulkan_driver
engine_version
arch
os
kernel

# ── FPS / Frametimes ────────────────────────────────────────────────────────�[...]
fps
fps_color_change=1
fps_value=30,60
fps_color=FF3333,F5C211,33FF33
frame_timing=1
frametime
histogram
show_fps_limit

# ── Colours (Raptor OS F-22 palette) ─────────────────────────────────────────
background_color=020F12
background_alpha=0.60
text_color=C8E8C8
gpu_color=33FF33
cpu_color=00E5C8
memory_color=A8FF78
engine_color=F5A623
frametime_color=00E5FF
wine_color=C890FF
vram_color=33FF33
media_player_color=33FF33
battery_color=F5A623
text_outline=true

# ── FPS cap (0 = uncapped; override per-game via MANGOHUD_CONFIG) ─────────────
fps_limit=0
fps_limit_method=early

# ── Logging (output to ~/mangohud_logs/) ─────────────────────────────────────
log_interval=100
output_folder=$HOME/mangohud_logs
MANGOCFG

# ── Gamemode: full configuration ──────────────────────────────────────────────
cat << 'GAMEMODE' > /etc/gamemode.ini
[general]
# Reworked for faster game start and response time: check clients every second
# so renicing and process priority take effect almost at once.
reaper_freq=1
# SCHED_ISO gives the game low-latency scheduling where the kernel supports
# it, without changing CPU frequency policy directly.
softrealtime=auto
# Raise the game above normal desktop work (nice -5, allowed by
# /etc/security/limits.d/raptor-gaming.conf). Do not use renice=10, which
# can starve audio and compositor threads on low-core laptops.
renice=5
ioprio=0
inhibit_screensaver=1
disable_splitlock=1

[filter]
whitelist=
blacklist=

# No global GameMode GPU performance/clock overrides. Feral warns that
# enabling GPU optimisations is an at-your-own-risk operation and may change
# hardware performance levels. Raptor leaves GPU policy to the vendor driver
# and desktop power profile rather than forcing it for every game.

[cpu]
# Keep every core awake; pinning avoids migrating the game across cores and
# cuts cache misses and scheduling jitter during play.
park_cores=no
pin_cores=yes
# GameMode's CPU governor only lasts for the session and is restored on end;
# the Cortex hook also switches PPD and the GPU profile to Performance.
desiredgov=performance

[supervisor]
# Empty whitelist means any GameMode-compatible supervisor may request it.
# Games without native integration can use gamemoderun %command%.
supervisor_whitelist=

[custom]
# GameMode calls the same idempotent Cortex helper as the One-Click Boost
# button. These hooks are part of the active /etc/gamemode.ini (not an
# unreferenced conf.d file), and restore exactly the processes paused at start.
start=/usr/lib/raptor/gamemode-start
end=/usr/lib/raptor/gamemode-end
GAMEMODE

# ── GameMode compatibility notes ─────────────────────────────────────────────
mkdir -p /usr/share/doc/raptor-gaming
cat << 'GAMEDOC' > /usr/share/doc/raptor-gaming/README.md
# Raptor OS GameMode compatibility

Raptor OS does not restrict GameMode supervisors by launcher name. Any
GameMode-compatible launcher or supervisor may request GameMode; this avoids
blocking newer or less common clients.

This does not force every launcher or game to request GameMode automatically.
Clients need native GameMode integration, or a custom launch command using
the standard gamemoderun wrapper.

For a game or client without native GameMode integration, use the standard
GameMode wrapper in that client's launch-command / launch-options field:

    gamemoderun %command%

For a standalone executable:

    gamemoderun ./game

This wrapper works with any game executable that can be launched through it;
it is not limited to a fixed list of game titles. A launcher that does not
support custom launch commands and does not integrate GameMode natively cannot
be made universally compatible by an allow-list alone.

GameMode temporarily applies the configured local performance settings and
restores them when the session ends. Raptor's audio services and gaming
services are not removed or disabled by this configuration.
GAMEDOC

# ── Input device udev rules ───────────────────────────────────────────────────
cat << 'INPUTRULES' > /usr/lib/udev/rules.d/61-raptor-input.rules
# Preserve kernel USB autosuspend defaults. Blanket autosuspend disable rules
# can increase idle power draw on laptops; apply device-specific workarounds
# only when a reproducible controller, Bluetooth or audio issue requires one.
# uinput: allow user-space to create virtual devices (antimicro, xpadneo, etc.)
KERNEL=="uinput", SUBSYSTEM=="misc", \
    OPTIONS+="static_node=uinput", TAG+="uaccess", TAG+="udev-acl", \
    MODE="0660", GROUP="input"

# Xbox controllers
SUBSYSTEM=="input", ATTRS{name}=="Xbox*", TAG+="uaccess"
SUBSYSTEM=="input", ATTRS{name}=="Microsoft X-Box*", TAG+="uaccess"

# Sony DualSense / DualShock, hidraw access for Chiaki / PS Remote Play
SUBSYSTEM=="hidraw", ATTRS{idVendor}=="054c", TAG+="uaccess"
KERNEL=="hidraw*", ATTRS{idVendor}=="054c", MODE="0660", GROUP="input"

# Steam Controller / Valve Index
SUBSYSTEM=="hidraw", ATTRS{idVendor}=="28de", TAG+="uaccess"
KERNEL=="hidraw*", ATTRS{idVendor}=="28de", MODE="0660", GROUP="input"
INPUTRULES
udevadm control --reload-rules 2>/dev/null || true

# ── Fastfetch: Raptor OS themed config ────────────────────────────────────────
mkdir -p /etc/xdg/fastfetch
cat << 'FFCONF' > /etc/xdg/fastfetch/config.jsonc
{
  "$schema": "https://github.com/fastfetch-cli/fastfetch/raw/dev/doc/json_schema.json",
  "logo": { "source": "small", "color": { "1": "green", "2": "cyan" } },
  "display": {
    "separator": "  ",
    "color": { "keys": "green", "title": "cyan", "output": "white" },
    "brightColor": true
  },
  "modules": [
    { "type": "title",    "format": "{user-name}@{host-name}" },
    "break",
    { "type": "os",       "key": "OS       " },
    { "type": "kernel",   "key": "Kernel   " },
    { "type": "uptime",   "key": "Uptime   " },
    { "type": "packages", "key": "Packages " },
    { "type": "shell",    "key": "Shell    " },
    "break",
    { "type": "de",       "key": "Desktop  " },
    { "type": "wm",       "key": "WM       " },
    { "type": "theme",    "key": "Theme    " },
    "break",
    { "type": "cpu",      "key": "CPU      " },
    { "type": "gpu",      "key": "GPU      ", "detectionMethod": "pci" },
    { "type": "memory",   "key": "RAM      " },
    { "type": "swap",     "key": "Swap     " },
    { "type": "disk",     "key": "Disk     ", "folders": "/" },
    "break",
    { "type": "localip",  "key": "IP       " },
    "break",
    "colors"
  ]
}
FFCONF
mkdir -p /etc/skel/.config/fastfetch
cp /etc/xdg/fastfetch/config.jsonc /etc/skel/.config/fastfetch/config.jsonc


# ── Network gaming sysctl ─────────────────────────────────────────────────────
cat << 'NETSYSCTL' > /etc/sysctl.d/91-raptor-network.conf
# Raptor OS: moderate networking defaults for games and everyday traffic.
# Avoid oversized socket queues and busy-poll spinning on low-memory CPUs.
net.core.rmem_max                  = 16777216
net.core.wmem_max                  = 16777216
net.core.rmem_default              = 262144
net.core.wmem_default              = 262144
net.ipv4.tcp_rmem                  = 4096 262144 16777216
net.ipv4.tcp_wmem                  = 4096 262144 16777216
net.ipv4.udp_rmem_min              = 8192
net.ipv4.udp_wmem_min              = 8192
net.core.default_qdisc             = fq_codel
net.ipv4.tcp_congestion_control    = bbr
net.ipv4.tcp_fastopen              = 3
net.ipv4.tcp_tw_reuse              = 1
net.ipv4.tcp_fin_timeout           = 15
net.ipv4.tcp_slow_start_after_idle = 0
net.core.netdev_max_backlog        = 4096
net.core.netdev_budget             = 300
net.core.netdev_budget_usecs       = 3000
net.core.somaxconn                 = 4096
net.ipv4.ip_local_port_range       = 1024 65535
fs.file-max                        = 2097152
NETSYSCTL

# ── BBR / FQ-CoDel module preload ─────────────────────────────────────────────
mkdir -p /etc/modules-load.d
cat << 'MODULES' > /etc/modules-load.d/raptor-network.conf
# Raptor OS: load BBR and fair-queueing CoDel before applying network sysctls
tcp_bbr
sch_fq_codel
MODULES

# ── DNS-over-TLS ─────────────────────────────────────────────────────────��[...]
mkdir -p /etc/systemd/resolved.conf.d
cat << 'RESOLVED' > /etc/systemd/resolved.conf.d/raptor-dns.conf
# Raptor OS: fast public DoT resolvers as a FALLBACK.
# The per-link (DHCP) resolver, e.g. a school/corporate DNS, always wins;
# Cloudflare/Quad9 DoT are only used when a network provides no DNS server.
# Pinning Cloudflare DoT as the SOLE resolver broke school/corporate DPI
# networks that raw-block 1.1.1.1: every uncached lookup stalled, including
# the network's own sites.
[Resolve]
FallbackDNS=1.1.1.1#cloudflare-dns.com 1.0.0.1#cloudflare-dns.com 9.9.9.9#dns.quad9.net 8.8.8.8#dns.google
DNSOverTLS=opportunistic
DNSSEC=allow-downgrade
Cache=yes
DNSStubListener=yes
RESOLVED

# ── Legacy Steam download override repair ────────────────────────────────────
# Older Raptor OS images copied a steam_dev.cfg into every new home that
# disabled HTTP/2 and forced extra download connections. Current Steam clients
# can get stuck on "No internet connection" while downloading with those
# overrides, even though the store and friends list still load. Remove the
# template and clean those exact keys from existing homes at every login,
# keeping every other line the user or Steam added.
rm -f /etc/skel/.steam/steam/steam_dev.cfg
cat <<'STEAMREPAIR' > /usr/lib/raptor/steam-config-repair
#!/usr/bin/env bash
# Repair Steam downloads without touching installed games or saves.
# Default mode (run at login): remove only the legacy steam_dev.cfg overrides
# that old Raptor OS images wrote. --repair-downloads (run from Cortex after
# Steam is closed): also clear partial download data and cached web download
# state, refresh DNS, and let Steam fetch fresh data.
set -u

legacy_keys='^(@nClientDownloadEnableHTTP2PlatformLinux[[:space:]]+0|@fDownloadRateImprovementToAddAnotherConnection[[:space:]]+1\.0|@cMaxFileSystemWriteBufferSizeBytes[[:space:]]+4194304|@bEnableShaderPreCaching[[:space:]]+1)[[:space:]]*$'
mode="${1:-}"
changed=0
declare -A seen=()

repair_one() {
  local file="$1"
  [[ -f "$file" ]] || return 0
  local real
  real="$(readlink -f -- "$file" 2>/dev/null || printf '%s' "$file")"
  [[ -z "${seen[$real]:-}" ]] || return 0
  seen[$real]=1
  grep -q -E "$legacy_keys" "$file" 2>/dev/null || return 0
  local cleaned
  cleaned="$(mktemp "${TMPDIR:-/tmp}/raptor-steam-cfg.XXXXXX")" || return 0
  grep -v -E "$legacy_keys" "$file" > "$cleaned" 2>/dev/null || true
  if grep -q -v -E '^[[:space:]]*(#|$)' "$cleaned" 2>/dev/null; then
    if cat "$cleaned" > "$file" 2>/dev/null; then
      changed=1
    fi
  else
    if rm -f -- "$file" 2>/dev/null; then
      changed=1
    fi
  fi
  rm -f -- "$cleaned" 2>/dev/null || true
}

steam_is_running() {
  local pidfile pid
  for pidfile in \
    "$HOME/.steam/steam.pid" \
    "$HOME/.steam/steam/steam.pid" \
    "$HOME/.local/share/Steam/steam.pid" \
    "$HOME/.var/app/com.valvesoftware.Steam/data/Steam/steam.pid" \
    "$HOME/.var/app/com.valvesoftware.Steam/.local/share/Steam/steam.pid"; do
    [[ -r "$pidfile" ]] || continue
    read -r pid < "$pidfile" 2>/dev/null || continue
    if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
      return 0
    fi
  done
  if command -v pgrep >/dev/null 2>&1; then
    pgrep -x steam >/dev/null 2>&1 && return 0
    pgrep -x steamwebhelper >/dev/null 2>&1 && return 0
    pgrep -f 'com\.valvesoftware\.Steam' >/dev/null 2>&1 && return 0
  fi
  return 1
}

declare -A steam_libraries=()

add_library_root() {
  local root="$1" real
  [[ -d "$root/steamapps" ]] || return 0
  real="$(readlink -f -- "$root" 2>/dev/null || printf '%s' "$root")"
  [[ -n "$real" ]] || return 0
  steam_libraries["$real"]=1
}

read_library_folders() {
  local vdf="$1" path
  [[ -f "$vdf" ]] || return 0
  while IFS= read -r path; do
    [[ -n "$path" ]] && add_library_root "$path"
  done < <(sed -n 's/^[[:space:]]*"path"[[:space:]]*"\(.*\)"[[:space:]]*$/\1/p' "$vdf" 2>/dev/null)
}

clear_steam_download_cache() {
  local roots=(
    "$HOME/.local/share/Steam"
    "$HOME/.steam/steam"
    "$HOME/.steam/root"
    "$HOME/.var/app/com.valvesoftware.Steam/.local/share/Steam"
    "$HOME/.var/app/com.valvesoftware.Steam/data/Steam"
    "$HOME/.var/app/com.valvesoftware.Steam/config/Steam"
  )
  local root library dir cleared=0
  for root in "${roots[@]}"; do
    add_library_root "$root"
  done
  for root in "${roots[@]}"; do
    read_library_folders "$root/steamapps/libraryfolders.vdf"
    read_library_folders "$root/config/libraryfolders.vdf"
  done
  for library in "${!steam_libraries[@]}"; do
    for dir in "$library/steamapps/downloading" "$library/steamapps/temp" "$library/appcache/httpcache"; do
      [[ -d "$dir" && ! -L "$dir" ]] || continue
      if [[ -n "$(find "$dir" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]; then
        find "$dir" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>/dev/null || true
        cleared=$((cleared + 1))
      fi
    done
  done
  printf '%s\n' "$cleared"
}

if [[ "$mode" == "--repair-downloads" ]] && steam_is_running; then
  echo "Close Steam completely, then run the repair again." >&2
  exit 2
fi

repair_one "$HOME/.steam/steam/steam_dev.cfg"
repair_one "$HOME/.steam/root/steam_dev.cfg"
repair_one "$HOME/.local/share/Steam/steam_dev.cfg"
repair_one "$HOME/.var/app/com.valvesoftware.Steam/.local/share/Steam/steam_dev.cfg"
repair_one "$HOME/.var/app/com.valvesoftware.Steam/data/Steam/steam_dev.cfg"
repair_one "$HOME/.var/app/com.valvesoftware.Steam/config/Steam/steam_dev.cfg"

if [[ "$mode" == "--repair-downloads" ]]; then
  cleared="$(clear_steam_download_cache)"
  if command -v resolvectl >/dev/null 2>&1; then
    resolvectl flush-caches >/dev/null 2>&1 || true
  fi
  if (( changed )); then
    echo "Removed old Steam download overrides and cleared $cleared cache folder(s). Start Steam and resume the download."
  else
    echo "Cleared $cleared cache folder(s) and refreshed DNS. Start Steam and resume the download."
  fi
  exit 0
fi

if (( changed )); then
  # A stale DNS cache can keep Steam pointed at an old CDN edge.
  if command -v resolvectl >/dev/null 2>&1; then
    resolvectl flush-caches >/dev/null 2>&1 || true
  fi
  echo "Raptor OS removed legacy Steam download overrides. Restart Steam and resume the download."
fi
exit 0
STEAMREPAIR
chmod 0755 /usr/lib/raptor/steam-config-repair
cat <<'STEAMUNIT' > /usr/lib/systemd/user/raptor-steam-config-repair.service
[Unit]
Description=Remove legacy Raptor OS Steam download overrides

[Service]
Type=oneshot
ExecStart=/usr/lib/raptor/steam-config-repair

[Install]
WantedBy=default.target
STEAMUNIT
chmod 0644 /usr/lib/systemd/user/raptor-steam-config-repair.service
systemctl --global enable raptor-steam-config-repair.service 2>/dev/null || true

# ── Self-check ────────────────────────────────────────────────────────────────
# A malformed heredoc here can install a truncated trim/restore script, and the
# feature then silently does nothing with an empty build log. Verify each
# artifact landed and is non-empty; fail the build if not.
RAPTOR_EXPECTED_PAYLOAD="
/usr/bin/raptor-trim-background.sh
/usr/bin/raptor-restore-background.sh
/usr/bin/raptor-zram-teardown.sh
/usr/lib/raptor/steam-config-repair
/usr/lib/raptor/game-launch-options
/usr/lib/systemd/user/raptor-steam-config-repair.service
"
raptor_missing=""
for raptor_f in $RAPTOR_EXPECTED_PAYLOAD; do
    [ -s "$raptor_f" ] || raptor_missing="$raptor_missing $raptor_f"
done
if [ -n "$raptor_missing" ]; then
    echo "GAMING_PAYLOAD_MISSING:$raptor_missing" >&2
    exit 1
fi

# Syntax-check every generated shell helper, including the Brave helper that configures itself
# launcher. A broken heredoc must fail the image build instead of shipping.
for raptor_shell in \
    /usr/bin/brave-optimized \
    /usr/bin/raptor-trim-background.sh \
    /usr/bin/raptor-restore-background.sh \
    /usr/bin/raptor-zram-teardown.sh \
    /usr/lib/raptor/game-launch-options \
    /usr/lib/raptor/steam-config-repair; do
    if ! bash -n "$raptor_shell"; then
        echo "GAMING_SHELL_SYNTAX_ERROR:$raptor_shell" >&2
        exit 1
    fi
done

# Validate managed Firefox policy JSON before the image can be published.
python3 - <<'PY'
import json
with open("/etc/firefox/policies/policies.json", encoding="utf-8") as source:
    json.load(source)
PY
echo "GAMING_READY payload=$(echo $RAPTOR_EXPECTED_PAYLOAD | wc -w | tr -d ' ') files verified"
