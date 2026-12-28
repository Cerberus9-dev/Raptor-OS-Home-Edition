#!/bin/bash
set -euo pipefail

# Raptor Wine keeps the ordinary Wine setup intact. The system "wine"
# command, default ~/.wine prefix, winecfg, wineboot, wineserver and winetricks
# remain the primary interface. Raptor adds simple desktop integration and an
# optional Proton path for games that benefit from Proton's runtime/patches.

# Wine may not be in the base image any more, it can come from the firstboot
# App Picker instead. The wrappers below check for Wine when they run and
# tell the user how to install it, so only warn here and keep building.
mkdir -p /usr/lib/raptor
cat <<'WINECOMMON' > /usr/lib/raptor/wine-common.sh
# Shared Wine discovery for Raptor Wine tools. There is one detector so the
# manager, doctor, launcher and Raptor Wine never disagree about whether Wine
# is installed.
raptor_flatpak_has_wine() {
  local user_data="${XDG_DATA_HOME:-${HOME:-}/.local/share}"
  if command -v flatpak >/dev/null 2>&1; then
    flatpak info org.winehq.Wine >/dev/null 2>&1 && return 0
    flatpak info --user org.winehq.Wine >/dev/null 2>&1 && return 0
  fi
  [[ -d "$user_data/flatpak/app/org.winehq.Wine" ]] && return 0
  [[ -d "/var/lib/flatpak/app/org.winehq.Wine" ]] && return 0
  return 1
}

raptor_find_wine() {
  local c
  # Native Wine on PATH.
  for c in wine wine64 wine-stable wine8 wine-core wine64-8 wine64-unstable; do
    if command -v "$c" >/dev/null 2>&1; then
      RAPTOR_WINE_KIND="native"
      RAPTOR_WINE_BIN="$(command -v "$c")"
      return 0
    fi
  done
  # Native Wine at common filesystem locations, including the versioned
  # prefixes used by WineHQ packages and /usr/lib64/wine.
  for c in /usr/bin/wine /usr/bin/wine64 /usr/bin/wine-stable /usr/bin/wine8 \
           /usr/bin/wine-core /usr/games/wine "${HOME:-}/.local/bin/wine" \
           /opt/wine/bin/wine /opt/wine-stable/bin/wine /opt/wine-staging/bin/wine \
           /opt/wine-devel/bin/wine /usr/lib/wine/wine /usr/lib64/wine/wine \
           /usr/lib64/wine/wine64; do
    if [[ -n "$c" && -x "$c" ]]; then
      RAPTOR_WINE_KIND="native"
      RAPTOR_WINE_BIN="$c"
      return 0
    fi
  done
  # Any other WineHQ side-by-side directory, for example /opt/wine-10.0.
  for c in /opt/wine*/bin/wine; do
    if [[ -x "$c" ]]; then
      RAPTOR_WINE_KIND="native"
      RAPTOR_WINE_BIN="$c"
      return 0
    fi
  done
  # Flatpak Wine. Check both the system and the per-user installation: the
  # App Picker and the auto-install use --user, so a bare `flatpak info`
  # reported a user-installed Wine as missing. Also accept the on-disk app
  # folder when the Flatpak CLI is slow or unavailable.
  if raptor_flatpak_has_wine; then
    RAPTOR_WINE_KIND="flatpak"
    RAPTOR_WINE_BIN="flatpak"
    return 0
  fi
  return 1
}

# Wrappers call this when they only need to know yes/no and the single entry
# point that every Raptor Wine tool uses.
raptor_wine_bin() {
  raptor_find_wine || return 1
  printf '/usr/bin/raptor-wine-bin'
}

# True when a staged rpm-ostree deployment includes Wine; the App Picker
# layers Wine as an RPM, which only becomes available after a reboot.
raptor_wine_pending_reboot() {
  command -v rpm-ostree >/dev/null 2>&1 || return 1
  if command -v python3 >/dev/null 2>&1; then
    if rpm-ostree status --json 2>/dev/null | python3 -c '
import json, sys
try:
    deps = json.load(sys.stdin).get("deployments", [])
except Exception:
    sys.exit(1)
for item in deps:
    if item.get("booted"):
        continue
    if not item.get("staged") and not item.get("staged-deployment"):
        continue
    for name in (item.get("requested-packages") or []):
        if name == "wine" or name.startswith("wine-"):
            sys.exit(0)
sys.exit(1)
' >/dev/null 2>&1; then
      return 0
    fi
  fi
  rpm-ostree status 2>/dev/null | awk 'BEGIN{RS=""} /State: staged/ {print}' \
    | grep -Eq '(^|[[:space:]])wine(-[^[:space:]]*)?([[:space:]]|$)'
}

# Make sure Wine is usable. Return codes:
#   0 ready, 2 installed but a reboot is needed, 1 not installed / install failed.
# On failure or reboot-pending, RAPTOR_WINE_ENSURE_DETAIL explains it in plain
# language for the CLI and for kdialog/zenity dialogs.
raptor_wine_ensure() {
  RAPTOR_WINE_ENSURE_DETAIL=""
  if raptor_wine_bin >/dev/null 2>&1; then
    return 0
  fi
  if raptor_wine_pending_reboot; then
    RAPTOR_WINE_ENSURE_DETAIL="Wine is installed, but your system needs a reboot to finish installing it. Reboot, then try again."
    return 2
  fi
  if command -v flatpak >/dev/null 2>&1; then
    local log_dir="${XDG_STATE_HOME:-$HOME/.local/state}/raptor"
    local log_file="$log_dir/wine-install.log"
    local tail_line
    mkdir -p "$log_dir" 2>/dev/null || true
    echo "Raptor Wine: Wine not found; installing the Wine Flatpak (this can take a few minutes)..." >&2
    if command -v notify-send >/dev/null 2>&1; then
      notify-send --app-name="Raptor OS" --icon=wine "Installing Wine" \
        "Wine was not found. Raptor OS is installing the Wine Flatpak now." >/dev/null 2>&1 || true
    fi
    {
      echo "--- Raptor Wine auto-install ---"
      flatpak remote-add --user --if-not-exists flathub \
        https://dl.flathub.org/repo/flathub.flatpakrepo 2>&1 || true
      flatpak install --user -y --noninteractive flathub org.winehq.Wine 2>&1
    } >>"$log_file" 2>&1 || true
    if raptor_wine_bin >/dev/null 2>&1; then
      echo "Raptor Wine: Flatpak Wine installed." >&2
      return 0
    fi
    if raptor_wine_pending_reboot; then
      RAPTOR_WINE_ENSURE_DETAIL="Wine is installed, but your system needs a reboot to finish installing it. Reboot, then try again."
      return 2
    fi
    tail_line="$(tail -n 2 "$log_file" 2>/dev/null | tr '\n' ' ' | cut -c1-200)"
    RAPTOR_WINE_ENSURE_DETAIL="Wine isn't installed. Raptor OS tried to install it automatically, but that failed.${tail_line:+ ($tail_line)} Check your internet connection, or install Wine from the Raptor App Picker, then try again. Details: $log_file"
    return 1
  fi
  RAPTOR_WINE_ENSURE_DETAIL="Wine isn't installed. Install Wine from the Raptor App Picker, then try again."
  return 1
}
WINECOMMON
chmod 0644 /usr/lib/raptor/wine-common.sh

. /usr/lib/raptor/wine-common.sh
if ! raptor_find_wine; then
  echo "RAPTOR_WINE_WARNING: Wine is not installed in this image; the Raptor Wine wrappers will ask the user to install it from the App Picker." >&2
fi
cat <<'WINEBIN' > /usr/bin/raptor-wine-bin
#!/usr/bin/env bash
set -euo pipefail
# Single wine entry point used by all Raptor Wine wrappers. The shared
# detector resolves native wine (including WineHQ's /opt/wine-* builds) and
# Flatpak's org.winehq.Wine so an installed wine is never reported missing.
. /usr/lib/raptor/wine-common.sh
if raptor_find_wine; then
  if [[ "$RAPTOR_WINE_KIND" == "flatpak" ]]; then
    exec flatpak run org.winehq.Wine "$@"
  fi
  exec "$RAPTOR_WINE_BIN" "$@"
fi
echo "Raptor Wine: no Wine installation found (native wine or Flatpak org.winehq.Wine)." >&2
exit 1
WINEBIN
chmod 0755 /usr/bin/raptor-wine-bin

cat <<'WINE' > /usr/bin/raptor-wine
#!/usr/bin/env bash
set -euo pipefail

# Resolve a usable Wine binary. Falls back from `wine` to wine64 / wine-stable
# and a few common install locations, so an installed Wine that isn't first on
# PATH (or is named wine64/wine-stable) isn't misreported as "not installed".
. /usr/lib/raptor/wine-common.sh

# Wine may come from the App Picker, so it may not be in this image yet.
# raptor_wine_ensure auto-installs Flatpak Wine (adding Flathub if needed),
# reports a staged RPM install that needs a reboot, and logs install details.
wine_status=0
raptor_wine_ensure || wine_status=$?
if [ "$wine_status" -ne 0 ]; then
  echo "Raptor Wine: ${RAPTOR_WINE_ENSURE_DETAIL:-Wine could not be started.}" >&2
  echo "Checked: wine, wine64, wine-stable, wine8, wine-core in PATH, /usr/bin, /usr/games, ~/.local/bin, /opt/wine*/bin, /usr/lib*/wine and Flatpak org.winehq.Wine." >&2
  echo "Install Wine from the Raptor App Picker, or enable Flatpak and try again." >&2
  exit 1
fi

# A Wine prefix is the folder that holds the fake C: drive and the Windows
# registry (drive_c, system.reg). If it is missing, Wine builds a fresh one
# on its own, that is normal the first time. If it is there but broken
# (the C: drive or registry is gone), Wine just crashes, so spot that here
# and offer to start over instead of crashing.
raptor_check_wine_prefix() {
  local prefix="${WINEPREFIX:-$HOME/.wine}"
  [[ -d "$prefix" ]] || return 0
  # A healthy prefix always has a C: drive and a registry.
  [[ -d "$prefix/drive_c" && -f "$prefix/system.reg" ]] && return 0
  # Leave a prefix alone while another program is still using it: a prefix
  # being built right now can look broken for a moment, and moving it aside
  # mid-build would make things worse. A program using the default prefix
  # has no WINEPREFIX in its environment, so also check what it is running.
  local proc pid comm env_entry
  for proc in /proc/[0-9]*; do
    pid="${proc##*/}"
    [[ "$pid" == "$BASHPID" || "$pid" == "$PPID" ]] && continue
    [[ -r "$proc/environ" ]] || continue
    comm=""
    [[ -r "$proc/comm" ]] && IFS= read -r comm < "$proc/comm" || true
    if [[ -z "${WINEPREFIX:-}" ]]; then
      case "$comm" in
        wine|wine-preloader|wineserver|wineboot)
          echo "Raptor Wine: your Wine prefix ($prefix) looks incomplete, but another Wine program is running right now, so it was left alone." >&2
          return 0
          ;;
      esac
    fi
    # Note: the message is printed after the loop, not inside it, anything
    # the loop body writes to stderr is swallowed by the 2>/dev/null below,
    # so the match is remembered in a flag instead.
    local in_use=0
    while IFS= read -r -d '' env_entry; do
      if [[ "$env_entry" == "WINEPREFIX=$prefix" ]]; then
        in_use=1
        break
      fi
    done 2>/dev/null < "$proc/environ" || true
    if (( in_use )); then
      echo "Raptor Wine: your Wine prefix ($prefix) looks incomplete, but another program is using it right now, so it was left alone." >&2
      return 0
    fi
  done
  local backup="$prefix.broken-$(date +%Y%m%d-%H%M%S)"
  if [[ -t 0 ]]; then
    printf 'Raptor Wine: your Wine prefix (%s) looks broken, its Windows drive or registry is missing.\n' "$prefix" >&2
    printf 'Recreate it from scratch? The old prefix will be moved aside to %s, not deleted. [y/N] ' "$backup" >&2
    local answer=""
    IFS= read -r answer || true
    case "${answer,,}" in
      y|yes) ;;
      *)
        echo "Raptor Wine: leaving the prefix as it is. To fix it yourself, move $prefix out of the way and run Wine again, it will build a fresh prefix." >&2
        return 1
        ;;
    esac
  else
    # No terminal to ask in (for example a double-click in the file manager):
    # move the broken prefix aside and let Wine build a fresh one, and say so.
    echo "Raptor Wine: your Wine prefix ($prefix) looks broken, so it was moved aside to $backup and a fresh one will be created." >&2
  fi
  mv -- "$prefix" "$backup" || {
    echo "Raptor Wine: could not move the broken prefix ($prefix) out of the way. Check the folder's permissions and try again." >&2
    return 1
  }
}
raptor_check_wine_prefix || exit 1

