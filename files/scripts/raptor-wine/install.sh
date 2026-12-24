#!/bin/bash
set -euo pipefail

# Raptor Wine keeps the ordinary Wine setup intact. The system "wine"
# command, default ~/.wine prefix, winecfg, wineboot, wineserver and winetricks
# remain the primary interface. Raptor adds simple desktop integration and an
# optional Proton path for games that benefit from Proton's runtime/patches.

# Wine may not be in the base image any more, it can come from the firstboot
# App Picker instead. The wrappers below check for Wine when they run and
# tell the user how to install it, so only warn here and keep building.
_wine_found=0
for c in wine wine64 wine-stable wine8 wine-core; do
  if command -v "$c" >/dev/null 2>&1; then _wine_found=1; break; fi
done
for c in /usr/bin/wine /usr/bin/wine64 /usr/bin/wine-stable /usr/bin/wine8 \
         /usr/bin/wine-core /usr/games/wine "$HOME/.local/bin/wine" \
         /opt/wine/bin/wine; do
  [[ -x "$c" ]] && { _wine_found=1; break; }
done
if command -v flatpak >/dev/null 2>&1 && flatpak list --app 2>/dev/null | grep -q '^org.winehq.Wine'; then
  _wine_found=1
fi
if [[ $_wine_found -eq 0 ]]; then
  echo "RAPTOR_WINE_WARNING: Wine is not installed in this image; the Raptor Wine wrappers will ask the user to install it from the App Picker." >&2
fi
cat <<'WINEBIN' > /usr/bin/raptor-wine-bin
#!/usr/bin/env bash
set -euo pipefail
# Single wine entry point used by all Raptor Wine wrappers. Resolves to a
# native wine on PATH if present, otherwise falls back to Flatpak's
# org.winehq.Wine so a Flatpak-installed wine works transparently.
if command -v wine >/dev/null 2>&1; then
  exec wine "$@"
elif command -v wine64 >/dev/null 2>&1; then
  exec wine64 "$@"
elif command -v wine-stable >/dev/null 2>&1; then
  exec wine-stable "$@"
elif command -v flatpak >/dev/null 2>&1 && flatpak list --app 2>/dev/null | grep -q '^org.winehq.Wine'; then
  exec flatpak run org.winehq.Wine "$@"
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
raptor_wine_bin() {
  local c
  # Native wine on PATH.
  for c in wine wine64 wine-stable wine8 wine-core wine64-8 wine64-unstable; do
    if command -v "$c" >/dev/null 2>&1; then printf '/usr/bin/raptor-wine-bin'; return 0; fi
  done
  # Native wine at a filesystem location.
  for c in /usr/bin/wine /usr/bin/wine64 /usr/bin/wine-stable /usr/bin/wine8 \
           /usr/bin/wine-core /usr/games/wine "$HOME/.local/bin/wine" \
           /usr/lib/wine/wine /opt/wine/bin/wine; do
    [[ -x "$c" ]] && { printf '/usr/bin/raptor-wine-bin'; return 0; }
  done
  # Flatpak wine: no native binary, but the raptor-wine-bin wrapper dispatches
  # to `flatpak run org.winehq.Wine` so it works transparently.
  if command -v flatpak >/dev/null 2>&1 && flatpak list --app 2>/dev/null | grep -q '^org.winehq.Wine'; then
    printf '/usr/bin/raptor-wine-bin'
    return 0
  fi
  return 1
}

# Wine may come from the App Picker, so it may not be in this image yet.
# Try a best-effort auto-install (Flatpak, works without reboot on atomic
# systems) before reporting it missing.
ensure_wine_installed() {
  if raptor_wine_bin >/dev/null 2>&1; then return 0; fi
  if command -v flatpak >/dev/null 2>&1; then
    echo "Raptor Wine: Wine not found; attempting to install org.winehq.Wine (this may take a while)..." >&2
    if flatpak install --user -y org.winehq.Wine >/dev/null 2>&1; then
      echo "Raptor Wine: Flatpak Wine installed." >&2
      if raptor_wine_bin >/dev/null 2>&1; then return 0; fi
    fi
  fi
  return 1
}

