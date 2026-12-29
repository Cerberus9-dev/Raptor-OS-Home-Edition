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
# Print key=value resource tier facts. All inputs can be overridden for diagnostics.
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

# Game launch-option hints scale heap caps to the detected RAM tier. The
# gaming module owns the generator; skip this until it is installed.
if [ -x /usr/lib/raptor/game-launch-options ]; then
    /usr/lib/raptor/game-launch-options >/dev/null || true
fi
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

# ── Media player memory bounds ────────────────────────────────────────────────
# mpv-based players read /etc/mpv/mpv.conf. Cap the demuxer cache so long or
# paused videos do not grow RAM without limit; user config and command-line
# options can still override these defaults.
install -d -m 0755 /etc/mpv
cat > /etc/mpv/mpv.conf <<'EOF'
cache=auto
demuxer-max-bytes=64MiB
demuxer-max-back-bytes=16MiB
EOF
chmod 0644 /etc/mpv/mpv.conf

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

# Renderer and cache ceilings per tier. High tier leaves flags alone.
case "$ram_tier" in
    low)
        renderer_limit=2
        disk_cache_bytes=134217728   # 128 MiB
        media_cache_bytes=33554432   # 32 MiB
        ;;
    medium)
        renderer_limit=4
        disk_cache_bytes=268435456   # 256 MiB
        media_cache_bytes=67108864   # 64 MiB
        ;;
    *)
        renderer_limit=0
        disk_cache_bytes=0
        media_cache_bytes=0
        ;;
esac
CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"

flatpak_app_installed() {
    local id="$1"
    # Directory checks are fast at login and avoid spawning flatpak per app.
    [ -d "/var/lib/flatpak/app/$id/current/active" ] && return 0
    [ -d "${XDG_DATA_HOME:-$HOME/.local/share}/flatpak/app/$id/current/active" ] && return 0
    [ -d "$HOME/.local/share/flatpak/app/$id/current/active" ] && return 0
    return 1
}

native_app_installed() {
    local name
    for name in "$@"; do
        command -v "$name" >/dev/null 2>&1 && return 0
    done
    return 1
}

# Usage: apply_flag_file FILE KIND CREATE
# KIND is "browser" or "chat". CREATE=1 when the app is installed, so an
# installed app with no flags file gets one; existing files are always updated.
apply_flag_file() {
    local file="$1" kind="${2:-browser}" installed="${3:-0}" chunk=""
    if [ "$renderer_limit" -gt 0 ] 2>/dev/null \
        || { [ "$kind" = "chat" ] && [ "$gpu_tier" = "low" ]; }; then
        chunk=1
    fi
    if [ ! -f "$file" ]; then
        [ "$installed" = "1" ] && [ -n "$chunk" ] || return 0
        mkdir -p "${file%/*}" 2>/dev/null || return 0
        : > "$file" 2>/dev/null || return 0
    fi
    [ -w "$file" ] || return 0
    awk 'BEGIN{skip=0} /^# BEGIN Raptor resource tier/{skip=1; next} /^# END Raptor resource tier/{skip=0; next} !skip{print}' \
        "$file" > "$file.raptor-tmp" && mv "$file.raptor-tmp" "$file" || {
        rm -f "$file.raptor-tmp"
        return 0
    }
    [ -n "$chunk" ] || return 0
    awk '!/^--renderer-process-limit=/ && !/^--process-per-site$/' "$file" > "$file.raptor-tmp" \
        && mv "$file.raptor-tmp" "$file" || {
        rm -f "$file.raptor-tmp"
        return 0
    }
    # Do not add a second value for a switch the user already set in their own
    # flags: Chromium keeps only one value per switch, so appending ours last
    # would silently override their choice.
    have_disk=0; have_media=0; have_features=0; have_js=0
    grep -q '^--disk-cache-size=' "$file" 2>/dev/null && have_disk=1
    grep -q '^--media-cache-size=' "$file" 2>/dev/null && have_media=1
    grep -q '^--disable-features=' "$file" 2>/dev/null && have_features=1
    grep -q '^--js-flags=' "$file" 2>/dev/null && have_js=1
    if [ -s "$file" ] && [ "$(tail -c 1 "$file" | wc -l)" -eq 0 ]; then
        printf '\n' >> "$file"
    fi
    {
        printf '%s\n' '# BEGIN Raptor resource tier'
        if [ "$renderer_limit" -gt 0 ] 2>/dev/null; then
            printf '%s\n' "--renderer-process-limit=$renderer_limit"
            if [ "$ram_tier" = "low" ]; then
                printf '%s\n' '--process-per-site'
            fi
            [ "$have_disk" = 0 ] && printf '%s\n' "--disk-cache-size=$disk_cache_bytes"
            [ "$have_media" = 0 ] && printf '%s\n' "--media-cache-size=$media_cache_bytes"
            [ "$have_features" = 0 ] && printf '%s\n' '--disable-features=BackForwardCache'
            if [ "$ram_tier" = "low" ] && [ "$have_js" = 0 ]; then
                printf '%s\n' '--js-flags=--max-old-space-size=1024'
            fi
        fi
        if [ "$kind" = "chat" ] && [ "$gpu_tier" = "low" ]; then
            # Chat/Electron clients on integrated or old GPUs: keep their UI
            # off the GPU so VRAM and GPU time stay free for video and games.
            printf '%s\n' '--disable-gpu'
        fi
        printf '%s\n' '# END Raptor resource tier'
    } >> "$file"
}

# Usage: apply_app_flag_file FILE KIND FLATPAK_ID [NATIVE_COMMAND...]
# Creates the flags file only when the matching Flatpak or native app exists.
apply_app_flag_file() {
    local file="$1" kind="$2" flatpak_id="$3" installed=0
    shift 3
    if [ -n "$flatpak_id" ] && flatpak_app_installed "$flatpak_id"; then
        installed=1
    elif [ "$#" -gt 0 ] && native_app_installed "$@"; then
        installed=1
    fi
    apply_flag_file "$file" "$kind" "$installed"
}

# Discord clients and chat apps. --disable-gpu is added on low-GPU systems.
apply_app_flag_file "$HOME/.var/app/com.discordapp.Discord/config/discord-flags.conf" chat com.discordapp.Discord
apply_app_flag_file "$HOME/.var/app/dev.vencord.Vesktop/config/vesktop-flags.conf" chat dev.vencord.Vesktop
apply_app_flag_file "$HOME/.var/app/dev.vencord.Vesktop/config/vesktop/flags.txt" chat dev.vencord.Vesktop
apply_app_flag_file "$CONFIG_HOME/vesktop-flags.conf" chat "" vesktop
apply_app_flag_file "$HOME/.var/app/org.equicord.equibop/config/equibop-flags.conf" chat org.equicord.equibop
apply_app_flag_file "$CONFIG_HOME/equibop-flags.conf" chat "" equibop
apply_app_flag_file "$HOME/.var/app/io.github.milkshiift.GoofCord/config/GoofCord/flags.txt" chat io.github.milkshiift.GoofCord