if [[ $# -eq 0 ]]; then
  exec /usr/bin/raptor-wine-bin
fi

first="$1"
case "${first,,}" in
  *.msi)
    shift
    exec /usr/bin/raptor-wine-bin msiexec /i "$first" "$@"
    ;;
  *.lnk)
    # A .lnk is a Windows shortcut, not an executable. Let Wine resolve it so
    # shortcuts copied out of a prefix still open their target with the right
    # working directory, instead of failing with "not a valid Win32 application".
    shift
    exec /usr/bin/raptor-wine-bin start /unix "$first" "$@"
    ;;
  *.exe|*.com|*.bat)
    exec /usr/bin/raptor-wine-bin "$@"
    ;;
  *)
    # Preserve Wine's normal command semantics for winecfg, wineboot,
    # regedit, control, arbitrary commands, and caller-supplied options.
    exec /usr/bin/raptor-wine-bin "$@"
    ;;
esac
WINE
chmod 0755 /usr/bin/raptor-wine

cat <<'PROTON' > /usr/bin/raptor-wine-proton
#!/usr/bin/env bash
set -euo pipefail

if [[ $# -eq 0 || "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  cat <<'HELP'
Raptor Proton, Proton-powered Windows games and applications.

Usage:
  raptor-wine-proton program.exe [arguments...]
  RAPTOR_WINE_GAME_ID=my-game raptor-wine-proton game.exe

Raptor Proton uses UMU and the Steam Linux Runtime without requiring the
Steam client. Installed programs can be added to the application menu.

A new program gets its own prefix under ~/Games/umu, named from its
executable. Set RAPTOR_WINE_GAME_ID (or GAMEID) to choose the name. An
existing shared umu-default prefix is reused so upgrades keep their saves.

Diagnostics: raptor-wine-doctor
HELP
  [[ $# -gt 0 ]] || exit 0
fi

# Self-test: exercise the Vulkan parsing/renderer decision with fixtures and
# exit without launching anything or needing UMU. Used by image validation
# and by raptor-wine-doctor.
if [[ "${1:-}" == "--self-test" ]]; then
  # Pure helpers (defined here so the self-test runs before the UMU/target
  # checks that follow).
  raptor_highest_vulkan() { grep -oE '[0-9]+\.[0-9]+' | sort -V | tail -n 1; }
  raptor_classify_renderer() {
    local override="$1" vulkan="$2"
    case "$override" in
      wined3d|dxvk) printf '%s' "$override"; return 0 ;;
      auto|"") ;;
      *) override="auto" ;;
    esac
    # DXVK 2.x needs Vulkan 1.3; anything older (or unknown) uses wined3d.
    # Compare major.minor numerically so "1.2.175" and "1.3" are handled.
    local major minor
    major="$(printf '%s' "$vulkan" | grep -oE '^[0-9]+' | head -n1)"
    minor="$(printf '%s' "$vulkan" | grep -oE '^[^.]+\.[0-9]+' | grep -oE '[0-9]+$')"
    if [[ -n "$major" && -n "$minor" ]] && (( major > 1 || (major == 1 && minor >= 3) )); then
      printf 'dxvk'
    else
      printf 'wined3d'
    fi
  }
  fail=0
  check() {
    if [[ "$1" != "$2" ]]; then echo "  FAIL: $3 (expected '$1', got '$2')" >&2; fail=1
    else echo "  ok: $3"; fi
  }
check "wined3d" "$(raptor_classify_renderer auto 1.2.175)" "Vulkan 1.2.175 -> wined3d"
  check "wined3d" "$(raptor_classify_renderer auto 1.2)" "Vulkan 1.2 -> wined3d"
  check "dxvk" "$(raptor_classify_renderer auto 1.3.280)" "Vulkan 1.3.280 -> dxvk"
  check "dxvk" "$(raptor_classify_renderer auto 1.3)" "Vulkan 1.3 -> dxvk"
  check "wined3d" "$(raptor_classify_renderer auto '')" "no Vulkan -> wined3d"
  check "dxvk" "$(raptor_classify_renderer dxvk 1.2.175)" "explicit dxvk wins"
  check "wined3d" "$(raptor_classify_renderer wined3d 1.3.280)" "explicit wined3d wins"
  check "1.3" "$(printf 'apiVersion = 1.1.0\napiVersion = 1.3.280\n' | raptor_highest_vulkan)" "highest of 1.1/1.3 -> 1.3"
  check "1.3" "$(printf '"api_version": "1.2.175"\n"api_version": "1.3.266"\n' | raptor_highest_vulkan)" "highest ICD -> 1.3"
  exit "$fail"
fi

# UMU comes with the Wine picker entry now, so it may not be here yet.
# Say so plainly instead of failing with "umu-run: command not found".
command -v umu-run >/dev/null 2>&1 || {
  echo "Raptor Proton: UMU (the Proton runner) isn't installed yet." >&2
  echo "Open the Raptor App Picker and install Wine, then try again." >&2
  exit 1
}

target="${1:-}"
shift || true
[[ -n "$target" && -f "$target" ]] || {
  if [[ -n "$target" ]]; then
    echo "Raptor Proton: could not find the Windows program '$target', check the file name and try again." >&2
  else
    echo "Raptor Proton: no Windows program was given. Run it as: raptor-wine-proton program.exe" >&2
  fi
  exit 2
}

# UMU turns GAMEID into a directory name, so reject path separators and
# shell-hostile characters instead of letting a typo create or use an
# unexpected prefix. An explicit WINEPREFIX still wins for existing setups.
#
# New setups get one prefix per program, named from the executable. An
# existing shared umu-default prefix is kept for compatibility, so upgrading
# Raptor does not strand an already-installed game and its saves.
game_id="${RAPTOR_WINE_GAME_ID:-${GAMEID:-}}"
if [[ -z "$game_id" ]]; then
  if [[ -n "${WINEPREFIX:-}" ]]; then
    # The caller chose the prefix explicitly; keep UMU's app ID stable instead
    # of inventing one that does not match that folder.
    game_id="umu-default"
  elif [[ -d "$HOME/Games/umu/umu-default/drive_c" ]]; then
    game_id="umu-default"
  else
    slug="$(basename -- "$target")"
    slug="${slug%.*}"
    slug="${slug//[^A-Za-z0-9._-]/-}"
    slug="${slug#-}"
    slug="${slug%-}"
    [[ -n "$slug" ]] || slug="game"
    game_id="raptor-${slug:0:48}"
  fi
fi
if [[ ! "$game_id" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]]; then
  echo "Raptor Proton: GAMEID must be 1-64 safe characters; using umu-default." >&2
  game_id="umu-default"
fi
export GAMEID="$game_id"
export WINEPREFIX="${WINEPREFIX:-$HOME/Games/umu/$GAMEID}"
[[ -z "${RAPTOR_WINE_STORE:-}" ]] || export STORE="$RAPTOR_WINE_STORE"
[[ -z "${RAPTOR_WINE_PROTONPATH:-}" ]] || export PROTONPATH="$RAPTOR_WINE_PROTONPATH"

# Capture UMU's useful startup diagnostics in the Raptor per-launch log.
export UMU_LOG="${UMU_LOG:-1}"
if [[ "${RAPTOR_WINE_DEBUG:-0}" == "1" ]]; then
  export UMU_LOG=1
  export PROTON_LOG=1
fi
if [[ "${WINEDEBUG:-}" == "-all" ]]; then
  export WINEDEBUG="-all,+err"
fi

# Pick the graphics path for this machine's GPU.
#
# The Proton builds UMU downloads ship DXVK 2.x and VKD3D-Proton, which need
# Vulkan 1.3. Older graphics cards top out at Vulkan 1.2, Kepler (GTX 780)
# and old AMD and Intel parts, and DXVK 2.x just fails there. On those cards
# Wine's own OpenGL renderer (wined3d) still works, so use that instead.
# On Vulkan 1.3+ cards nothing changes: the normal Proton path runs as before.
#
# How the version is found, in order:
#   1. vulkaninfo, when it is installed, it asks the driver for each GPU's
#      real Vulkan version, which is the reliable answer.
#   2. The Vulkan version each installed driver reports in its ICD file
#      (/usr/share/vulkan/icd.d/*.json). That is the version the driver
#      claims; on some cards the hardware caps it lower than the driver
#      claims, so it is only a fallback when vulkaninfo is missing.
# If neither is available the version is unknown, which means no Vulkan
# driver was found at all, DXVK cannot work then, so wined3d is used.
# RAPTOR_WINE_RENDERER overrides the automatic choice: auto (the default),
# wined3d (always use Wine's OpenGL renderer) or dxvk (always use the
# normal Proton/DXVK path).
raptor_vulkan_version() {
  local version=""
  if command -v vulkaninfo >/dev/null 2>&1; then
    # vulkaninfo --summary prints one "apiVersion = 1.3.280" line per GPU.
    # Take the highest: a machine can have an older integrated GPU next to
    # a newer discrete one, and games use the newer card.
    version="$(vulkaninfo --summary 2>/dev/null \
      | grep -oE 'apiVersion[[:space:]]*=[[:space:]]*[0-9]+\.[0-9]+' \
      | grep -oE '[0-9]+\.[0-9]+$' | sort -V | tail -n 1)"
  fi
  if [[ -z "$version" ]]; then
    # Each ICD file reports its driver version as "api_version" : "1.2.175".
    # Gather every one and take the highest, the same way as above.
    version="$(grep -hoE '"api_version"[[:space:]]*:[[:space:]]*"[0-9]+\.[0-9]+' \
      /usr/share/vulkan/icd.d/*.json /etc/vulkan/icd.d/*.json \
      "$HOME"/.local/share/vulkan/icd.d/*.json 2>/dev/null \
      | grep -oE '[0-9]+\.[0-9]+$' | sort -V | tail -n 1)"
  fi
  printf '%s' "$version"
}

renderer="${RAPTOR_WINE_RENDERER:-auto}"
case "$renderer" in
  auto|wined3d|dxvk) ;;
  *)
    echo "Raptor Proton: RAPTOR_WINE_RENDERER is set to '$renderer', which is not one of auto, wined3d or dxvk, using auto." >&2
    renderer="auto"
    ;;
esac
if [[ "$renderer" == "auto" ]]; then
  vulkan_version="$(raptor_vulkan_version)"
  renderer="$(raptor_classify_renderer auto "$vulkan_version")"
  if [[ -z "$vulkan_version" ]]; then
    echo "Raptor Proton: no Vulkan driver was found on this system, so the game will run with Wine's OpenGL renderer instead of DXVK. If your card does support Vulkan, run with RAPTOR_WINE_RENDERER=dxvk to use the normal Proton path."
  elif [[ "$renderer" == "wined3d" ]]; then
    echo "Raptor Proton: this graphics card only supports Vulkan $vulkan_version, so the game will run with Wine's OpenGL renderer instead of DXVK. Some newer games may run slower or not at all, that is a limit of the graphics card, not the game."
  fi
fi
if [[ "$renderer" == "wined3d" ]]; then
  # wined3d handles Direct3D 9/10/11 through OpenGL; keep VKD3D-Proton
  # (Direct3D 12, also Vulkan 1.3-only) off as well.
  export PROTON_USE_WINED3D=1
  export PROTON_NO_D3D12=1
fi