if ! ensure_wine_installed; then
  echo "Raptor Wine: Wine isn't installed." >&2
  echo "Checked: wine, wine64, wine-stable, wine8, wine-core in PATH and /usr/bin, /usr/games, ~/.local/bin, /opt/wine/bin." >&2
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
  exe="$(zenity --list --title="Raptor Proton, Add to launcher" \
    --text="Choose the application installed by the program you just ran." \
    --column="Application" --column="Executable" --hide-column=2 --print-column=2 \
    "${rows[@]}" 2>/dev/null)" || exit 0
  [[ -n "$exe" && -f "$exe" ]] || exit 0
fi

default_name="$(basename "$exe")"
default_name="${default_name%.[eE][xX][eE]}"
app_name="$(zenity --entry --title="Raptor Proton, Application name" \
  --text="Name to show in the application menu:" --entry-text="$default_name" 2>/dev/null)" || exit 0
[[ -n "$app_name" ]] || exit 0

category="$(zenity --list --radiolist --title="Raptor Proton, Application category" \
  --text="Choose where this application belongs in the menu." \
  --column="" --column="Menu section" TRUE "Game" FALSE "Utility" 2>/dev/null)" || exit 0
[[ "$category" == "Game" || "$category" == "Utility" ]] || exit 0

python3 - "$app_name" "$prefix" "$exe" "$category" <<'PY'
import hashlib
import os
import re
import sys

directory, name, prefix, executable, category = sys.argv[1:]
def key_escape(value):
    return value.replace("\\", "\\\\").replace("\n", "\\n").replace("\r", "")
def exec_quote(value):
    value = value.replace("\\", "\\\\").replace('"', '\\"')
    value = value.replace("$", "\\$")
    value = value.replace("%", "%%")
    return '"' + value + '"'

# Expose the prefix app as a TOOL: a CLI wrapper in ~/.local/bin plus one
# shared "Raptor Proton Tools" launcher, instead of an application-menu entry.
slug = re.sub(r"[^A-Za-z0-9._-]+", "-", name).strip("-") or "application"
tool_bin = os.path.expanduser("~/.local/bin/raptor-proton-" + slug[:48])
os.makedirs(os.path.dirname(tool_bin), exist_ok=True)
with open(tool_bin, "w", encoding="utf-8") as stream:
    stream.write("#!/bin/bash\n"
                 "# Raptor Proton tool: launch " + executable + " from the " + prefix + " prefix.\n"
                 "exec /usr/bin/raptor-proton-launch-installed " + exec_quote(prefix) + " "
                 + exec_quote(executable) + " \\$@\n")
os.chmod(tool_bin, 0o755)
tools_entry = os.path.expanduser("~/.local/share/applications/raptor-proton-tools.desktop")
os.makedirs(os.path.dirname(tools_entry), exist_ok=True)
with open(tools_entry, "w", encoding="utf-8") as stream:
    stream.write("[Desktop Entry]\n"
                 "Type=Application\n"
                 "Version=1.1\n"
                 "Name=Raptor Proton Tools\n"
                 "Comment=Launch Raptor Proton tools (prefixes)\n"
                 "Exec=/usr/bin/raptor-proton-manager\n"
                 "Icon=applications-system\n"
                 "Terminal=false\n"
                 "Categories=X-RaptorOS;Utility;\n")
print(tool_bin)
PY
# Refresh the application cache in the background rather than blocking the installer.
if command -v kbuildsycoca6 >/dev/null 2>&1; then
  kbuildsycoca6 --noincremental >/dev/null 2>&1 &
fi
command -v notify-send >/dev/null 2>&1 && notify-send --app-name="Raptor Proton" \
  "Added tool" "$app_name is now available as a Proton tool (in ~/.local/bin)."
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
      printf 'Wine binary: %s\n' "$(command -v wine 2>/dev/null || echo MISSING)"
      wine --version 2>&1 || true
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