# Chromium-family browser choices read their own flags file; apply the renderer
# and disk/media cache ceilings there.
apply_app_flag_file "$CONFIG_HOME/brave-flags.conf" browser "" brave-browser brave
apply_app_flag_file "$HOME/.var/app/com.brave.Browser/config/brave-flags.conf" browser com.brave.Browser
apply_app_flag_file "$CONFIG_HOME/chromium-flags.conf" browser "" chromium chromium-browser
apply_app_flag_file "$HOME/.var/app/org.chromium.Chromium/config/chromium-flags.conf" browser org.chromium.Chromium
apply_app_flag_file "$CONFIG_HOME/chrome-flags.conf" browser "" google-chrome google-chrome-stable chrome
apply_app_flag_file "$HOME/.var/app/com.google.Chrome/config/chrome-flags.conf" browser com.google.Chrome
apply_app_flag_file "$CONFIG_HOME/microsoft-edge-flags.conf" browser "" microsoft-edge microsoft-edge-stable msedge
apply_app_flag_file "$CONFIG_HOME/microsoft-edge-stable-flags.conf" browser "" microsoft-edge-stable microsoft-edge msedge
apply_app_flag_file "$HOME/.var/app/com.microsoft.Edge/config/microsoft-edge-flags.conf" browser com.microsoft.Edge
apply_app_flag_file "$CONFIG_HOME/vivaldi-flags.conf" browser "" vivaldi-stable vivaldi vivaldi-bin
apply_app_flag_file "$HOME/.var/app/com.vivaldi.Vivaldi/config/vivaldi-flags.conf" browser com.vivaldi.Vivaldi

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
            printf '%s\n' \
                'user_pref("browser.cache.disk.capacity", 131072);' \
                'user_pref("browser.cache.disk.smart_size.enabled", false);' \
                'user_pref("browser.cache.memory.capacity", 16384);' \
                'user_pref("dom.ipc.processCount", 1);' \
                'user_pref("dom.ipc.processCount.webIsolated", 1);' \
                'user_pref("browser.sessionhistory.max_total_viewers", 1);' \
                'user_pref("browser.tabs.unloadOnLowMemory", true);' \
                'user_pref("media.memory_cache_max_size", 8192);' \
                'user_pref("media.cache_size", 16384);'
        else
            printf '%s\n' \
                'user_pref("browser.cache.disk.capacity", 262144);' \
                'user_pref("browser.cache.disk.smart_size.enabled", false);' \
                'user_pref("browser.cache.memory.capacity", 32768);' \
                'user_pref("dom.ipc.processCount", 2);' \
                'user_pref("dom.ipc.processCount.webIsolated", 1);' \
                'user_pref("browser.sessionhistory.max_total_viewers", 2);' \
                'user_pref("browser.tabs.unloadOnLowMemory", true);' \
                'user_pref("media.memory_cache_max_size", 16384);' \
                'user_pref("media.cache_size", 32768);'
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

Eligible apps are Firefox-family browsers, Chromium-family browsers, chat
clients, Spotify and Steam. They are found both from systemd .scope units and
from /proc, so native apps started by Xfce or another launcher outside their
own scope are seen too. When an eligible app shares a cgroup with the desktop
(for example a stock systemd-logind session scope), the guard first tries to
move only the eligible processes into a child cgroup it owns. When the kernel
or file permissions refuse that, it asks the socket-activated privileged
helper to split the session scope into a desktop group and an apps group. The
helper pages out the apps' existing memory too, because cgroup v2 keeps memory
charges in the old group when a process moves. It hands back the files the
guard needs, so later runs can move new apps, ask the helper to page them out,
and reclaim memory even without it. The guard never touches the desktop, the
game, or system services. It reclaims only when MemAvailable is low.

