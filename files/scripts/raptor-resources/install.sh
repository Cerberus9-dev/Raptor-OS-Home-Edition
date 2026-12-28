#!/bin/bash
set -euo pipefail

# =============================================================================
# Raptor OS: resource-aware tuning for low-RAM and integrated/old-GPU systems
#
# Installs:
#   /usr/lib/raptor/resource-tier             detects RAM and GPU tiers
#   /usr/lib/raptor/raptor-resource-detect    boot service wrapper
#   /usr/lib/raptor/resource-tune             per-login Firefox/chat/Steam/Xfce tuning
#   /usr/lib/raptor/resource-guard            pressure-aware cgroup reclaim (user timer)
#   /usr/lib/raptor/resource-game-trim        closes browsers/chat apps for games on <=8 GB RAM
#   /usr/lib/raptor/raptor-steam-launch       Steam wrapper adding -cef-disable-gpu on iGPU/old GPU
#   /usr/lib/systemd/system/raptor-resource-detect.service
#   /usr/lib/systemd/user/raptor-resource-tune.service
#   /usr/lib/systemd/user/raptor-resource-guard.service + .timer
#
# Tiers:
#   RAM: <= 4608 MiB total -> low, <= 9216 MiB -> medium, else high
#   GPU: discrete NVIDIA or AMD with >= 2 GiB VRAM -> high, integrated/unknown -> low
# =============================================================================

mkdir -p /usr/lib/raptor /usr/lib/systemd/system /usr/lib/systemd/user /usr/local/share/applications

# ── Tier detection ────────────────────────────────────────────────────────────
cat > /usr/lib/raptor/resource-tier <<'EOF'
#!/bin/bash
# Print key=value resource tier facts. All inputs can be overridden for tests.
set -u
MEMINFO="${RAPTOR_MEMINFO_FILE:-/proc/meminfo}"
PCI_ROOT="${RAPTOR_PCI_ROOT:-/sys/bus/pci/devices}"
DRM_ROOT="${RAPTOR_DRM_ROOT:-/sys/class/drm}"
OUT="${RAPTOR_TIER_OUT:-}"

total_kb="$(awk '/^MemTotal:/ {print $2; exit}' "$MEMINFO" 2>/dev/null || true)"
[[ "$total_kb" =~ ^[0-9]+$ ]] || total_kb=0
ram_mb=$(( total_kb / 1024 ))
if (( ram_mb == 0 )); then
    ram_tier="medium"
    low_memory=1
elif (( ram_mb <= 4608 )); then
    ram_tier="low"
    low_memory=1
elif (( ram_mb <= 9216 )); then
    ram_tier="medium"
    low_memory=1
else
    ram_tier="high"
    low_memory=0
fi

has_discrete=0
has_igpu=0
if [[ -d "$PCI_ROOT" ]]; then
    for dev in "$PCI_ROOT"/*; do
        [[ -r "$dev/class" ]] || continue
        class="$(cat "$dev/class" 2>/dev/null || true)"
        case "$class" in
            0x0300*|0x0380*) ;;
            *) continue ;;
        esac
        vendor="$(cat "$dev/vendor" 2>/dev/null || true)"
        case "$vendor" in
            0x10de)
                vram=0
                for card in "$DRM_ROOT"/card*/device; do
                    [[ -d "$card" ]] || continue
                    card_vendor="$(cat "$card/vendor" 2>/dev/null || true)"
                    [[ "$card_vendor" == "0x10de" ]] || continue
                    v="$(cat "$card/mem_info_vram_total" 2>/dev/null || echo 0)"
                    if [[ "$v" =~ ^[0-9]+$ ]] && (( v > vram )); then
                        vram=$v
                    fi
                done
                if (( vram >= 2147483648 )); then
                    has_discrete=1
                else
                    # Old NVIDIA cards with 2 GiB or less, or no readable
                    # VRAM, get the low-GPU cutdown too.
                    has_igpu=1
                fi
                ;;
            0x8086)
                has_igpu=1
                ;;
            0x1002)
                vram=0
                for card in "$DRM_ROOT"/card*/device; do
                    [[ -d "$card" ]] || continue
                    card_vendor="$(cat "$card/vendor" 2>/dev/null || true)"
                    [[ "$card_vendor" == "0x1002" ]] || continue
                    v="$(cat "$card/mem_info_vram_total" 2>/dev/null || echo 0)"
                    if [[ "$v" =~ ^[0-9]+$ ]] && (( v > vram )); then
                        vram=$v
                    fi
                done
                if (( vram >= 2147483648 )); then
                    has_discrete=1
                else
                    has_igpu=1
                fi
                ;;
            *)
                has_igpu=1
                ;;
        esac
    done
fi

if (( has_discrete && has_igpu )); then
    gpu_kind="hybrid"
    gpu_tier="high"
elif (( has_discrete )); then
    gpu_kind="discrete"
    gpu_tier="high"
elif (( has_igpu )); then
    gpu_kind="igpu"
    gpu_tier="low"