raptor_wine_bin() {
  local c
  for c in wine wine64 wine-stable wine8 wine-core wine64-8 wine64-unstable; do
    if command -v "$c" >/dev/null 2>&1; then printf '/usr/bin/raptor-wine-bin'; return 0; fi
  done
  for c in /usr/bin/wine /usr/bin/wine64 /usr/bin/wine-stable /usr/bin/wine8 \
           /usr/bin/wine-core /usr/games/wine "$HOME/.local/bin/wine" \
           /usr/lib/wine/wine /opt/wine/bin/wine; do
    [[ -x "$c" ]] && { printf '/usr/bin/raptor-wine-bin'; return 0; }
  done
  if command -v flatpak >/dev/null 2>&1 && flatpak list --app 2>/dev/null | grep -q '^org.winehq.Wine'; then
    printf '/usr/bin/raptor-wine-bin'
    return 0
  fi
  return 1
}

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

raptor_wine_bin() {
  local c
  for c in wine wine64 wine-stable wine8 wine-core wine64-8 wine64-unstable; do
    if command -v "$c" >/dev/null 2>&1; then printf '/usr/bin/raptor-wine-bin'; return 0; fi
  done
  for c in /usr/bin/wine /usr/bin/wine64 /usr/bin/wine-stable /usr/bin/wine8 \
           /usr/bin/wine-core /usr/games/wine "$HOME/.local/bin/wine" \
           /usr/lib/wine/wine /opt/wine/bin/wine; do
    [[ -x "$c" ]] && { printf '/usr/bin/raptor-wine-bin'; return 0; }
  done
  if command -v flatpak >/dev/null 2>&1 && flatpak list --app 2>/dev/null | grep -q '^org.winehq.Wine'; then
    printf '/usr/bin/raptor-wine-bin'
    return 0
  fi
  return 1
}

ensure_wine_installed() {
  if raptor_wine_bin >/dev/null 2>&1; then return 0; fi
  if command -v flatpak >/dev/null 2>&1; then
    echo "Raptor Wine: Wine not found; attempting to install org.winehq.Wine (this may take a while)..." >&2
    if flatpak install --user -y org.winehq.Wine >/dev/null 2>&1; then
      echo "Raptor Wine: Flatpak Wine installed." >&2
      if raptor_wine_bin >/dev/null 2>&1; then return 0; fi
    fi
  fi
  return 1
}

# Wine is installed from the App Picker now, so it may not be here yet.
if ! ensure_wine_installed; then
  if command -v kdialog >/dev/null 2>&1; then
    kdialog --error "Wine isn't installed. Install it from the Raptor App Picker (or enable Flatpak for auto-install), then try again."
  elif command -v zenity >/dev/null 2>&1; then
    zenity --error --title="Raptor Wine" --text="Wine isn't installed. Install it from the Raptor App Picker (or enable Flatpak for auto-install), then try again."
  else
    echo "Raptor Wine: Wine isn't installed. Checked wine/wine64/wine-stable/wine8/wine-core in PATH, /usr/bin, /usr/games, ~/.local/bin, /opt/wine/bin, and Flatpak. Install Wine from the Raptor App Picker, or enable Flatpak and try again." >&2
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

# UMU comes with the Wine picker entry now, so it may not be here yet.
if ! command -v umu-run >/dev/null 2>&1; then
  if command -v kdialog >/dev/null 2>&1; then
    kdialog --error "UMU (the Proton runner) isn't installed yet. Open the Raptor App Picker and install Wine, then try again."
  elif command -v zenity >/dev/null 2>&1; then
    zenity --error --title="Raptor Proton" --text="UMU (the Proton runner) isn't installed yet. Open the Raptor App Picker and install Wine, then try again."
  else
    echo "Raptor Proton: UMU (the Proton runner) isn't installed yet. Open the Raptor App Picker and install Wine, then try again." >&2
  fi
  exit 1
fi

if command -v kdialog >/dev/null 2>&1; then
  action="$(kdialog --title="Raptor Proton" --menu="Choose an action" \
    launch "Launch a Windows app or game" \
    install "Install a Windows application" \
    register "Add an installed app to the menu" \
    prefixes "Manage Steam / Proton prefixes" \
    doctor "Run diagnostics")" || exit 0