target="$(realpath -e -- "$target")"
target_dir="$(dirname "$target")"
target_name="$(basename "$target")"
# UMU 1.4 has a reported path-handling regression for absolute EXE paths.
# Launch from the executable directory with a relative target, and explicitly
# expose non-home locations to pressure-vessel for removable/external drives.
case "$target_dir/" in
  "$HOME/"*) ;;
  *)
    export STEAM_COMPAT_LIBRARY_PATHS="${STEAM_COMPAT_LIBRARY_PATHS:+$STEAM_COMPAT_LIBRARY_PATHS:}$target_dir"
    ;;
esac
cd "$target_dir"
target="./$target_name"

# UMU stores its Steam Linux Runtime in ~/.local/share/umu. Reuse the cached
# runtime between checks, but leave automatic updates enabled at least daily.
# The initial runtime and Proton downloads are still required on first launch.
state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/raptor"
mkdir -p "$state_dir"
chmod 700 "$state_dir"
runtime_stamp="$state_dir/umu-runtime-last-check"
now="$(date +%s)"
runtime_is_fresh=0
if [[ -d "$HOME/.local/share/umu" && -s "$runtime_stamp" ]]; then
  last="$(cat "$runtime_stamp" 2>/dev/null || true)"
  if [[ "$last" =~ ^[0-9]+$ ]] && (( now >= last && now - last < 86400 )); then
    runtime_is_fresh=1
  fi
fi

# UMU owns the Proton toolchain for this prefix. Never call the host Wine
# wineserver here: it may be a different version from the Proton prefix.
# Ignore this launcher and its parent, then preserve any other app sharing the
# same prefix. The quoted installer heredoc keeps these expansions literal
# until the generated helper is executed.
cleanup_idle_wineserver() {
  local proc pid comm env_entry
  for proc in /proc/[0-9]*; do
    pid="${proc##*/}"
    [[ "$pid" == "$BASHPID" || "$pid" == "$PPID" ]] && continue
    [[ -r "$proc/environ" ]] || continue
    comm=""
    [[ -r "$proc/comm" ]] && IFS= read -r comm < "$proc/comm" || true
    [[ "$comm" == "wineserver" ]] && continue
    while IFS= read -r -d '' env_entry; do
      if [[ "$env_entry" == "WINEPREFIX=$WINEPREFIX" ]]; then
        return 0
      fi
    done 2>/dev/null < "$proc/environ" || true
  done
  WINEPREFIX="$WINEPREFIX" GAMEID="$GAMEID" UMU_RUNTIME_UPDATE=0 \
    umu-run wineboot -k >/dev/null 2>&1 || true
}

if (( runtime_is_fresh )); then
  export UMU_RUNTIME_UPDATE=0
else
  # UMU's documented empty-executable form creates/updates its prefix without
  # launching an app. Do this once per day, before any game/installer, so a
  # game that exits with a non-zero code does not force a slow runtime check
  # again on its next launch.
  echo "Raptor Proton: preparing its compatibility runtime (first launch or daily check)"
  if ! umu-run ""; then
    echo "Raptor Proton: the compatibility runtime could not be prepared, the download may have failed or the network may be down." >&2
    echo "Check your network connection and try again. Details are in the UMU log (run with RAPTOR_WINE_DEBUG=1 for more)." >&2
    exit 1
  fi
  printf '%s\n' "$(date +%s)" > "$runtime_stamp"
  chmod 600 "$runtime_stamp"
  export UMU_RUNTIME_UPDATE=0
  # Prefix initialization can leave a wineserver behind even though no app
  # was launched. Shut it down through UMU/Proton before continuing.
  cleanup_idle_wineserver
fi

# If the prefix folder is there but its Windows drive is gone, the prefix is
# broken and the game will not start. UMU builds a fresh prefix when the
# folder is gone, so point the user at the fix instead of letting the game
# fail later with a confusing error. This is only a warning: if UMU can
# still repair the prefix on launch, the game goes ahead.
if [[ -d "$WINEPREFIX" && ! -d "$WINEPREFIX/drive_c" ]]; then
  echo "Raptor Proton: the Proton prefix ($WINEPREFIX) exists but its Windows drive is missing, so the game may not start." >&2
  echo "Move that folder out of the way and try again, UMU will build a fresh prefix." >&2
fi

# Direct CLI launches of an installer should offer to add the installed app
# to the menu too, not only launches that came through raptor-proton-open.
# An explicit RAPTOR_PROTON_REGISTER_AFTER always wins.
register_after="${RAPTOR_PROTON_REGISTER_AFTER:-}"
if [[ -z "$register_after" ]]; then
  case "${target,,}" in
    *.msi|*setup*.exe|*install*.exe|*installer*.exe|*bootstrap*.exe)
      register_after=1
      ;;
    *) register_after=0 ;;
  esac
fi
marker=""
if [[ "$register_after" == "1" ]]; then
  marker="$(mktemp "${TMPDIR:-/tmp}/raptor-proton-before.XXXXXX")"
  if [[ -d "$WINEPREFIX/drive_c" ]]; then
    find "$WINEPREFIX/drive_c" -type f -iname '*.exe' \
      ! -path "$WINEPREFIX/drive_c/windows/*" -print0 2>/dev/null | sort -z > "$marker"
  fi
fi

declare -a launch_command
case "${target,,}" in
  *.msi)
    # The common preflight above has already initialized the default prefix.
    msiexec="$WINEPREFIX/drive_c/windows/system32/msiexec.exe"
    [[ -f "$msiexec" ]] || {
      echo "Raptor Proton: Windows Installer was not created in the Proton prefix." >&2
      exit 1
    }
    launch_command=("$msiexec" /i "$target" "$@")
    ;;
  *)
    launch_command=("$target" "$@")
    ;;
esac

set +e
umu-run "${launch_command[@]}"
status=$?
set -e

if (( status == 0 )); then
  printf '%s\n' "$(date +%s)" > "$runtime_stamp"
  chmod 600 "$runtime_stamp"
  if [[ "$register_after" == "1" && -n "$marker" ]]; then
    /usr/bin/raptor-proton-register-apps "$WINEPREFIX" "$marker" || true
  fi
fi
[[ -z "$marker" ]] || rm -f "$marker"
exit "$status"
PROTON
chmod 0755 /usr/bin/raptor-wine-proton

cat <<'REGISTER' > /usr/bin/raptor-proton-register-apps
#!/usr/bin/env bash
set -euo pipefail

prefix="${1:-}"
mode="${2:-}"
[[ -d "$prefix/drive_c" ]] || exit 0
command -v zenity >/dev/null 2>&1 || exit 0

exe=""
if [[ "$mode" == "--manual" ]]; then
  start_dir="$prefix/drive_c/Program Files"
  [[ -d "$start_dir" ]] || start_dir="$prefix/drive_c"
  exe="$(zenity --file-selection --title="Add an installed app" \
    --filename="$start_dir/" \
    --file-filter="Windows applications | *.exe" 2>/dev/null)" || exit 0
  [[ -n "$exe" && -f "$exe" ]] || exit 0
else
  [[ -n "$mode" && -f "$mode" ]] || exit 0
  declare -a rows=()
  count=0
  while IFS= read -r -d '' candidate; do
    lower="${candidate,,}"
    case "$lower" in
      */windows/*|*/windows|*/unins*.exe|*/uninstall*.exe|*/setup*.exe|*/update*.exe|*/vcredist*.exe|*/dxsetup.exe|*/crash*.exe|*/redist*.exe)
        continue ;;
    esac
    name="$(basename "$candidate")"
    name="${name%.[eE][xX][eE]}"
    rows+=("$name" "$candidate")
    ((count+=1))
    (( count >= 50 )) && break
  # Installers sometimes preserve the original executable timestamps, so do not
  # depend on mtime. Search app locations outside the Windows system directory.
  # Compare against the pre-install snapshot, rather than mtimes: many
  # installers unpack EXEs with preserved timestamps and would be missed.
  done < <(comm -z -13 "$mode" <(find "$prefix/drive_c" -type f -iname '*.exe' -size +128k \
      ! -path "$prefix/drive_c/windows/*" -print0 2>/dev/null | sort -z))
  (("${#rows[@]}" > 0)) || exit 0
  exe="$(zenity --list --title="Raptor Proton Tools, Add app" \
    --text="Choose the application installed by the program you just ran." \
    --column="Application" --column="Executable" --hide-column=2 --print-column=2 \
    "${rows[@]}" 2>/dev/null)" || exit 0
  [[ -n "$exe" && -f "$exe" ]] || exit 0
fi

default_name="$(basename "$exe")"
default_name="${default_name%.[eE][xX][eE]}"
app_name="$(zenity --entry --title="Raptor Proton Tools" \
  --text="Name to show in Raptor Proton Tools:" --entry-text="$default_name" 2>/dev/null)" || exit 0
[[ -n "$app_name" ]] || exit 0

if /usr/bin/raptor-proton-tools --add "$prefix" "$exe" "$app_name" >/dev/null 2>&1; then
  command -v notify-send >/dev/null 2>&1 && notify-send --app-name="Raptor Proton" \
    "Added to Raptor Proton Tools" "$app_name is ready in Raptor Proton Tools."
else
  command -v notify-send >/dev/null 2>&1 && notify-send --app-name="Raptor Proton" \
    "Could not add the app" "Raptor Proton Tools could not save $app_name."
  exit 1
fi
REGISTER
chmod 0755 /usr/bin/raptor-proton-register-apps