Steam starts each game in its own user-manager scope outside the login session
scope (for example app-steam-app<appid>-<pid>.scope or
app-steam-unknown-<pid>.scope under user@<uid>.service/app.slice or a game
slice). Under pressure, those game scopes are reported in protected_scopes in
the state file and are never moved, paged out or reclaimed, even when a
process in them has an eligible name. Steam client scopes outside the session scope are reclaimed
directly; the privileged helper still accepts only session scopes. Flatpak
Steam puts each game in a scope with the same name pattern as its client
scope (app-flatpak-com.valvesoftware.Steam-<suffix>.scope), so such a scope
is protected as a game unless it holds a Steam client process.
"""
import json
import os
import re
import socket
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
PROC_ROOT = os.environ.get("RAPTOR_PROC_ROOT", "/proc")
UID_OVERRIDE = os.environ.get("RAPTOR_UID", "")
GUARD_SUBGROUP = "raptor-guard"
GUARD_KEEP = "keep"
GUARD_APPS = "apps"
HELPER_SOCKET = os.environ.get(
    "RAPTOR_GUARD_HELPER_SOCKET", "/run/raptor/resource-guard-helper.sock"
)
HELPER_NAME = "raptor-resource-guard-helper"
SESSION_SCOPE_RE = re.compile(r"session-\d+\.scope")
# Steam game scopes: app-steam-app<appid>-<pid>.scope,
# app-steam-unknown-<pid>.scope and app-steam-<appid>-<random>.scope from
# third-party wrappers. Games are never eligible, inside or outside the login
# session scope.
STEAM_GAME_SCOPE_RE = re.compile(
    r"app-steam-(?:(?:app\d+|unknown)-\d+|\d+-\d+)\.scope"
)
# Steam client scopes: app-steam-<pid>.scope or app-steam-<32-hex-uuid>.scope.
STEAM_CLIENT_SCOPE_RE = re.compile(r"app-steam-(?:\d+|[0-9a-fA-F]{32})\.scope")
# Flatpak Steam game scopes use the same name pattern as its client scope.
FLATPAK_STEAM_SCOPE_RE = re.compile(
    r"app-flatpak-com\.valvesoftware\.Steam-.+\.scope"
)
# Helpers that live in the same app cgroup as a main process.
NATIVE_APP_HELPERS = ("steamwebhelper", "steamwebhelper.sh")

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
    "com.vivaldi.Vivaldi",
    "com.opera.Opera",
    "org.mozilla.Thunderbird",
    "org.libreoffice.LibreOffice",
    "org.gimp.GIMP",
    "org.kde.krita",
    "org.kde.kdenlive",
    "com.obsproject.Studio",
    "com.visualstudio.code",
    "com.vscodium.codium",
    "md.obsidian.Obsidian",
    "org.onlyoffice.desktopeditors",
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
    "vivaldi",
    "vivaldi-stable",
    "opera",
    "thunderbird",
    "thunderbird-bin",
    "libreoffice",
    "soffice.bin",
    "gimp",
    "gimp-3.0",
    "gimp-2.10",
    "krita",
    "kdenlive",
    "obs",
    "code",
    "codium",
    "obsidian",
    "onlyoffice-desktopeditors",
    "vlc",
    "mpv",
    "totem",
    "rhythmbox",
    "audacious",
    "clementine",
    "elisa",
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
                capture_output=True, text=True, timeout=10, check=False,
            )
            data = proc.stdout or ""
        except (OSError, subprocess.SubprocessError):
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
    except (OSError, ValueError):
        return enabled
    if isinstance(data, dict) and "memory_guard_enabled" in data:
        enabled = bool(data["memory_guard_enabled"])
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


def is_steam_game_scope(name):
    base = os.path.basename(os.path.normpath(str(name)))
    return bool(STEAM_GAME_SCOPE_RE.fullmatch(base))


def in_steam_game_scope(relative):
    return any(
        is_steam_game_scope(part)
        for part in str(relative).split("/")
        if part
    )


def is_flatpak_steam_scope(name):
    base = os.path.basename(os.path.normpath(str(name)))
    return bool(FLATPAK_STEAM_SCOPE_RE.fullmatch(base))


def scope_allowed(name):
    base = name.removesuffix(".scope")
    if is_steam_game_scope(name):
        return False
    if base.startswith("app-steam-"):
        return bool(STEAM_CLIENT_SCOPE_RE.fullmatch(name))
    if base.startswith("app-flatpak-"):
        return any(f"-{app_id}-" in base or base.endswith(f"-{app_id}") for app_id in FLATPAK_APPS)
    if base.startswith("app-"):
        rest = base[4:]
        for app_name in sorted(NATIVE_APPS, key=len, reverse=True):
            if app_name == "steam":
                continue
            if re.fullmatch(re.escape(app_name) + r"-\d+(?:.*)?", rest):
                return True
    return False


def scan_scopes(base):
    """Return (eligible scopes, protected Steam game scopes) under base."""
    scopes = []
    protected = []
    if not os.path.isdir(base):
        return scopes, protected
    for root, dirs, _files in os.walk(base, followlinks=False):
        depth = root[len(base):].count(os.sep)
        if depth >= 6:
            dirs[:] = []
            continue
        for name in list(dirs):
            if is_steam_game_scope(name):
                protected.append(os.path.join(root, name))
                dirs.remove(name)
            elif name.endswith(".scope") and scope_allowed(name):
                scopes.append(os.path.join(root, name))
    return sorted(scopes), sorted(protected)


def guard_uid():
    raw = UID_OVERRIDE.strip()
    if raw.isdigit():
        return int(raw)
    return os.getuid()


def cgroup_root():
    return os.environ.get("RAPTOR_CGROUP_ROOT", "") or "/sys/fs/cgroup"


def cgroup_dir(relative):
    parts = [part for part in relative.split("/") if part]
    if not parts or any(part in (".", "..") for part in parts):
        return None
    root_real = os.path.realpath(cgroup_root())
    path = os.path.join(root_real, *parts)
    return path


def cgroup_relative(path):
    root = os.path.realpath(cgroup_root())
    path = os.path.normpath(path)
    prefix = root.rstrip(os.sep) + os.sep
    if not path.startswith(prefix):
        return None
    return "/" + path[len(prefix):].replace(os.sep, "/")


def in_user_slice(relative, uid):
    prefix = f"/user.slice/user-{uid}.slice"
    return relative == prefix or relative.startswith(prefix + "/")


def guard_role(path):
    """Return "keep" or "apps" for the guard groups under a session scope."""
    norm = os.path.normpath(path)
    if os.path.basename(os.path.dirname(norm)) != GUARD_SUBGROUP:
        return None
    name = os.path.basename(norm)
    if name in (GUARD_KEEP, GUARD_APPS):
        return name
    return None


def is_guard_apps(path):
    return guard_role(path) == GUARD_APPS


def guard_apps_label(scope_cg):
    return f"{os.path.basename(os.path.normpath(scope_cg))}/{GUARD_SUBGROUP}/{GUARD_APPS}"


def guard_apps_name(path):
    scope_cg = os.path.dirname(os.path.dirname(os.path.normpath(path)))
    return guard_apps_label(scope_cg)


def enclosing_session_relative(path, uid):
    relative = cgroup_relative(path)
    if not relative:
        return None
    parts = relative.strip("/").split("/")
    if len(parts) < 3:
        return None
    if parts[0] != "user.slice" or parts[1] != f"user-{uid}.slice":
        return None
    if not SESSION_SCOPE_RE.fullmatch(parts[2]):
        return None
    return "/" + "/".join(parts[:3])


def read_memory_current(cg):
    try:
        with open(os.path.join(cg, "memory.current"), encoding="utf-8") as handle:
            return int(handle.read().strip())
    except (OSError, ValueError):
        return 64 * 1024 * 1024


def process_names(pid_dir):
    names = set()
    try:
        target = os.readlink(os.path.join(pid_dir, "exe")).removesuffix(" (deleted)")
        name = os.path.basename(target)
        if name:
            names.add(name)
    except OSError:
        pass
    try:
        with open(os.path.join(pid_dir, "comm"), encoding="utf-8", errors="replace") as handle:
            comm = handle.read().strip()
        if comm:
            names.add(comm)
    except OSError:
        pass
    try:
        with open(os.path.join(pid_dir, "cmdline"), "rb") as handle:
            argv0 = handle.read(4096).split(b"\0", 1)[0].decode("utf-8", "replace")
        name = os.path.basename(argv0)
        if name:
            names.add(name)
    except OSError:
        pass
    return names


def name_matches(raw, allowed):
    name = raw.casefold()
    if name in allowed:
        return True
    # The kernel truncates comm to 15 characters (for example
    # "telegram-deskt"); accept a truncated prefix of a known name.
    return len(name) == 15 and any(app.startswith(name) for app in allowed)


def process_allowed(pid_dir, names=None):
    allowed = {name.casefold() for name in NATIVE_APPS + NATIVE_APP_HELPERS}
    if names is None:
        names = process_names(pid_dir)
    return any(name_matches(raw, allowed) for raw in names)


def process_is_steam(pid_dir, names=None):
    allowed = {name.casefold() for name in ("steam",) + NATIVE_APP_HELPERS}
    if names is None:
        names = process_names(pid_dir)
    return any(name_matches(raw, allowed) for raw in names)


def process_uid(pid_dir):
    try:
        with open(os.path.join(pid_dir, "status"), encoding="utf-8", errors="replace") as handle:
            for line in handle:
                if line.startswith("Uid:"):
                    parts = line.split()
                    if len(parts) >= 2 and parts[1].isdigit():
                        return int(parts[1])
    except OSError:
        pass
    return None


def process_cgroup(pid_dir):
    try:
        with open(os.path.join(pid_dir, "cgroup"), encoding="utf-8", errors="replace") as handle:
            for line in handle:
                parts = line.rstrip("\n").split(":", 2)
                if len(parts) == 3 and parts[0] == "0" and parts[1] == "":
                    path = parts[2].strip()
                    if path.startswith("/"):
                        return path
    except OSError:
        pass
    return None


def discover_processes(uid):
    """Group this user's processes by cgroup and mark eligible app PIDs.

    Also return the cgroups that hold Steam client processes, so a Flatpak
    Steam game scope (same name pattern as the client scope) can be told
    apart from the Steam client scope.
    """
    all_pids = {}
    matched = {}
    steam = set()
    try:
        entries = os.listdir(PROC_ROOT)
    except OSError:
        return all_pids, matched, steam
    for entry in entries:
        if not entry.isdigit() or int(entry) <= 0:
            continue
        pid_dir = os.path.join(PROC_ROOT, entry)
        if process_uid(pid_dir) != uid:
            continue
        relative = process_cgroup(pid_dir)
        if not relative or not in_user_slice(relative, uid):
            continue
        if in_steam_game_scope(relative):
            continue
        cg = cgroup_dir(relative)
        if not cg or not os.path.isdir(cg) or os.path.islink(cg):
            continue
        cg = os.path.normpath(cg)
        all_pids.setdefault(cg, set()).add(int(entry))
        names = process_names(pid_dir)
        if process_allowed(pid_dir, names):
            matched.setdefault(cg, set()).add(int(entry))
            if process_is_steam(pid_dir, names):
                steam.add(cg)
    return all_pids, matched, steam


def move_pids(src_cg, dst_cg, pids):
    """Move PIDs into dst_cg and put them back in src_cg if a move fails."""
    if os.path.islink(src_cg) or os.path.islink(dst_cg):
        raise OSError("cgroup path is a symlink")
    moved = []
    try:
        for pid in sorted(pids):
            with open(os.path.join(dst_cg, "cgroup.procs"), "a", encoding="utf-8") as handle:
                handle.write(f"{pid}\n")
            moved.append(pid)
    except OSError:
        for pid in moved:
            try:
                with open(os.path.join(src_cg, "cgroup.procs"), "a", encoding="utf-8") as handle:
                    handle.write(f"{pid}\n")
            except OSError:
                pass
        raise
    return moved


def isolate_shared_cgroup(cg, pids):
    """Move eligible PIDs into a child cgroup so the parent stays untouched.

    cgroup v2 does not let a populated cgroup enable a controller in its
    subtree_control, so the PIDs move out first. If other processes still
    hold the parent, enabling fails and the moved PIDs go back.
    """
    child = os.path.join(cg, GUARD_SUBGROUP)
    moved = []
    try:
        if os.path.islink(cg) or os.path.islink(child):
            raise OSError("shared cgroup path is a symlink")
        os.makedirs(child, exist_ok=True)
        if not os.path.exists(os.path.join(child, "memory.reclaim")):
            moved = move_pids(cg, child, pids)
            try:
                with open(
                    os.path.join(cg, "cgroup.subtree_control"),
                    "w",
                    encoding="utf-8",
                ) as handle:
                    handle.write("+memory")
            except OSError:
                move_pids(child, cg, moved)
                raise
        if not os.path.exists(os.path.join(child, "memory.reclaim")):
            if moved:
                try:
                    with open(
                        os.path.join(cg, "cgroup.subtree_control"),
                        "w",
                        encoding="utf-8",
                    ) as handle:
                        handle.write("-memory")
                except OSError:
                    pass
                try:
                    move_pids(child, cg, moved)
                except OSError:
                    pass
            raise OSError("memory controller is not delegated to the shared cgroup")
        if not moved:
            moved = move_pids(cg, child, pids)
        return child, moved
    except OSError as exc:
        return None, exc


def call_guard_helper(request):
    """Ask the socket-activated root helper to split or page out session apps."""
    payload = (json.dumps(request, sort_keys=True) + "\n").encode("utf-8")
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(120)
    chunks = []
    try:
        sock.connect(HELPER_SOCKET)
        sock.sendall(payload)
        sock.shutdown(socket.SHUT_WR)
        size = 0
        while True:
            chunk = sock.recv(65536)
            if not chunk:
                break
            chunks.append(chunk)
            size += len(chunk)
            if b"\n" in chunk or size > 1024 * 1024:
                break
    except OSError as exc:
        return None, f"privileged helper unavailable: {exc}"
    finally:
        sock.close()
    data = b"".join(chunks).split(b"\n", 1)[0]
    if not data:
        return None, "privileged helper returned no response"
    try:
        response = json.loads(data.decode("utf-8", "replace"))
    except ValueError as exc:
        return None, f"privileged helper returned invalid JSON: {exc}"
    if not isinstance(response, dict):
        return None, "privileged helper returned an invalid response"
    return response, None


def helper_reclaim_entry(item, cg, response, fallback_want):
    """Build the guard state entry for a successful helper response."""
    raw_target = response.get("target_bytes")
    entry = {
        "scope": item.get("name") or os.path.basename(cg),
        "target_bytes": int(raw_target) if raw_target is not None else fallback_want,
        "reclaimed": bool(response.get("reclaimed")),
        "pids": item["pids"],
        "source": item["source"],
        "cgroup": cg,
        "helper": HELPER_NAME,
    }
    if item.get("isolated_from"):
        entry["isolated_from"] = item["isolated_from"]
    if response.get("advised_bytes") is not None:
        entry["advised_bytes"] = int(response["advised_bytes"])
    if response.get("freed_bytes") is not None:
        entry["freed_bytes"] = int(response["freed_bytes"])
    if response.get("error"):
        entry["error"] = str(response["error"])
    return entry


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
        "protected_scopes": [],
        "reclaim_bytes": 0,
    }
    if not low_pressure:
        write_state(payload)
        return 0
    uid = guard_uid()
    all_pids, matched_pids, steam_cgs = discover_processes(uid)
    eligible_scopes, game_scopes = scan_scopes(cgroup_base())
    protected = {os.path.normpath(path) for path in game_scopes}
    for scope in eligible_scopes:
        path = os.path.normpath(scope)
        if is_flatpak_steam_scope(path) and path not in steam_cgs:
            # A Flatpak Steam game scope has the same name pattern as the
            # Steam client scope and holds no Steam client process.
            protected.add(path)
    eligible_scopes = [
        scope for scope in eligible_scopes if os.path.normpath(scope) not in protected
    ]
    for cg in list(matched_pids):
        if os.path.normpath(cg) in protected:
            del matched_pids[cg]
    payload["protected_scopes"] = [
        {
            "scope": os.path.basename(path),
            "cgroup": path,
            "reason": "steam-game",
        }
        for path in sorted(protected)
    ]
    dedicated = {}
    for scope in eligible_scopes:
        path = os.path.normpath(scope)
        dedicated[path] = {
            "cg": path,
            "source": "cgroup",
            "pids": [],
        }
    # Apps started outside a named systemd scope (Xfce session, direct launch)
    # are found through /proc. Apps the privileged helper already split out
    # stay eligible as dedicated groups so later runs reclaim without root.
    for cg, pids in matched_pids.items():
        if scope_allowed(os.path.basename(cg)) or is_guard_apps(cg):
            item = dedicated.setdefault(
                cg,
                {
                    "cg": cg,
                    "source": "proc",
                    "pids": [],
                    "name": guard_apps_name(cg) if is_guard_apps(cg) else None,
                    "isolated_from": (
                        os.path.dirname(os.path.dirname(cg))
                        if is_guard_apps(cg)
                        else None
                    ),
                },
            )
            item["pids"] = sorted(set(item["pids"]) | pids)
    for cg, pids in all_pids.items():
        if is_guard_apps(cg):
            item = dedicated.setdefault(
                cg,
                {
                    "cg": cg,
                    "source": "proc",
                    "pids": [],
                    "name": guard_apps_name(cg),
                    "isolated_from": os.path.dirname(os.path.dirname(cg)),
                },
            )
            item["pids"] = sorted(set(item["pids"]) | pids)
    entries = []
    budget = min(int(total * 0.04), 256 * 1024 * 1024)
    shared = [
        cg
        for cg in sorted(matched_pids)
        if cg not in dedicated and os.path.basename(cg) and not is_guard_apps(cg)
    ]
    helper_share = max(
        budget // max(len(shared) + len(dedicated), 1), 4 * 1024 * 1024
    )
    for cg in sorted(matched_pids):
        if cg in dedicated or not os.path.basename(cg) or is_guard_apps(cg):
            continue
        pids = sorted(matched_pids[cg])
        name = os.path.basename(cg)
        if DRY_RUN:
            entries.append({
                "scope": name,
                "target_bytes": 0,
                "reclaimed": False,
                "pids": pids,
                "source": "proc",
                "cgroup": cg,
                "would_isolate": True,
            })
            continue
        direct_error = None
        child = None
        role = guard_role(cg)
        scope_rel = enclosing_session_relative(cg, uid)
        scope_cg = cgroup_dir(scope_rel) if scope_rel else None
        if role == GUARD_KEEP:
            apps_cg = os.path.join(os.path.dirname(cg), GUARD_APPS)
            # New apps inherit keep from the desktop. Use the root helper when
            # it is available so their already-charged pages are paged out too.
            if (
                scope_rel
                and scope_cg
                and os.path.isdir(apps_cg)
                and not os.path.islink(apps_cg)
            ):
                response, _helper_error = call_guard_helper({
                    "cgroup": scope_rel,
                    "pids": pids,
                    "target_bytes": helper_share,
                })
                if response and response.get("ok"):
                    item = dedicated.setdefault(
                        apps_cg,
                        {
                            "cg": apps_cg,
                            "name": guard_apps_label(scope_cg),
                            "source": "proc",
                            "pids": [],
                            "isolated_from": scope_cg,
                        },
                    )
                    item["pids"] = sorted(set(item["pids"]) | set(pids))
                    item["isolated_from"] = scope_cg
                    item["helper_pending"] = response
                    continue
            try:
                if not os.path.isdir(apps_cg) or os.path.islink(apps_cg):
                    raise OSError("guard apps cgroup is missing")
                move_pids(cg, apps_cg, pids)
                child = apps_cg
            except OSError as exc:
                direct_error = exc
        elif scope_rel and scope_cg:
            # A stock logind session scope is root-owned and populated. The
            # privileged helper does the split in the kernel's required order.
            child = None
            direct_error = None
        else:
            child, direct_error = isolate_shared_cgroup(cg, pids)
        if child is not None:
            child = os.path.normpath(child)
            if role == GUARD_KEEP:
                item_name = guard_apps_label(scope_cg)
                isolated_from = scope_cg
            else:
                item_name = f"{name}/{GUARD_SUBGROUP}"
                isolated_from = cg
            item = dedicated.setdefault(
                child,
                {
                    "cg": child,
                    "name": item_name,
                    "source": "proc",
                    "pids": [],
                    "isolated_from": isolated_from,
                },
            )
            item["pids"] = sorted(set(item["pids"]) | set(pids))
            continue
        # Stock systemd-logind session scopes are root-owned and hold the
        # desktop. The socket-activated helper splits the scope safely.
        if scope_rel and scope_cg:
            response, helper_error = call_guard_helper({
                "cgroup": scope_rel,
                "pids": pids,
                "target_bytes": helper_share,
            })
            if response and response.get("ok"):
                entry = {
                    "scope": guard_apps_label(scope_cg),
                    "target_bytes": int(response.get("target_bytes") or 0),
                    "reclaimed": bool(response.get("reclaimed")),
                    "pids": pids,
                    "source": "proc",
                    "cgroup": os.path.join(scope_cg, GUARD_SUBGROUP, GUARD_APPS),
                    "isolated_from": scope_cg,
                    "helper": HELPER_NAME,
                }
                if response.get("advised_bytes") is not None:
                    entry["advised_bytes"] = int(response["advised_bytes"])
                if response.get("freed_bytes") is not None:
                    entry["freed_bytes"] = int(response["freed_bytes"])
                if response.get("reclaimed"):
                    got = int(response.get("reclaim_bytes") or 0)
                    if got > 0:
                        entry["reclaim_bytes"] = got
                        payload["reclaim_bytes"] += got
                if response.get("error"):
                    entry["error"] = str(response["error"])
                entries.append(entry)
                continue
            helper_message = helper_error
            if not helper_message:
                helper_message = (response or {}).get("error") or "privileged helper failed"
            detail = helper_message
            if direct_error is not None:
                detail = f"{direct_error}; {helper_message}"
            entries.append({
                "scope": name,
                "target_bytes": 0,
                "reclaimed": False,
                "pids": pids,
                "source": "proc",
                "cgroup": cg,
                "blocked": "shared-cgroup",
                "error": detail,
            })
            continue
        entries.append({
            "scope": name,
            "target_bytes": 0,
            "reclaimed": False,
            "pids": pids,
            "source": "proc",
            "cgroup": cg,
            "blocked": "shared-cgroup",
            "error": str(direct_error),
        })
    eligible = []
    for key in sorted(dedicated):
        item = dedicated[key]
        cg = item["cg"]
        if not os.path.isdir(cg) or os.path.islink(cg):
            continue
        eligible.append((item, read_memory_current(cg), cg))
    if not eligible:
        payload["scopes"] = entries
        write_state(payload)
        if DRY_RUN:
            print(json.dumps(payload, sort_keys=True))
        return 0
    share = max(budget // len(eligible), 4 * 1024 * 1024)
    for item, current, cg in eligible:
        pending = item.get("helper_pending")
        if pending:
            entry = helper_reclaim_entry(item, cg, pending, 0)
            if entry["reclaimed"]:
                got = int(pending.get("reclaim_bytes") or 0)
                if got > 0:
                    entry["reclaim_bytes"] = got
                    payload["reclaim_bytes"] += got
            entries.append(entry)
            continue
        is_apps = is_guard_apps(cg)
        scope_rel = enclosing_session_relative(cg, uid) if is_apps else None
        scope_cg = cgroup_dir(scope_rel) if scope_rel else None
        if DRY_RUN:
            if current < 24 * 1024 * 1024:
                continue
            want = min(share, max(current // 4, 4 * 1024 * 1024))
            entry = {
                "scope": item.get("name") or os.path.basename(cg),
                "target_bytes": want,
                "reclaimed": False,
                "pids": item["pids"],
                "source": item["source"],
                "cgroup": cg,
            }
            if item.get("isolated_from"):
                entry["isolated_from"] = item["isolated_from"]
            entries.append(entry)
            payload["reclaim_bytes"] += want
            continue
        helper_note = None
        # Existing app pages stay charged to the old group after a cgroup move.
        # Ask the root helper to page them out before falling back to a plain
        # unprivileged memory.reclaim on the apps group.
        if is_apps and scope_rel and scope_cg and item["pids"]:
            want = share
            response, helper_error = call_guard_helper({
                "cgroup": scope_rel,
                "pids": [],
                "target_bytes": want,
            })
            if response and response.get("ok") and response.get("reclaimed"):
                entry = helper_reclaim_entry(item, cg, response, want)
                got = int(response.get("reclaim_bytes") or 0)
                if got > 0:
                    entry["reclaim_bytes"] = got
                    payload["reclaim_bytes"] += got
                entries.append(entry)
                continue
            if response and response.get("ok") and current < 24 * 1024 * 1024:
                entries.append(helper_reclaim_entry(item, cg, response, want))
                continue
            helper_note = helper_error or (response or {}).get("error")
        if current < 24 * 1024 * 1024:
            continue
        want = min(share, max(current // 4, 4 * 1024 * 1024))
        entry = {
            "scope": item.get("name") or os.path.basename(cg),
            "target_bytes": want,
            "reclaimed": False,
            "pids": item["pids"],
            "source": item["source"],
            "cgroup": cg,
        }
        if item.get("isolated_from"):
            entry["isolated_from"] = item["isolated_from"]
        try:
            with open(os.path.join(cg, "memory.reclaim"), "w", encoding="utf-8") as handle:
                handle.write(str(want))
            entry["reclaimed"] = True
            entry["reclaim_bytes"] = want
            payload["reclaim_bytes"] += want
        except OSError as exc:
            entry["error"] = f"{exc}; {helper_note}" if helper_note else str(exc)
        entries.append(entry)
    payload["scopes"] = entries
    write_state(payload)
    if DRY_RUN:
        print(json.dumps(payload, sort_keys=True))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:  # noqa: BLE001 - never fail the timer unit noisily
        print(f"raptor-resource-guard: {exc}", file=sys.stderr)
        sys.exit(0)
EOF
chmod 0755 /usr/lib/raptor/resource-guard

# Stock systemd-logind creates session-N.scope as a root-owned cgroup that
# holds the desktop and every app Xfce starts. Delegate=memory lets systemd
# hand the memory controller to the session and stop managing the subtree so
# the helper can split it into desktop and app groups without fighting PID 1.
mkdir -p /etc/systemd/system/session-.scope.d
cat > /etc/systemd/system/session-.scope.d/99-raptor-resource-guard.conf <<'EOF'
[Scope]
Delegate=memory
EOF
chmod 0644 /etc/systemd/system/session-.scope.d/99-raptor-resource-guard.conf

cat > /usr/lib/raptor/resource-guard-helper <<'EOF'
#!/usr/bin/env python3
"""Privileged half of the Raptor memory guard for shared session scopes.