else
  action="$(zenity --list --radiolist --title="Raptor Proton" \
    --text="Choose what you want to do." \
    --column="" --column="Action" TRUE "Launch" FALSE "Install" \
    FALSE "Add installed app" FALSE "Manage Steam / Proton prefixes" \
    FALSE "Run diagnostics" 2>/dev/null)" || exit 0
  case "$action" in
    Launch) action="launch" ;;
    Install) action="install" ;;
    "Add installed app") action="register" ;;
    "Manage Steam / Proton prefixes") action="prefixes" ;;
    "Run diagnostics") action="doctor" ;;
    *) exit 0 ;;
  esac
fi

case "$action" in
  register) exec /usr/bin/raptor-proton-register-apps "$prefix" --manual ;;
  prefixes) exec /usr/bin/raptor-proton-prefix-manager ;;
  doctor) exec /usr/bin/raptor-wine-doctor --gui ;;
  launch|install) ;;
  *) exit 0 ;;
esac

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
# Dialog backend: kdialog on Plasma, zenity elsewhere (Xfce). The Wine and
# Proton managers already use this pattern; the prefix manager used to
# hard-require kdialog and always exited 1 on a non-KDE desktop.
if command -v kdialog >/dev/null 2>&1; then
  DIALOG=kdialog
elif command -v zenity >/dev/null 2>&1; then
  DIALOG=zenity
else
  echo 'Raptor Proton: no graphical dialog (kdialog or zenity) is available.' >&2
  exit 1
