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
    local marker="$1" out="$2" source="${3:-$SOURCE}"
    awk -v marker="$marker" '
        $0 == "cat > " marker " <<\047EOF\047" { inside=1; next }
        inside && $0 == "EOF" { exit }
        inside { print }
    ' "$source" > "$out"
    test -s "$out"
}
GAMING_SOURCE="$ROOT/files/scripts/raptor-gaming/install.sh"
extract /usr/lib/raptor/resource-tier "$TMP/resource-tier"
extract /usr/lib/raptor/resource-guard "$TMP/resource-guard"
extract /usr/lib/raptor/resource-guard-helper "$TMP/resource-guard-helper"
extract /usr/lib/raptor/resource-tune "$TMP/resource-tune"
extract /usr/lib/raptor/resource-game-trim "$TMP/resource-game-trim"
extract /usr/lib/raptor/raptor-steam-launch "$TMP/raptor-steam-launch"
extract /usr/lib/raptor/game-launch-options "$TMP/game-launch-options" "$GAMING_SOURCE"
chmod +x "$TMP"/*

fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }

# cgroup v2 keeps existing memory charges in the old cgroup when a process
# moves, so the root helper pages out the apps' existing memory directly.
python3 - "$TMP/resource-guard-helper" <<'PY' || fail "helper process_madvise wrapper is broken"
import ctypes, importlib.util, mmap, os, sys
from importlib.machinery import SourceFileLoader
loader = SourceFileLoader("raptor_guard_helper_test", sys.argv[1])
spec = importlib.util.spec_from_loader(loader.name, loader)
helper = importlib.util.module_from_spec(spec)
loader.exec_module(helper)
size = 4 * 1024 * 1024
arena = mmap.mmap(-1, size, flags=mmap.MAP_PRIVATE, prot=mmap.PROT_READ | mmap.PROT_WRITE)
arena.write(b"x" * size)
addr = ctypes.addressof(ctypes.c_char.from_buffer(arena))
ranges = helper.writable_ranges(os.getpid())
assert any(base <= addr and base + length >= addr + size for base, length in ranges), ranges[:8]
advised, error = helper.advise_process(os.getpid(), [(addr, size)])
assert error is None, error
assert advised == size, (advised, error)

class OwnGuard:
    @staticmethod
    def process_uid(pid_dir):
        return os.getuid() if os.path.isdir(pid_dir) else None

real_resident = helper.resident_writable_ranges
real_advise = helper.advise_process
# The kernel returns the advised range length even when no page leaves RAM.
# Feed a stub that advises 4 MiB while RSS drops only 2 MiB, then one that
# leaves RSS unchanged, and check that only the measured drop is freed.
snapshots = iter([
    [(0x10000000, 8 * 1024 * 1024, 4 * 1024 * 1024)],
    [(0x10000000, 8 * 1024 * 1024, 2 * 1024 * 1024)],
])
helper.resident_writable_ranges = lambda pid, proc_root=None: next(snapshots)
helper.advise_process = lambda pid, selected: (4 * 1024 * 1024, None)
advised, freed, error = helper.advise_pids(
    [os.getpid()], 2 * 1024 * 1024, os.getuid(), OwnGuard(), "/proc"
)
assert error is None, error
assert advised == 4 * 1024 * 1024, advised
assert freed == 2 * 1024 * 1024, freed
snapshots = iter([
    [(0x10000000, 8 * 1024 * 1024, 4 * 1024 * 1024)],
    [(0x10000000, 8 * 1024 * 1024, 4 * 1024 * 1024)],
])
advised, freed, error = helper.advise_pids(
    [os.getpid()], 2 * 1024 * 1024, os.getuid(), OwnGuard(), "/proc"
)
assert error is None, error
assert advised == 4 * 1024 * 1024, advised
assert freed == 0, (advised, freed)
helper.resident_writable_ranges = real_resident
helper.advise_process = real_advise
advised, freed, error = helper.advise_pids(
    [os.getpid()], size // 2, os.getuid(), OwnGuard(), "/proc"
)
assert error is None, error
assert advised > 0, (advised, error)
assert 0 <= freed <= advised, (advised, freed)
PY
ok "helper process_madvise wrapper measures freed bytes instead of advised range bytes"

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
EMPTY_PROC="$TMP/empty-proc"
mkdir -p "$TMP/run" "$EMPTY_PROC"
guard_out="$(HOME="$HOME_LOW" XDG_RUNTIME_DIR="$TMP/run" RAPTOR_TIER_FILE="$LOW_TIER" \
    RAPTOR_MEMINFO_FILE="$TMP/mem-pressure" RAPTOR_CGROUP_ROOT="$TMP/cgroup" \
    RAPTOR_PROC_ROOT="$EMPTY_PROC" RAPTOR_UID=1000 \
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
    RAPTOR_PROC_ROOT="$EMPTY_PROC" RAPTOR_UID=1000 \
    RAPTOR_RESOURCE_CONFIG="$GUARD_CFG" RAPTOR_GUARD_DRY_RUN=1 \
    python3 "$TMP/resource-guard" >/dev/null
test ! -e "$TMP/run/raptor-resource-guard.state" || fail "disabled guard must do nothing"
ok "memory guard runs only under pressure and respects its switch"

# ── Memory guard: Xfce/native apps in a stock systemd-logind session scope ───
# Stock logind keeps session-N.scope root-owned and full of desktop processes,
# so cgroup v2 does not let the unprivileged guard enable the memory controller
# or move apps out. The socket-activated root helper splits the scope first;
# after that it hands the guard the files it needs for later runs.
mark_delegated() {
    python3 - "$1" <<'PY'
import os, sys
os.setxattr(sys.argv[1], "user.delegate", b"1")
PY
}
XUID="$(id -u)"
XOTHER=$((XUID + 1))
XPROC="$TMP/xproc"
XCROOT="$TMP/xcgroup"
XSCOPE="$XCROOT/user.slice/user-$XUID.slice/session-1.scope"
XGUARD="$XSCOPE/raptor-guard"
XKEEP="$XGUARD/keep"
XAPPS="$XGUARD/apps"
mkdir -p "$XKEEP" "$XAPPS" "$EMPTY_PROC"
chmod 0755 "$XSCOPE"
mark_delegated "$XSCOPE"
printf '524288000\n' > "$XSCOPE/memory.current"
: > "$XSCOPE/memory.reclaim"
printf '501\n502\n503\n504\n' > "$XSCOPE/cgroup.procs"
: > "$XSCOPE/cgroup.subtree_control"
printf '104857600\n' > "$XKEEP/memory.current"
: > "$XKEEP/memory.reclaim"
: > "$XKEEP/cgroup.procs"
printf '83886080\n' > "$XAPPS/memory.current"
: > "$XAPPS/memory.reclaim"
: > "$XAPPS/cgroup.procs"
mkfake_proc() {
    local pid="$1" uid="$2" cg="$3" comm="$4" argv0="$5" exe="${6:-}"
    mkdir -p "$XPROC/$pid"
    printf '%s\n' "$comm" > "$XPROC/$pid/comm"
    printf '%s\0' "$argv0" > "$XPROC/$pid/cmdline"
    printf 'Name:\t%s\nUid:\t%s\t%s\t%s\t%s\n' "$comm" "$uid" "$uid" "$uid" "$uid" > "$XPROC/$pid/status"
    printf '0::%s\n' "$cg" > "$XPROC/$pid/cgroup"
    printf '100 50 10 5 0 0 0\n' > "$XPROC/$pid/statm"
    [ -z "$exe" ] || ln -s "$exe" "$XPROC/$pid/exe"
}
mkfake_proc 501 "$XUID" "/user.slice/user-$XUID.slice/session-1.scope" xfce4-session /usr/bin/xfce4-session
mkfake_proc 502 "$XUID" "/user.slice/user-$XUID.slice/session-1.scope" firefox /usr/lib/firefox/firefox /usr/lib/firefox/firefox
mkfake_proc 503 "$XUID" "/user.slice/user-$XUID.slice/session-1.scope" steamwebhelper /usr/lib/steam/steamwebhelper
mkfake_proc 504 "$XUID" "/user.slice/user-$XUID.slice/session-1.scope" gnome-terminal-server gnome-terminal-server
mkfake_proc 505 "$XOTHER" "/user.slice/user-$XOTHER.slice/session-1.scope" firefox /usr/lib/firefox/firefox
# Steam game scopes sit outside session-1.scope under the user manager. The
# colliding firefox process proves that eligible names inside a game scope are
# still ignored, and the conflicting pids/paths cannot change the split.
XGAME_PARENT="$XCROOT/user.slice/user-$XUID.slice/user@$XUID.service/app.slice"
XGAME="$XGAME_PARENT/app-steam-app108600-51610.scope"
mkdir -p "$XGAME"
printf '1073741824\n' > "$XGAME/memory.current"
: > "$XGAME/memory.reclaim"
printf '510\n511\n' > "$XGAME/cgroup.procs"
: > "$XGAME/cgroup.subtree_control"
mkfake_proc 510 "$XUID" "/user.slice/user-$XUID.slice/user@$XUID.service/app.slice/app-steam-app108600-51610.scope" ProjectZomboid64 ./ProjectZomboid64
mkfake_proc 511 "$XUID" "/user.slice/user-$XUID.slice/user@$XUID.service/app.slice/app-steam-app108600-51610.scope" firefox /usr/lib/firefox/firefox /usr/lib/firefox/firefox
mkdir -p "$XCROOT/system.slice/systemd-test.service" "$XPROC/506"
printf 'firefox\n' > "$XPROC/506/comm"
printf 'Uid:\t%s\t%s\t%s\t%s\n' "$XUID" "$XUID" "$XUID" "$XUID" > "$XPROC/506/status"
printf '0::/system.slice/systemd-test.service\n' > "$XPROC/506/cgroup"
cat > "$TMP/helper-server.py" <<'PY'
import os, socket, subprocess, sys
sock_path, helper = sys.argv[1], sys.argv[2]
try:
    os.unlink(sock_path)
except FileNotFoundError:
    pass
server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
server.bind(sock_path)
server.listen(8)
while True:
    conn, _ = server.accept()
    with conn:
        subprocess.run(
            [sys.executable, helper],
            stdin=conn.fileno(),
            stdout=conn.fileno(),
            close_fds=True,
        )
PY
HELPER_SOCK="$TMP/resource-guard-helper.sock"
RAPTOR_CGROUP_ROOT="$XCROOT" RAPTOR_PROC_ROOT="$XPROC" \
    python3 "$TMP/helper-server.py" "$HELPER_SOCK" "$TMP/resource-guard-helper" &
HELPER_SERVER_PID=$!
PIDS+=("$HELPER_SERVER_PID")
for _ in $(seq 1 50); do
    [ -S "$HELPER_SOCK" ] && break
    sleep 0.1
done
[ -S "$HELPER_SOCK" ] || fail "memory guard helper test server did not start"
XCFG="$TMP/xguard-config.json"
printf '{"memory_guard_enabled": true}\n' > "$XCFG"
run_xguard() {
    local runtime="$1" dry="$2"
    mkdir -p "$runtime"
    HOME="$HOME_LOW" XDG_RUNTIME_DIR="$runtime" RAPTOR_TIER_FILE="$LOW_TIER" \
        RAPTOR_MEMINFO_FILE="$TMP/mem-pressure" RAPTOR_CGROUP_ROOT="$XCROOT" \
        RAPTOR_PROC_ROOT="$XPROC" RAPTOR_UID="$XUID" RAPTOR_RESOURCE_CONFIG="$XCFG" \
        RAPTOR_GUARD_HELPER_SOCKET="$HELPER_SOCK" \
        RAPTOR_GUARD_DRY_RUN="$dry" python3 "$TMP/resource-guard"
}
run_xguard "$TMP/run-x-dry" 1 >/dev/null
python3 - "$TMP/run-x-dry/raptor-resource-guard.state" "$XKEEP" "$XAPPS" "$XSCOPE" "$XGAME" <<'PY' \
    || fail "shared-cgroup dry run must not isolate or reclaim"
import json, os, sys
state = json.load(open(sys.argv[1], encoding="utf-8"))
entry = next((e for e in state["scopes"] if e["scope"] == "session-1.scope"), None)
assert entry is not None and entry.get("would_isolate") is True, state
assert entry["pids"] == [502, 503], entry
assert any(p["scope"] == "app-steam-app108600-51610.scope" and p["reason"] == "steam-game" for p in state["protected_scopes"]), state
assert all(p["scope"] != "app-steam-app108600-51610.scope" for p in state["scopes"]), state
assert open(sys.argv[2] + "/cgroup.procs").read() == "", "dry run moved processes"
assert open(sys.argv[3] + "/cgroup.procs").read() == "", "dry run moved apps"
assert open(sys.argv[3] + "/memory.reclaim").read() == "", "dry run reclaimed"
assert open(sys.argv[4] + "/cgroup.procs").read().split() == ["501", "502", "503", "504"]
assert open(sys.argv[5] + "/memory.reclaim").read() == "", "dry run reclaimed the game scope"
assert not os.path.exists(sys.argv[5] + "/raptor-guard"), "dry run split the game scope"
assert open(sys.argv[5] + "/cgroup.procs").read().split() == ["510", "511"]
PY
run_xguard "$TMP/run-x" 0 >/dev/null
python3 - "$TMP/run-x/raptor-resource-guard.state" "$XSCOPE" "$XKEEP" "$XAPPS" "$XGUARD" "$XGAME" <<'PY' \
    || fail "guard helper did not split and reclaim native apps from the Xfce session scope"
import json, os, sys
state = json.load(open(sys.argv[1], encoding="utf-8"))
entries = {e["scope"]: e for e in state["scopes"]}
iso = entries.get("session-1.scope/raptor-guard/apps")
assert set(entries) == {"session-1.scope/raptor-guard/apps"}, state
assert any(p["scope"] == "app-steam-app108600-51610.scope" and p["reason"] == "steam-game" for p in state["protected_scopes"]), state
assert iso is not None, state
assert iso["reclaimed"] is True, iso
assert iso["pids"] == [502, 503], iso
assert iso["source"] == "proc", iso
assert iso["isolated_from"].endswith("/session-1.scope"), iso
assert iso["helper"] == "raptor-resource-guard-helper", iso
assert iso["advised_bytes"] == 0, iso
assert iso["freed_bytes"] == 0, iso
assert iso["target_bytes"] == 83886080, iso
assert state["reclaim_bytes"] >= iso["target_bytes"], state
assert open(sys.argv[2] + "/memory.reclaim").read() == "", "desktop session scope was reclaimed"
assert open(sys.argv[3] + "/memory.reclaim").read() == "", "desktop keep group was reclaimed"
keep_procs = open(sys.argv[3] + "/cgroup.procs").read().split()
assert "501" in keep_procs and "504" in keep_procs, keep_procs
apps_procs = open(sys.argv[4] + "/cgroup.procs").read().split()
assert "502" in apps_procs and "503" in apps_procs, apps_procs
assert "+memory" in open(sys.argv[2] + "/cgroup.subtree_control").read(), "scope controller not enabled"
assert "+memory" in open(sys.argv[5] + "/cgroup.subtree_control").read(), "guard controller not enabled"
assert int(open(sys.argv[4] + "/memory.reclaim").read()) == 83886080
assert open(sys.argv[6] + "/memory.reclaim").read() == "", "game scope was reclaimed"
assert not os.path.exists(sys.argv[6] + "/raptor-guard"), "game scope was split"
assert open(sys.argv[6] + "/cgroup.procs").read().split() == ["510", "511"]
PY
ok "privileged helper splits the Xfce session scope and guard reclaims the apps group"

# Simulate the kernel after the helper move: existing apps are now in apps and
# new apps launched by the desktop appear in keep (their old memory charges
# stay in scope/keep). With the helper alive, a new app in keep goes through
# the helper so its existing pages are paged out; later pressure calls also use
# the helper to page out resident app pages still charged to the old groups.
printf '0::%s\n' "/user.slice/user-$XUID.slice/session-1.scope/raptor-guard/apps" > "$XPROC/502/cgroup"
printf '0::%s\n' "/user.slice/user-$XUID.slice/session-1.scope/raptor-guard/apps" > "$XPROC/503/cgroup"
mkfake_proc 507 "$XUID" "/user.slice/user-$XUID.slice/session-1.scope/raptor-guard/keep" firefox /usr/lib/firefox/firefox /usr/lib/firefox/firefox
: > "$XAPPS/memory.reclaim"
run_xguard "$TMP/run-x2" 0 >/dev/null
python3 - "$TMP/run-x2/raptor-resource-guard.state" "$XAPPS" <<'PY' \
    || fail "helper path did not move and page out a newly started app from keep"
import json, sys
state = json.load(open(sys.argv[1], encoding="utf-8"))
entries = {e["scope"]: e for e in state["scopes"]}
entry = entries.get("session-1.scope/raptor-guard/apps")
assert entry is not None, state
assert entry["reclaimed"] is True, entry
assert entry["helper"] == "raptor-resource-guard-helper", entry
assert entry["pids"] == [502, 503, 507], entry
assert entry["advised_bytes"] == 0, entry
apps_procs = open(sys.argv[2] + "/cgroup.procs").read().split()
assert "507" in apps_procs, apps_procs
assert int(open(sys.argv[2] + "/memory.reclaim").read()) > 0
PY
ok "helper moves a new native app out of keep and reclaims its memory"

printf '0::%s\n' "/user.slice/user-$XUID.slice/session-1.scope/raptor-guard/apps" > "$XPROC/507/cgroup"
: > "$XAPPS/memory.reclaim"
run_xguard "$TMP/run-x3" 0 >/dev/null
python3 - "$TMP/run-x3/raptor-resource-guard.state" "$XAPPS" <<'PY' \
    || fail "guard did not ask the helper to page out already-isolated apps"
import json, sys
state = json.load(open(sys.argv[1], encoding="utf-8"))
entries = {e["scope"]: e for e in state["scopes"]}
entry = entries.get("session-1.scope/raptor-guard/apps")
assert entry is not None, state
assert entry["reclaimed"] is True, entry
assert entry["helper"] == "raptor-resource-guard-helper", entry
assert entry["pids"] == [502, 503, 507], entry
assert entry["advised_bytes"] == 0, entry
assert int(open(sys.argv[2] + "/memory.reclaim").read()) > 0
PY
ok "guard asks the helper to page out already-isolated apps on later pressure runs"

# Stop the helper and add one more app in keep. The guard must still move and
# reclaim it with the permissions the helper handed over.
mkfake_proc 508 "$XUID" "/user.slice/user-$XUID.slice/session-1.scope/raptor-guard/keep" firefox /usr/lib/firefox/firefox /usr/lib/firefox/firefox
: > "$XAPPS/memory.reclaim"
kill "$HELPER_SERVER_PID" 2>/dev/null || true
wait "$HELPER_SERVER_PID" 2>/dev/null || true
rm -f "$HELPER_SOCK"
run_xguard "$TMP/run-x4" 0 >/dev/null
python3 - "$TMP/run-x4/raptor-resource-guard.state" "$XAPPS" <<'PY' \
    || fail "guard did not move and reclaim a newly started app without the helper"
import json, sys
state = json.load(open(sys.argv[1], encoding="utf-8"))
entries = {e["scope"]: e for e in state["scopes"]}
entry = entries.get("session-1.scope/raptor-guard/apps")
assert entry is not None, state
assert entry["reclaimed"] is True, entry
assert entry["pids"] == [502, 503, 507, 508], entry
assert entry.get("helper") is None, entry
apps_procs = open(sys.argv[2] + "/cgroup.procs").read().split()
assert "508" in apps_procs, apps_procs
assert int(open(sys.argv[2] + "/memory.reclaim").read()) > 0
PY
ok "guard moves and reclaims new native apps without the helper"

# ── Memory guard: Steam app scopes outside the login session scope ───────────
# Steam keeps its client in the login session scope on Xfce and runs each game
# in its own user-manager scope under user@UID.service (app.slice or a game
# slice). The guard must reclaim the Steam client scope when a launcher starts
# it outside the session scope, and must never move, split or reclaim a game
# scope, even when a process in the game scope has an eligible name.
SPROC="$TMP/sproc"
SCROOT="$TMP/scgroup"
SAPP="$SCROOT/user.slice/user-$XUID.slice/user@$XUID.service/app.slice"
SGAME="$SAPP/app-steam-app108600-51610.scope"
SGAME_UNKNOWN="$SAPP/app-steam-unknown-12345.scope"
SGAME_WRAP="$SAPP/app-steam-108600-99999.scope"
SCLIENT_HEX="$SAPP/app-steam-a1b2c3d4e5f60718293a4b5c6d7e8f90.scope"
SCLIENT_PID="$SAPP/app-steam-12345.scope"
SFLATPAK_CLIENT="$SAPP/app-flatpak-com.valvesoftware.Steam-9201.scope"
SFLATPAK_GAME="$SAPP/app-flatpak-com.valvesoftware.Steam-9202.scope"
mkdir -p "$SPROC" "$SGAME" "$SGAME_UNKNOWN" "$SGAME_WRAP" "$SCLIENT_HEX" "$SCLIENT_PID" \
    "$SFLATPAK_CLIENT" "$SFLATPAK_GAME"
printf '1073741824\n' > "$SGAME/memory.current"
printf '52428800\n' > "$SGAME_UNKNOWN/memory.current"
printf '52428800\n' > "$SGAME_WRAP/memory.current"
printf '209715200\n' > "$SCLIENT_HEX/memory.current"
printf '104857600\n' > "$SCLIENT_PID/memory.current"
printf '104857600\n' > "$SFLATPAK_CLIENT/memory.current"
printf '209715200\n' > "$SFLATPAK_GAME/memory.current"
printf '9101\n9102\n' > "$SGAME/cgroup.procs"
printf '9103\n' > "$SGAME_UNKNOWN/cgroup.procs"
printf '9104\n' > "$SGAME_WRAP/cgroup.procs"
printf '9105\n' > "$SCLIENT_HEX/cgroup.procs"
printf '9106\n' > "$SCLIENT_PID/cgroup.procs"
printf '9201\n' > "$SFLATPAK_CLIENT/cgroup.procs"
printf '9202\n9203\n' > "$SFLATPAK_GAME/cgroup.procs"
for _dir in "$SGAME" "$SGAME_UNKNOWN" "$SGAME_WRAP" "$SCLIENT_HEX" "$SCLIENT_PID" \
    "$SFLATPAK_CLIENT" "$SFLATPAK_GAME"; do
    : > "$_dir/memory.reclaim"
    : > "$_dir/cgroup.subtree_control"
done
SCGAME_CG="/user.slice/user-$XUID.slice/user@$XUID.service/app.slice/app-steam-app108600-51610.scope"
SGAME_UNKNOWN_CG="/user.slice/user-$XUID.slice/user@$XUID.service/app.slice/app-steam-unknown-12345.scope"
SGAME_WRAP_CG="/user.slice/user-$XUID.slice/user@$XUID.service/app.slice/app-steam-108600-99999.scope"
SCLIENT_HEX_CG="/user.slice/user-$XUID.slice/user@$XUID.service/app.slice/app-steam-a1b2c3d4e5f60718293a4b5c6d7e8f90.scope"
SCLIENT_PID_CG="/user.slice/user-$XUID.slice/user@$XUID.service/app.slice/app-steam-12345.scope"
SFLATPAK_CLIENT_CG="/user.slice/user-$XUID.slice/user@$XUID.service/app.slice/app-flatpak-com.valvesoftware.Steam-9201.scope"
SFLATPAK_GAME_CG="/user.slice/user-$XUID.slice/user@$XUID.service/app.slice/app-flatpak-com.valvesoftware.Steam-9202.scope"
XPROC_SAVE="$XPROC"
XPROC="$SPROC"
mkfake_proc 9101 "$XUID" "$SCGAME_CG" ProjectZomboid64 ./ProjectZomboid64
mkfake_proc 9102 "$XUID" "$SCGAME_CG" firefox /usr/lib/firefox/firefox /usr/lib/firefox/firefox
mkfake_proc 9103 "$XUID" "$SGAME_UNKNOWN_CG" winedevice.exe /usr/lib/wine/winedevice.exe
mkfake_proc 9104 "$XUID" "$SGAME_WRAP_CG" reaper /usr/lib/pressure-vessel/bin/reaper
mkfake_proc 9105 "$XUID" "$SCLIENT_HEX_CG" steam /usr/bin/steam
mkfake_proc 9106 "$XUID" "$SCLIENT_PID_CG" steamwebhelper /usr/lib/steam/steamwebhelper
mkfake_proc 9201 "$XUID" "$SFLATPAK_CLIENT_CG" steam /usr/bin/steam
mkfake_proc 9202 "$XUID" "$SFLATPAK_GAME_CG" ProjectZomboid64 ./ProjectZomboid64
mkfake_proc 9203 "$XUID" "$SFLATPAK_GAME_CG" firefox /usr/lib/firefox/firefox /usr/lib/firefox/firefox
XPROC="$XPROC_SAVE"
run_sguard() {
    local runtime="$1" dry="$2"
    mkdir -p "$runtime"
    HOME="$HOME_LOW" XDG_RUNTIME_DIR="$runtime" RAPTOR_TIER_FILE="$LOW_TIER" \
        RAPTOR_MEMINFO_FILE="$TMP/mem-pressure" RAPTOR_CGROUP_ROOT="$SCROOT" \
        RAPTOR_PROC_ROOT="$SPROC" RAPTOR_UID="$XUID" RAPTOR_RESOURCE_CONFIG="$XCFG" \
        RAPTOR_GUARD_HELPER_SOCKET="$TMP/missing-helper.sock" \
        RAPTOR_GUARD_DRY_RUN="$dry" python3 "$TMP/resource-guard"
}
SGAME_PATHS=("$SGAME" "$SGAME_UNKNOWN" "$SGAME_WRAP" "$SFLATPAK_GAME")
SCLIENT_PATHS=("$SCLIENT_HEX" "$SCLIENT_PID" "$SFLATPAK_CLIENT")
run_sguard "$TMP/run-s-dry" 1 >/dev/null
python3 - "$TMP/run-s-dry/raptor-resource-guard.state" "${SGAME_PATHS[@]}" "${SCLIENT_PATHS[@]}" <<'PY' \
    || fail "Steam dry run must report game scopes as protected and list Steam client scopes"
import json, os, sys
state = json.load(open(sys.argv[1], encoding="utf-8"))
entries = {e["scope"]: e for e in state["scopes"]}
protected = {p["scope"]: p for p in state["protected_scopes"]}
assert set(protected) == {
    "app-steam-app108600-51610.scope",
    "app-steam-unknown-12345.scope",
    "app-steam-108600-99999.scope",
    "app-flatpak-com.valvesoftware.Steam-9202.scope",
}, protected
assert all(p["reason"] == "steam-game" and p["cgroup"].endswith("/" + p["scope"]) for p in protected.values()), protected
assert set(entries) == {
    "app-steam-a1b2c3d4e5f60718293a4b5c6d7e8f90.scope",
    "app-steam-12345.scope",
    "app-flatpak-com.valvesoftware.Steam-9201.scope",
}, entries
hex_entry = entries["app-steam-a1b2c3d4e5f60718293a4b5c6d7e8f90.scope"]
pid_entry = entries["app-steam-12345.scope"]
flatpak_entry = entries["app-flatpak-com.valvesoftware.Steam-9201.scope"]
assert hex_entry["target_bytes"] == 52428800 and hex_entry["reclaimed"] is False, hex_entry
assert pid_entry["target_bytes"] == 26214400 and pid_entry["reclaimed"] is False, pid_entry
assert flatpak_entry["target_bytes"] == 26214400 and flatpak_entry["reclaimed"] is False, flatpak_entry
for path in sys.argv[2:]:
    assert open(os.path.join(path, "memory.reclaim")).read() == "", path
    assert not os.path.exists(os.path.join(path, "raptor-guard")), path
PY
ok "Steam dry run protects game scopes and selects only the Steam client scopes"
run_sguard "$TMP/run-s" 0 >/dev/null
python3 - "$TMP/run-s/raptor-resource-guard.state" "${SGAME_PATHS[@]}" "${SCLIENT_PATHS[@]}" <<'PY' \
    || fail "guard must reclaim Steam client scopes and leave Steam game scopes untouched"
import json, os, sys
state = json.load(open(sys.argv[1], encoding="utf-8"))
entries = {e["scope"]: e for e in state["scopes"]}
protected = {p["scope"]: p for p in state["protected_scopes"]}
assert set(protected) == {
    "app-steam-app108600-51610.scope",
    "app-steam-unknown-12345.scope",
    "app-steam-108600-99999.scope",
    "app-flatpak-com.valvesoftware.Steam-9202.scope",
}, protected
assert all(p["reason"] == "steam-game" for p in protected.values()), protected
game_pids = {
    sys.argv[2]: ["9101", "9102"],
    sys.argv[3]: ["9103"],
    sys.argv[4]: ["9104"],
    sys.argv[5]: ["9202", "9203"],
}
for path, pids in game_pids.items():
    assert open(os.path.join(path, "memory.reclaim")).read() == "", path + " was reclaimed"
    assert not os.path.exists(os.path.join(path, "raptor-guard")), path + " was split"
    assert open(os.path.join(path, "cgroup.procs")).read().split() == pids, path + " cgroup.procs changed"
assert set(entries) == {
    "app-steam-a1b2c3d4e5f60718293a4b5c6d7e8f90.scope",
    "app-steam-12345.scope",
    "app-flatpak-com.valvesoftware.Steam-9201.scope",
}, entries
hex_entry = entries["app-steam-a1b2c3d4e5f60718293a4b5c6d7e8f90.scope"]
pid_entry = entries["app-steam-12345.scope"]
flatpak_entry = entries["app-flatpak-com.valvesoftware.Steam-9201.scope"]
assert hex_entry["reclaimed"] is True and hex_entry["source"] == "cgroup", hex_entry
assert hex_entry["pids"] == [9105] and hex_entry["target_bytes"] == 52428800, hex_entry
assert pid_entry["reclaimed"] is True and pid_entry["source"] == "cgroup", pid_entry
assert pid_entry["pids"] == [9106] and pid_entry["target_bytes"] == 26214400, pid_entry
assert flatpak_entry["reclaimed"] is True and flatpak_entry["source"] == "cgroup", flatpak_entry
assert flatpak_entry["pids"] == [9201] and flatpak_entry["target_bytes"] == 26214400, flatpak_entry
assert int(open(sys.argv[6] + "/memory.reclaim").read()) == 52428800
assert int(open(sys.argv[7] + "/memory.reclaim").read()) == 26214400
assert int(open(sys.argv[8] + "/memory.reclaim").read()) == 26214400
assert open(sys.argv[6] + "/cgroup.procs").read().split() == ["9105"]
assert open(sys.argv[7] + "/cgroup.procs").read().split() == ["9106"]
assert open(sys.argv[8] + "/cgroup.procs").read().split() == ["9201"]
assert state["reclaim_bytes"] == 52428800 + 26214400 + 26214400, state
PY
ok "guard reclaims Steam client scopes outside the session scope and protects game scopes"

BPROC="$TMP/bproc"
BCROOT="$TMP/bcgroup"
BSCOPE="$BCROOT/user.slice/user-$XUID.slice/session-2.scope"
mkdir -p "$BSCOPE"
printf '524288000\n' > "$BSCOPE/memory.current"
: > "$BSCOPE/memory.reclaim"
: > "$BSCOPE/cgroup.procs"
: > "$BSCOPE/cgroup.subtree_control"
XPROC_SAVE="$XPROC"
XPROC="$BPROC"
mkfake_proc 601 "$XUID" "/user.slice/user-$XUID.slice/session-2.scope" xfce4-session /usr/bin/xfce4-session
mkfake_proc 602 "$XUID" "/user.slice/user-$XUID.slice/session-2.scope" firefox /usr/lib/firefox/firefox /usr/lib/firefox/firefox
XPROC="$XPROC_SAVE"
mkdir -p "$TMP/run-b"
HOME="$HOME_LOW" XDG_RUNTIME_DIR="$TMP/run-b" RAPTOR_TIER_FILE="$LOW_TIER" \
    RAPTOR_MEMINFO_FILE="$TMP/mem-pressure" RAPTOR_CGROUP_ROOT="$BCROOT" \
    RAPTOR_PROC_ROOT="$BPROC" RAPTOR_UID="$XUID" RAPTOR_RESOURCE_CONFIG="$XCFG" \
    RAPTOR_GUARD_HELPER_SOCKET="$TMP/missing-helper.sock" \
    python3 "$TMP/resource-guard" >/dev/null
python3 - "$TMP/run-b/raptor-resource-guard.state" "$BSCOPE" <<'PY' \
    || fail "guard must leave a shared cgroup untouched and report it when no helper is available"
import json, sys
state = json.load(open(sys.argv[1], encoding="utf-8"))
entries = {e["scope"]: e for e in state["scopes"]}
entry = entries.get("session-2.scope")
assert entry is not None, state
assert entry["reclaimed"] is False, entry
assert entry["blocked"] == "shared-cgroup", entry
assert entry["pids"] == [602], entry
assert entry.get("error"), entry
assert state["reclaim_bytes"] == 0, state
assert open(sys.argv[2] + "/memory.reclaim").read() == "", "shared cgroup was reclaimed"
assert open(sys.argv[2] + "/cgroup.procs").read() == "", "shared cgroup processes were changed"
PY
ok "guard refuses to touch a shared cgroup it cannot isolate"

# Direct helper checks: a fresh scope with no memory controller enabled yet,
# plus requests that try to move another user's process or a non-app process.
HPROC="$TMP/hproc"
HCROOT="$TMP/hcgroup"
HSCOPE="$HCROOT/user.slice/user-$XUID.slice/session-3.scope"
HGUARD="$HSCOPE/raptor-guard"
mkdir -p "$HGUARD/keep" "$HGUARD/apps"
chmod 0755 "$HSCOPE"
mark_delegated "$HSCOPE"
printf '524288000\n' > "$HSCOPE/memory.current"
: > "$HSCOPE/memory.reclaim"
printf '801\n802\n806\n' > "$HSCOPE/cgroup.procs"
: > "$HSCOPE/cgroup.subtree_control"
printf '104857600\n' > "$HGUARD/keep/memory.current"
: > "$HGUARD/keep/memory.reclaim"
: > "$HGUARD/keep/cgroup.procs"
printf '52428800\n' > "$HGUARD/apps/memory.current"
: > "$HGUARD/apps/memory.reclaim"
: > "$HGUARD/apps/cgroup.procs"
mkdir -p "$HCROOT/user.slice/user-$XOTHER.slice/session-3.scope"
USCOPE="$HCROOT/user.slice/user-$XUID.slice/session-4.scope"
mkdir -p "$USCOPE"
chmod 0755 "$USCOPE"
printf '807\n' > "$USCOPE/cgroup.procs"
: > "$USCOPE/cgroup.subtree_control"
XPROC_SAVE="$XPROC"
XPROC="$HPROC"
mkfake_proc 801 "$XUID" "/user.slice/user-$XUID.slice/session-3.scope" gnome-terminal-server /usr/bin/gnome-terminal-server
mkfake_proc 802 "$XUID" "/user.slice/user-$XUID.slice/session-3.scope" firefox /usr/lib/firefox/firefox /usr/lib/firefox/firefox
mkfake_proc 803 "$XUID" "/user.slice/user-$XUID.slice/session-3.scope/raptor-guard/keep" firefox /usr/lib/firefox/firefox /usr/lib/firefox/firefox
mkfake_proc 804 "$XOTHER" "/user.slice/user-$XUID.slice/session-3.scope" firefox /usr/lib/firefox/firefox /usr/lib/firefox/firefox
mkfake_proc 805 "$XUID" "/user.slice/user-$XUID.slice/session-3.scope" gnome-terminal-server /usr/bin/gnome-terminal-server
mkfake_proc 806 "$XOTHER" "/user.slice/user-$XUID.slice/session-3.scope" firefox /usr/lib/firefox/firefox /usr/lib/firefox/firefox
mkfake_proc 807 "$XUID" "/user.slice/user-$XUID.slice/session-4.scope" firefox /usr/lib/firefox/firefox /usr/lib/firefox/firefox
XPROC="$XPROC_SAVE"
python3 - "$TMP" "$XUID" "$XOTHER" <<'PY' \
    || fail "privileged helper failed its scope split or security checks"
import json, os, socket, subprocess, sys
tmp, uid, other = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
helper = os.path.join(tmp, "resource-guard-helper")
env = os.environ.copy()
env["RAPTOR_CGROUP_ROOT"] = os.path.join(tmp, "hcgroup")
env["RAPTOR_PROC_ROOT"] = os.path.join(tmp, "hproc")
env["RAPTOR_GUARD_MODULE"] = os.path.join(tmp, "resource-guard")

def call(request):
    parent, child = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        proc = subprocess.Popen(
            [sys.executable, helper],
            stdin=child.fileno(),
            stdout=child.fileno(),
            env=env,
            close_fds=True,
        )
        child.close()
        parent.sendall((json.dumps(request) + "\n").encode())
        parent.shutdown(socket.SHUT_WR)
        chunks = []
        while True:
            chunk = parent.recv(65536)
            if not chunk:
                break
            chunks.append(chunk)
        proc.wait(timeout=15)
        return json.loads(b"".join(chunks).decode().strip() or "{}")
    finally:
        parent.close()

scope = "/user.slice/user-%d.slice/session-3.scope" % uid
seed = os.path.join(tmp, "hcgroup", "user.slice", "user-%d.slice" % uid, "session-3.scope")
guard = os.path.join(seed, "raptor-guard")
keep = os.path.join(guard, "keep")
apps = os.path.join(guard, "apps")
steam_game_scope = "/user.slice/user-%d.slice/user@%d.service/app.slice/app-steam-app108600-51610.scope" % (uid, uid)
steam_game_dir = os.path.join(tmp, "hcgroup", "user.slice", "user-%d.slice" % uid, "user@%d.service" % uid, "app.slice", "app-steam-app108600-51610.scope")
os.makedirs(steam_game_dir, exist_ok=True)
open(os.path.join(steam_game_dir, "cgroup.procs"), "w").write("802\n")
for bad in (
    {"cgroup": scope, "pids": [804], "target_bytes": 1048576},
    {"cgroup": scope, "pids": [805], "target_bytes": 1048576},
    {"cgroup": "/user.slice/user-%d.slice/session-3.scope" % other, "pids": [802], "target_bytes": 1048576},
    {"cgroup": scope + "/raptor-guard/other", "pids": [802], "target_bytes": 1048576},
    {"cgroup": steam_game_scope, "pids": [802], "target_bytes": 1048576},
):
    res = call(bad)
    assert res.get("ok") is False and res.get("error"), (bad, res)
assert not os.path.exists(os.path.join(steam_game_dir, "raptor-guard")), "helper touched a game scope"
assert open(os.path.join(steam_game_dir, "cgroup.procs")).read().split() == ["802"]
undel_scope = "/user.slice/user-%d.slice/session-4.scope" % uid
undel_dir = os.path.join(tmp, "hcgroup", "user.slice", "user-%d.slice" % uid, "session-4.scope")
res = call({"cgroup": undel_scope, "pids": [807], "target_bytes": 1048576})
assert res.get("ok") is False and "delegat" in str(res.get("error", "")), res
assert not os.path.exists(os.path.join(undel_dir, "raptor-guard"))
assert not os.path.exists(os.path.join(undel_dir, "raptor-leader"))
assert open(os.path.join(undel_dir, "cgroup.procs")).read().split() == ["807"]
assert open(os.path.join(seed, "memory.reclaim")).read() == ""
assert open(os.path.join(apps, "memory.reclaim")).read() == ""
assert open(os.path.join(keep, "cgroup.procs")).read() == ""
res = call({"cgroup": scope, "pids": [802, 803], "target_bytes": 40000000})
assert res.get("ok") is True, res
assert res["cgroup"].endswith("/session-3.scope/raptor-guard/apps"), res
assert res["reclaimed"] is True and res["reclaim_bytes"] == 40000000, res
assert res["target_bytes"] == 40000000, res
assert res["advised_bytes"] == 0, res
assert res["freed_bytes"] == 0, res
leader_procs = open(os.path.join(seed, "raptor-leader", "cgroup.procs")).read().split()
assert "806" in leader_procs, leader_procs
keep_procs = open(os.path.join(keep, "cgroup.procs")).read().split()
assert "801" in keep_procs and "802" in keep_procs, keep_procs
assert "806" not in keep_procs, keep_procs
apps_procs = open(os.path.join(apps, "cgroup.procs")).read().split()
assert apps_procs == ["802", "803"], apps_procs
assert open(os.path.join(seed, "memory.reclaim")).read() == "", "session scope was reclaimed"
assert open(os.path.join(keep, "memory.reclaim")).read() == "", "desktop group was reclaimed"
assert int(open(os.path.join(apps, "memory.reclaim")).read()) == 40000000
assert "+memory" in open(os.path.join(seed, "cgroup.subtree_control")).read()
assert "+memory" in open(os.path.join(guard, "cgroup.subtree_control")).read()
PY
ok "privileged helper validates callers and splits a root-owned session scope"

# Near-zero apps memory.current is the real stock-Xfce case right after the
# first split: old charges stay in the scope/keep groups, so reclaim depends on
# process_madvise. Stub advice to check that only measured freed bytes count
# as reclaimed, and advised bytes with no freed pages count as nothing.
python3 - "$TMP" "$XUID" "$(id -g)" <<'PY' \
    || fail "helper near-zero apps-current reclaim path is wrong"
import importlib.util, os, sys
from importlib.machinery import SourceFileLoader
tmp, uid, gid = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
root = os.path.join(tmp, "zcgroup")
proc = os.path.join(tmp, "zproc")
own = "/user.slice/user-%d.slice" % uid
scope_rel = own + "/session-5.scope"
scope = os.path.join(root, own.lstrip("/"), "session-5.scope")
guard_root = os.path.join(scope, "raptor-guard")
keep = os.path.join(guard_root, "keep")
apps = os.path.join(guard_root, "apps")
for path in (keep, apps):
    os.makedirs(path)
    open(os.path.join(path, "cgroup.procs"), "w").close()
    open(os.path.join(path, "memory.reclaim"), "w").close()
open(os.path.join(keep, "memory.current"), "w").write("104857600\n")
open(os.path.join(apps, "memory.current"), "w").write("0\n")
open(os.path.join(scope, "cgroup.procs"), "w").write("901\n902\n")
open(os.path.join(scope, "cgroup.subtree_control"), "w").close()
open(os.path.join(scope, "memory.reclaim"), "w").close()
os.chmod(scope, 0o755)
os.setxattr(scope, "user.delegate", b"1")
for pid, comm, argv0 in ((901, "xfce4-session", "/usr/bin/xfce4-session"), (902, "firefox", "/usr/lib/firefox/firefox")):
    d = os.path.join(proc, str(pid))
    os.makedirs(d)
    open(os.path.join(d, "comm"), "w").write(comm + "\n")
    open(os.path.join(d, "cmdline"), "wb").write(argv0.encode() + b"\0")
    open(os.path.join(d, "status"), "w").write(
        "Name:\t%s\nUid:\t%d\t%d\t%d\t%d\n" % (comm, uid, uid, uid, uid)
    )
    open(os.path.join(d, "cgroup"), "w").write("0::" + scope_rel + "\n")
    if pid == 902:
        os.symlink(argv0, os.path.join(d, "exe"))
os.environ["RAPTOR_CGROUP_ROOT"] = root
os.environ["RAPTOR_PROC_ROOT"] = proc
os.environ["RAPTOR_GUARD_MODULE"] = os.path.join(tmp, "resource-guard")
loader = SourceFileLoader("zhelper", os.path.join(tmp, "resource-guard-helper"))
helper = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
loader.exec_module(helper)
guard = helper.load_guard_module()
calls = []
def advise(pids, budget, user, guard_module):
    calls.append((list(pids), budget))
    return 8 * 1024 * 1024, 5 * 1024 * 1024, None
helper.advise_pids = advise
res = helper.handle_request(
    {"cgroup": scope_rel, "pids": [902], "target_bytes": 20 * 1024 * 1024},
    uid, gid, guard,
)
assert res["ok"] is True, res
assert res["reclaimed"] is True, res
assert res["advised_bytes"] == 8 * 1024 * 1024, res
assert res["freed_bytes"] == 5 * 1024 * 1024, res
assert res["target_bytes"] == 5 * 1024 * 1024, res
assert res["reclaim_bytes"] == 5 * 1024 * 1024, res
assert calls and calls[0][0] == [902], calls
assert open(os.path.join(apps, "memory.reclaim")).read() == "", "cgroup budget reused after process advice"
assert open(os.path.join(scope, "memory.reclaim")).read() == ""
assert "902" in open(os.path.join(apps, "cgroup.procs")).read().split()
helper.advise_pids = lambda pids, budget, user, guard_module: (
    8 * 1024 * 1024, 0, None,
)
res = helper.handle_request(
    {"cgroup": scope_rel, "pids": [], "target_bytes": 20 * 1024 * 1024},
    uid, gid, guard,
)
assert res["ok"] is True, res
assert res["reclaimed"] is False, res
assert res["target_bytes"] == 0 and res["reclaim_bytes"] == 0, res
assert res["advised_bytes"] == 8 * 1024 * 1024, res
assert res["freed_bytes"] == 0, res
assert open(os.path.join(apps, "memory.reclaim")).read() == "", "reclaimed with no freed pages"
# With charges in the apps group, memory.reclaim takes the budget left after
# measured freed bytes (20 MiB - 5 MiB), not after advised range bytes.
open(os.path.join(apps, "memory.current"), "w").write("31457280\n")
helper.advise_pids = lambda pids, budget, user, guard_module: (
    8 * 1024 * 1024, 5 * 1024 * 1024, None,
)
res = helper.handle_request(
    {"cgroup": scope_rel, "pids": [], "target_bytes": 20 * 1024 * 1024},
    uid, gid, guard,
)
assert res["ok"] is True, res
assert res["reclaimed"] is True, res
assert res["advised_bytes"] == 8 * 1024 * 1024, res
assert res["freed_bytes"] == 5 * 1024 * 1024, res
assert res["target_bytes"] == 20 * 1024 * 1024, res
assert res["reclaim_bytes"] == 20 * 1024 * 1024, res
assert int(open(os.path.join(apps, "memory.reclaim")).read()) == 15 * 1024 * 1024
PY
ok "helper measures freed bytes and reports no reclaim when no pages are freed"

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

# ── Game launch-option hints scale heap caps with the RAM tier ───────────────
check_hints() {
    local dir="$1" tier="$2" xmx="$3" gc="$4"
    grep -Fq "RAM tier: $tier," "$dir/zomboid-launch-options.txt" \
        || fail "Zomboid hint does not name the $tier RAM tier"
    test "$(grep -oE -- '-Xmx[0-9]+m' "$dir/zomboid-launch-options.txt" | sort -u)" = "-Xmx${xmx}m" \
        || fail "Zomboid heap must be -Xmx${xmx}m on the $tier tier"
    grep -Fq -- '-Xms512m' "$dir/zomboid-launch-options.txt" || fail "Zomboid hint lost -Xms512m"
    grep -Fq -- '-XX:+UseG1GC' "$dir/zomboid-launch-options.txt" || fail "Zomboid hint lost its GC flags"
    grep -Fq "RAM tier: $tier," "$dir/unturned-launch-options.txt" \
        || fail "Unturned hint does not name the $tier RAM tier"
    test "$(grep -oE -- '-gc.maxreserved [0-9]+' "$dir/unturned-launch-options.txt" | sort -u)" = "-gc.maxreserved $gc" \
        || fail "Unturned GC cap must be -gc.maxreserved $gc on the $tier tier"
    grep -Fq -- '-force-vulkan' "$dir/unturned-launch-options.txt" || fail "Unturned hint lost its flags"
}
for spec in "low:3900:1536:128" "medium:7900:3072:256" "high:15800:4096:512"; do
    IFS=: read -r tier mb xmx gc <<<"$spec"
    printf 'ram_mb=%s\nram_tier=%s\nlow_memory=1\n' "$mb" "$tier" > "$TMP/tier-$tier"
    out="$TMP/launch-$tier"
    RAPTOR_TIER_FILE="$TMP/tier-$tier" RAPTOR_LAUNCH_OPTIONS_DIR="$out" \
        bash "$TMP/game-launch-options" || fail "game launch-option generator failed for $tier"
    check_hints "$out" "$tier" "$xmx" "$gc"
done
if grep -Fq -- '-Xmx4096m' "$TMP/launch-low/zomboid-launch-options.txt" \
    || grep -Fq -- '-Xmx4096m' "$TMP/launch-medium/zomboid-launch-options.txt"; then
    fail "4 GB and 8 GB machines must not get the 4 GB heap recommendation"
fi
# Without a tier file the generator asks the shared resource detector, so the
# RAM thresholds have one owner.
for spec in "mem-4g:low:1536:128" "mem-8g:medium:3072:256" "mem-16g:high:4096:512"; do
    IFS=: read -r mem tier xmx gc <<<"$spec"
    out="$TMP/launch-fallback-$tier"
    RAPTOR_TIER_FILE="$TMP/missing-tier" RAPTOR_RESOURCE_TIER_BIN="$TMP/resource-tier" \
        RAPTOR_MEMINFO_FILE="$TMP/$mem" RAPTOR_PCI_ROOT="$TMP/pci-intel" \
        RAPTOR_DRM_ROOT="$TMP/drm-amd" RAPTOR_LAUNCH_OPTIONS_DIR="$out" \
        bash "$TMP/game-launch-options" \
        || fail "game launch-option generator fallback failed for $mem"
    check_hints "$out" "$tier" "$xmx" "$gc"
done
# A tier file without a trailing newline is read, and a missing tier source
# falls back to the middle tier instead of the 4 GB heap.
printf 'ram_tier=low' > "$TMP/tier-no-newline"
RAPTOR_TIER_FILE="$TMP/tier-no-newline" RAPTOR_LAUNCH_OPTIONS_DIR="$TMP/launch-no-newline" \
    bash "$TMP/game-launch-options" || fail "generator rejected a tier file without a newline"
check_hints "$TMP/launch-no-newline" low 1536 128
RAPTOR_TIER_FILE="$TMP/missing-tier" RAPTOR_RESOURCE_TIER_BIN="$TMP/missing-tier-bin" \
    RAPTOR_LAUNCH_OPTIONS_DIR="$TMP/launch-default" bash "$TMP/game-launch-options" \
    || fail "generator failed without a tier source"
check_hints "$TMP/launch-default" medium 3072 256
# Boot path: raptor-resource-detect writes the tier file, then runs the
# generator. Run a path-substituted copy in a temp tree to prove the order.
mkdir -p "$TMP/binhook" "$TMP/boot-run"
cp "$TMP/resource-tier" "$TMP/binhook/resource-tier"
cp "$TMP/game-launch-options" "$TMP/binhook/game-launch-options"
chmod +x "$TMP/binhook"/*
extract /usr/lib/raptor/raptor-resource-detect "$TMP/resource-detect" "$SOURCE"
sed -e "s|/run/raptor|$TMP/boot-run|g" \
    -e "s|/etc/environment.d|$TMP/boot-env|g" \
    -e "s|/home/|$TMP/boot-homes/|g" \
    -e "s|/root|$TMP/boot-root|g" \
    -e "s|/usr/lib/raptor|$TMP/binhook|g" \
    "$TMP/resource-detect" > "$TMP/resource-detect-test"
RAPTOR_MEMINFO_FILE="$TMP/mem-4g" RAPTOR_PCI_ROOT="$TMP/pci-intel" \
    RAPTOR_DRM_ROOT="$TMP/drm-amd" RAPTOR_TIER_FILE="$TMP/boot-run/resource-tier" \
    RAPTOR_LAUNCH_OPTIONS_DIR="$TMP/boot-hints" \
    bash "$TMP/resource-detect-test" || fail "resource detector boot hook failed"
grep -qx 'ram_tier=low' "$TMP/boot-run/resource-tier" \
    || fail "boot detector did not write the low RAM tier"
check_hints "$TMP/boot-hints" low 1536 128
ok "game launch-option hints scale heap caps with the RAM tier"

echo "Resource-aware subsystem checks passed."