else
    gpu_kind="unknown"
    gpu_tier="low"
fi

result="$(printf 'ram_mb=%s\nram_tier=%s\ngpu_kind=%s\ngpu_tier=%s\nlow_memory=%s\n' \
    "$ram_mb" "$ram_tier" "$gpu_kind" "$gpu_tier" "$low_memory")"

if [[ -n "$OUT" ]]; then
    tmp="${OUT}.tmp.$$"
    if printf '%s\n' "$result" > "$tmp" 2>/dev/null; then
        mv -f "$tmp" "$OUT" 2>/dev/null || rm -f "$tmp"
    fi
fi
printf '%s\n' "$result"
EOF
chmod 0755 /usr/lib/raptor/resource-tier

cat > /usr/lib/raptor/raptor-resource-detect <<'EOF'
#!/bin/bash
# Boot-time tier detection. Writes /run/raptor/resource-tier and export files.
set -u
umask 022
mkdir -p /run/raptor
if /usr/lib/raptor/resource-tier > /run/raptor/resource-tier.tmp 2>/dev/null; then
    mv -f /run/raptor/resource-tier.tmp /run/raptor/resource-tier
    chmod 0644 /run/raptor/resource-tier
fi
[ -r /run/raptor/resource-tier ] || exit 0

mkdir -p /etc/environment.d
env_file=/etc/environment.d/90-raptor-resource-tier.conf
tmp_env="${env_file}.tmp.$$"
{
    echo "# Raptor OS: detected RAM and GPU tier (regenerated at each boot)."
    while IFS='=' read -r key value; do
        case "$key" in
            ram_tier) printf 'RAPTOR_RAM_TIER=%s\n' "$value" ;;
            gpu_kind) printf 'RAPTOR_GPU_KIND=%s\n' "$value" ;;
            gpu_tier) printf 'RAPTOR_GPU_TIER=%s\n' "$value" ;;
            low_memory) printf 'RAPTOR_LOW_MEMORY=%s\n' "$value" ;;
        esac
    done < /run/raptor/resource-tier
} > "$tmp_env" && mv -f "$tmp_env" "$env_file" && chmod 0644 "$env_file"