fi
dlg_error() {
  if [[ "$DIALOG" == kdialog ]]; then kdialog --error "$1";
  else zenity --error --title="Raptor Proton" --text="$1"; fi
}
dlg_msg() {
  if [[ "$DIALOG" == kdialog ]]; then kdialog --msgbox "$1";
  else zenity --info --title="Raptor Proton" --text="$1"; fi
}
dlg_pick() {
  local prompt="$1"; shift
  if [[ "$DIALOG" == kdialog ]]; then
    kdialog --combobox "$prompt" "$@" --title 'Raptor Proton, choose prefix'
  else
    local args=()
    for item in "$@"; do args+=(FALSE "$item"); done
    zenity --list --radiolist --title="Raptor Proton, choose prefix" \
      --text="$prompt" --column="" --column="Prefix" "${args[@]}" 2>/dev/null
  fi
}
dlg_file() {
  if [[ "$DIALOG" == kdialog ]]; then
    kdialog --getopenfilename "$1" 'Windows programs (*.exe)' --title 'Choose installed program'
  else
    zenity --file-selection --title="Raptor Proton, Choose installed program" \
      --filename="$1/" --file-filter="Windows programs | *.exe" 2>/dev/null
  fi
}
dlg_name() {
  if [[ "$DIALOG" == kdialog ]]; then
    kdialog --inputbox "$1" "$2"
  else
    zenity --entry --title="Raptor Proton" --text="$1" --entry-text="$2" 2>/dev/null
  fi
}
command -v protontricks-launch >/dev/null 2>&1 || { dlg_error 'Protontricks launcher is not installed.'; exit 1; }
declare -a ids=()
declare -A roots=()
# Native Steam, the legacy ~/.steam symlink, and the official Flatpak. The
# Flatpak keeps compatdata under its own ~/.var/app tree, which the old
# two-path scan never looked at.
for root in \
  "$HOME/.steam/steam/steamapps/compatdata" \
  "$HOME/.local/share/Steam/steamapps/compatdata" \
  "$HOME/.var/app/com.valvesoftware.Steam/.local/share/Steam/steamapps/compatdata" \
  "$HOME/.var/app/com.valvesoftware.Steam/data/Steam/steamapps/compatdata"; do
  [[ -d "$root" ]] || continue
  for prefix in "$root"/*/pfx; do
    [[ -d "$prefix" ]] || continue
    id="$(basename "$(dirname "$prefix")")"
    if [[ -z "${roots[$id]:-}" ]]; then ids+=("$id"); roots[$id]="$prefix"; fi
  done
done
((${#ids[@]} > 0)) || { dlg_msg 'No Steam/Proton prefixes were found.'; exit 0; }
choice="$(dlg_pick 'Choose the Steam/Proton prefix:' "${ids[@]}")" || exit 0
[[ -n "$choice" ]] || exit 0
prefix="${roots[$choice]}"
exe="$(dlg_file "$prefix/drive_c")" || exit 0
[[ -n "$exe" && -f "$exe" ]] || exit 0
name="$(dlg_name 'Name shown for the tool:' "$(basename "$exe" .exe)")" || exit 0
[[ -n "$name" ]] || exit 0
safe="$(printf '%s' "$name" | tr -cd '[:alnum:] _.-' | sed 's/[[:space:]]\+/-/g')"
safe="${safe:-app}"
# Prefixes are exposed as TOOLS (CLI wrappers in ~/.local/bin plus one
# "Raptor Proton Tools" launcher), not as application-menu entries, so they
# don't clutter the app list the way ordinary apps do.
tools_dir="$HOME/.local/bin"
mkdir -p "$tools_dir"
tool_bin="$tools_dir/raptor-proton-${safe}"
cat > "$tool_bin" <<TOOL_EOF
#!/bin/bash
# Raptor Proton tool: launch "$exe" from the $choice prefix.
exec /usr/bin/raptor-proton-prefix-open "$choice" "$(printf '%q' "$exe")" "\$@"
TOOL_EOF
chmod 0755 "$tool_bin"
tool_entry="${XDG_DATA_HOME:-$HOME/.local/share}/applications/raptor-proton-tools.desktop"
mkdir -p "$(dirname "$tool_entry")"
cat > "$tool_entry" <<ENTRY
[Desktop Entry]
Type=Application
Version=1.1
Name=Raptor Proton Tools
Comment=Launch Raptor Proton tools (prefixes)
Exec=/usr/bin/raptor-proton-manager
Icon=applications-system
Terminal=false
Categories=X-RaptorOS;Utility;
ENTRY
command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database "$(dirname "$tool_entry")" >/dev/null 2>&1 || true
command -v kbuildsycoca6 >/dev/null 2>&1 && kbuildsycoca6 --noincremental >/dev/null 2>&1 || true
hash -r 2>/dev/null || true
dlg_msg "Added tool '$name' (run as 'raptor-proton-${safe}').";
PREFIX
cat <<'PREFIXOPEN' > /usr/bin/raptor-proton-prefix-open
#!/usr/bin/env bash
set -euo pipefail
[[ $# -ge 2 ]] || { echo 'Usage: raptor-proton-prefix-open STEAM_APP_ID executable.exe [args...]' >&2; exit 2; }
appid="$1"; shift
[[ "$appid" =~ ^[0-9]+$ ]] || { echo 'Invalid Steam app ID.' >&2; exit 2; }
exec protontricks-launch --appid "$appid" "$@"
PREFIXOPEN
chmod 0755 /usr/bin/raptor-proton-prefix-manager /usr/bin/raptor-proton-prefix-open
# ── Prefix tool: safe, non-destructive prefix inspect/backup/restore/migrate ──
# Never silently deletes or overwrites a prefix: backups go to a new destination
# (refusing to overwrite) and restores move the current prefix aside first.
cat <<'PREFIXTOOL' > /usr/bin/raptor-proton-prefix-tool
#!/usr/bin/env bash
# Raptor Proton prefix tool: safe, non-destructive prefix inspection,
# backup/restore, and migration staging. Never silently deletes or overwrites
# a prefix: backups are written to a new destination (refusing to overwrite),
# and restores move the current prefix aside first.
set -euo pipefail

PROG="$(basename -- "$0")"
log()  { printf '%s\n' "$*" >&2; }
die()  { printf '%s: %s\n' "$PROG" "$*" >&2; exit 1; }

# A healthy prefix has a fake C: drive and a Wine registry. Read-only.
prefix_validate() {
  local prefix="${1:-}"
  [[ -n "$prefix" ]] || return 2
  [[ -d "$prefix" ]] || { log "not a directory: $prefix"; return 3; }
  local problems=()
  [[ -d "$prefix/drive_c" ]] || problems+=("no drive_c")
  [[ -f "$prefix/system.reg" ]] || problems+=("no system.reg")
  [[ -f "$prefix/user.reg" ]] || problems+=("no user.reg")
  if (( ${#problems[@]} )); then
    log "incomplete prefix $prefix: ${problems[*]}"
    return 1
  fi
  log "healthy prefix: $prefix"
  return 0
}

# Is anything currently using the prefix? (a wineserver for it or a live process)
prefix_in_use() {
  local prefix="${1:-}"
  # A running wineserver bound to this prefix is the main signal.
  if pgrep -f "wineserver.*${prefix}" >/dev/null 2>&1; then return 0; fi
  if pgrep -f "WINEPREFIX=${prefix}" >/dev/null 2>&1; then return 0; fi
  return 1
}

# List prefixes: Steam Proton compatdata and Raptor umu prefixes.
prefix_list() {
  local roots=(
    "$HOME/.steam/steam/steamapps/compatdata"
    "$HOME/.local/share/Steam/steamapps/compatdata"
    "$HOME/.var/app/com.valvesoftware.Steam/.local/share/Steam/steamapps/compatdata"
    "$HOME/Games/umu"
  )
  local root p found=0
  for root in "${roots[@]}"; do
    [[ -d "$root" ]] || continue
    for p in "$root"/*/pfx; do
      [[ -d "$p" ]] || continue
      printf '%s\t%s\n' "$(basename "$(dirname "$p")")" "$p"
      found=1
    done
    # umu prefixes are the game dirs themselves (contain drive_c)
    for p in "$root"/*/; do
      [[ -d "$p/drive_c" ]] || continue
      [[ "$p" == */pfx ]] && continue
      printf '%s\t%s\n' "$(basename "$p")" "$p"
      found=1
    done
  done
  (( found )) || { log "no prefixes found"; return 1; }
  return 0
}