cat <<'PREFIXLAUNCH' > /usr/bin/raptor-proton-launch-installed
#!/usr/bin/env bash
set -euo pipefail
[[ $# -ge 2 ]] || exit 2
prefix="$1"; shift
target="$1"; shift
[[ -d "$prefix/drive_c" && -f "$target" ]] || {
  command -v notify-send >/dev/null 2>&1 && notify-send --app-name="Raptor Proton" \
    "Application not found" "The installed program or its Proton prefix is missing."
  exit 2
}
export WINEPREFIX="$prefix"
export RAPTOR_WINE_GAME_ID="${RAPTOR_WINE_GAME_ID:-umu-default}"
exec /usr/bin/raptor-wine-proton "$target" "$@"
PREFIXLAUNCH
chmod 0755 /usr/bin/raptor-proton-launch-installed

# Desktop launches must not block Dolphin/Plasma while Wine creates its first
# prefix or UMU downloads its runtime/Proton distribution. Keep terminal use
# synchronous; these wrappers are only for file-manager/application launches.
cat <<'LAUNCH' > /usr/lib/raptor/launch-windows-app
#!/usr/bin/env bash
set -euo pipefail
mode="${1:-wine}"
shift || true
if [[ $# -lt 1 || ! -f "$1" ]]; then
  echo "Raptor ${mode}: select an existing Windows executable." >&2
  command -v notify-send >/dev/null 2>&1 && notify-send --app-name="Raptor OS" "Windows app not started" "The selected executable could not be found."
  exit 2
fi
target="$1"
shift
case "$mode" in
  wine) command=(/usr/bin/raptor-wine "$target" "$@"); label="Raptor Wine" ;;
  proton) command=(/usr/bin/raptor-wine-proton "$target" "$@"); label="Raptor Proton" ;;
  *) echo "Unknown Raptor compatibility mode: $mode" >&2; exit 2 ;;
esac
state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/raptor"
umask 077
if ! mkdir -p "$state_dir" 2>/dev/null || ! chmod 700 "$state_dir" 2>/dev/null; then
  command -v notify-send >/dev/null 2>&1 && notify-send --app-name="Raptor OS" --urgency=critical "$label could not start" "Cannot create the diagnostics folder in $state_dir. Check home-directory permissions and free space."
  exit 1
fi
stamp="$(date +%Y%m%d-%H%M%S)"
log="$state_dir/${mode}-${stamp}-$$.log"
# Create the log before detaching so the path in the notification always exists.
if ! (umask 077; : > "$log") || [[ ! -f "$log" ]]; then
  command -v notify-send >/dev/null 2>&1 && notify-send --app-name="Raptor OS" --urgency=critical "$label could not start" "Cannot create diagnostic log in $state_dir. Check home-directory permissions and free space."
  exit 1
fi
chmod 600 "$log"
# Detach from the file manager and show immediate feedback. First-time prefix
# creation and UMU runtime preparation can take longer than an ordinary launch.
if command -v notify-send >/dev/null 2>&1; then
  notify-send --app-name="Raptor OS" --icon=applications-games "$label" \
    "Starting the Windows application. First-time compatibility setup may take longer."
fi
(
  set +e
  {
    printf 'Raptor compatibility launch diagnostics\n'
    printf 'Timestamp: %s\n' "$(date --iso-8601=seconds 2>/dev/null || date)"
    printf 'Mode: %s\n' "$mode"
    printf 'Target: %s\n' "$target"
    printf 'User: %s (uid %s)\n' "${USER:-unknown}" "$(id -u 2>/dev/null || echo unknown)"
    printf 'Home: %s\n' "$HOME"
    printf '\n--- Target file ---\n'
    if command -v file >/dev/null 2>&1; then file -L -- "$target" 2>&1; fi
    if command -v stat >/dev/null 2>&1; then stat -Lc 'Permissions: %A (%a)  Size: %s bytes' -- "$target" 2>&1; fi
    printf '\n--- Compatibility runtime ---\n'
    if [[ "$mode" == "wine" ]]; then
      . /usr/lib/raptor/wine-common.sh
      if raptor_find_wine; then
        if [[ "$RAPTOR_WINE_KIND" == "flatpak" ]]; then
          printf 'Wine binary: Flatpak org.winehq.Wine\n'
          flatpak run org.winehq.Wine --version 2>&1 || true
        else
          printf 'Wine binary: %s\n' "$RAPTOR_WINE_BIN"
          "$RAPTOR_WINE_BIN" --version 2>&1 || true
        fi
      else
        printf 'Wine binary: MISSING\n'
      fi
      printf 'WINEPREFIX: %s\n' "${WINEPREFIX:-$HOME/.wine}"
    else
      printf 'UMU binary: %s\n' "$(command -v umu-run 2>/dev/null || echo MISSING)"
      umu-run --version 2>&1 || true
      printf 'GAMEID: %s\n' "${GAMEID:-umu-default}"
      printf 'WINEPREFIX: %s\n' "${WINEPREFIX:-$HOME/Games/umu/umu-default}"
      printf 'PROTONPATH: %s\n' "${PROTONPATH:-UMU default}"
    fi
    printf '\n--- Launch output ---\n'
  } >>"$log" 2>&1
  "${command[@]}" >>"$log" 2>&1
  status=$?
  if (( status != 0 )); then
    printf '\nRaptor launcher exit status: %s\n' "$status" >>"$log"
    summary="$(grep -Ei 'error|failed|failure|not found|cannot|could not|permission denied' "$log" | tail -n 1 | cut -c1-180 || true)"
    [[ -n "$summary" ]] || summary="The compatibility runtime exited without a matching diagnostic line."
    if command -v notify-send >/dev/null 2>&1; then
      notify-send --app-name="Raptor OS" --urgency=critical "$label could not start" "$summary
Exit code $status. Full log: $log"
    fi
  fi
) </dev/null >/dev/null 2>&1 &
exit 0
LAUNCH
chmod 0755 /usr/lib/raptor/launch-windows-app

cat <<'OPENWINE' > /usr/bin/raptor-wine-open
#!/usr/bin/env bash
set -euo pipefail
if [[ $# -eq 0 ]]; then
  exec /usr/bin/raptor-wine-manager
fi
exec /usr/lib/raptor/launch-windows-app wine "$@"
OPENWINE
cat <<'OPENPROTON' > /usr/bin/raptor-proton-open
#!/usr/bin/env bash
set -euo pipefail
if [[ $# -eq 0 ]]; then
  exec /usr/bin/raptor-proton-manager
fi
if [[ -z "${RAPTOR_PROTON_REGISTER_AFTER+x}" ]]; then
  case "${1,,}" in
    *.msi|*setup*.exe|*install*.exe|*installer*.exe|*bootstrap*.exe)
      export RAPTOR_PROTON_REGISTER_AFTER=1 ;;
    *)
      export RAPTOR_PROTON_REGISTER_AFTER=0 ;;
  esac
fi
exec /usr/lib/raptor/launch-windows-app proton "$@"
OPENPROTON
chmod 0755 /usr/bin/raptor-wine-open /usr/bin/raptor-proton-open

cat <<'ASSOC' > /usr/bin/raptor-wine-associations
#!/usr/bin/env bash
set -euo pipefail
command -v xdg-mime >/dev/null 2>&1 || exit 0
# Repair stale Protontricks associations from earlier images, but preserve a
# different handler if the user deliberately chose one (for example Bottles).
for mime in \
  application/x-ms-dos-executable \
  application/vnd.microsoft.portable-executable \
  application/x-msdownload \
  application/x-msi; do
  current="$(xdg-mime query default "$mime" 2>/dev/null || true)"
  case "${current,,}" in
    ""|*protontricks*)
      xdg-mime default raptor-wine-open.desktop "$mime" >/dev/null 2>&1 || true
      ;;
  esac
done
command -v kbuildsycoca6 >/dev/null 2>&1 && kbuildsycoca6 --noincremental >/dev/null 2>&1 || true
ASSOC
chmod 0755 /usr/bin/raptor-wine-associations

cat <<'DOCTOR' > /usr/bin/raptor-wine-doctor
#!/usr/bin/env bash
set -euo pipefail

. /usr/lib/raptor/wine-common.sh

# Raptor Wine / Proton diagnostics. This is read-only: it never creates a
# prefix, installs a dependency, changes a DLL override or writes to a game
# folder. Run it when a Windows app fails before the launcher has a useful
# error to show.
if [[ "${1:-}" == "--gui" ]]; then
  tmp="$(mktemp "${TMPDIR:-/tmp}/raptor-wine-doctor.XXXXXX")"
  trap 'rm -f "$tmp"' EXIT
  "$0" --plain >"$tmp" 2>&1 || true
  if command -v kdialog >/dev/null 2>&1; then
    kdialog --title "Raptor Wine / Proton diagnostics" --textbox "$tmp" 780 580
  elif command -v zenity >/dev/null 2>&1; then
    zenity --text-info --title="Raptor Wine / Proton diagnostics" \
      --filename="$tmp" --width=780 --height=580 2>/dev/null || true
  else
    cat "$tmp"
  fi
  exit 0
fi

status=0
say() { printf '%s\n' "$*"; }
missing() { say "  [missing] $1"; status=1; }

say "Raptor Wine / Proton diagnostics"
say "Date: $(date --iso-8601=seconds 2>/dev/null || date)"
say "Session: ${XDG_SESSION_TYPE:-unknown}; desktop: ${XDG_CURRENT_DESKTOP:-unknown}"
say "Home: $HOME"
say ""

say "Wine"
if _wine="$(raptor_wine_bin)"; then
  say "  [ok] $_wine"
  "$_wine" --version 2>&1 | sed 's/^/  /' || true
  say "  WINEPREFIX: ${WINEPREFIX:-$HOME/.wine}"
else
  missing "wine (install Wine from the Raptor App Picker)"
fi
if command -v winetricks >/dev/null 2>&1; then
  say "  [ok] winetricks: $(command -v winetricks)"
else
  say "  [optional] winetricks is not installed"
fi

say ""
say "Proton / UMU"
if command -v umu-run >/dev/null 2>&1; then
  say "  [ok] $(command -v umu-run)"
  umu-run --version 2>&1 | sed 's/^/  /' || true
else
  missing "umu-run (install the Wine picker entry to get UMU)"
fi
if command -v protontricks-launch >/dev/null 2>&1; then
  say "  [ok] protontricks-launch"
else
  say "  [optional] protontricks-launch is not installed"
fi
configured_game_id="${RAPTOR_WINE_GAME_ID:-${GAMEID:-}}"
if [[ -n "$configured_game_id" ]]; then
  say "  GAMEID: $configured_game_id"
  say "  WINEPREFIX: ${WINEPREFIX:-$HOME/Games/umu/$configured_game_id}"
else
  say "  GAMEID: auto per program (existing umu-default is reused)"
  say "  WINEPREFIX: ${WINEPREFIX:-auto}"
fi

say ""
say "Graphics / Vulkan"
if command -v vulkaninfo >/dev/null 2>&1; then
  api="$(vulkaninfo --summary 2>/dev/null | \
    grep -oE 'apiVersion[[:space:]]*=[[:space:]]*[0-9]+\.[0-9]+' | \
    head -n 1 | grep -oE '[0-9]+\.[0-9]+$' || true)"
  if [[ -n "$api" ]]; then
    say "  [ok] Vulkan $api"
  else
    say "  [warning] vulkaninfo ran but reported no API version"
    status=1
  fi
else
  say "  [warning] vulkaninfo is not installed; checking driver metadata"
  api="$(grep -hoE '"api_version"[[:space:]]*:[[:space:]]*"[0-9]+\.[0-9]+' \
    /usr/share/vulkan/icd.d/*.json /etc/vulkan/icd.d/*.json \
    "$HOME"/.local/share/vulkan/icd.d/*.json 2>/dev/null | \
    grep -oE '[0-9]+\.[0-9]+$' | sort -V | tail -n 1 || true)"
  if [[ -n "$api" ]]; then
    say "  Vulkan driver reports $api"
  else
    say "  [warning] no Vulkan driver metadata found"
    status=1
  fi
fi

say ""
say "Prefix health"
checked_prefix=0
for prefix in "${WINEPREFIX:-$HOME/.wine}" "$HOME/Games/umu/umu-default" \
  "$HOME/Games/umu"/*; do
  [[ -e "$prefix" ]] || continue
  checked_prefix=1
  if [[ -d "$prefix/drive_c" && -f "$prefix/system.reg" ]]; then
    say "  [ok] $prefix"
  elif [[ -d "$prefix/drive_c" ]]; then
    say "  [warning] $prefix has drive_c but no system.reg; it may still be initializing"
  else
    say "  [warning] $prefix is missing drive_c and may be broken"
  fi
done
(( checked_prefix )) || say "  No prefixes found yet. The first launch creates one."

say ""
say "Recent launch logs"
log_dir="${XDG_STATE_HOME:-$HOME/.local/state}/raptor"
if [[ -d "$log_dir" ]]; then
  find "$log_dir" -maxdepth 1 -type f -name '*.log' -printf '%TY-%Tm-%Td %TH:%TM  %p\n' \
    2>/dev/null | sort -r | head -n 5 || true
else
  say "  No launch logs yet."
fi

say ""
say "Disk space for prefixes"
if ! df -h "$HOME" 2>/dev/null | tail -n 1; then
  say "  Disk usage is unavailable for $HOME."
fi

say ""
say "No passwords, tokens or environment dumps are printed here."
exit "$status"
DOCTOR
chmod 0755 /usr/bin/raptor-wine-doctor

cat <<'UNIT' > /usr/lib/systemd/user/raptor-wine-associations.service
[Unit]
Description=Set Raptor Wine as the default Windows executable handler
After=graphical-session.target
PartOf=graphical-session.target

[Service]
Type=oneshot
ExecStart=/usr/bin/raptor-wine-associations

[Install]
WantedBy=graphical-session.target
UNIT

cat <<'WINEMANAGER' > /usr/bin/raptor-wine-manager
#!/usr/bin/env bash
set -euo pipefail

. /usr/lib/raptor/wine-common.sh

# Wine is installed from the App Picker now, so it may not be here yet.
# The shared helper tries Flatpak auto-install, adds Flathub when needed and
# explains when a staged RPM Wine only needs a reboot.
wine_status=0
raptor_wine_ensure || wine_status=$?
if [ "$wine_status" -ne 0 ]; then
  message="${RAPTOR_WINE_ENSURE_DETAIL:-}"
  if [ -z "$message" ]; then
    message="Wine isn't installed. Install Wine from the Raptor App Picker, then try again."
  fi
  if command -v kdialog >/dev/null 2>&1; then
    kdialog --error "$message"
  elif command -v zenity >/dev/null 2>&1; then
    zenity --error --title="Raptor Wine" --text="$message"
  else
    echo "Raptor Wine: $message" >&2
  fi
  exit 1
fi

if command -v kdialog >/dev/null 2>&1; then
  action="$(kdialog --title="Raptor Wine" --menu="Choose an action" \
    launch "Run a Windows program" \
    config "Open Wine configuration" \
    drive "Open the C: drive" \
    doctor "Run diagnostics")" || exit 0
else
  action="$(zenity --list --radiolist --title="Raptor Wine" \
    --text="Choose what you want to do." \
    --column="" --column="Action" TRUE "Run a Windows program" \
    FALSE "Open Wine configuration" FALSE "Open the C: drive" \
    FALSE "Run diagnostics" 2>/dev/null)" || exit 0
  case "$action" in
    "Run a Windows program") action="launch" ;;
    "Open Wine configuration") action="config" ;;
    "Open the C: drive") action="drive" ;;
    "Run diagnostics") action="doctor" ;;
    *) exit 0 ;;
  esac
fi

case "$action" in
  config) exec /usr/bin/raptor-wine-bin winecfg ;;
  drive)
    prefix="${WINEPREFIX:-$HOME/.wine}"
    if [[ ! -d "$prefix/drive_c" ]]; then
      echo "Raptor Wine: the prefix ($prefix) has no C: drive yet. Launch a program once to create it." >&2
      exit 1
    fi
    exec xdg-open "$prefix/drive_c"
    ;;
  doctor) exec /usr/bin/raptor-wine-doctor --gui ;;
  launch) ;;
  *) exit 0 ;;
esac

if command -v kdialog >/dev/null 2>&1; then
  file="$(kdialog --title="Raptor Wine" --getopenfilename "$HOME" \
    "Windows programs (*.exe *.msi *.com *.bat *.lnk)")" || exit 0
elif command -v zenity >/dev/null 2>&1; then
  file="$(zenity --file-selection --title="Raptor Wine, Choose a Windows program" \
    --file-filter="Windows programs | *.exe *.msi *.com *.bat *.lnk")" || exit 0
else
  command -v notify-send >/dev/null 2>&1 && notify-send --app-name="Raptor OS" \
    "Raptor Wine unavailable" "A graphical file chooser is not available."
  exit 1
fi
[[ -n "$file" && -f "$file" ]] || exit 0
exec /usr/bin/raptor-wine-open "$file"
WINEMANAGER
cat <<'PROTONMANAGER' > /usr/bin/raptor-proton-manager
#!/usr/bin/env bash
set -euo pipefail
prefix="${WINEPREFIX:-$HOME/Games/umu/${RAPTOR_WINE_GAME_ID:-${GAMEID:-umu-default}}}"

# The old per-user "Raptor Proton Tools" launcher shadowed the system entry and
# pointed at this generic menu, which refused to open without UMU. Remove the
# stale copy so the real Raptor Proton Tools launcher is used from now on.
stale_tools_entry="$HOME/.local/share/applications/raptor-proton-tools.desktop"
if [[ -f "$stale_tools_entry" ]] && grep -qE '^Exec=/usr/bin/raptor-proton-(manager|prefix-manager)$' "$stale_tools_entry" 2>/dev/null; then
  rm -f "$stale_tools_entry"
  command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database "$(dirname "$stale_tools_entry")" >/dev/null 2>&1 || true
fi

# UMU is only needed to launch or install a new program with Proton. Opening
# Raptor Proton Tools must work without it: it only manages existing prefixes.
if command -v kdialog >/dev/null 2>&1; then
  action="$(kdialog --title="Raptor Proton" --menu="Choose an action" \
    tools "Raptor Proton Tools (apps in Steam prefixes)" \
    launch "Launch a Windows app or game" \
    install "Install a Windows application" \
    register "Add the installed app to Raptor Proton Tools" \
    doctor "Run diagnostics")" || exit 0
else
  action="$(zenity --list --radiolist --title="Raptor Proton" \
    --text="Choose what you want to do." \
    --column="" --column="Action" TRUE "Raptor Proton Tools" \
    FALSE "Launch a Windows app or game" FALSE "Install a Windows application" \
    FALSE "Add the installed app to Raptor Proton Tools" \
    FALSE "Run diagnostics" 2>/dev/null)" || exit 0
  case "$action" in
    "Raptor Proton Tools") action="tools" ;;
    "Launch a Windows app or game") action="launch" ;;
    "Install a Windows application") action="install" ;;
    "Add the installed app to Raptor Proton Tools") action="register" ;;
    "Run diagnostics") action="doctor" ;;
    *) exit 0 ;;
  esac
fi

case "$action" in
  tools) exec /usr/bin/raptor-proton-tools ;;
  register) exec /usr/bin/raptor-proton-register-apps "$prefix" --manual ;;
  doctor) exec /usr/bin/raptor-wine-doctor --gui ;;
  launch|install) ;;
  *) exit 0 ;;
esac

if ! command -v umu-run >/dev/null 2>&1; then
  message="UMU (the Proton runner) isn't installed yet. Install the Wine bundle from the Raptor App Picker to launch or install new apps. Raptor Proton Tools and Raptor Wine still work without it."
  if command -v kdialog >/dev/null 2>&1; then
    kdialog --error "$message"
  elif command -v zenity >/dev/null 2>&1; then
    zenity --error --title="Raptor Proton" --text="$message"
  else
    echo "Raptor Proton: $message" >&2
  fi
  exit 1
fi

if command -v kdialog >/dev/null 2>&1; then
  file="$(kdialog --title="Raptor Proton" --getopenfilename "$HOME" \
    "Windows programs (*.exe *.msi *.com *.bat)")" || exit 0
else
  file="$(zenity --file-selection --title="Raptor Proton, Choose a Windows program" \
    --file-filter="Windows programs | *.exe *.msi *.com *.bat")" || exit 0
fi
[[ -n "$file" && -f "$file" ]] || exit 0

if [[ "$action" == "install" ]]; then
  export RAPTOR_PROTON_REGISTER_AFTER=1
else
  export RAPTOR_PROTON_REGISTER_AFTER=0
fi
exec /usr/bin/raptor-proton-open "$file"
PROTONMANAGER
cat <<'PREFIX' > /usr/bin/raptor-proton-prefix-manager
#!/usr/bin/env bash
set -euo pipefail
# Kept for older menu entries and scripts that call this path. The real
# manager is Raptor Proton Tools, which shows prefixes by game name.
exec /usr/bin/raptor-proton-tools "$@"
PREFIX
cat <<'PREFIXOPEN' > /usr/bin/raptor-proton-prefix-open
#!/usr/bin/env bash
set -euo pipefail
# Launch an app in a Steam/Proton or UMU prefix. Accepts either a Steam app ID
# (old tool wrappers) or a prefix directory (Raptor Proton Tools).
[[ $# -ge 2 ]] || { echo 'Usage: raptor-proton-prefix-open PREFIX_OR_STEAM_APP_ID executable.exe [args...]' >&2; exit 2; }
target="$1"; exe="$2"; shift 2
[[ -f "$exe" ]] || {
  command -v notify-send >/dev/null 2>&1 && notify-send --app-name="Raptor Proton" \
    "Application not found" "The selected Windows program no longer exists."
  exit 2
}
prefix=""
appid=""
if [[ -d "$target" && -d "$target/drive_c" ]]; then
  prefix="$target"
elif [[ "$target" =~ ^[0-9]+$ ]]; then
  appid="$target"
  for root in "$HOME/.steam/steam/steamapps/compatdata" \
              "$HOME/.local/share/Steam/steamapps/compatdata" \
              "$HOME/.var/app/com.valvesoftware.Steam/.local/share/Steam/steamapps/compatdata" \
              "$HOME/.var/app/com.valvesoftware.Steam/data/Steam/steamapps/compatdata"; do
    if [[ -d "$root/$appid/pfx/drive_c" ]]; then
      prefix="$root/$appid/pfx"
      break
    fi
  done
else
  echo "Raptor Proton: prefix not found: $target" >&2
  exit 2
fi
[[ -n "$prefix" ]] || { echo "Raptor Proton: Steam prefix $target was not found." >&2; exit 2; }
if [[ -z "$appid" && "$prefix" == */compatdata/*/pfx ]]; then
  appid="$(basename "$(dirname "$prefix")")"
fi
# Steam's Proton prefix is run with protontricks-launch when it is available.
if [[ -n "$appid" && "$appid" =~ ^[0-9]+$ ]] && command -v protontricks-launch >/dev/null 2>&1; then
  exec protontricks-launch --appid "$appid" "$exe" "$@"
fi
# Fall back to UMU/Proton, then to native Wine, using the existing prefix so
# the app still opens when protontricks is missing.
if command -v umu-run >/dev/null 2>&1; then
  exec /usr/bin/raptor-proton-launch-installed "$prefix" "$exe" "$@"
fi
if /usr/bin/raptor-wine-bin --version >/dev/null 2>&1; then
  export WINEPREFIX="$prefix"
  exec /usr/bin/raptor-wine "$exe" "$@"
fi
echo "Raptor Proton: neither protontricks-launch, UMU nor Wine is available to launch this app." >&2
exit 1
PREFIXOPEN
cat <<'PROTONTOOLS' > /usr/bin/raptor-proton-tools
#!/usr/bin/env python3
"""Raptor Proton Tools: manage apps that live in Steam/Proton prefixes."""

import json
import os
import re
import shlex
import subprocess
import sys
import threading
import time
import traceback
from pathlib import Path

LAUNCHER = "/usr/bin/raptor-proton-prefix-open"
VDF_PATH_RE = re.compile(r'"path"\s+"((?:[^"\\]|\\.)*)"')
MANIFEST_NAME_RE = re.compile(r'"name"\s+"((?:[^"\\]|\\.)*)"')
MANIFEST_APPID_RE = re.compile(r'"appid"\s+"(\d+)"')
SKIP_DIRS = {
    "windows", "programdata", "$recycle.bin", "system volume information",
    "temp", "tmp", "cache", "cache2", "caches", "gpucache", "code cache",
    "crashdumps", "crashpad", "logs", "microsoft", "packages",
    "connecteddevicesplatform", "commondownloads", "shadercache",
}
SKIP_EXE = re.compile(
    r"(unins|uninstall|setup|install|update|updater|vcredist|dxsetup|redist|"
    r"crash|helper|repair|report|telemetry)",
    re.IGNORECASE,
)


def home_dir():
    return Path(os.path.expanduser("~"))


def data_dir():
    return Path(os.environ.get("XDG_DATA_HOME") or str(home_dir() / ".local" / "share"))


def state_dir():
    return Path(os.environ.get("XDG_STATE_HOME") or str(home_dir() / ".local" / "state"))


def tools_file():
    return data_dir() / "raptor" / "proton-tools.json"


def bin_dir():
    return home_dir() / ".local" / "bin"


def same_path(first, second):
    try:
        return os.path.realpath(os.path.expanduser(str(first))) == os.path.realpath(
            os.path.expanduser(str(second))
        )
    except OSError:
        return str(first) == str(second)


def pretty_name(filename):
    stem = Path(str(filename)).stem
    stem = re.sub(r"[-_.]+", " ", stem).strip()
    if stem and stem == stem.lower():
        stem = " ".join(word.capitalize() for word in stem.split())
    return stem or "app"


def slugify(name):
    base = re.sub(r"[^a-z0-9]+", "-", str(name).lower()).strip("-")[:40].strip("-")
    return base or "app"


def unique_slug(base, tools):
    existing = {tool.get("slug") for tool in tools}
    slug = base
    number = 2
    while slug in existing:
        suffix = f"-{number}"
        slug = base[: 40 - len(suffix)].rstrip("-") + suffix
        number += 1
    return slug


def unescape_vdf(value):
    return value.replace("\\\\", "\\").replace('\\"', '"')


def steam_roots():
    home = home_dir()
    candidates = [
        home / ".steam" / "steam",
        home / ".steam" / "root",
        home / ".local" / "share" / "Steam",
        home / ".var" / "app" / "com.valvesoftware.Steam" / ".local" / "share" / "Steam",
        home / ".var" / "app" / "com.valvesoftware.Steam" / "data" / "Steam",
    ]
    roots = []
    seen = set()
    for path in candidates:
        key = os.path.realpath(str(path))
        if path.is_dir() and key not in seen:
            seen.add(key)
            roots.append(path)
    return roots


def steam_libraries(root):
    libraries = []
    seen = set()

    def add(path):
        key = os.path.realpath(str(path))
        if path.is_dir() and key not in seen:
            seen.add(key)
            libraries.append(path)

    add(root)
    vdf = root / "steamapps" / "libraryfolders.vdf"
    try:
        text = vdf.read_text(encoding="utf-8", errors="ignore")
    except OSError:
        text = ""
    for raw in VDF_PATH_RE.findall(text):
        add(Path(unescape_vdf(raw)))
    return libraries


def app_manifest_names():
    names = {}
    for root in steam_roots():
        for library in steam_libraries(root):
            steamapps = library / "steamapps"
            try:
                manifests = sorted(steamapps.glob("appmanifest_*.acf"))
            except OSError:
                continue
            for manifest in manifests:
                try:
                    text = manifest.read_text(encoding="utf-8", errors="ignore")
                except OSError:
                    continue
                name_match = MANIFEST_NAME_RE.search(text)
                if name_match is None:
                    continue
                appid_match = MANIFEST_APPID_RE.search(text)
                appid = appid_match.group(1) if appid_match else manifest.stem.rsplit("_", 1)[-1]
                name = unescape_vdf(name_match.group(1)).strip()
                if name:
                    names.setdefault(appid, name)
    return names


def discover_prefixes():
    names = app_manifest_names()
    prefixes = []
    seen = set()

    def add(entry):
        key = os.path.realpath(str(entry))
        if key in seen:
            return False
        seen.add(key)
        return True

    for root in steam_roots():
        for library in steam_libraries(root):
            compat = library / "steamapps" / "compatdata"
            if not compat.is_dir():
                continue
            try:
                entries = sorted(compat.iterdir())
            except OSError:
                continue
            for entry in entries:
                prefix = entry / "pfx"
                if not entry.name.isdigit() or not (prefix / "drive_c").is_dir():
                    continue
                if not add(prefix):
                    continue
                prefixes.append({
                    "name": names.get(entry.name) or f"Steam app {entry.name}",
                    "prefix": str(prefix),
                    "appid": entry.name,
                    "kind": "Steam",
                })

    umu_root = home_dir() / "Games" / "umu"
    if umu_root.is_dir():
        try:
            entries = sorted(umu_root.iterdir())
        except OSError:
            entries = []
        for entry in entries:
            if not (entry / "drive_c").is_dir() or not add(entry):
                continue
            if entry.name == "umu-default":
                label = "UMU default"
            else:
                label = entry.name.replace("-", " ").replace("_", " ").strip() or entry.name
            prefixes.append({
                "name": label,
                "prefix": str(entry),
                "appid": "",
                "kind": "UMU",
            })

    prefixes.sort(key=lambda item: (item["name"].lower(), item["appid"]))
    return prefixes


def find_apps(prefix, limit=40):
    root = Path(prefix) / "drive_c"
    if not root.is_dir():
        return []
    found = []
    seen = set()
    for current, dirs, files in os.walk(root):
        dirs[:] = sorted(name for name in dirs if name.lower() not in SKIP_DIRS)
        current_path = Path(current)
        try:
            depth = len(current_path.relative_to(root).parts)
        except ValueError:
            continue
        if depth > 9:
            dirs[:] = []
        for name in sorted(files):
            if not name.lower().endswith(".exe"):
                continue
            if SKIP_EXE.search(Path(name).stem):
                continue
            path = current_path / name
            try:
                if path.stat().st_size < 64 * 1024:
                    continue
            except OSError:
                continue
            key = os.path.realpath(str(path))
            if key in seen:
                continue
            seen.add(key)
            found.append((pretty_name(name), str(path)))
    found.sort(key=lambda item: (item[0].lower(), item[1].lower()))
    return found[:limit]


def load_tools(import_legacy=True):
    path = tools_file()
    if import_legacy and not path.exists():
        import_legacy_tools()
    tools = []
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return tools
    if isinstance(data, dict):
        data = data.get("tools", [])
    if not isinstance(data, list):
        return tools
    for item in data:
        if not isinstance(item, dict):
            continue
        name = " ".join(str(item.get("name") or "").split())
        prefix = str(item.get("prefix") or "").strip()
        exe = str(item.get("exe") or "").strip()
        if not name or not prefix or not exe:
            continue
        slug = re.sub(r"[^a-z0-9-]+", "-", str(item.get("slug") or slugify(name)).lower()).strip("-")
        tools.append({
            "name": name,
            "prefix": prefix,
            "exe": exe,
            "slug": slug or slugify(name),
        })
    return tools


def save_tools(tools):
    path = tools_file()
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    temporary = path.with_name(f"{path.name}.tmp-{os.getpid()}")
    payload = json.dumps({"version": 1, "tools": tools}, indent=2) + "\n"
    temporary.write_text(payload, encoding="utf-8")
    os.chmod(temporary, 0o600)
    os.replace(temporary, path)


def write_wrapper(entry):
    bin_dir().mkdir(parents=True, exist_ok=True)
    wrapper = bin_dir() / f"raptor-proton-{entry['slug']}"
    body = (
        "#!/bin/bash\n"
        f"# Raptor Proton tool: {entry['name']}\n"
        f"exec {LAUNCHER} {shlex.quote(entry['prefix'])} {shlex.quote(entry['exe'])} \"$@\"\n"
    )
    wrapper.write_text(body, encoding="utf-8")
    os.chmod(wrapper, 0o755)


def import_legacy_tools():
    path = tools_file()
    if path.exists():
        return
    prefixes = discover_prefixes()
    by_appid = {item["appid"]: item["prefix"] for item in prefixes if item.get("appid")}
    directory = bin_dir()
    if not directory.is_dir():
        return
    imported = []
    try:
        wrappers = sorted(directory.glob("raptor-proton-*"))
    except OSError:
        return
    for wrapper in wrappers:
        if not wrapper.is_file() or wrapper.name == "raptor-proton-tools":
            continue
        try:
            text = wrapper.read_text(encoding="utf-8", errors="ignore")
        except OSError:
            continue
        match = re.search(r"raptor-proton-launch-installed\s+([^\n]+)", text)
        kind = "launch"
        if match is None:
            match = re.search(r"raptor-proton-prefix-open\s+([^\n]+)", text)
            kind = "prefix"
        if match is None:
            continue
        line = match.group(1).replace('"$@"', "").replace("\\$@", "").replace("$@", "").strip()
        try:
            parts = shlex.split(line)
        except ValueError:
            continue
        if len(parts) < 2:
            continue
        if kind == "launch":
            prefix, exe = parts[0], parts[1]
        else:
            target, exe = parts[0], parts[1]
            prefix = target if os.path.isdir(target) else by_appid.get(target, "")
        if not prefix or not exe or not os.path.isfile(exe):
            continue
        if not os.path.isdir(os.path.join(prefix, "drive_c")):
            continue
        if any(same_path(tool["prefix"], prefix) and same_path(tool["exe"], exe) for tool in imported):
            continue
        name = pretty_name(os.path.basename(exe))
        imported.append({
            "name": name,
            "prefix": prefix,
            "exe": exe,
            "slug": unique_slug(slugify(name), imported),
        })
    if imported:
        save_tools(imported)


def add_tool(prefix, exe, name=None):
    prefix = os.path.abspath(os.path.expanduser(str(prefix)))
    exe = os.path.abspath(os.path.expanduser(str(exe)))
    if not os.path.isdir(os.path.join(prefix, "drive_c")):
        raise ValueError("That prefix is missing its drive_c folder.")
    if not os.path.isfile(exe):
        raise ValueError("The selected program file no longer exists.")
    display = " ".join(str(name or "").split()) or pretty_name(os.path.basename(exe))
    tools = load_tools()
    entry = next(
        (
            item for item in tools
            if same_path(item["prefix"], prefix) and same_path(item["exe"], exe)
        ),
        None,
    )
    if entry is not None:
        entry["name"] = display
        entry["prefix"] = prefix
        entry["exe"] = exe
    else:
        entry = {
            "name": display,
            "prefix": prefix,
            "exe": exe,
            "slug": unique_slug(slugify(display), tools),
        }
        tools.append(entry)
    save_tools(tools)
    write_wrapper(entry)
    return entry


def wrapper_launches_exe(text, exe):
    """Return True when a wrapper script starts the given executable."""
    if exe in text or shlex.quote(exe) in text:
        return True
    for line in text.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        if "raptor-proton-" not in stripped and "launch-windows-app" not in stripped:
            continue
        try:
            tokens = shlex.split(stripped, comments=False, posix=True)
        except ValueError:
            tokens = stripped.split()
        for token in tokens:
            token = token.replace("$@", "")
            if token and same_path(token, exe):
                return True
    return False


def remove_wrappers_for(entry):
    """Delete per-app wrappers for a removed tool, including imported legacy ones."""
    directory = bin_dir()
    if not directory.is_dir():
        return
    exe = str(entry.get("exe") or "")
    if not exe:
        return
    try:
        wrappers = list(directory.glob("raptor-proton-*"))
    except OSError:
        return
    for wrapper in wrappers:
        if wrapper.name == "raptor-proton-tools" or wrapper.is_symlink() or not wrapper.is_file():
            continue
        try:
            text = wrapper.read_text(encoding="utf-8", errors="ignore")
        except OSError:
            continue
        if wrapper_launches_exe(text, exe):
            try:
                wrapper.unlink()
            except OSError:
                pass


def remove_tool(slug):
    tools = load_tools(import_legacy=False)
    removed = [item for item in tools if item.get("slug") == slug]
    if not removed:
        return False
    save_tools([item for item in tools if item.get("slug") != slug])
    remove_wrappers_for(removed[0])
    return True


def clean_stale_desktop_entry():
    """Remove an old per-user launcher that shadowed the system entry."""
    entry = data_dir() / "applications" / "raptor-proton-tools.desktop"
    try:
        text = entry.read_text(encoding="utf-8", errors="ignore")
    except OSError:
        return
    old_targets = (
        "Exec=/usr/bin/raptor-proton-manager",
        "Exec=/usr/bin/raptor-proton-prefix-manager",
        "Exec=/usr/bin/raptor-proton-tools",
    )
    if not any(line in text for line in old_targets):
        return
    try:
        entry.unlink()
    except OSError:
        return
    updater = shutil_which("update-desktop-database")
    if updater:
        subprocess.run(
            [updater, str(entry.parent)],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=10,
            check=False,
        )


def shutil_which(name):
    for directory in os.environ.get("PATH", "/usr/bin:/bin").split(os.pathsep):
        candidate = os.path.join(directory, name)
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return None


def launch_tool(tool):
    prefix = tool["prefix"]
    exe = tool["exe"]
    if not os.path.isdir(os.path.join(prefix, "drive_c")) or not os.path.isfile(exe):
        raise ValueError("Its prefix or program file is missing.")
    log_path = state_dir() / "raptor-proton-tools.log"
    log_path.parent.mkdir(parents=True, exist_ok=True)
    with open(log_path, "a", encoding="utf-8") as log:
        log.write(f"\n--- Launching {tool['name']} ({exe}) ---\n")
        log.flush()
        process = subprocess.Popen(
            [LAUNCHER, prefix, exe],
            stdin=subprocess.DEVNULL,
            stdout=log,
            stderr=subprocess.STDOUT,
            start_new_session=True,
            close_fds=True,
        )
    return process, log_path


def report_gui_error(message):
    """Write details to the Proton Tools log and show a desktop error dialog.

    A double-click on the launcher has no terminal, so a Python traceback used
    to vanish with no feedback and the window never appeared. This makes the
    failure visible and keeps the full details in the user's state folder.
    """
    log_path = state_dir() / "raptor-proton-tools.log"
    try:
        log_path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        with open(log_path, "a", encoding="utf-8") as log:
            log.write(f"\n--- {time.strftime('%Y-%m-%d %H:%M:%S')} ---\n{message}\n")
    except OSError:
        pass
    text = " ".join(str(message).split())[:600]
    for program, args in (
        ("kdialog", ["--title", "Raptor Proton Tools", "--error", text]),
        ("zenity", ["--error", "--title=Raptor Proton Tools", "--no-markup", "--text=" + text]),
    ):
        binary = shutil_which(program)
        if not binary:
            continue
        try:
            subprocess.run([binary] + args, timeout=120, check=False)
            break
        except Exception:
            pass
    return log_path


def run_gui():
    clean_stale_desktop_entry()
    try:
        import gi
        gi.require_version("Gtk", "4.0")
        from gi.repository import GLib, Gio, Gtk
    except Exception as exc:
        report_gui_error(f"The GTK 4 interface is unavailable: {exc}")
        print(f"Raptor Proton Tools: the GTK 4 interface is unavailable ({exc}).", file=sys.stderr)
        return 1

    class ToolsWindow(Gtk.ApplicationWindow):
        def __init__(self, app):
            super().__init__(application=app)
            self._alive = True
            self._scan_generation = 0
            self.connect("close-request", self._on_close_request)
            self.set_title("Raptor Proton Tools")
            self.set_default_size(900, 680)
            self._build_ui()
            self.refresh()

        def _on_close_request(self, _window):
            self._alive = False
            return False

        def _build_ui(self):
            header = Gtk.HeaderBar()
            self.refresh_button = Gtk.Button(label="Refresh")
            self.refresh_button.connect("clicked", lambda _button: self.refresh())
            header.pack_end(self.refresh_button)
            self.set_titlebar(header)

            outer = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=0)
            self.set_child(outer)

            scrolled = Gtk.ScrolledWindow()
            scrolled.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
            scrolled.set_vexpand(True)
            self.content = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=14)
            for side in ("top", "bottom", "start", "end"):
                getattr(self.content, f"set_margin_{side}")(20)
            scrolled.set_child(self.content)
            outer.append(scrolled)

            self.status_label = Gtk.Label(label="", xalign=0)
            self.status_label.set_wrap(True)
            self.status_label.set_margin_top(8)
            self.status_label.set_margin_bottom(10)
            self.status_label.set_margin_start(20)
            self.status_label.set_margin_end(20)
            outer.append(self.status_label)

        def _set_status(self, message):
            self.status_label.set_text(message)

        def _clear(self):
            child = self.content.get_first_child()
            while child is not None:
                following = child.get_next_sibling()
                self.content.remove(child)
                child = following

        def _section(self, title, subtitle=""):
            box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=5)
            heading = Gtk.Label(label=title, xalign=0)
            heading.add_css_class("heading")
            box.append(heading)
            if subtitle:
                sub = Gtk.Label(label=subtitle, xalign=0)
                sub.add_css_class("dim-label")
                sub.set_wrap(True)
                box.append(sub)
            self.content.append(box)
            return box

        def _list(self, parent):
            frame = Gtk.Frame()
            listbox = Gtk.ListBox()
            listbox.set_selection_mode(Gtk.SelectionMode.NONE)
            listbox.set_show_separators(True)
            frame.set_child(listbox)
            parent.append(frame)
            return listbox

        def _row(self, title, subtitle, buttons):
            row_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10)
            row_box.set_margin_top(8)
            row_box.set_margin_bottom(8)
            row_box.set_margin_start(12)
            row_box.set_margin_end(12)
            text_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2)
            text_box.set_hexpand(True)
            title_label = Gtk.Label(label=title, xalign=0)
            title_label.set_wrap(True)
            text_box.append(title_label)
            if subtitle:
                sub_label = Gtk.Label(label=subtitle, xalign=0)
                sub_label.add_css_class("dim-label")
                sub_label.set_wrap(True)
                text_box.append(sub_label)
            row_box.append(text_box)
            for label, css, callback, sensitive in buttons:
                button = Gtk.Button(label=label)
                button.set_valign(Gtk.Align.CENTER)
                if css:
                    button.add_css_class(css)
                button.set_sensitive(sensitive)
                if callback is not None:
                    button.connect("clicked", lambda _button, cb=callback: cb())
                row_box.append(button)
            row = Gtk.ListBoxRow()
            row.set_activatable(False)
            row.set_selectable(False)
            row.set_child(row_box)
            return row

        def refresh(self, message=None):
            """Scan prefixes in a worker thread so the window appears at once.

            Walking every Steam/Proton drive_c and matching game manifests can
            take many seconds on a large library. The old synchronous scan ran
            before the window was presented, so clicking the launcher looked
            like nothing happened. The UI now opens immediately and fills in
            when the scan finishes.
            """
            if not self._alive:
                return
            self._scan_generation += 1
            generation = self._scan_generation
            try:
                self.refresh_button.set_sensitive(False)
            except Exception:
                pass
            if self.content.get_first_child() is None:
                self._set_status("Looking for Steam and Proton prefixes...")

            def worker():
                try:
                    tools = load_tools()
                    prefixes = discover_prefixes()
                    apps_by_prefix = {
                        prefix["prefix"]: find_apps(prefix["prefix"])
                        for prefix in prefixes
                    }
                    error = ""
                except Exception as exc:
                    tools, prefixes, apps_by_prefix = [], [], {}
                    error = f"{type(exc).__name__}: {exc}"

                def deliver():
                    if not self._alive or generation != self._scan_generation:
                        return False
                    self._apply_scan(message, tools, prefixes, apps_by_prefix, error)
                    return False

                GLib.idle_add(deliver)

            threading.Thread(target=worker, name="raptor-proton-scan", daemon=True).start()

        def _apply_scan(self, message, tools, prefixes, apps_by_prefix, error=""):
            self._clear()
            try:
                self.refresh_button.set_sensitive(True)
            except Exception:
                pass
            if error:
                self._section("Could not finish scanning", error)
            tool_pairs = [(item["prefix"], item["exe"]) for item in tools]

            tools_section = self._section(
                "Your tools",
                "Apps you added from a prefix. Run them here or from ~/.local/bin.",
            )
            tools_list = self._list(tools_section)
            if not tools:
                tools_list.append(
                    self._row("No tools yet. Add an app from a prefix below.", "", [])
                )
            for tool in tools:
                slug = tool["slug"]
                tools_list.append(
                    self._row(
                        tool["name"],
                        tool["exe"],
                        [
                            ("Run", "suggested-action", lambda item=tool: self._launch(item), True),
                            (
                                "Remove",
                                None,
                                lambda item_slug=slug, item_name=tool["name"]: self._confirm_remove(
                                    item_slug, item_name
                                ),
                                True,
                            ),
                        ],
                    )
                )

            prefixes_section = self._section(
                "Steam and Proton prefixes",
                (
                    f"{len(prefixes)} prefix(es) found in your Steam libraries and UMU folder. "
                    "Apps are listed by game name, not by a bare number."
                    if prefixes
                    else "No Steam or Proton prefixes were found yet. Start a game through Steam once, then press Refresh."
                ),
            )
            for prefix in prefixes:
                box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2)
                box.set_margin_top(10)
                heading = Gtk.Label(label=prefix["name"], xalign=0)
                heading.add_css_class("heading")
                box.append(heading)
                meta = f"{prefix['kind']} prefix"
                if prefix["appid"]:
                    meta += f" · Steam App ID {prefix['appid']}"
                meta += f" · {prefix['prefix']}"
                meta_label = Gtk.Label(label=meta, xalign=0)
                meta_label.add_css_class("dim-label")
                meta_label.set_wrap(True)
                box.append(meta_label)
                app_list = self._list(box)
                apps = apps_by_prefix.get(prefix["prefix"], [])
                if not apps:
                    app_list.append(
                        self._row(
                            "No Windows apps were found automatically in this prefix.",
                            "Use Browse to choose a program inside its drive_c folder.",
                            [],
                        )
                    )
                drive_c = os.path.join(prefix["prefix"], "drive_c")
                for app_name, app_path in apps:
                    already = any(
                        same_path(item_prefix, prefix["prefix"]) and same_path(item_exe, app_path)
                        for item_prefix, item_exe in tool_pairs
                    )
                    try:
                        relative = os.path.relpath(app_path, drive_c)
                    except ValueError:
                        relative = app_path
                    app_list.append(
                        self._row(
                            app_name,
                            relative,
                            [
                                (
                                    "Added" if already else "Add",
                                    None if already else "suggested-action",
                                    None if already else lambda p=prefix["prefix"], path=app_path: self._prompt_add(p, path),
                                    not already,
                                )
                            ],
                        )
                    )
                app_list.append(
                    self._row(
                        "Add another app",
                        "Choose a .exe inside this prefix.",
                        [
                            (
                                "Browse…",
                                None,
                                lambda p=prefix["prefix"]: self._browse(p),
                                True,
                            )
                        ],
                    )
                )
                prefixes_section.append(box)

            if message is not None:
                self._set_status(message)
            elif error:
                self._set_status(f"Scan finished with a problem: {error}")
            else:
                self._set_status("Choose Run to launch a tool, or add an app from a prefix.")

        def _dialog(self, title):
            dialog = Gtk.Dialog(title=title, transient_for=self, modal=True)
            dialog.set_default_size(460, -1)
            area = dialog.get_content_area()
            area.set_spacing(10)
            area.set_margin_top(14)
            area.set_margin_bottom(14)
            area.set_margin_start(14)
            area.set_margin_end(14)
            return dialog, area

        def _prompt_name(self, title, default_name, on_accept):
            dialog, area = self._dialog(title)
            area.append(Gtk.Label(label="Name shown in Raptor Proton Tools:", xalign=0))
            entry = Gtk.Entry()
            entry.set_text(default_name)
            entry.set_activates_default(True)
            area.append(entry)
            dialog.add_button("Cancel", Gtk.ResponseType.CANCEL)
            add_button = dialog.add_button("Add", Gtk.ResponseType.OK)
            add_button.add_css_class("suggested-action")
            dialog.set_default_response(Gtk.ResponseType.OK)

            def respond(dlg, response):
                if response == Gtk.ResponseType.OK:
                    name = entry.get_text().strip()
                    if name:
                        on_accept(name)
                dlg.destroy()

            dialog.connect("response", respond)
            dialog.present()
            entry.grab_focus()

        def _confirm(self, title, detail, action_label, on_accept):
            dialog, area = self._dialog(title)
            title_label = Gtk.Label(label=title, xalign=0)
            title_label.set_wrap(True)
            title_label.add_css_class("heading")
            area.append(title_label)
            detail_label = Gtk.Label(label=detail, xalign=0)
            detail_label.set_wrap(True)
            area.append(detail_label)
            dialog.add_button("Cancel", Gtk.ResponseType.CANCEL)
            action_button = dialog.add_button(action_label, Gtk.ResponseType.OK)
            action_button.add_css_class("destructive-action")

            def respond(dlg, response):
                if response == Gtk.ResponseType.OK:
                    on_accept()
                dlg.destroy()

            dialog.connect("response", respond)
            dialog.present()

        def _prompt_add(self, prefix, path):
            default_name = pretty_name(os.path.basename(path))

            def accept(name):
                try:
                    entry = add_tool(prefix, path, name)
                except (OSError, ValueError) as exc:
                    self._set_status(f"Could not add the app: {exc}")
                    return
                self.refresh(f"Added {entry['name']} to Raptor Proton Tools.")

            self._prompt_name("Add app to Raptor Proton Tools", default_name, accept)

        def _confirm_remove(self, slug, name):
            def accept():
                try:
                    removed = remove_tool(slug)
                except OSError as exc:
                    self._set_status(f"Could not remove {name}: {exc}")
                    return
                if removed:
                    self.refresh(f"Removed {name}.")
                else:
                    self.refresh(f"{name} was already removed.")

            self._confirm(
                f"Remove {name}?",
                "This removes the tool shortcut only. The prefix and the program files are not touched.",
                "Remove",
                accept,
            )

        def _browse(self, prefix):
            start = Path(prefix) / "drive_c" / "Program Files"
            if not start.is_dir():
                start = Path(prefix) / "drive_c"
            try:
                dialog = Gtk.FileDialog(title="Choose a Windows program", modal=True)
                file_filter = Gtk.FileFilter()
                file_filter.set_name("Windows programs (*.exe)")
                file_filter.add_pattern("*.exe")
                file_filter.add_pattern("*.EXE")
                filters = Gio.ListStore.new(Gtk.FileFilter)
                filters.append(file_filter)
                dialog.set_filters(filters)
                dialog.set_default_filter(file_filter)
                dialog.set_initial_folder(Gio.File.new_for_path(str(start)))
            except Exception:
                dialog = None
            if dialog is None:
                self._set_status("This GTK version cannot open a file chooser. Add the app with raptor-proton-tools --add.")
                return

            def finish(dlg, result):
                try:
                    chosen = dlg.open_finish(result)
                except Exception:
                    return
                path = chosen.get_path() if chosen is not None else None
                if path:
                    self._prompt_add(prefix, path)

            dialog.open(self, None, finish)

        def _launch(self, tool):
            try:
                process, log_path = launch_tool(tool)
            except (OSError, ValueError) as exc:
                self._set_status(f"Could not start {tool['name']}: {exc}")
                return
            self._set_status(f"Started {tool['name']}. If nothing opens, check {log_path}.")
            GLib.timeout_add(1200, self._check_launch, tool["name"], process, log_path)

        def _check_launch(self, name, process, log_path):
            if process.poll() is None:
                return False
            if process.returncode:
                self._set_status(
                    f"{name} did not start (exit {process.returncode}). Check {log_path}."
                )
            return False

    class ToolsApplication(Gtk.Application):
        def __init__(self):
            super().__init__(
                application_id="io.github.cerberus9dev.RaptorProtonTools",
                flags=Gio.ApplicationFlags.NON_UNIQUE,
            )
            self.window = None

        def do_activate(self):
            if self.window is None:
                self.window = ToolsWindow(self)
            self.window.present()

    try:
        application = ToolsApplication()
        return application.run([sys.argv[0]])
    except Exception:
        detail = traceback.format_exc()
        report_gui_error(detail)
        print(f"Raptor Proton Tools: could not open the window:", file=sys.stderr)
        print(detail, file=sys.stderr)
        return 1


def self_test():
    import tempfile

    saved = {key: os.environ.get(key) for key in ("HOME", "XDG_DATA_HOME", "XDG_STATE_HOME")}
    try:
        with tempfile.TemporaryDirectory(prefix="raptor-proton-tools-test-") as temporary:
            root = Path(temporary)
            os.environ["HOME"] = str(root)
            os.environ["XDG_DATA_HOME"] = str(root / ".local" / "share")
            os.environ["XDG_STATE_HOME"] = str(root / ".local" / "state")
            prefix = root / ".local" / "share" / "Steam" / "steamapps" / "compatdata" / "12345" / "pfx"
            exe = prefix / "drive_c" / "Program Files" / "My Test Game" / "game.exe"
            exe.parent.mkdir(parents=True, exist_ok=True)
            exe.write_bytes(b"MZ" + b"\0" * (200 * 1024))
            steamapps = prefix.parents[2]
            (steamapps / "appmanifest_12345.acf").write_text(
                '"AppState"\n{\n\t"appid"\t"12345"\n\t"name"\t"My Test Game"\n}\n',
                encoding="utf-8",
            )

            prefixes = discover_prefixes()
            assert prefixes and prefixes[0]["name"] == "My Test Game", "prefix name discovery failed"
            apps = find_apps(str(prefix))
            assert any(name == "Game" for name, _ in apps), "app discovery failed"
            assert any(same_path(path, str(exe)) for _, path in apps), "app path discovery failed"

            entry = add_tool(str(prefix), str(exe), "Test Game")
            assert entry["name"] == "Test Game", "add_tool name failed"
            wrapper = bin_dir() / f"raptor-proton-{entry['slug']}"
            assert wrapper.is_file(), "wrapper was not created"
            assert any(item["slug"] == entry["slug"] for item in load_tools()), "tool was not saved"
            assert remove_tool(entry["slug"]), "remove_tool failed"
            assert not wrapper.exists(), "wrapper was not removed"
            assert not load_tools(import_legacy=False), "tool was not removed from storage"

            try:
                tools_file().unlink()
            except OSError:
                pass
            legacy = bin_dir() / "raptor-proton-old-tool"
            legacy.write_text(
                "#!/bin/bash\nexec /usr/bin/raptor-proton-launch-installed "
                + shlex.quote(str(prefix))
                + " "
                + shlex.quote(str(exe))
                + ' "$@"\n',
                encoding="utf-8",
            )
            legacy.chmod(0o755)
            imported = load_tools()
            assert imported and imported[0]["name"] == "Game", "legacy tool import failed"
            assert remove_tool(imported[0]["slug"]), "legacy tool removal failed"
            assert not legacy.exists(), "legacy wrapper was not removed"
            assert not load_tools(import_legacy=False), "legacy tool was not removed from storage"
    finally:
        for key, value in saved.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value
    print("proton tools self-test: all passed")
    return 0


def main(argv):
    args = list(argv)
    if not args:
        try:
            return run_gui()
        except Exception:
            detail = traceback.format_exc()
            report_gui_error(detail)
            print(detail, file=sys.stderr)
            return 1
    command = args[0]
    if command == "--add":
        if len(args) < 3:
            print("Usage: raptor-proton-tools --add PREFIX EXE [NAME]", file=sys.stderr)
            return 2
        name = args[3] if len(args) > 3 else None
        try:
            entry = add_tool(args[1], args[2], name)
        except (OSError, ValueError) as exc:
            print(f"raptor-proton-tools: {exc}", file=sys.stderr)
            return 1
        print(entry["name"])
        return 0
    if command == "--list":
        for item in load_tools():
            print("\t".join((item["name"], item["slug"], item["prefix"], item["exe"])))
        return 0
    if command == "--remove":
        if len(args) < 2:
            print("Usage: raptor-proton-tools --remove SLUG", file=sys.stderr)
            return 2
        return 0 if remove_tool(args[1]) else 1
    if command == "--self-test":
        try:
            return self_test()
        except Exception as exc:
            print(f"raptor-proton-tools self-test failed: {exc}", file=sys.stderr)
            return 1
    if command in ("--help", "-h"):
        print("Usage: raptor-proton-tools [--add PREFIX EXE [NAME] | --list | --remove SLUG | --self-test]")
        print("With no arguments, opens the Raptor Proton Tools window.")
        return 0
    print(f"raptor-proton-tools: unknown option {command}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
PROTONTOOLS
chmod 0755 /usr/bin/raptor-proton-tools
chmod 0755 /usr/bin/raptor-proton-prefix-manager /usr/bin/raptor-proton-prefix-open
chmod 0755 /usr/bin/raptor-wine-manager /usr/bin/raptor-proton-manager
cat <<'DESKTOP' > /usr/share/applications/raptor-wine-manager.desktop
[Desktop Entry]
Type=Application
Version=1.1
Name=Raptor Wine
GenericName=Windows application compatibility
Comment=Choose and run a Windows application with Wine
Exec=raptor-wine-manager
Icon=application-x-ms-dos-executable
Terminal=false
Categories=X-RaptorOS;System;Utility;
DESKTOP
cat <<'PROTONDESKTOP' > /usr/share/applications/raptor-proton-manager.desktop
[Desktop Entry]
Type=Application
Version=1.1
Name=Raptor Proton
GenericName=Windows game compatibility
Comment=Choose and run a Windows game with Proton
Exec=raptor-proton-manager
Icon=applications-games
Terminal=false
Categories=X-RaptorOS;Game;
PROTONDESKTOP
cat <<'PROTONTOOLSDESKTOP' > /usr/share/applications/raptor-proton-tools.desktop
[Desktop Entry]
Type=Application
Version=1.1
Name=Raptor Proton Tools
GenericName=Steam and Proton prefix apps
Comment=Manage and launch apps installed in Steam and Proton prefixes
Exec=/usr/bin/raptor-proton-tools
TryExec=/usr/bin/raptor-proton-tools
Icon=applications-games
Terminal=false
Categories=X-RaptorOS;Game;Utility;
PROTONTOOLSDESKTOP
cat <<'OPENHANDLER' > /usr/share/applications/raptor-wine-open.desktop
[Desktop Entry]
Type=Application
Version=1.1
Name=Raptor Wine
Exec=raptor-wine-open %f
Icon=application-x-ms-dos-executable
Terminal=false
NoDisplay=true
MimeType=application/x-ms-dos-executable;application/x-msi;application/vnd.microsoft.portable-executable;application/x-msdownload;
OPENHANDLER
cat <<'PROTONHANDLER' > /usr/share/applications/raptor-proton-open.desktop
[Desktop Entry]
Type=Application
Version=1.1
Name=Raptor Proton
Exec=raptor-proton-open %f
Icon=applications-games
Terminal=false
NoDisplay=true
MimeType=application/x-ms-dos-executable;application/vnd.microsoft.portable-executable;application/x-msdownload;application/x-msi;
PROTONHANDLER
mkdir -p /usr/share/kio/servicemenus
cat <<'SERVICE' > /usr/share/kio/servicemenus/raptor-wine.desktop
[Desktop Entry]
Type=Service
X-KDE-ServiceTypes=KonqPopupMenu/Plugin
MimeType=application/x-ms-dos-executable;application/x-msi;application/vnd.microsoft.portable-executable;application/x-msdownload;
Actions=raptorWineRun;raptorProtonRun;
X-KDE-Priority=TopLevel

[Desktop Action raptorWineRun]
Name=Raptor Wine
Icon=application-x-ms-dos-executable
Exec=raptor-wine-open %f

[Desktop Action raptorProtonRun]
Name=Raptor Proton
Icon=applications-games
Exec=raptor-proton-open %f
SERVICE

update-desktop-database /usr/share/applications >/dev/null 2>&1 || true

for required in /usr/lib/raptor/wine-common.sh /usr/bin/raptor-wine /usr/bin/raptor-wine-proton /usr/bin/raptor-wine-open /usr/bin/raptor-proton-open /usr/bin/raptor-wine-doctor /usr/bin/raptor-proton-tools /usr/bin/raptor-proton-register-apps /usr/bin/raptor-proton-launch-installed /usr/bin/raptor-proton-prefix-manager /usr/bin/raptor-proton-prefix-open /usr/lib/raptor/launch-windows-app /usr/bin/raptor-wine-associations /usr/lib/systemd/user/raptor-wine-associations.service /usr/share/applications/raptor-wine-manager.desktop /usr/share/applications/raptor-proton-manager.desktop /usr/share/applications/raptor-proton-tools.desktop /usr/share/applications/raptor-wine-open.desktop /usr/share/applications/raptor-proton-open.desktop /usr/share/kio/servicemenus/raptor-wine.desktop; do
  [[ -s "$required" ]] || { echo "RAPTOR_WINE_PAYLOAD_MISSING:$required" >&2; exit 1; }
done
bash -n /usr/lib/raptor/wine-common.sh
bash -n /usr/bin/raptor-wine
bash -n /usr/bin/raptor-wine-proton
bash -n /usr/bin/raptor-wine-doctor
bash -n /usr/lib/raptor/launch-windows-app
bash -n /usr/bin/raptor-wine-open
bash -n /usr/bin/raptor-proton-open
bash -n /usr/bin/raptor-proton-register-apps
bash -n /usr/bin/raptor-proton-launch-installed
bash -n /usr/bin/raptor-wine-associations
bash -n /usr/bin/raptor-wine-manager
bash -n /usr/bin/raptor-proton-manager
bash -n /usr/bin/raptor-proton-prefix-manager
bash -n /usr/bin/raptor-proton-prefix-open
python3 - <<'PY' || { echo "PROTON_TOOLS_PYTHON_SYNTAX_ERROR" >&2; exit 1; }
import ast
with open("/usr/bin/raptor-proton-tools", encoding="utf-8") as source:
    ast.parse(source.read(), filename="/usr/bin/raptor-proton-tools")
PY
/usr/bin/raptor-proton-tools --self-test >/dev/null 2>&1 || { echo "PROTON_TOOLS_SELF_TEST_FAILED" >&2; exit 1; }
echo "RAPTOR_WINE_READY: Wine plus UMU/Proton, Proton Tools, installer registration and application launchers"