# Existing home folders: sessions not started through the systemd user manager
# still read this export file from their desktop environment.
for home in /home/* /root; do
    [ -d "$home" ] || continue
    [ -d "$home/.config" ] || [ "$home" = /root ] || continue
    mkdir -p "$home/.config/environment.d" 2>/dev/null || continue
    if cp -f "$env_file" "$home/.config/environment.d/90-raptor-resource-tier.conf" 2>/dev/null; then
        owner="$(stat -c '%u:%g' "$home" 2>/dev/null || true)"
        [ -n "$owner" ] && chown "$owner" "$home/.config/environment.d/90-raptor-resource-tier.conf" 2>/dev/null || true
    fi
done
exit 0
EOF
chmod 0755 /usr/lib/raptor/raptor-resource-detect

cat > /usr/lib/systemd/system/raptor-resource-detect.service <<'EOF'
[Unit]
Description=Raptor OS resource tier detection (RAM and GPU)
Documentation=https://github.com/Cerberus9-dev/Raptor-OS-Home-Edition
After=local-fs.target systemd-sysctl.service
Before=display-manager.service

[Service]
Type=oneshot
ExecStart=/usr/lib/raptor/raptor-resource-detect
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 /usr/lib/systemd/system/raptor-resource-detect.service

# ── Per-login tuner ───────────────────────────────────────────────────────────
cat > /usr/lib/raptor/resource-tune <<'EOF'
#!/bin/bash
# Per-user, tier-aware tuning. Runs once per graphical login and is safe to run
# by hand. Only writes defaults the user has not replaced (except the marked
# Raptor blocks, which it owns).
set -u

TIER_FILE="${RAPTOR_TIER_FILE:-/run/raptor/resource-tier}"
ram_tier="medium"
gpu_tier="low"
gpu_kind="unknown"
ram_mb=0

load_tier() {
    local src="$TIER_FILE" tmp=""
    if [ ! -r "$src" ]; then
        tmp="$(mktemp 2>/dev/null || true)"
        if [ -n "$tmp" ] && /usr/lib/raptor/resource-tier > "$tmp" 2>/dev/null; then
            src="$tmp"
        else
            [ -n "$tmp" ] && rm -f "$tmp"
            return 0
        fi
    fi
    while IFS='=' read -r key value; do
        case "$key" in
            ram_tier) ram_tier="$value" ;;
            gpu_tier) gpu_tier="$value" ;;
            gpu_kind) gpu_kind="$value" ;;
            ram_mb) ram_mb="$value" ;;
        esac
    done < "$src"
    [ -n "$tmp" ] && rm -f "$tmp"
    return 0
}
load_tier

# Resource mode config shared with Cortex and resource-game-trim.
RESOURCE_CONFIG="${RAPTOR_RESOURCE_CONFIG:-$HOME/.config/raptor-resource-mode.json}"
default_close="true"
[ "$ram_tier" = "high" ] && default_close="false"
if command -v python3 >/dev/null 2>&1; then
    mkdir -p "${RESOURCE_CONFIG%/*}" 2>/dev/null || true
    python3 - "$RESOURCE_CONFIG" "$default_close" <<'PY' >/dev/null 2>&1 || true
import json, os, sys
path = sys.argv[1]
default_close = sys.argv[2] == "true"
defaults = {"memory_guard_enabled": True, "close_heavy_apps_on_game": default_close}
data = {}
try:
    with open(path, encoding="utf-8") as handle:
        loaded = json.load(handle)
    if isinstance(loaded, dict):
        data = loaded
except Exception:
    data = {}
changed = False
for key, value in defaults.items():
    if key not in data:
        data[key] = value
        changed = True
if changed or not os.path.exists(path):
    tmp = path + ".tmp"
    try:
        with open(tmp, "w", encoding="utf-8") as handle:
            json.dump(data, handle, indent=2, sort_keys=True)
            handle.write("\n")
        os.replace(tmp, path)
    except OSError:
        pass
PY
fi

# Renderer process ceiling per tier. High tier leaves existing flags alone.
case "$ram_tier" in
    low) renderer_limit=2 ;;
    medium) renderer_limit=4 ;;
    *) renderer_limit=0 ;;
esac

apply_flag_file() {
    local file="$1" limit="$2"
    [ -d "${file%/*}" ] || return 0
    # Only tune an existing app config. Creating flag files for apps that are
    # not installed or never ran just litters ~/.config and does nothing.
    [ -f "$file" ] || return 0
    awk 'BEGIN{skip=0} /^# BEGIN Raptor resource tier/{skip=1; next} /^# END Raptor resource tier/{skip=0; next} !skip{print}' \
        "$file" > "$file.raptor-tmp" && mv "$file.raptor-tmp" "$file"
    if [ "$limit" -gt 0 ] 2>/dev/null; then
        awk '!/^--renderer-process-limit=/ && !/^--process-per-site$/' "$file" > "$file.raptor-tmp" \
            && mv "$file.raptor-tmp" "$file"
        if [ -s "$file" ] && [ "$(tail -c 1 "$file" | wc -l)" -eq 0 ]; then
            printf '\n' >> "$file"
        fi
        {
            printf '%s\n' '# BEGIN Raptor resource tier'
            printf '%s\n' "--renderer-process-limit=$limit"
            if [ "$ram_tier" = "low" ]; then
                printf '%s\n' '--process-per-site'
            fi
            printf '%s\n' '# END Raptor resource tier'
        } >> "$file"
    fi
}

apply_flag_file "$HOME/.var/app/com.discordapp.Discord/config/discord-flags.conf" "$renderer_limit"
apply_flag_file "$HOME/.var/app/dev.vencord.Vesktop/config/vesktop/flags.txt" "$renderer_limit"
apply_flag_file "$HOME/.var/app/org.equicord.equibop/config/equibop-flags.conf" "$renderer_limit"
apply_flag_file "$HOME/.var/app/io.github.milkshiift.GoofCord/config/GoofCord/flags.txt" "$renderer_limit"
# Chromium-family browser choices (Brave, Chromium, Chrome, Edge) read their
# own flags file when present; apply the same renderer ceiling there.
for browser_flags in \
    "$HOME/.config/brave-flags.conf" \
    "$HOME/.var/app/com.brave.Browser/config/brave-flags.conf" \
    "$HOME/.config/chromium-flags.conf" \
    "$HOME/.var/app/org.chromium.Chromium/config/chromium-flags.conf" \
    "$HOME/.config/chrome-flags.conf" \
    "$HOME/.var/app/com.google.Chrome/config/chrome-flags.conf" \
    "$HOME/.config/microsoft-edge-flags.conf" \
    "$HOME/.config/microsoft-edge-stable-flags.conf" \
    "$HOME/.var/app/com.microsoft.Edge/config/microsoft-edge-flags.conf"; do
    apply_flag_file "$browser_flags" "$renderer_limit"
done

# Firefox-family browsers: one managed pref block per existing profile.
apply_firefox_prefs() {
    local file="$1"
    [ -d "${file%/*}" ] || return 0
    # user.js is created on demand: a profile has prefs.js from its first run
    # but usually no user.js yet.
    if [ -f "$file" ]; then
        awk 'BEGIN{skip=0} /^\/\/ BEGIN Raptor resource tier/{skip=1; next} /^\/\/ END Raptor resource tier/{skip=0; next} !skip{print}' \
            "$file" > "$file.raptor-tmp" && mv "$file.raptor-tmp" "$file"
    fi
    [ "$ram_tier" = "high" ] && return 0
    if [ -s "$file" ] && [ "$(tail -c 1 "$file" | wc -l)" -eq 0 ]; then
        printf '\n' >> "$file"
    fi
    {
        printf '%s\n' '// BEGIN Raptor resource tier'
        if [ "$ram_tier" = "low" ]; then
            printf '%s\n' 'user_pref("browser.cache.memory.capacity", 16384);' \
                'user_pref("dom.ipc.processCount", 1);' \
                'user_pref("dom.ipc.processCount.webIsolated", 1);' \
                'user_pref("browser.sessionhistory.max_total_viewers", 1);' \
                'user_pref("browser.tabs.unloadOnLowMemory", true);' \
                'user_pref("media.memory_cache_max_size", 8192);'
        else
            printf '%s\n' 'user_pref("browser.cache.memory.capacity", 32768);' \
                'user_pref("dom.ipc.processCount", 2);' \
                'user_pref("dom.ipc.processCount.webIsolated", 1);' \
                'user_pref("browser.sessionhistory.max_total_viewers", 2);' \
                'user_pref("browser.tabs.unloadOnLowMemory", true);' \
                'user_pref("media.memory_cache_max_size", 16384);'
        fi
        printf '%s\n' '// END Raptor resource tier'
    } >> "$file"
}

FF_ROOTS=(
    "$HOME/.mozilla/firefox"
    "$HOME/.var/app/org.mozilla.firefox/.mozilla/firefox"
    "$HOME/.zen"
    "$HOME/.var/app/app.zen_browser.zen/.zen"
    "$HOME/.floorp"
    "$HOME/.var/app/one.ablaze.floorp/.floorp"
    "$HOME/.waterfox"
    "$HOME/.var/app/net.waterfox.waterfox/.waterfox"
    "$HOME/.librewolf"
    "$HOME/.var/app/io.gitlab.librewolf-community/.librewolf"
)
for root_dir in "${FF_ROOTS[@]}"; do
    [ -d "$root_dir" ] || continue
    while IFS= read -r -d '' prefs_file; do
        apply_firefox_prefs "${prefs_file%/*}/user.js"
    done < <(find "$root_dir" -mindepth 2 -maxdepth 2 -name prefs.js -print0 2>/dev/null)
done

# Xfce: turn the compositor off on integrated/old GPUs once per tier. The Xfce
# image is the low-memory option, so also hide Tumbler thumbnails at login when
# RAM is low. Never touches Plasma sessions.
if command -v xfconf-query >/dev/null 2>&1 \
    && { pgrep -x xfce4-session >/dev/null 2>&1 || pgrep -x xfwm4 >/dev/null 2>&1; }; then
    xfce_marker="${XDG_STATE_HOME:-$HOME/.local/state}/raptor/xfce-resource-tune"
    xfce_sig="${ram_tier}:${gpu_tier}"
    if [ "$(cat "$xfce_marker" 2>/dev/null || true)" != "$xfce_sig" ]; then
        if [ "$gpu_tier" = "low" ]; then
            xfconf-query -c xfwm4 -p /general/use_compositing -n -t bool -s false 2>/dev/null || true
        fi
        mkdir -p "${xfce_marker%/*}" 2>/dev/null || true
        printf '%s\n' "$xfce_sig" > "$xfce_marker" 2>/dev/null || true
    fi
fi

tumbler_override="$HOME/.config/autostart/tumbler.desktop"
if [ "$ram_tier" = "low" ]; then
    if [ ! -f "$tumbler_override" ] || grep -q '^X-Raptor-Managed=true' "$tumbler_override" 2>/dev/null; then
        mkdir -p "${tumbler_override%/*}" 2>/dev/null || true
        cat > "$tumbler_override" <<'DESK'
[Desktop Entry]
Type=Application
Name=Tumbler
Exec=/usr/libexec/tumblerd
Hidden=true
NoDisplay=true
X-Raptor-Managed=true
DESK
    fi
fi

# Steam launcher: on integrated/old GPUs, route native and Flatpak Steam
# desktop entries through the wrapper that adds -cef-disable-gpu. A per-user
# override also covers a Steam Flatpak installed after the image was built.
STEAM_WRAPPER="${RAPTOR_STEAM_WRAPPER:-/usr/lib/raptor/raptor-steam-launch}"
if [ "$gpu_tier" = "low" ] && [ -x "$STEAM_WRAPPER" ]; then
    steam_src=""
    for candidate in \
        "$HOME/.local/share/flatpak/exports/share/applications/com.valvesoftware.Steam.desktop" \
        "/var/lib/flatpak/exports/share/applications/com.valvesoftware.Steam.desktop" \
        "$HOME/.local/share/applications/steam.desktop" \
        "/usr/share/applications/steam.desktop"; do
        if [ -r "$candidate" ]; then
            steam_src="$candidate"
            break
        fi
    done
    if [ -n "$steam_src" ]; then
        case "$steam_src" in
            *com.valvesoftware.Steam.desktop)
                steam_out="$HOME/.local/share/applications/com.valvesoftware.Steam.desktop" ;;
            *)
                steam_out="$HOME/.local/share/applications/steam.desktop" ;;
        esac
        mkdir -p "${steam_out%/*}" 2>/dev/null || true
        if awk -v wrapper="$STEAM_WRAPPER" '
            /^Exec=/ {
                line = $0
                sub(/^Exec=/, "", line)
                split(line, parts, /[ \t]+/)
                if (parts[1] !~ /^(env|sh|bash|.*raptor-steam-launch)$/) {
                    print "Exec=" wrapper " " line
                    next
                }
            }
            { print }
        ' "$steam_src" > "$steam_out.raptor-tmp" 2>/dev/null; then
            if grep -q '^Exec=.*raptor-steam-launch ' "$steam_out.raptor-tmp" 2>/dev/null; then
                mv -f "$steam_out.raptor-tmp" "$steam_out" 2>/dev/null || rm -f "$steam_out.raptor-tmp"
            else
                rm -f "$steam_out.raptor-tmp"
            fi
        else
            rm -f "$steam_out.raptor-tmp"
        fi
    fi
fi

exit 0
EOF
chmod 0755 /usr/lib/raptor/resource-tune

cat > /usr/lib/systemd/user/raptor-resource-tune.service <<'EOF'
[Unit]
Description=Raptor OS resource-aware browser, chat and desktop defaults
Documentation=https://github.com/Cerberus9-dev/Raptor-OS-Home-Edition
After=graphical-session.target
PartOf=graphical-session.target

[Service]
Type=oneshot
ExecStart=/usr/lib/raptor/resource-tune
RemainAfterExit=yes

[Install]
WantedBy=graphical-session.target
EOF
chmod 0644 /usr/lib/systemd/user/raptor-resource-tune.service

# ── Pressure-aware memory guard ───────────────────────────────────────────────
cat > /usr/lib/raptor/resource-guard <<'EOF'
#!/usr/bin/env python3
"""Reclaim memory from this user's heavy apps only under real RAM pressure.

Eligible cgroups are Firefox-family browsers, Chromium-family browsers, chat
clients, Spotify and Steam. The guard never touches the desktop, the game, or
system services. It writes only memory.reclaim when MemAvailable is low.
"""
import json
import os
import re
import subprocess
import sys
import time

TIER_FILE = os.environ.get("RAPTOR_TIER_FILE", "/run/raptor/resource-tier")
CONFIG = os.environ.get(
    "RAPTOR_RESOURCE_CONFIG",
    os.path.expanduser("~/.config/raptor-resource-mode.json"),
)
MEMINFO = os.environ.get("RAPTOR_MEMINFO_FILE", "/proc/meminfo")
DRY_RUN = os.environ.get("RAPTOR_GUARD_DRY_RUN", "") == "1"

FLATPAK_APPS = (
    "org.mozilla.firefox",
    "app.zen_browser.zen",
    "one.ablaze.floorp",
    "net.waterfox.waterfox",
    "io.gitlab.librewolf-community",
    "com.brave.Browser",
    "org.chromium.Chromium",
    "com.google.Chrome",
    "com.microsoft.Edge",
    "com.discordapp.Discord",
    "dev.vencord.Vesktop",
    "org.equicord.equibop",
    "io.github.milkshiift.GoofCord",
    "org.telegram.desktop",
    "org.signal.Signal",
    "com.slack.Slack",
    "im.riot.Riot",
    "org.element.Element",
    "com.spotify.Client",
    "com.valvesoftware.Steam",
)
NATIVE_APPS = (
    "firefox",
    "firefox-bin",
    "firefox-esr",
    "zen",
    "zen-bin",
    "floorp",
    "floorp-bin",
    "waterfox",
    "waterfox-bin",
    "librewolf",
    "librewolf-bin",
    "brave",
    "brave-browser",
    "chromium",
    "chromium-browser",
    "google-chrome",
    "chrome",
    "microsoft-edge",
    "msedge",
    "vivaldi-bin",
    "discord",
    "vesktop",
    "equibop",
    "goofcord",
    "telegram-desktop",
    "signal-desktop",
    "slack",
    "spotify",
    "steam",
)


def read_tier():
    tier = {"ram_tier": "medium", "gpu_tier": "low", "ram_mb": 0}
    data = ""
    try:
        with open(TIER_FILE, encoding="utf-8") as handle:
            data = handle.read()
    except OSError:
        try:
            proc = subprocess.run(
                ["/usr/lib/raptor/resource-tier"],
                capture_output=True, text=True, timeout=10,
            )
            data = proc.stdout or ""
        except Exception:
            data = ""
    for line in data.splitlines():
        key, sep, value = line.partition("=")
        if not sep:
            continue
        key = key.strip()
        if key == "ram_tier" and value.strip() in ("low", "medium", "high"):
            tier["ram_tier"] = value.strip()
        elif key == "gpu_tier" and value.strip() in ("low", "high"):
            tier["gpu_tier"] = value.strip()
        elif key == "ram_mb":
            try:
                tier["ram_mb"] = int(value.strip())
            except ValueError:
                pass
    return tier


def config_enabled(tier):
    enabled = True
    try:
        with open(CONFIG, encoding="utf-8") as handle:
            data = json.load(handle)
        if isinstance(data, dict) and "memory_guard_enabled" in data:
            enabled = bool(data["memory_guard_enabled"])
    except Exception:
        pass
    return enabled


def read_meminfo():
    values = {}
    try:
        with open(MEMINFO, encoding="utf-8") as handle:
            for line in handle:
                key, sep, rest = line.partition(":")
                if not sep:
                    continue
                parts = rest.split()
                if parts:
                    try:
                        values[key.strip()] = int(parts[0]) * 1024
                    except ValueError:
                        pass
    except OSError:
        return 0, 0
    total = values.get("MemTotal", 0)
    available = values.get("MemAvailable")
    if available is None:
        available = (
            values.get("MemFree", 0)
            + values.get("Buffers", 0)
            + values.get("Cached", 0)
        )
    return total, available


def pressure_threshold(total, tier):
    ram_tier = tier["ram_tier"]
    if ram_tier == "low":
        return max(int(total * 0.12), 384 * 1024 * 1024)
    if ram_tier == "medium":
        return max(int(total * 0.10), 640 * 1024 * 1024)
    return max(int(total * 0.06), 1024 * 1024 * 1024)


def cgroup_base():
    override = os.environ.get("RAPTOR_CGROUP_ROOT", "")
    if override:
        return override
    uid = os.getuid()
    return f"/sys/fs/cgroup/user.slice/user-{uid}.slice"


def scope_allowed(name):
    base = name[:-6] if name.endswith(".scope") else name
    if base.startswith("app-flatpak-"):
        return any(f"-{app_id}-" in base or base.endswith(f"-{app_id}") for app_id in FLATPAK_APPS)
    if base.startswith("app-"):
        rest = base[4:]
        for app_name in sorted(NATIVE_APPS, key=len, reverse=True):
            if re.fullmatch(re.escape(app_name) + r"-\d+(?:.*)?", rest):
                return True
    return False


def find_scopes(base):
    scopes = []
    if not os.path.isdir(base):
        return scopes
    for root, dirs, _files in os.walk(base, followlinks=False):
        depth = root[len(base):].count(os.sep)
        if depth >= 6:
            dirs[:] = []
            continue
        for name in list(dirs):
            if name.endswith(".scope") and scope_allowed(name):
                scopes.append(os.path.join(root, name))
    return sorted(scopes)


def state_path():
    runtime = os.environ.get("XDG_RUNTIME_DIR", "/tmp")
    return os.path.join(runtime, "raptor-resource-guard.state")


def write_state(payload):
    path = state_path()
    tmp = path + ".tmp"
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(tmp, "w", encoding="utf-8") as handle:
            json.dump(payload, handle, sort_keys=True)
            handle.write("\n")
        os.replace(tmp, path)
    except OSError:
        try:
            if os.path.exists(tmp):
                os.unlink(tmp)
        except OSError:
            pass


def main():
    tier = read_tier()
    if not config_enabled(tier):
        return 0
    total, available = read_meminfo()
    if total <= 0:
        return 0
    threshold = pressure_threshold(total, tier)
    low_pressure = available < threshold
    payload = {
        "time": int(time.time()),
        "ram_tier": tier["ram_tier"],
        "gpu_tier": tier["gpu_tier"],
        "available_mb": available // (1024 * 1024),
        "threshold_mb": threshold // (1024 * 1024),
        "pressure": low_pressure,
        "scopes": [],
        "reclaim_bytes": 0,
    }
    if not low_pressure:
        write_state(payload)
        return 0
    scopes = find_scopes(cgroup_base())
    eligible = []
    for scope in scopes:
        try:
            current = int(open(os.path.join(scope, "memory.current"), encoding="utf-8").read().strip())
        except Exception:
            current = 64 * 1024 * 1024
        if current < 24 * 1024 * 1024:
            continue
        eligible.append((scope, os.path.basename(scope), current))
    if not eligible:
        write_state(payload)
        return 0
    budget = min(int(total * 0.04), 256 * 1024 * 1024)
    share = max(budget // len(eligible), 4 * 1024 * 1024)
    for scope, name, current in eligible:
        want = min(share, max(current // 4, 4 * 1024 * 1024))
        entry = {"scope": name, "target_bytes": want, "reclaimed": False}
        if DRY_RUN:
            payload["scopes"].append(entry)
            payload["reclaim_bytes"] += want
            continue
        try:
            with open(os.path.join(scope, "memory.reclaim"), "w", encoding="utf-8") as handle:
                handle.write(str(want))
            entry["reclaimed"] = True
            payload["reclaim_bytes"] += want
        except OSError as exc:
            entry["error"] = str(exc)
        payload["scopes"].append(entry)
    write_state(payload)
    if DRY_RUN:
        print(json.dumps(payload, sort_keys=True))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:  # never fail the timer unit noisily
        print(f"raptor-resource-guard: {exc}", file=sys.stderr)
        sys.exit(0)
EOF
chmod 0755 /usr/lib/raptor/resource-guard

cat > /usr/lib/systemd/user/raptor-resource-guard.service <<'EOF'
[Unit]
Description=Raptor OS pressure-aware memory reclaim for browsers, chat apps and Steam
Documentation=https://github.com/Cerberus9-dev/Raptor-OS-Home-Edition

[Service]
Type=oneshot
ExecStart=/usr/lib/raptor/resource-guard
EOF
chmod 0644 /usr/lib/systemd/user/raptor-resource-guard.service

cat > /usr/lib/systemd/user/raptor-resource-guard.timer <<'EOF'
[Unit]
Description=Raptor OS pressure-aware memory guard timer

[Timer]
OnStartupSec=45
OnUnitActiveSec=60
AccuracySec=10s

[Install]
WantedBy=timers.target
EOF
chmod 0644 /usr/lib/systemd/user/raptor-resource-guard.timer

# ── Game-mode trim: close browsers and chat clients on low/medium RAM ─────────
cat > /usr/lib/raptor/resource-game-trim <<'EOF'
#!/bin/bash
# Called from the GameMode hooks. On 4/8 GB systems, closes browsers, chat
# clients and music/email apps when a game starts so the game gets the RAM.
set -u
ACTION="${1:-start}"
STATE="${XDG_RUNTIME_DIR:-/tmp}/raptor-game-trim.state"
if [ "$ACTION" = "stop" ]; then
    rm -f "$STATE"
    exit 0
fi
[ "$ACTION" = "start" ] || exit 0
[ -f "$STATE" ] && exit 0

TIER_FILE="${RAPTOR_TIER_FILE:-/run/raptor/resource-tier}"
ram_tier="medium"
if [ -r "$TIER_FILE" ]; then
    value="$(awk -F= '$1=="ram_tier"{print $2; exit}' "$TIER_FILE" 2>/dev/null || true)"
    [ -n "$value" ] && ram_tier="$value"
fi
default_close="true"
[ "$ram_tier" = "high" ] && default_close="false"

CONFIG="${RAPTOR_RESOURCE_CONFIG:-$HOME/.config/raptor-resource-mode.json}"
close_heavy="$default_close"
if command -v python3 >/dev/null 2>&1 && [ -r "$CONFIG" ]; then
    value="$(python3 - "$CONFIG" "$default_close" <<'PY' 2>/dev/null || true
import json, sys
path, default_close = sys.argv[1], sys.argv[2] == "true"
enabled = default_close
try:
    with open(path, encoding="utf-8") as handle:
        data = json.load(handle)
    if isinstance(data, dict) and "close_heavy_apps_on_game" in data:
        enabled = bool(data["close_heavy_apps_on_game"])
except Exception:
    pass
print("true" if enabled else "false")
PY
)"
    [ -n "$value" ] && close_heavy="$value"
fi
[ "$close_heavy" = "true" ] || exit 0

my_uid="$(id -u)"
declare -a CLOSED_NAMES=()
closed_count=0
while read -r pid uid comm; do
    [ -n "${pid:-}" ] || continue
    [ "$uid" = "$my_uid" ] || continue
    [ "$pid" = "$$" ] && continue
    [ "$pid" = "$PPID" ] && continue
    lower="${comm,,}"
    case "$lower" in
        firefox|firefox-bin|firefox-esr|zen|zen-bin|floorp|floorp-bin|waterfox|waterfox-bin|librewolf|librewolf-bin|\
        brave|brave-browser|chrome|google-chrome|chromium|chromium-browse|msedge|microsoft-edge|vivaldi|vivaldi-bin|opera|\
        discord|vesktop|equibop|goofcord|telegram-deskto|telegram|signal-desktop|slack|element|spotify|thunderbird)
            if kill -TERM "$pid" 2>/dev/null; then
                closed_count=$((closed_count + 1))
                CLOSED_NAMES+=("$comm")
            fi
            ;;
    esac
done < <(ps -eo pid=,uid=,comm= 2>/dev/null)

if [ "$closed_count" -gt 0 ]; then
    printf 'closed=%s\n' "$closed_count" > "$STATE" 2>/dev/null || true
    printf '%s\n' "${CLOSED_NAMES[@]}" >> "$STATE" 2>/dev/null || true
    summary="$(printf '%s\n' "${CLOSED_NAMES[@]}" | sort -u | paste -sd ', ' -)"
    if command -v notify-send >/dev/null 2>&1; then
        notify-send --app-name="Raptor OS" --icon=applications-games "Raptor Game Mode" \
            "Closed $closed_count background app(s) to free RAM for the game: $summary" 2>/dev/null || true
    fi
    echo "Raptor Game Mode: closed $closed_count background app(s): $summary"
fi
exit 0
EOF
chmod 0755 /usr/lib/raptor/resource-game-trim

# ── Steam wrapper: disable CEF GPU acceleration on iGPU / old GPUs ────────────
cat > /usr/lib/raptor/raptor-steam-launch <<'EOF'
#!/bin/bash
# Usage: raptor-steam-launch REAL_STEAM_COMMAND [ARGS...]
# On integrated/old GPUs adds Steam's documented -cef-disable-gpu switch so the
# Steam web helper does not consume GPU time and VRAM needed by games.
set -u
[ "$#" -ge 1 ] || exit 2
real="$1"
shift
extra=()
gpu_tier=""
TIER_FILE="${RAPTOR_TIER_FILE:-/run/raptor/resource-tier}"
if [ -r "$TIER_FILE" ]; then
    gpu_tier="$(awk -F= '$1=="gpu_tier"{print $2; exit}' "$TIER_FILE" 2>/dev/null || true)"
fi
if [ -z "$gpu_tier" ] && [ -r /etc/environment.d/90-raptor-resource-tier.conf ]; then
    gpu_tier="$(awk -F= '$1=="RAPTOR_GPU_TIER"{print $2; exit}' /etc/environment.d/90-raptor-resource-tier.conf 2>/dev/null || true)"
fi
if [ "$gpu_tier" = "low" ]; then
    has_flag=0
    for arg in "$@"; do
        [ "$arg" = "-cef-disable-gpu" ] && has_flag=1
    done
    if [ "$has_flag" = 0 ]; then
        # Flatpak launchers like `/usr/bin/flatpak run com.valvesoftware.Steam`
        # need Steam flags after the app command. Putting the flag before
        # `run` makes flatpak treat it as an unknown flatpak option.
        if [ "${real##*/}" = "flatpak" ]; then
            exec "$real" "$@" -cef-disable-gpu
        fi
        extra+=(-cef-disable-gpu)
    fi