# Backup a prefix to a NEW destination. Refuses to overwrite an existing
# destination and refuses to run while the prefix is in use. Never deletes source.
prefix_backup() {
  local prefix="${1:-}" dest="${2:-}"
  [[ -n "$prefix" && -n "$dest" ]] || { log "usage: backup <prefix> <dest>"; return 2; }
  prefix_validate "$prefix" >/dev/null 2>&1 || die "refusing to backup an invalid prefix: $prefix"
  prefix_in_use "$prefix" && die "prefix $prefix is in use; close it before backing up"
  [[ -e "$dest" ]] && die "destination already exists (refusing to overwrite): $dest"
  mkdir -p -- "$(dirname -- "$dest")" || die "cannot create parent of $dest"
  # cp -a preserves everything; write to dest directly (dest was checked absent).
  cp -a -- "$prefix" "$dest" || die "backup failed"
  log "backed up $prefix -> $dest"
}

# Restore a backup into a target prefix. Moves the current prefix aside (never
# deletes it) and copies the backup back. Refuses if target doesn't exist or
# backup is missing/invalid.
prefix_restore() {
  local backup="${1:-}" target="${2:-}"
  [[ -n "$backup" && -n "$target" ]] || { log "usage: restore <backup> <target>"; return 2; }
  [[ -d "$backup" ]] || die "backup not found: $backup"
  prefix_validate "$backup" >/dev/null 2>&1 || die "backup is not a valid prefix: $backup"
  [[ -d "$target" ]] || die "target prefix does not exist: $target (create it first)"
  prefix_in_use "$target" && die "target $target is in use; close it before restoring"
  local aside="${target}.pre-restore-$(date +%Y%m%d-%H%M%S)"
  mv -- "$target" "$aside" || die "could not move current prefix aside: $target"
  if cp -a -- "$backup" "$target"; then
    log "restored $backup -> $target (previous prefix kept at $aside)"
    return 0
  fi
  # roll back
  mv -- "$aside" "$target" 2>/dev/null || true
  die "restore failed; rolled back to $target"
}

