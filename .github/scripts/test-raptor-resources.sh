#!/bin/bash
# Focused runtime checks for the resource-aware subsystem in
# files/scripts/raptor-resources/install.sh. Runs with fake sysfs/proc/cgroup
# inputs and temporary HOME folders, so no real tuning or processes are touched.
set -euo pipefail

ROOT="${1:-.}"
SOURCE="$ROOT/files/scripts/raptor-resources/install.sh"
TMP="$(mktemp -d)"
PIDS=()
cleanup() {
    for pid in "${PIDS[@]:-}"; do
        kill "$pid" 2>/dev/null || true
    done
    rm -rf "$TMP"
}
trap cleanup EXIT

extract() {
    local marker="$1" out="$2"
    awk -v marker="$marker" '
        $0 == "cat > " marker " <<\047EOF\047" { inside=1; next }
        inside && $0 == "EOF" { exit }
        inside { print }
    ' "$SOURCE" > "$out"
    test -s "$out"
}
extract /usr/lib/raptor/resource-tier "$TMP/resource-tier"
extract /usr/lib/raptor/resource-guard "$TMP/resource-guard"
extract /usr/lib/raptor/resource-tune "$TMP/resource-tune"
extract /usr/lib/raptor/resource-game-trim "$TMP/resource-game-trim"
extract /usr/lib/raptor/raptor-steam-launch "$TMP/raptor-steam-launch"
chmod +x "$TMP"/*

fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }

# ── Tier detection ────────────────────────────────────────────────────────────
cat > "$TMP/mem-4g" <<'EOF'
MemTotal:        4000000 kB
EOF
cat > "$TMP/mem-8g" <<'EOF'
MemTotal:        8000000 kB
EOF
cat > "$TMP/mem-16g" <<'EOF'
MemTotal:       16000000 kB
EOF

mkpci() { mkdir -p "$1"; }
mkdev() { mkdir -p "$1"; printf '%s\n' "$2" > "$1/class"; printf '%s\n' "$3" > "$1/vendor"; }

mkdir -p "$TMP/pci-intel" "$TMP/pci-nvidia" "$TMP/pci-amd"
mkdev "$TMP/pci-intel/0000:00:02.0" 0x030000 0x8086
mkdev "$TMP/pci-nvidia/0000:01:00.0" 0x030000 0x10de
mkdev "$TMP/pci-amd/0000:03:00.0" 0x030000 0x1002
cp -r "$TMP/pci-intel/." "$TMP/pci-amd/" 2>/dev/null || true
rm -rf "$TMP/pci-amd/0000:00:02.0"
mkdir -p "$TMP/drm-amd/card0/device" "$TMP/drm-amd/card1/device"
printf '0x1002\n' > "$TMP/drm-amd/card0/device/vendor"
printf '0x1002\n' > "$TMP/drm-amd/card1/device/vendor"
printf '4294967296\n' > "$TMP/drm-amd/card0/device/mem_info_vram_total"
printf '268435456\n' > "$TMP/drm-amd/card1/device/mem_info_vram_total"
mkdir -p "$TMP/drm-nvidia/card0/device" "$TMP/drm-nvidia-old/card0/device"
printf '0x10de\n' > "$TMP/drm-nvidia/card0/device/vendor"
printf '4294967296\n' > "$TMP/drm-nvidia/card0/device/mem_info_vram_total"
printf '0x10de\n' > "$TMP/drm-nvidia-old/card0/device/vendor"
printf '1073741824\n' > "$TMP/drm-nvidia-old/card0/device/mem_info_vram_total"

tier() {
    RAPTOR_MEMINFO_FILE="$1" RAPTOR_PCI_ROOT="$2" RAPTOR_DRM_ROOT="$3" \
        bash "$TMP/resource-tier"
}

low="$(tier "$TMP/mem-4g" "$TMP/pci-intel" "$TMP/drm-amd")"
grep -qx 'ram_tier=low' <<<"$low" || fail "4 GB must be the low RAM tier: $low"
grep -qx 'low_memory=1' <<<"$low" || fail "4 GB must set low_memory=1"
grep -qx 'gpu_kind=igpu' <<<"$low" || fail "Intel graphics must be detected as iGPU: $low"
grep -qx 'gpu_tier=low' <<<"$low" || fail "iGPU must be the low GPU tier"

med="$(tier "$TMP/mem-8g" "$TMP/pci-intel" "$TMP/drm-amd")"
grep -qx 'ram_tier=medium' <<<"$med" || fail "8 GB must be the medium RAM tier: $med"
grep -qx 'low_memory=1' <<<"$med" || fail "8 GB must still count as limited memory"

amd="$(tier "$TMP/mem-16g" "$TMP/pci-amd" "$TMP/drm-amd")"
grep -qx 'gpu_kind=discrete' <<<"$amd" || fail "AMD dGPU with 4 GiB VRAM must be discrete: $amd"
grep -qx 'gpu_tier=high' <<<"$amd" || fail "AMD dGPU must be the high GPU tier"
grep -qx 'ram_tier=high' <<<"$amd" || fail "16 GB must be the high RAM tier"

nvidia="$(tier "$TMP/mem-8g" "$TMP/pci-nvidia" "$TMP/drm-nvidia")"
grep -qx 'gpu_kind=discrete' <<<"$nvidia" || fail "NVIDIA must be detected as discrete: $nvidia"
grep -qx 'gpu_tier=high' <<<"$nvidia" || fail "NVIDIA must be the high GPU tier"
grep -qx 'ram_tier=medium' <<<"$nvidia" || fail "8 GB with NVIDIA must keep the medium RAM tier"
old_nvidia="$(tier "$TMP/mem-8g" "$TMP/pci-nvidia" "$TMP/drm-nvidia-old")"
grep -qx 'gpu_tier=low' <<<"$old_nvidia" || fail "Old 1 GB NVIDIA must get the low GPU tier: $old_nvidia"
ok "RAM and GPU tier detection"

# ── Per-login tuner ───────────────────────────────────────────────────────────
LOW_TIER="$TMP/tier-low"
printf 'ram_mb=3906\nram_tier=low\ngpu_kind=igpu\ngpu_tier=low\nlow_memory=1\n' > "$LOW_TIER"
HIGH_TIER="$TMP/tier-high"
printf 'ram_mb=16000\nram_tier=high\ngpu_kind=discrete\ngpu_tier=high\nlow_memory=0\n' > "$HIGH_TIER"

HOME_LOW="$TMP/home-low"
mkdir -p "$HOME_LOW/.mozilla/firefox/abc.default" \
    "$HOME_LOW/.var/app/dev.vencord.Vesktop/config/vesktop" \
    "$HOME_LOW/.var/app/com.discordapp.Discord/config"
printf '// keep this pref\nuser_pref("browser.startup.page", 3);\n' \
    > "$HOME_LOW/.mozilla/firefox/abc.default/prefs.js"
printf '%s\n' '--ozone-platform=wayland' \
    > "$HOME_LOW/.var/app/dev.vencord.Vesktop/config/vesktop/flags.txt"
printf '%s\n' '--disable-features=Something' \
    > "$HOME_LOW/.var/app/com.discordapp.Discord/config/discord-flags.conf"
mkdir -p "$HOME_LOW/.config"
printf '%s\n' '--user-browser-flag' > "$HOME_LOW/.config/brave-flags.conf"
mkdir -p "$HOME_LOW/.local/share/flatpak/exports/share/applications"
printf '%s\n' '[Desktop Entry]' 'Name=Steam' \
    'Exec=/usr/bin/flatpak run --branch=stable com.valvesoftware.Steam %U' \
    > "$HOME_LOW/.local/share/flatpak/exports/share/applications/com.valvesoftware.Steam.desktop"

run_tune() {
    HOME="$1" XDG_STATE_HOME="$TMP/state" XDG_RUNTIME_DIR="$TMP/run" \
        RAPTOR_TIER_FILE="$2" RAPTOR_RESOURCE_CONFIG="$1/.config/raptor-resource-mode.json" \
        RAPTOR_STEAM_WRAPPER="$TMP/raptor-steam-launch" \
        bash "$TMP/resource-tune"
}
run_tune "$HOME_LOW" "$LOW_TIER"
run_tune "$HOME_LOW" "$LOW_TIER"

CONFIG_LOW="$HOME_LOW/.config/raptor-resource-mode.json"
test -s "$CONFIG_LOW" || fail "tune must create the shared resource config"
python3 - "$CONFIG_LOW" <<'PY' || fail "low-tier resource config defaults are wrong"
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
assert data["memory_guard_enabled"] is True, data
assert data["close_heavy_apps_on_game"] is True, data
PY
FF_PREFS="$HOME_LOW/.mozilla/firefox/abc.default/prefs.js"
FF_USER="$HOME_LOW/.mozilla/firefox/abc.default/user.js"
grep -Fq 'user_pref("browser.startup.page", 3);' "$FF_PREFS" || fail "Firefox user prefs were removed"
test -s "$FF_USER" || fail "low tier did not write the Firefox user.js block"
grep -Fq 'user_pref("dom.ipc.processCount", 1);' "$FF_USER" || fail "low tier must cap Firefox processes"
test "$(grep -c 'BEGIN Raptor resource tier' "$FF_USER")" -eq 1 || fail "Firefox block duplicated"
VESKTOP="$HOME_LOW/.var/app/dev.vencord.Vesktop/config/vesktop/flags.txt"
grep -Fxq -- '--ozone-platform=wayland' "$VESKTOP" || fail "Vesktop Wayland flag was removed"
grep -Fxq -- '--renderer-process-limit=2' "$VESKTOP" || fail "low tier must cap Vesktop renderers to 2"
grep -Fxq -- '--process-per-site' "$VESKTOP" || fail "low tier must set process-per-site"
test "$(grep -c 'BEGIN Raptor resource tier' "$VESKTOP")" -eq 1 || fail "Vesktop block duplicated"
DISCORD="$HOME_LOW/.var/app/com.discordapp.Discord/config/discord-flags.conf"
grep -Fxq -- '--disable-features=Something' "$DISCORD" || fail "Discord user flag was removed"
grep -Fxq -- '--renderer-process-limit=2' "$DISCORD" || fail "low tier must cap Discord renderers"
BRAVE="$HOME_LOW/.config/brave-flags.conf"
grep -Fxq -- '--renderer-process-limit=2' "$BRAVE" || fail "low tier must cap Chromium-family browsers"
grep -Fxq -- '--user-browser-flag' "$BRAVE" || fail "browser user flags were removed"
STEAM_DESKTOP_OUT="$HOME_LOW/.local/share/applications/com.valvesoftware.Steam.desktop"
grep -Fq "Exec=$TMP/raptor-steam-launch /usr/bin/flatpak run --branch=stable com.valvesoftware.Steam %U" \
    "$STEAM_DESKTOP_OUT" || fail "low GPU tier must wrap the Steam launcher"
ok "low-tier per-login tuning is additive and idempotent"

run_tune "$HOME_LOW" "$HIGH_TIER"
test "$(grep -c 'BEGIN Raptor resource tier' "$FF_USER")" -eq 0 || fail "high tier must remove the Firefox block"
grep -Fq 'user_pref("browser.startup.page", 3);' "$FF_PREFS" || fail "high tier removed Firefox user prefs"
test "$(grep -c 'BEGIN Raptor resource tier' "$VESKTOP")" -eq 0 || fail "high tier must remove the Vesktop block"
grep -Fxq -- '--ozone-platform=wayland' "$VESKTOP" || fail "high tier removed the user Vesktop flag"
grep -Fxq -- '--disable-features=Something' "$DISCORD" || fail "high tier removed the user Discord flag"
test "$(grep -c 'BEGIN Raptor resource tier' "$BRAVE")" -eq 0 || fail "high tier must remove the browser block"
grep -Fxq -- '--user-browser-flag' "$BRAVE" || fail "high tier removed the browser user flag"
ok "high-tier tuning removes only Raptor-managed blocks"

HOME_HIGH="$TMP/home-high"
mkdir -p "$HOME_HIGH"
run_tune "$HOME_HIGH" "$HIGH_TIER"
python3 - "$HOME_HIGH/.config/raptor-resource-mode.json" <<'PY' || fail "high-tier defaults are wrong"
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
assert data["memory_guard_enabled"] is True, data
assert data["close_heavy_apps_on_game"] is False, data
PY
ok "high-tier resource defaults"

# ── Memory guard ──────────────────────────────────────────────────────────────
cat > "$TMP/mem-pressure" <<'EOF'
MemTotal:        4000000 kB
MemAvailable:     120000 kB
EOF
CGROOT="$TMP/cgroup/user.slice/user-1000.slice/app.slice"
DISCORD_SCOPE="$CGROOT/app-flatpak-com.discordapp.Discord-42.scope"
OTHER_SCOPE="$CGROOT/app-gnome-terminal-77.scope"
mkdir -p "$DISCORD_SCOPE" "$OTHER_SCOPE"
printf '104857600\n' > "$DISCORD_SCOPE/memory.current"
printf '104857600\n' > "$OTHER_SCOPE/memory.current"
: > "$DISCORD_SCOPE/memory.reclaim"
: > "$OTHER_SCOPE/memory.reclaim"
GUARD_CFG="$TMP/guard-config.json"
printf '{"memory_guard_enabled": true, "close_heavy_apps_on_game": true}\n' > "$GUARD_CFG"
mkdir -p "$TMP/run"
guard_out="$(HOME="$HOME_LOW" XDG_RUNTIME_DIR="$TMP/run" RAPTOR_TIER_FILE="$LOW_TIER" \
    RAPTOR_MEMINFO_FILE="$TMP/mem-pressure" RAPTOR_CGROUP_ROOT="$TMP/cgroup" \
    RAPTOR_RESOURCE_CONFIG="$GUARD_CFG" RAPTOR_GUARD_DRY_RUN=1 \
    python3 "$TMP/resource-guard")"
python3 - "$TMP/run/raptor-resource-guard.state" "$guard_out" \
    "$DISCORD_SCOPE/memory.reclaim" "$OTHER_SCOPE/memory.reclaim" <<'PY' \
    || fail "memory guard dry run is wrong"
import json, os, sys
state = json.load(open(sys.argv[1], encoding="utf-8"))
dry = json.loads(sys.argv[2])
assert state["pressure"] is True, state
scopes = [item["scope"] for item in state["scopes"]]
assert "app-flatpak-com.discordapp.Discord-42.scope" in scopes, state
assert all("gnome-terminal" not in name for name in scopes), state
assert dry["reclaim_bytes"] > 0, dry
assert os.path.getsize(sys.argv[3]) == 0, "dry run wrote memory.reclaim"
assert os.path.getsize(sys.argv[4]) == 0, "dry run touched a non-eligible app"
PY

printf '{"memory_guard_enabled": false}\n' > "$GUARD_CFG"
rm -f "$TMP/run/raptor-resource-guard.state"
HOME="$HOME_LOW" XDG_RUNTIME_DIR="$TMP/run" RAPTOR_TIER_FILE="$LOW_TIER" \
    RAPTOR_MEMINFO_FILE="$TMP/mem-pressure" RAPTOR_CGROUP_ROOT="$TMP/cgroup" \
    RAPTOR_RESOURCE_CONFIG="$GUARD_CFG" RAPTOR_GUARD_DRY_RUN=1 \
    python3 "$TMP/resource-guard" >/dev/null
test ! -e "$TMP/run/raptor-resource-guard.state" || fail "disabled guard must do nothing"
ok "memory guard runs only under pressure and respects its switch"

# ── Game-mode trim ────────────────────────────────────────────────────────────
mkdir -p "$TMP/fakebin"
cat > "$TMP/fakebin/ps" <<'EOF'
#!/bin/bash
printf '%s %s firefox\n' "$FAKE_PID" "$(id -u)"
EOF
chmod +x "$TMP/fakebin/ps"
# A wrapper script, not a copy of sleep: on Ubuntu sleep is a coreutils
# multicall binary and refuses to run under the name firefox.
cat > "$TMP/firefox" <<'EOF'
#!/bin/bash
exec sleep "$@"
EOF
chmod +x "$TMP/firefox"
HOME_GAME="$TMP/home-game"
mkdir -p "$HOME_GAME/.config" "$TMP/run-game"
printf '{"memory_guard_enabled": true, "close_heavy_apps_on_game": true}\n' \
    > "$HOME_GAME/.config/raptor-resource-mode.json"
start_fake_firefox() {
    "$TMP/firefox" 30 &
    FAKE_PID=$!
    PIDS+=("$FAKE_PID")
}
run_trim() {
    HOME="$HOME_GAME" XDG_RUNTIME_DIR="$TMP/run-game" RAPTOR_TIER_FILE="$LOW_TIER" \
        RAPTOR_RESOURCE_CONFIG="$HOME_GAME/.config/raptor-resource-mode.json" \
        PATH="$TMP/fakebin:$PATH" FAKE_PID="$FAKE_PID" \
        bash "$TMP/resource-game-trim" "$1"
}
start_fake_firefox
run_trim start
sleep 0.3
if kill -0 "$FAKE_PID" 2>/dev/null; then fail "game trim did not close the heavy app"; fi
grep -Fq 'closed=1' "$TMP/run-game/raptor-game-trim.state" || fail "game trim state was not written"

start_fake_firefox
run_trim start
sleep 0.2
kill -0 "$FAKE_PID" 2>/dev/null || fail "game trim ran twice for the same game session"
kill "$FAKE_PID" 2>/dev/null || true
run_trim stop
test ! -e "$TMP/run-game/raptor-game-trim.state" || fail "game trim stop must clear its state"

printf '{"memory_guard_enabled": true, "close_heavy_apps_on_game": false}\n' \
    > "$HOME_GAME/.config/raptor-resource-mode.json"
start_fake_firefox
run_trim start
sleep 0.2
kill -0 "$FAKE_PID" 2>/dev/null || fail "game trim closed apps while switched off"
kill "$FAKE_PID" 2>/dev/null || true
ok "game-mode trim closes heavy apps only when enabled"

# ── Steam iGPU wrapper ────────────────────────────────────────────────────────
cat > "$TMP/real-steam" <<'EOF'
#!/bin/bash
printf '%s\n' "$@"
EOF
chmod +x "$TMP/real-steam"
steam_low="$(RAPTOR_TIER_FILE="$LOW_TIER" bash "$TMP/raptor-steam-launch" "$TMP/real-steam" --foo)"
grep -Fxq -- '-cef-disable-gpu' <<<"$steam_low" || fail "low GPU tier must disable Steam CEF GPU use"
grep -Fxq -- '--foo' <<<"$steam_low" || fail "Steam wrapper dropped caller arguments"
steam_once="$(RAPTOR_TIER_FILE="$LOW_TIER" bash "$TMP/raptor-steam-launch" "$TMP/real-steam" -cef-disable-gpu)"
test "$(grep -Fxc -- '-cef-disable-gpu' <<<"$steam_once")" -eq 1 || fail "Steam wrapper duplicated its flag"
steam_high="$(RAPTOR_TIER_FILE="$HIGH_TIER" bash "$TMP/raptor-steam-launch" "$TMP/real-steam" --foo)"
if grep -Fxq -- '-cef-disable-gpu' <<<"$steam_high"; then
    fail "high GPU tier must not change Steam arguments"
fi
# Flatpak Steam desktop entries call `flatpak run ...`; the Steam flag must come
# after the app id, never before flatpak's `run` subcommand.
cat > "$TMP/flatpak" <<'EOF'
#!/bin/bash
if [ "${1:-}" != "run" ]; then
    echo "error: unknown option $1" >&2
    exit 1
fi
printf '%s\n' "$@"
EOF
chmod +x "$TMP/flatpak"
steam_flatpak="$(RAPTOR_TIER_FILE="$LOW_TIER" bash "$TMP/raptor-steam-launch" \
    "$TMP/flatpak" run --branch=stable com.valvesoftware.Steam %U)" || fail "Flatpak Steam wrapper command failed"
test "$(head -n 1 <<<"$steam_flatpak")" = "run" || fail "Flatpak wrapper put a flag before run: $steam_flatpak"
test "$(tail -n 1 <<<"$steam_flatpak")" = "-cef-disable-gpu" || fail "Flatpak wrapper did not append the Steam flag"
grep -Fxq -- 'com.valvesoftware.Steam' <<<"$steam_flatpak" || fail "Flatpak wrapper dropped the app id"
ok "Steam wrapper adds the CEF GPU flag only on integrated or old GPUs"

echo "Resource-aware subsystem checks passed."