fi
exec "$real" "${extra[@]}" "$@"
EOF
chmod 0755 /usr/lib/raptor/raptor-steam-launch

STEAM_DESKTOP=""
for candidate in /usr/share/applications/steam.desktop /var/lib/flatpak/exports/share/applications/com.valvesoftware.Steam.desktop; do
    if [ -r "$candidate" ]; then
        STEAM_DESKTOP="$candidate"
        break
    fi
done
if [ -n "$STEAM_DESKTOP" ]; then
    steam_out=/usr/local/share/applications/steam.desktop
    awk -v wrapper=/usr/lib/raptor/raptor-steam-launch '
        /^Exec=/ {
            line = $0
            sub(/^Exec=/, "", line)
            split(line, parts, /[ \t]+/)
            if (parts[1] !~ /^(env|sh|bash|.*raptor-steam-launch)$/) {
                print "Exec=" wrapper " " line
                next
            }
        }
        { print }
    ' "$STEAM_DESKTOP" > "$steam_out"
    if grep -q '^Exec=/usr/lib/raptor/raptor-steam-launch ' "$steam_out"; then
        chmod 0644 "$steam_out"
    else
        rm -f "$steam_out"
    fi
fi

# Enable the user units for every user at image build time.
systemctl --global enable raptor-resource-tune.service raptor-resource-guard.timer 2>/dev/null || true