# Print a migration plan: back up first, then note the safe next step. Does
# not modify anything unless --execute is given, and even then it only backs
# up (it never deletes the old prefix); version switching is left to the
# user/toolchain after a verified backup.
prefix_migrate() {
  local prefix="${1:-}" backupdir="${2:-}" execute="${3:-no}"
  [[ -n "$prefix" && -n "$backupdir" ]] || { log "usage: migrate <prefix> <backupdir> [--execute]"; return 2; }
  prefix_validate "$prefix" >/dev/null 2>&1 || die "refusing to migrate an invalid prefix: $prefix"
  local stamp; stamp="$(date +%Y%m%d-%H%M%S)"
  local dest="$backupdir/${prefix##*/}.-$stamp"
  if [[ "$execute" == "--execute" ]]; then
    prefix_backup "$prefix" "$dest" || die "migration backup failed; aborting"
    log "migration backup complete: $dest"
    log "next: recreate/switch the prefix against the new Proton/Wine toolchain, then verify with 'validate'."
    log "The old prefix was NOT deleted; it is preserved at $prefix (and backed up at $dest)."
  else
    log "migration plan for $prefix:"
    log "  1. backup  -> $dest  (run: '$PROG migrate $prefix $backupdir --execute')"
    log "  2. switch the prefix to the new toolchain, keeping the old prefix intact."
    log "  3. validate the new prefix; restore with '$PROG restore <backup> <prefix>' if needed."
  fi
}


PREFIX_TOOL_TEST_ROOT=""
run_self_test() {
  local fails=0
  PREFIX_TOOL_TEST_ROOT="$(mktemp -d)"
  t() { # desc condition-command
    local desc="$1"; shift
    if "$@" >/dev/null 2>&1; then printf '  ok: %s\n' "$desc"
    else printf '  FAIL: %s\n' "$desc"; fails=$((fails+1)); fi
  }
  local root="$PREFIX_TOOL_TEST_ROOT"

  # fixtures: a healthy prefix and an incomplete one
  mkdir -p "$root/good/drive_c"
  : > "$root/good/system.reg"; : > "$root/good/user.reg"
  mkdir -p "$root/bad/drive_c"            # missing registries

  t "validate healthy" prefix_validate "$root/good"
  if prefix_validate "$root/bad" >/dev/null 2>&1; then
    printf '  FAIL: validate accepted an incomplete prefix\n'; fails=$((fails+1))
  else printf '  ok: validate rejects incomplete\n'; fi

  # backup to a new dest succeeds and preserves the source
  prefix_backup "$root/good" "$root/good.bak" 2>/dev/null
  t "backup creates dest" test -d "$root/good.bak"
  t "backup preserves source" test -d "$root/good/drive_c"
  t "backup has registry" test -f "$root/good.bak/system.reg"
  # backup refuses to overwrite an existing dest (subshell: die exits the subshell)
  if ( prefix_backup "$root/good" "$root/good.bak" ) >/dev/null 2>&1; then
    printf '  FAIL: backup overwrote an existing destination\n'; fails=$((fails+1))
  else printf '  ok: backup refuses to overwrite\n'; fi
  # backup refuses an invalid prefix
  if ( prefix_backup "$root/bad" "$root/bad.bak" ) >/dev/null 2>&1; then
    printf '  FAIL: backup accepted an invalid prefix\n'; fails=$((fails+1))
  else printf '  ok: backup rejects invalid prefix\n'; fi

  # restore: moves current aside, restores backup, keeps the aside
  mkdir -p "$root/rest/drive_c"
  : > "$root/rest/system.reg"; : > "$root/rest/user.reg"
  echo original > "$root/rest/drive_c/marker"
  prefix_restore "$root/good.bak" "$root/rest" 2>/dev/null
  t "restore replaces target with backup" bash -c "test -f '$root/rest/system.reg' && test ! -e '$root/rest/drive_c/marker'"
  t "restore keeps current aside" bash -c 'ls -d "$0".pre-restore-* >/dev/null 2>&1' "$root/rest"
  # restore rollbacks: invalid backup should not destroy target
  mkdir -p "$root/rest2/drive_c"
  : > "$root/rest2/system.reg"; : > "$root/rest2/user.reg"
  echo keep > "$root/rest2/drive_c/marker"
  if ( prefix_restore "$root/bad" "$root/rest2" ) >/dev/null 2>&1; then
    printf '  FAIL: restore accepted an invalid backup\n'; fails=$((fails+1))
  else
    t "restore rejects invalid backup" test -f "$root/rest2/drive_c/marker"
  fi

  # migrate plan (no execute) prints and changes nothing; execute backs up
  before="$(ls -A "$root")"
  prefix_migrate "$root/good" "$root/migs" >/dev/null 2>&1
  t "migrate plan does not modify" test "$(ls -A "$root")" = "$before"
  prefix_migrate "$root/good" "$root/migs" --execute >/dev/null 2>&1
  t "migrate execute creates backup" bash -c 'ls -d "$0"/*/ 2>/dev/null | grep -q . || ls -d "$0".* >/dev/null 2>&1' "$root/migs"

  echo
  if (( fails )); then printf 'self-test: %d failure(s)\n' "$fails"; exit 1; fi
  printf 'prefix tool self-test: all passed\n'
  rm -rf "$PREFIX_TOOL_TEST_ROOT"
  PREFIX_TOOL_TEST_ROOT=""
}