Systemd socket activation starts one short-lived instance per request
(raptor-resource-guard-helper@.service). The caller is identified with
SO_PEERCRED, never by the request body. The helper accepts only PIDs that
belong to that user, live in that user's own systemd-logind session scope,
and are eligible heavy apps.

Stock systemd-logind creates session-N.scope as a root-owned cgroup that
holds the desktop and every app Xfce starts. cgroup v2 does not let an
unprivileged process move the user's apps out of it, and memory.reclaim
needs an empty parent before the memory controller can be enabled. The
helper moves every process in the scope's own group into raptor-guard/keep
(same session scope, same processes), enables the memory controller on the
scope and on raptor-guard, moves the eligible apps into raptor-guard/apps,
and reclaims only from that apps group. The desktop group is never
reclaimed. cgroup v2 keeps memory charges in the old cgroup when a process
moves, so the helper also pages out the apps' existing private memory with
process_madvise(2). process_madvise returns the advised range length, not the
freed page count, so the helper measures the resident-memory drop and counts
only bytes that really left RAM as reclaimed. Later allocations are charged to
the apps group and are reclaimed there. The helper then hands the user guard
write access to the
cgroup files it needs for later moves and reclaims:
raptor-guard/cgroup.procs, keep/cgroup.procs, apps/cgroup.procs and
apps/memory.reclaim.
"""
import ctypes
import errno
import importlib.util
import json
import os
import re
import socket
import stat
import struct
import sys
from importlib.machinery import SourceFileLoader

CGROUP_ROOT = os.environ.get("RAPTOR_CGROUP_ROOT", "") or "/sys/fs/cgroup"
PROC_ROOT = os.environ.get("RAPTOR_PROC_ROOT", "/proc")
MAX_REQUEST_BYTES = 64 * 1024
MAX_PIDS = 4096
MAX_RECLAIM_BYTES = 256 * 1024 * 1024
MAX_IOVEC = 256
MADV_PAGEOUT = 21
SYS_PROCESS_MADVISE = 440
SESSION_SCOPE_RE = re.compile(r"session-\d+\.scope")


def load_guard_module():
    here = os.path.dirname(os.path.realpath(__file__))
    candidates = [
        os.environ.get("RAPTOR_GUARD_MODULE", ""),
        os.path.join(here, "resource-guard"),
        "/usr/lib/raptor/resource-guard",
    ]
    for path in candidates:
        if path and os.path.isfile(path):
            loader = SourceFileLoader("raptor_resource_guard", path)
            spec = importlib.util.spec_from_loader(loader.name, loader)
            module = importlib.util.module_from_spec(spec)
            loader.exec_module(module)
            return module
    raise RuntimeError("resource-guard module is not installed")


def peer_credentials():
    try:
        with socket.fromfd(0, socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            raw = sock.getsockopt(
                socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i")
            )
    except OSError as exc:
        raise RuntimeError(f"cannot read caller credentials: {exc}") from exc
    _pid, uid, gid = struct.unpack("3i", raw)
    if uid <= 0:
        raise RuntimeError("requests must come from a logged-in user")
    return uid, gid


def cgroup_dir(cgroup_root, relative):
    parts = [part for part in str(relative).split("/") if part]
    if not parts or any(part in (".", "..") for part in parts):
        return None
    root_real = os.path.realpath(cgroup_root)
    path = os.path.normpath(os.path.join(root_real, *parts))
    if not path.startswith(root_real.rstrip(os.sep) + os.sep):
        return None
    return path


def scope_relative_for(relative, uid):
    if not isinstance(relative, str):
        return None
    parts = [part for part in relative.split("/") if part]
    if len(parts) < 3 or parts[0] != "user.slice" or parts[1] != f"user-{uid}.slice":
        return None
    if any(part in (".", "..") for part in parts):
        return None
    if not SESSION_SCOPE_RE.fullmatch(parts[2]):
        return None
    allowed_tail = (["raptor-guard"], ["raptor-guard", "keep"], ["raptor-guard", "apps"])
    if len(parts) > 3 and parts[3:] not in allowed_tail:
        return None
    return "/" + "/".join(parts[:3])


def scope_delegated(scope):
    """Return True when systemd marked this session scope as delegated."""
    try:
        info = os.lstat(scope)
    except OSError:
        return False
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid():
        return False
    if info.st_mode & 0o022:
        return False
    for name in ("trusted.delegate", "user.delegate"):
        try:
            if os.getxattr(scope, name, follow_symlinks=False) == b"1":
                return True
        except OSError:
            continue
    return False


def read_proc_file(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as handle:
            return handle.read()
    except OSError:
        return None


def read_pids(path):
    text = read_proc_file(path)
    if not text:
        return []
    pids = []
    for token in text.split():
        if token.isdigit():
            pid = int(token)
            if pid > 1 and pid not in pids:
                pids.append(pid)
    return pids


def write_pids(path, pids):
    with open(path, "a", encoding="utf-8") as handle:
        handle.writelines(f"{pid}\n" for pid in pids)


def controller_enabled(cg, controller):
    text = read_proc_file(os.path.join(cg, "cgroup.subtree_control")) or ""
    return controller in text.split()


def enable_memory(cg):
    if controller_enabled(cg, "memory"):
        return False
    with open(os.path.join(cg, "cgroup.subtree_control"), "w", encoding="utf-8") as handle:
        handle.write("+memory")
    return True


def disable_memory(cg):
    if not controller_enabled(cg, "memory"):
        return
    try:
        with open(os.path.join(cg, "cgroup.subtree_control"), "w", encoding="utf-8") as handle:
            handle.write("-memory")
    except OSError:
        pass


def read_current(cg):
    text = read_proc_file(os.path.join(cg, "memory.current"))
    try:
        return int((text or "").strip())
    except ValueError:
        return 0


class Iovec(ctypes.Structure):
    _fields_ = [("iov_base", ctypes.c_void_p), ("iov_len", ctypes.c_size_t)]


def mapping_span(line):
    """Parse a maps or smaps header line into (start, length, perms)."""
    fields = line.split(None, 5)
    if len(fields) < 2 or len(fields[1]) < 4 or "-" not in fields[0]:
        return None
    perms = fields[1]
    if perms[0] not in "rwx-":
        return None
    start_text, _sep, end_text = fields[0].partition("-")
    try:
        start = int(start_text, 16)
        end = int(end_text, 16)
    except ValueError:
        return None
    if end <= start:
        return None
    return start, end - start, perms


def writable_ranges(pid, proc_root=None):
    """Return private writable mappings of pid for page-out."""
    root = proc_root or PROC_ROOT
    ranges = []
    try:
        with open(
            os.path.join(root, str(pid), "maps"),
            encoding="utf-8",
            errors="replace",
        ) as handle:
            for line in handle:
                parsed = mapping_span(line)
                if not parsed:
                    continue
                start, length, perms = parsed
                if perms[1] == "w" and perms[3] == "p":
                    ranges.append((start, length))
    except OSError:
        return []
    return ranges


def resident_writable_ranges(pid, proc_root=None):
    """Return (start, length, rss) for private writable mappings in smaps."""
    root = proc_root or PROC_ROOT
    ranges = []
    current = None
    try:
        with open(
            os.path.join(root, str(pid), "smaps"),
            encoding="utf-8",
            errors="replace",
        ) as handle:
            for line in handle:
                parsed = mapping_span(line)
                if parsed:
                    start, length, perms = parsed
                    if perms[1] == "w" and perms[3] == "p":
                        current = [start, length, 0]
                        ranges.append(current)
                    else:
                        current = None
                elif current is not None and line.startswith("Rss:"):
                    parts = line.split()
                    if len(parts) >= 2 and parts[1].isdigit():
                        current[2] = int(parts[1]) * 1024
    except OSError:
        return None
    return [(start, length, rss) for start, length, rss in ranges if rss > 0]


def advise_process(pid, ranges):
    """Page out ranges of pid. Return (advised_bytes, error).

    process_madvise(2) returns the length of the advised ranges even when the
    kernel leaves the pages resident, so this is not a reclaim count.
    """
    if not ranges:
        return 0, None
    try:
        pidfd = os.pidfd_open(pid, 0)
    except ProcessLookupError:
        return 0, None
    except (AttributeError, OSError) as exc:
        return 0, f"pidfd_open({pid}): {exc}"
    try:
        libc = ctypes.CDLL(None, use_errno=True)
        libc.syscall.restype = ctypes.c_long
        total = 0
        for start in range(0, len(ranges), MAX_IOVEC):
            chunk = ranges[start:start + MAX_IOVEC]
            iov = (Iovec * len(chunk))(*[
                Iovec(address, length) for address, length in chunk
            ])
            ctypes.set_errno(0)
            result = libc.syscall(
                SYS_PROCESS_MADVISE,
                ctypes.c_int(pidfd),
                ctypes.c_void_p(ctypes.addressof(iov)),
                ctypes.c_size_t(len(chunk)),
                ctypes.c_int(MADV_PAGEOUT),
                ctypes.c_ulong(0),
            )
            if result < 0:
                err = ctypes.get_errno()
                return total, f"process_madvise({pid}): {os.strerror(err)}"
            total += int(result)
        return total, None
    finally:
        os.close(pidfd)


def advise_pids(pids, budget, uid, guard, proc_root=None):
    """Page out private memory and measure what really left RAM.

    Return (advised_bytes, freed_bytes, error). The advised count is what
    process_madvise(2) reports (range bytes). The freed count is the drop in
    RSS of the advised private mappings, so pages that stay resident are never
    counted as reclaimed.
    """
    root = proc_root or PROC_ROOT
    page = os.sysconf("SC_PAGE_SIZE")
    remaining = max(int(budget), 0)
    advised = 0
    freed = 0
    errors = []
    for pid in pids:
        if remaining <= 0:
            break
        if guard.process_uid(os.path.join(root, str(pid))) != uid:
            continue
        resident = resident_writable_ranges(pid, root)
        measured = resident is not None
        if not measured:
            resident = [
                (base, length, length) for base, length in writable_ranges(pid, root)
            ]
        selected = []
        expected = {}
        for base, length, rss in resident:
            if remaining <= page:
                break
            if rss <= 0:
                continue
            take_rss = min(rss, remaining)
            if take_rss < rss:
                take = (take_rss * length) // rss
                take = ((take + page - 1) // page) * page
                take = min(length, take)
            else:
                take = length
            selected.append((base, take))
            expected[base] = (rss, take_rss)
            remaining -= take_rss
        if not selected:
            continue
        got, error = advise_process(pid, selected)
        advised += got
        if error and len(errors) < 4:
            errors.append(error)
        if not measured:
            continue
        after = resident_writable_ranges(pid, root)
        if after is None:
            continue
        after_rss = {base: rss for base, _length, rss in after}
        for base, (rss, take_rss) in expected.items():
            drop = max(rss - after_rss.get(base, 0), 0)
            freed += min(drop, take_rss)
    return advised, freed, "; ".join(errors) if errors else None


def validate_pids(request_pids, uid, scope_rel, guard):
    if not isinstance(request_pids, list) or len(request_pids) > MAX_PIDS:
        raise ValueError("pids must be a list")
    pids = []
    for raw in request_pids:
        if isinstance(raw, bool) or not isinstance(raw, int) or raw <= 1:
            raise ValueError("pid must be an integer greater than 1")
        if raw not in pids:
            pids.append(raw)
    existing = []
    for pid in pids:
        pid_dir = os.path.join(PROC_ROOT, str(pid))
        if not os.path.isdir(pid_dir):
            continue
        if guard.process_uid(pid_dir) != uid:
            raise ValueError(f"pid {pid} does not belong to the caller")
        relative = guard.process_cgroup(pid_dir)
        if not relative or not (relative == scope_rel or relative.startswith(scope_rel + "/")):
            raise ValueError(f"pid {pid} is not in the caller's session scope")
        if not guard.process_allowed(pid_dir):
            raise ValueError(f"pid {pid} is not an eligible app")
        existing.append(pid)
    return existing


def handle_request(request, uid, gid, guard):
    if not isinstance(request, dict):
        return {"ok": False, "error": "request must be a JSON object"}
    scope_rel = scope_relative_for(request.get("cgroup"), uid)
    if not scope_rel:
        return {"ok": False, "error": "cgroup is not one of the caller's session scopes"}
    scope = cgroup_dir(CGROUP_ROOT, scope_rel)
    leader_rel = scope_rel.rstrip("/") + "/raptor-leader"
    guard_rel = scope_rel.rstrip("/") + "/" + guard.GUARD_SUBGROUP
    keep_rel = guard_rel + "/" + guard.GUARD_KEEP
    apps_rel = guard_rel + "/" + guard.GUARD_APPS
    leader = cgroup_dir(CGROUP_ROOT, leader_rel)
    guard_cg = cgroup_dir(CGROUP_ROOT, guard_rel)
    keep = cgroup_dir(CGROUP_ROOT, keep_rel)
    apps = cgroup_dir(CGROUP_ROOT, apps_rel)
    if not scope or not leader or not guard_cg or not keep or not apps:
        return {"ok": False, "error": "invalid session scope path"}
    if not os.path.isdir(scope) or os.path.islink(scope):
        return {"ok": False, "error": f"session scope {scope_rel} does not exist"}
    if not scope_delegated(scope):
        return {
            "ok": False,
            "error": (
                f"session scope {scope_rel} is not delegated; the "
                "session-.scope.d Delegate=memory drop-in is not in effect for this session"
            ),
        }
    for path in (leader, guard_cg, keep, apps):
        if os.path.islink(path):
            return {"ok": False, "error": "guard cgroup path is a symlink"}
    try:
        pids = validate_pids(request.get("pids", []), uid, scope_rel, guard)
        target = int(request.get("target_bytes") or 0)
    except (TypeError, ValueError) as exc:
        return {"ok": False, "error": str(exc)}
    if target < 0:
        return {"ok": False, "error": "target_bytes must not be negative"}
    target = min(target, MAX_RECLAIM_BYTES)
    for path in (leader, guard_cg, keep, apps):
        os.makedirs(path, exist_ok=True)
    enabled_scope = False
    enabled_guard = False
    moved_keep = []
    moved_leader = []

    def restore_scope():
        if enabled_guard:
            disable_memory(guard_cg)
        if enabled_scope:
            disable_memory(scope)
        for pid in moved_keep + moved_leader:
            try:
                write_pids(os.path.join(scope, "cgroup.procs"), [pid])
            except OSError:
                pass

    try:
        for pid in read_pids(os.path.join(scope, "cgroup.procs")):
            owner = guard.process_uid(os.path.join(PROC_ROOT, str(pid)))
            # Only the caller's processes enter the user-writable keep group.
            # Other owners stay in a root-owned child outside raptor-guard.
            dest = keep if owner == uid else leader
            try:
                write_pids(os.path.join(dest, "cgroup.procs"), [pid])
            except OSError as exc:
                if exc.errno == errno.ESRCH:
                    continue
                raise
            if dest == keep:
                moved_keep.append(pid)
            else:
                moved_leader.append(pid)
        enabled_scope = enable_memory(scope)
        enabled_guard = enable_memory(guard_cg)
    except OSError as exc:
        restore_scope()
        return {"ok": False, "error": f"cannot prepare {scope_rel}: {exc}"}
    if not os.path.exists(os.path.join(apps, "memory.reclaim")):
        restore_scope()
        return {
            "ok": False,
            "error": "memory controller is not available in the guard apps cgroup",
        }
    moved_apps = []
    for pid in pids:
        try:
            write_pids(os.path.join(apps, "cgroup.procs"), [pid])
        except OSError as exc:
            if exc.errno == errno.ESRCH:
                continue
            for moved in moved_apps:
                try:
                    write_pids(os.path.join(keep, "cgroup.procs"), [moved])
                except OSError:
                    pass
            return {"ok": False, "error": f"cannot move eligible apps into {apps_rel}: {exc}"}
        moved_apps.append(pid)
    target_pids = []
    for pid in read_pids(os.path.join(apps, "cgroup.procs")):
        if guard.process_uid(os.path.join(PROC_ROOT, str(pid))) != uid:
            continue
        if pid not in target_pids:
            target_pids.append(pid)
    advised = 0
    freed = 0
    advice_error = None
    if target > 0 and target_pids:
        advised, freed, advice_error = advise_pids(target_pids, target, uid, guard)
    cgroup_budget = max(target - min(target, freed), 0)
    cgroup_want = min(cgroup_budget, read_current(apps))
    cgroup_reclaimed = 0
    reclaimed = False
    reclaim_error = None
    if cgroup_want > 0:
        try:
            with open(os.path.join(apps, "memory.reclaim"), "w", encoding="utf-8") as handle:
                handle.write(str(cgroup_want))
            # memory.reclaim returns EAGAIN when it reclaims less than asked,
            # so a successful write reclaimed at least this many bytes.
            cgroup_reclaimed = cgroup_want
            reclaimed = True
        except OSError as exc:
            reclaim_error = str(exc)
    if freed > 0:
        reclaimed = True
    effective = min(target, freed + cgroup_reclaimed) if reclaimed else 0
    chown_error = None
    for name in (
        os.path.join(guard_cg, "cgroup.procs"),
        os.path.join(keep, "cgroup.procs"),
        os.path.join(apps, "cgroup.procs"),
        os.path.join(apps, "memory.reclaim"),
    ):
        if not os.path.exists(name):
            continue
        try:
            os.chown(name, uid, gid, follow_symlinks=False)
        except OSError as exc:
            chown_error = str(exc)
    result = {
        "ok": True,
        "cgroup": apps_rel,
        "isolated_from": scope_rel,
        "pids": pids,
        "moved_session_pids": moved_keep + moved_leader,
        "target_bytes": effective,
        "reclaimed": reclaimed,
        "reclaim_bytes": effective if reclaimed else 0,
        "advised_bytes": advised,
        "freed_bytes": freed,
    }
    if advice_error:
        result["advice_error"] = advice_error
    if reclaim_error:
        result["error"] = f"memory.reclaim failed: {reclaim_error}"
    elif chown_error:
        result["error"] = f"cannot hand guard files to the user: {chown_error}"
    elif advice_error and not reclaimed:
        result["error"] = f"process_madvise failed: {advice_error}"
    return result


def main():
    guard = load_guard_module()
    try:
        raw = sys.stdin.buffer.readline(MAX_REQUEST_BYTES + 1)
        if not raw or len(raw) > MAX_REQUEST_BYTES:
            raise ValueError("request is missing or too large")
        request = json.loads(raw.decode("utf-8", "replace"))
        uid, gid = peer_credentials()
        result = handle_request(request, uid, gid, guard)
    except Exception as exc:  # noqa: BLE001 - report every failure to the caller
        result = {"ok": False, "error": str(exc)}
    sys.stdout.write(json.dumps(result, sort_keys=True) + "\n")
    sys.stdout.flush()
    return 0


if __name__ == "__main__":
    sys.exit(main())
EOF
chmod 0755 /usr/lib/raptor/resource-guard-helper

cat > /usr/lib/systemd/system/raptor-resource-guard-helper.socket <<'EOF'
[Unit]
Description=Raptor OS memory guard privileged helper socket

[Socket]
ListenStream=/run/raptor/resource-guard-helper.sock
SocketMode=0666
Accept=yes
MaxConnections=64

[Install]
WantedBy=sockets.target
EOF
chmod 0644 /usr/lib/systemd/system/raptor-resource-guard-helper.socket

cat > /usr/lib/systemd/system/raptor-resource-guard-helper@.service <<'EOF'
[Unit]
Description=Raptor OS memory guard privileged helper for one request
Documentation=https://github.com/Cerberus9-dev/Raptor-OS-Home-Edition
Requires=raptor-resource-guard-helper.socket
After=raptor-resource-guard-helper.socket

[Service]
ExecStart=/usr/lib/raptor/resource-guard-helper
StandardInput=socket
StandardOutput=socket
NoNewPrivileges=yes
PrivateTmp=yes
EOF
chmod 0644 /usr/lib/systemd/system/raptor-resource-guard-helper@.service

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
        brave|brave-browser|chrome|google-chrome|chromium|chromium-browse|msedge|microsoft-edge|vivaldi|vivaldi-bin|vivaldi-stable|opera|epiphany|midori|\
        discord|vesktop|equibop|goofcord|telegram-deskto|telegram|signal-desktop|slack|element|spotify|thunderbird|\
        vlc|mpv|totem|rhythmbox|audacious|clementine|elisa)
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

# Enable the user units for every user at image build time, and the privileged
# helper socket that lets the guard split a stock logind session scope.
systemctl --global enable raptor-resource-tune.service raptor-resource-guard.timer 2>/dev/null || true
systemctl enable raptor-resource-guard-helper.socket 2>/dev/null || true

# ── Self-check ────────────────────────────────────────────────────────────────
RAPTOR_EXPECTED_PAYLOAD="
/usr/lib/raptor/resource-tier
/usr/lib/raptor/raptor-resource-detect
/usr/lib/raptor/resource-tune
/usr/lib/raptor/resource-guard
/usr/lib/raptor/resource-guard-helper
/usr/lib/raptor/resource-game-trim
/usr/lib/raptor/raptor-steam-launch
/etc/mpv/mpv.conf
/usr/lib/systemd/system/raptor-resource-detect.service
/usr/lib/systemd/system/raptor-resource-guard-helper.socket
/usr/lib/systemd/system/raptor-resource-guard-helper@.service
/usr/lib/systemd/user/raptor-resource-tune.service
/usr/lib/systemd/user/raptor-resource-guard.service
/usr/lib/systemd/user/raptor-resource-guard.timer
/etc/systemd/system/session-.scope.d/99-raptor-resource-guard.conf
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
for path in ("/usr/lib/raptor/resource-guard", "/usr/lib/raptor/resource-guard-helper"):
    with open(path, encoding="utf-8") as source:
        ast.parse(source.read(), filename=path)
PY
then
    echo "RAPTOR_RESOURCES_PYTHON_SYNTAX_ERROR: memory guard" >&2
    exit 1
fi
echo "RAPTOR_RESOURCES_READY: resource tiers, per-login tuning, memory guard and game-mode trim installed"