# ── Self-check ────────────────────────────────────────────────────────────────
RAPTOR_EXPECTED_PAYLOAD="
/usr/lib/raptor/resource-tier
/usr/lib/raptor/raptor-resource-detect
/usr/lib/raptor/resource-tune
/usr/lib/raptor/resource-guard
/usr/lib/raptor/resource-game-trim
/usr/lib/raptor/raptor-steam-launch
/usr/lib/systemd/system/raptor-resource-detect.service
/usr/lib/systemd/user/raptor-resource-tune.service
/usr/lib/systemd/user/raptor-resource-guard.service
/usr/lib/systemd/user/raptor-resource-guard.timer
"
raptor_missing=""
for raptor_f in $RAPTOR_EXPECTED_PAYLOAD; do
    [ -s "$raptor_f" ] || raptor_missing="$raptor_missing $raptor_f"
done
if [ -n "$raptor_missing" ]; then
    echo "RAPTOR_RESOURCES_PAYLOAD_MISSING:$raptor_missing" >&2
    exit 1
fi
for raptor_shell in \
    /usr/lib/raptor/resource-tier \
    /usr/lib/raptor/raptor-resource-detect \
    /usr/lib/raptor/resource-tune \
    /usr/lib/raptor/resource-game-trim \
    /usr/lib/raptor/raptor-steam-launch; do
    if ! bash -n "$raptor_shell"; then
        echo "RAPTOR_RESOURCES_SHELL_SYNTAX_ERROR:$raptor_shell" >&2
        exit 1
    fi
done
if ! python3 - <<'PY'
import ast
with open("/usr/lib/raptor/resource-guard", encoding="utf-8") as source:
    ast.parse(source.read(), filename="/usr/lib/raptor/resource-guard")
PY
then
    echo "RAPTOR_RESOURCES_PYTHON_SYNTAX_ERROR:/usr/lib/raptor/resource-guard" >&2
    exit 1
fi
echo "RAPTOR_RESOURCES_READY: resource tiers, per-login tuning, memory guard and game-mode trim installed"