usage() {
  cat >&2 <<EOF
Usage: $PROG <command> [args]

Commands:
  list                       List known prefixes (Steam compatdata + ~/Games/umu)
  validate <prefix>          Report whether a prefix is healthy (read-only)
  backup <prefix> <dest>     Back up a prefix to a NEW dest (refuses to overwrite/in-use)
  restore <backup> <target>  Restore a backup, moving the current prefix aside first
  migrate <prefix> <dir> [--execute]
                             Print/perform a safe migration backup (never deletes)
  self-test                  Run built-in tests with fixtures
EOF
}

case "${1:-}" in
  list)     shift; prefix_list "$@" ;;
  validate) shift; prefix_validate "$@" ;;
  backup)   shift; prefix_backup "$@" ;;
  restore)  shift; prefix_restore "$@" ;;
  migrate)  shift; prefix_migrate "$@" ;;
  self-test) shift; run_self_test ;;
  *)        usage; exit 2 ;;
esac
PREFIXTOOL
chmod 0755 /usr/bin/raptor-proton-prefix-tool

cat <<'PREFIXTOOLDESK' > /usr/share/applications/raptor-proton-prefix-tool.desktop
[Desktop Entry]
Type=Application
Version=1.1
Name=Raptor Proton Prefix Tool
GenericName=Prefix management
Comment=Back up, restore and safely inspect Proton/Wine prefixes
Exec=raptor-proton-prefix-tool validate %f
Icon=applications-system
Terminal=false
Categories=X-RaptorOS;System;Utility;
PREFIXTOOLDESK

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
cat <<'PREFIXDESKTOP' > /usr/share/applications/raptor-proton-prefix-manager.desktop
[Desktop Entry]
Type=Application
Version=1.1
Name=Raptor Proton Prefix Apps
GenericName=Installed Windows applications
Comment=Add a program installed in a Steam/Proton prefix to application search
Exec=raptor-proton-prefix-manager
Icon=applications-games
Terminal=false
Categories=X-RaptorOS;Game;
PREFIXDESKTOP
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

for required in /usr/bin/raptor-wine /usr/bin/raptor-wine-proton /usr/bin/raptor-wine-open /usr/bin/raptor-proton-open /usr/bin/raptor-wine-doctor /usr/bin/raptor-proton-register-apps /usr/bin/raptor-proton-launch-installed /usr/bin/raptor-proton-prefix-manager /usr/bin/raptor-proton-prefix-open /usr/lib/raptor/launch-windows-app /usr/bin/raptor-wine-associations /usr/lib/systemd/user/raptor-wine-associations.service /usr/share/applications/raptor-wine-manager.desktop /usr/share/applications/raptor-proton-manager.desktop /usr/share/applications/raptor-proton-prefix-manager.desktop /usr/share/applications/raptor-wine-open.desktop /usr/share/applications/raptor-proton-open.desktop /usr/share/kio/servicemenus/raptor-wine.desktop; do
  [[ -s "$required" ]] || { echo "RAPTOR_WINE_PAYLOAD_MISSING:$required" >&2; exit 1; }
done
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
bash -n /usr/bin/raptor-proton-prefix-tool
/usr/bin/raptor-proton-prefix-tool self-test >/dev/null 2>&1 || { echo "PREFIX_TOOL_SELF_TEST_FAILED" >&2; exit 1; }
echo "RAPTOR_WINE_READY: Wine plus UMU/Proton, installer registration and application launchers"
