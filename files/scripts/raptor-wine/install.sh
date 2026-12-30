#!/bin/bash
set -euo pipefail

# Raptor Wine keeps the ordinary Wine setup intact. The system "wine"
# command, default ~/.wine prefix, winecfg, wineboot, wineserver and winetricks
# remain the primary interface. Raptor adds simple desktop integration and an
# optional Proton path for games that benefit from Proton's runtime/patches.
#
# System Wine (wine, winetricks, cabextract) is part of the Raptor OS image.
# Raptor Wine only configures and launches it; it never downloads or layers
# Wine behind the user's back.
mkdir -p /usr/lib/raptor
cat <<'WINECOMMON' > /usr/lib/raptor/wine-common.sh
# Shared Wine discovery for Raptor Wine tools. There is one detector so the
# manager, doctor, launcher and Raptor Wine never disagree about whether Wine
# is installed.
#
# Safe compatibility defaults shared by raw Wine and Proton launchers. Every
# value can be overridden in the caller's environment before launching.
raptor_wine_export_env() {
  export WINEDEBUG="${WINEDEBUG:--all,+err}"
  export WINE_LARGE_ADDRESS_AWARE="${WINE_LARGE_ADDRESS_AWARE:-1}"
  export PROTON_FORCE_LARGE_ADDRESS_AWARE="${PROTON_FORCE_LARGE_ADDRESS_AWARE:-1}"
  export STAGING_SHARED_MEMORY="${STAGING_SHARED_MEMORY:-1}"
  export PROTON_NO_ESYNC="${PROTON_NO_ESYNC:-0}"
  export PROTON_NO_FSYNC="${PROTON_NO_FSYNC:-0}"
  export MESA_SHADER_CACHE_DISABLE="${MESA_SHADER_CACHE_DISABLE:-false}"
}

raptor_flatpak_has_wine() {
  local user_data="${XDG_DATA_HOME:-${HOME:-}/.local/share}"
  if command -v flatpak >/dev/null 2>&1; then
    flatpak info org.winehq.Wine >/dev/null 2>&1 && return 0
    flatpak info --user org.winehq.Wine >/dev/null 2>&1 && return 0
  fi
  [[ -d "$user_data/flatpak/app/org.winehq.Wine" ]] && return 0
  [[ -d "${HOME:-}/.local/share/flatpak/app/org.winehq.Wine" ]] && return 0
  [[ -d "/var/lib/flatpak/app/org.winehq.Wine" ]] && return 0
  return 1
}

# Check that a Wine candidate really runs instead of only existing on disk.
# A broken library or a stub binary is not an installed Wine. Sets
# RAPTOR_WINE_VERSION and RAPTOR_WINE_PROBE_FAILED when the probe is refused.
raptor_wine_probe() {
  local bin="$1" kind="$2" out=""
  if [[ "$kind" == "flatpak" ]]; then
    command -v flatpak >/dev/null 2>&1 || return 1
    if ! out="$(timeout 25s flatpak run org.winehq.Wine --version 2>/dev/null)"; then
      RAPTOR_WINE_PROBE_FAILED="flatpak org.winehq.Wine did not start (--version failed or timed out)"
      return 1
    fi
  else
    [[ -x "$bin" ]] || return 1
    if ! out="$(timeout 10s "$bin" --version 2>/dev/null)"; then
      RAPTOR_WINE_PROBE_FAILED="$bin did not start (--version failed or timed out)"
      return 1
    fi
  fi
  out="$(printf '%s' "$out" | head -n 1 | tr -d '\r')"
  [[ -n "$out" ]] || return 1
  RAPTOR_WINE_VERSION="$out"
  return 0
}

raptor_find_wine() {
  RAPTOR_WINE_KIND=""
  RAPTOR_WINE_BIN=""
  RAPTOR_WINE_VERSION=""
  RAPTOR_WINE_PROBE_FAILED=""
  local c d
  # Native Wine on PATH. WineHQ packages use wine / wine64, while side-by-side
  # builds use wine-stable, wine-devel, wine-staging and versioned names.
  for c in wine wine64 wine-stable winehq-stable wine-devel winehq-devel \
           wine-staging winehq-staging wine8 wine9 wine10 wine11 \
           wine64-stable wine64-devel wine64-staging \
           wine-core wine64-8 wine64-9 wine64-10 wine64-unstable; do
    if command -v "$c" >/dev/null 2>&1; then
      d="$(command -v "$c")"
      if raptor_wine_probe "$d" native; then
        RAPTOR_WINE_KIND="native"
        RAPTOR_WINE_BIN="$d"
        return 0
      fi
    fi
  done
  # Native Wine at common filesystem locations, including WineHQ side-by-side
  # prefixes in /opt and the multiarch library directories.
  local -a paths=(
    /usr/bin/wine /usr/bin/wine64 /usr/bin/wine-stable /usr/bin/wine-devel
    /usr/bin/wine-staging /usr/bin/winehq-stable /usr/bin/winehq-devel
    /usr/bin/winehq-staging /usr/bin/wine8 /usr/bin/wine9 /usr/bin/wine10
    /usr/bin/wine-core /usr/games/wine
    /usr/local/bin/wine /usr/local/bin/wine64
    "${HOME:-}/.local/bin/wine" "${HOME:-}/.local/bin/wine64"
    "${HOME:-}/.local/share/wine/bin/wine"
    /opt/wine/bin/wine /opt/wine-stable/bin/wine /opt/wine-staging/bin/wine
    /opt/wine-devel/bin/wine
    /opt/winehq-stable/bin/wine /opt/winehq-devel/bin/wine
    /opt/winehq-staging/bin/wine
    /usr/lib/wine/wine /usr/lib/wine/wine64
    /usr/lib64/wine/wine /usr/lib64/wine/wine64
    /usr/lib/x86_64-linux-gnu/wine/wine /usr/lib/x86_64-linux-gnu/wine/wine64
    /usr/lib/i386-linux-gnu/wine/wine
  )
  # Any other WineHQ side-by-side directory, for example /opt/wine-10.0
  # or /opt/winehq-10.0.
  for c in /opt/wine*/bin/wine /opt/wine*/bin/wine64 \
           /opt/winehq*/bin/wine /opt/winehq*/bin/wine64; do
    [[ -x "$c" ]] && paths+=("$c")
  done
  for c in "${paths[@]}"; do
    if [[ -n "$c" && -x "$c" ]] && raptor_wine_probe "$c" native; then
      RAPTOR_WINE_KIND="native"
      RAPTOR_WINE_BIN="$c"
      return 0
    fi
  done
  # Flatpak Wine. Check both the system and the per-user installation: the
  # A user-installed --user Flatpak Wine must not be reported as missing. Also accept the on-disk app
  # folder when the Flatpak CLI is slow or unavailable.
  if raptor_flatpak_has_wine; then
    RAPTOR_WINE_KIND="flatpak"
    RAPTOR_WINE_BIN="flatpak"
    RAPTOR_WINE_PROBE_FAILED=""
    raptor_wine_probe flatpak flatpak || true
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

# True when a staged rpm-ostree deployment includes Wine; a layered Wine
# package only becomes available after a reboot.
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
  RAPTOR_WINE_ENSURE_REBOOT=0
  if raptor_wine_bin >/dev/null 2>&1; then
    RAPTOR_WINE_ENSURE_DETAIL="Wine is ready: ${RAPTOR_WINE_VERSION:-Wine} (${RAPTOR_WINE_KIND}: ${RAPTOR_WINE_BIN})."
    return 0
  fi
  if raptor_wine_pending_reboot; then
    RAPTOR_WINE_ENSURE_DETAIL="Wine is installed, but your system needs a reboot to finish installing it. Reboot, then try again."
    RAPTOR_WINE_ENSURE_REBOOT=1
    return 2
  fi
# Raptor Wine never installs or downloads Wine automatically. System Wine is
  # included in the image; this helper only reports what is present so every
  # launcher fails fast with one clear instruction instead of starting a slow,
  # invisible rpm-ostree transaction that later blocks system updates.
  RAPTOR_WINE_ENSURE_DETAIL="Wine is included in Raptor OS, but no working Wine program was found. Run 'raptor-wine-install' to repair the system Wine packages, then try again."
  return 1
}
WINECOMMON
chmod 0644 /usr/lib/raptor/wine-common.sh

. /usr/lib/raptor/wine-common.sh
if ! raptor_find_wine; then
  echo "RAPTOR_WINE_WARNING: Wine is not installed in this image; run raptor-wine-install to repair it." >&2
fi
cat <<'DETECT' > /usr/bin/raptor-wine-detect
#!/usr/bin/env bash
set -euo pipefail
# Report the Wine installation found by the shared detector. Used by Raptor
# Proton Tools, the doctor and scripts. --json prints one JSON object.
. /usr/lib/raptor/wine-common.sh
json=0
case "${1:-}" in
  --json|json) json=1 ;;
  -h|--help) echo "Usage: raptor-wine-detect [--json]"; exit 0 ;;
esac
ok=false; kind=""; bin=""; version=""; note=""
if raptor_find_wine; then
  ok=true
  kind="$RAPTOR_WINE_KIND"
  bin="$RAPTOR_WINE_BIN"
  version="$RAPTOR_WINE_VERSION"
  note="${RAPTOR_WINE_PROBE_FAILED:-}"
elif raptor_wine_pending_reboot; then
  note="Wine is installed, but a reboot is required to finish installing it."
fi
if [[ "$json" -eq 1 ]]; then
  j_escape() { local s="$1"; s="${s//\\/\\\\}"; s="${s//\"/\\\"}"; s="${s//$'\n'/ }"; printf '%s' "$s"; }
  printf '{"ok": %s, "kind": "%s", "binary": "%s", "version": "%s", "probe_note": "%s"}\n' \
    "$ok" "$(j_escape "$kind")" "$(j_escape "$bin")" "$(j_escape "$version")" "$(j_escape "$note")"
  [[ "$ok" == "true" ]]
  exit $?
fi
if [[ "$ok" == "true" ]]; then
  printf 'Wine detected: %s (%s: %s)\n' "${version:-unknown version}" "$kind" "$bin"
  exit 0
fi
[[ -n "$note" ]] && { printf '%s\n' "$note"; exit 2; }
printf 'Wine not installed.\n'
exit 1
DETECT
chmod 0755 /usr/bin/raptor-wine-detect

cat <<'INSTALLER' > /usr/bin/raptor-wine-install
#!/usr/bin/env bash
set -euo pipefail
# Explicit Wine check/repair tool used by Raptor Wine, Raptor Proton and the
# Raptor Proton Tools window. Exit codes: 0 ready, 2 reboot needed, 1 failed.
# It never runs on its own: wrappers only check with raptor_wine_ensure.
. /usr/lib/raptor/wine-common.sh
mode="${1:-install}"
case "$mode" in
  --status|status|--check|check)
    if raptor_find_wine; then
      printf 'Wine detected: %s (%s: %s)\n' "${RAPTOR_WINE_VERSION:-unknown version}" "$RAPTOR_WINE_KIND" "$RAPTOR_WINE_BIN"
      exit 0
    fi
    if raptor_wine_pending_reboot; then
      printf 'Wine is installed, but a reboot is required to finish installing it.\n'
      exit 2
    fi
    printf 'Wine is not installed.\n'
    exit 1
    ;;
  --json)
    exec /usr/bin/raptor-wine-detect --json
    ;;
  -h|--help|help)
    echo "Usage: raptor-wine-install [--status | --json | install | repair]"
    echo "Checks for the system Wine packages included in Raptor OS. With install or"
    echo "repair it shows live rpm-ostree/dnf progress while restoring Wine, winetricks"
    echo "and cabextract. Use --status to check without changing the system."
    exit 0
    ;;
  install|repair|--install|--repair) ;;
  *)
    echo "raptor-wine-install: unknown option '$mode' (try --help)" >&2
    exit 2
    ;;
esac

status=0
raptor_wine_ensure || status=$?
if [[ "$status" -eq 0 ]]; then
  printf '%s\n' "${RAPTOR_WINE_ENSURE_DETAIL:-Wine is ready.}"
  exit 0
fi

log_dir="${XDG_STATE_HOME:-$HOME/.local/state}/raptor"
log_file="$log_dir/wine-install.log"
mkdir -p "$log_dir" 2>/dev/null || true
say() {
  printf 'Raptor Wine: %s\n' "$*"
  { printf '[%s] %s\n' "$(date --iso-8601=seconds 2>/dev/null || date)" "$*"; } >>"$log_file" 2>/dev/null || true
}

if [[ "$status" -eq 2 ]]; then
  printf '%s\n' "${RAPTOR_WINE_ENSURE_DETAIL:-Wine is installed, reboot to finish.}" >&2
  exit 2
fi

say "System Wine is missing. Checking the Raptor OS Wine packages..."
if command -v notify-send >/dev/null 2>&1; then
  notify-send --app-name="Raptor OS" --icon=raptor-wine "Repairing Wine" \
    "Installing the system Wine packages. Progress is shown in the open window." >/dev/null 2>&1 || true
fi

# Stream every line of the installer to the terminal/window and the log so the
# user sees progress instead of a silent several-minute wait.
tmp_out="$(mktemp)"
trap 'rm -f "$tmp_out"' EXIT

# Streams the command output live to the terminal/window, the log file and the
# temporary capture used to detect a stale transaction. Called through an if/else
# so a failed command returns its exit code instead of aborting under set -e.
run_privileged() {
  if sudo -n true >/dev/null 2>&1; then
    printf 'Raptor Wine: Running: sudo -n %s\n' "$*"
    sudo -n "$@" 2>&1 | tee -a "$log_file" "$tmp_out"
    return "${PIPESTATUS[0]}"
  fi
  if command -v pkexec >/dev/null 2>&1 && [[ -t 0 || -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}${DBUS_SESSION_BUS_ADDRESS:-}" ]]; then
    printf 'Raptor Wine: Administrator permission is required for: %s\n' "$*"
    pkexec "$@" 2>&1 | tee -a "$log_file" "$tmp_out"
    return "${PIPESTATUS[0]}"
  fi
  printf 'Raptor Wine: Administrator access is needed to install the system Wine packages.\n' >&2
  return 1
}

rc=1
if command -v rpm-ostree >/dev/null 2>&1; then
  packages=(wine winetricks cabextract)
  say "Installing with rpm-ostree: ${packages[*]}. Packages download first; then reboot to finish."
  if run_privileged rpm-ostree install --idempotent "${packages[@]}"; then rc=0; else rc=$?; fi
  if [[ "$rc" -ne 0 ]] && grep -qiE 'Transaction in progress:.*wine' "$tmp_out"; then
    say "A stale Wine install transaction is blocking rpm-ostree. Cancelling it and retrying..."
    run_privileged rpm-ostree cancel || true
    sleep 2
    : >"$tmp_out"
    if run_privileged rpm-ostree install --idempotent "${packages[@]}"; then rc=0; else rc=$?; fi
  elif [[ "$rc" -ne 0 ]] && grep -qiE 'Transaction in progress' "$tmp_out"; then
    say "Another system package transaction is still running. Wait for it to finish, or cancel it with: sudo rpm-ostree cancel"
  fi
elif command -v dnf >/dev/null 2>&1; then
  say "Installing with dnf: wine winetricks cabextract."
  if run_privileged dnf install -y wine winetricks cabextract; then rc=0; else rc=$?; fi
else
  say "Neither rpm-ostree nor dnf is available, so the system Wine packages cannot be restored here."
  exit 1
fi

if [[ "$rc" -eq 0 ]]; then
  if raptor_wine_bin >/dev/null 2>&1; then
    say "Wine is ready: ${RAPTOR_WINE_VERSION:-Wine} (${RAPTOR_WINE_KIND:-native}: ${RAPTOR_WINE_BIN:-wine})."
    exit 0
  fi
  if raptor_wine_pending_reboot; then
    say "Wine was staged for the next deployment. Reboot now, then Raptor Wine works without another install."
    exit 2
  fi
  say "The Wine packages were requested, but no working wine program was found yet. Reboot, then run raptor-wine-install --status."
  exit 1
fi
say "Wine could not be installed (exit $rc). The last lines were:"
tail -n 3 "$tmp_out" 2>/dev/null | sed 's/^/  /' >&2 || true
say "Details: $log_file"
exit 1
INSTALLER
chmod 0755 /usr/bin/raptor-wine-install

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
raptor_wine_export_env

# System Wine is included in Raptor OS. Only check for it here; never start
# a package install from a launcher. If it is missing or a staged update needs
# a reboot, tell the user what to do and stop.
wine_status=0
raptor_wine_ensure || wine_status=$?
if [ "$wine_status" -ne 0 ]; then
  echo "Raptor Wine: ${RAPTOR_WINE_ENSURE_DETAIL:-Wine could not be started.}" >&2
  echo "Checked: wine, wine64, wine-stable, wine8, wine-core in PATH, /usr/bin, /usr/games, ~/.local/bin, /opt/wine*/bin, /usr/lib*/wine and Flatpak org.winehq.Wine." >&2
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
  *.exe|*.com|*.bat|*.cmd)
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

. /usr/lib/raptor/wine-common.sh
raptor_wine_export_env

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

# UMU comes with the Wine picker entry now, so it may not be here yet.
# Try installing Wine first, then fall back to running the program with Wine
# instead of failing with "umu-run: command not found".
target="${1:-}"
orig_args=("$@")
shift || true
[[ -n "$target" && -f "$target" ]] || {
  if [[ -n "$target" ]]; then
    echo "Raptor Proton: could not find the Windows program '$target', check the file name and try again." >&2
  else
    echo "Raptor Proton: no Windows program was given. Run it as: raptor-wine-proton program.exe" >&2
  fi
  exit 2
}

if ! command -v umu-run >/dev/null 2>&1; then
  . /usr/lib/raptor/wine-common.sh
  wine_status=0
  raptor_wine_ensure || wine_status=$?
  if ! command -v umu-run >/dev/null 2>&1; then
    if raptor_find_wine; then
      echo "Raptor Proton: UMU (the Proton runner) isn't installed. Starting this program with Wine instead." >&2
      exec /usr/bin/raptor-wine "${orig_args[@]}"
    fi
    echo "Raptor Proton: UMU (the Proton runner) isn't installed yet, and Wine is not available either." >&2
    if [[ -n "${RAPTOR_WINE_ENSURE_DETAIL:-}" ]]; then
      echo "Raptor Proton: ${RAPTOR_WINE_ENSURE_DETAIL}" >&2
    fi
    echo "Run 'raptor-wine-install' to repair the system Wine packages, then try again." >&2
    exit 1
  fi
fi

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

cat <<'WINEDIALOG' > /usr/bin/raptor-winedialog
#!/usr/bin/python3
"""GTK dialog host for Raptor Wine, Raptor Proton and Raptor Proton Tools.

kdialog and zenity run as their own applications, so on Wayland the taskbar
cannot match their windows to the Raptor launcher and shows a generic icon.
This helper runs under the launcher's application ID, which matches its
desktop file, so the taskbar shows the Raptor icon. It also sets the X11
program name so StartupWMClass matches on Xfce and X11 sessions.
"""
import os
import sys

import gi

gi.require_version("Gtk", "4.0")
from gi.repository import Gio, GLib, Gtk

MODE_FLAGS = ("--error", "--menu", "--open", "--text", "--entry")


def parse(argv):
    mode_index = len(argv)
    mode = ""
    for flag in MODE_FLAGS:
        if flag in argv:
            index = argv.index(flag)
            if index < mode_index:
                mode_index = index
                mode = flag
    head = argv[:mode_index]
    payload = argv[mode_index + 1:] if mode_index < len(argv) else []

    def option(flag, default=None):
        if flag in head:
            index = head.index(flag)
            if index + 1 < len(head):
                return head[index + 1]
        return default

    return (option("--app-id", "io.github.cerberus9dev.RaptorWine"),
            option("--title", "Raptor"), mode, payload)


APP_ID, TITLE, MODE, PAYLOAD = parse(sys.argv[1:])
GLib.set_prgname(APP_ID)
APP = Gtk.Application(application_id=APP_ID,
                      flags=Gio.ApplicationFlags.NON_UNIQUE)
FINISHED = [False]


def finish(value=None):
    if not FINISHED[0]:
        FINISHED[0] = True
        if value:
            print(value, flush=True)
    APP.quit()


def make_window(width, height):
    window = Gtk.ApplicationWindow(application=APP, title=TITLE)
    window.set_default_size(width, height)
    box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12)
    for side in ("top", "bottom", "start", "end"):
        getattr(box, "set_margin_" + side)(18)
    window.set_child(box)
    return window, box


def add_buttons(box, buttons):
    row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
    row.set_halign(Gtk.Align.END)
    row.set_margin_top(6)
    for label, callback, suggested in buttons:
        button = Gtk.Button(label=label)
        if suggested:
            button.add_css_class("suggested-action")
        button.connect("clicked", lambda _button, cb=callback: cb())
        row.append(button)
    box.append(row)


def build_error():
    window, box = make_window(460, 190)
    message = " ".join(PAYLOAD).strip() or "An error occurred."
    label = Gtk.Label(label=message, xalign=0, yalign=0, wrap=True)
    label.set_selectable(True)
    box.append(label)
    add_buttons(box, [("Close", lambda: finish(None), True)])
    window.present()


def build_menu():
    rows = [item for item in PAYLOAD if item]
    window, box = make_window(480, min(480, 130 + max(1, len(rows)) * 58))
    listbox = Gtk.ListBox()
    listbox.set_selection_mode(Gtk.SelectionMode.NONE)
    listbox.set_activate_on_single_click(True)
    for item in rows:
        parts = item.split("|", 2)
        value = parts[0]
        label_text = parts[1] if len(parts) > 1 else value
        subtitle = parts[2] if len(parts) > 2 else ""
        row = Gtk.ListBoxRow()
        row.value = value
        content = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2)
        content.set_margin_top(10)
        content.set_margin_bottom(10)
        content.set_margin_start(12)
        content.set_margin_end(12)
        text = Gtk.Label(xalign=0, label=label_text)
        content.append(text)
        if subtitle:
            sub = Gtk.Label(xalign=0, label=subtitle, wrap=True)
            sub.add_css_class("dim-label")
            content.append(sub)
        row.set_child(content)
        listbox.append(row)
    listbox.connect(
        "row-activated",
        lambda _listbox, row: finish(getattr(row, "value", None)),
    )
    scroll = Gtk.ScrolledWindow()
    scroll.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
    scroll.set_vexpand(True)
    scroll.set_child(listbox)
    box.append(scroll)
    add_buttons(box, [("Cancel", lambda: finish(None), False)])
    window.present()


def build_open():
    dialog = Gtk.FileChooserDialog(
        title=TITLE, action=Gtk.FileChooserAction.OPEN)
    dialog.set_application(APP)
    dialog.add_buttons(
        "Cancel", Gtk.ResponseType.CANCEL,
        "Select", Gtk.ResponseType.OK)
    dialog.set_modal(True)
    for spec in PAYLOAD[1:]:
        name, separator, patterns = spec.partition("|")
        file_filter = Gtk.FileFilter()
        file_filter.set_name(name if separator else "Files")
        for pattern in (patterns if separator else spec).split():
            file_filter.add_pattern(pattern)
        dialog.add_filter(file_filter)
    start = PAYLOAD[0] if PAYLOAD else ""
    if start and os.path.isdir(start):
        try:
            dialog.set_current_folder(Gio.File.new_for_path(start))
        except Exception:
            pass

    def on_response(dlg, response):
        chosen = ""
        if response == Gtk.ResponseType.OK:
            chosen_file = dlg.get_file()
            if chosen_file is not None:
                chosen = chosen_file.get_path() or ""
        dlg.close()
        finish(chosen)

    dialog.connect("response", on_response)
    dialog.present()


def build_text():
    window, box = make_window(780, 580)
    text = ""
    try:
        with open(PAYLOAD[0], encoding="utf-8", errors="replace") as handle:
            text = handle.read()
    except (IndexError, OSError) as exc:
        text = f"Could not read the diagnostics output: {exc}"
    view = Gtk.TextView()
    view.set_editable(False)
    view.set_cursor_visible(False)
    view.set_monospace(True)
    view.set_wrap_mode(Gtk.WrapMode.WORD_CHAR)
    view.set_left_margin(10)
    view.set_right_margin(10)
    view.set_top_margin(10)
    view.set_bottom_margin(10)
    view.get_buffer().set_text(text)
    scroll = Gtk.ScrolledWindow()
    scroll.set_hexpand(True)
    scroll.set_vexpand(True)
    scroll.set_child(view)
    box.append(scroll)
    add_buttons(box, [("Close", lambda: finish(None), True)])
    window.present()


def build_entry():
    window, box = make_window(460, 200)
    prompt = Gtk.Label(xalign=0, wrap=True,
                       label=PAYLOAD[0] if PAYLOAD else "Enter a value:")
    box.append(prompt)
    entry = Gtk.Entry()
    entry.set_text(PAYLOAD[1] if len(PAYLOAD) > 1 else "")
    entry.set_activates_default(True)
    entry.set_hexpand(True)
    box.append(entry)

    def accept():
        finish(entry.get_text().strip())

    add_buttons(box, [("Cancel", lambda: finish(None), False),
                      ("OK", accept, True)])
    window.set_default_widget(entry)
    window.present()
    entry.grab_focus()


def on_activate(_application):
    if MODE == "--error":
        build_error()
    elif MODE == "--menu":
        build_menu()
    elif MODE == "--open":
        build_open()
    elif MODE == "--text":
        build_text()
    elif MODE == "--entry":
        build_entry()
    else:
        APP.quit()


APP.connect("activate", on_activate)
sys.exit(APP.run([]))
WINEDIALOG
chmod 0755 /usr/bin/raptor-winedialog

cat <<'REGISTER' > /usr/bin/raptor-proton-register-apps
#!/usr/bin/env bash
set -euo pipefail

prefix="${1:-}"
mode="${2:-}"
[[ -d "$prefix/drive_c" ]] || exit 0
command -v raptor-winedialog >/dev/null 2>&1 || exit 0

tools_dialog() {
  raptor-winedialog --app-id io.github.cerberus9dev.RaptorProtonTools "$@"
}

exe=""
if [[ "$mode" == "--manual" ]]; then
  start_dir="$prefix/drive_c/Program Files"
  [[ -d "$start_dir" ]] || start_dir="$prefix/drive_c"
  exe="$(tools_dialog --title "Add an installed app" --open "$start_dir" \
    "Windows applications|*.exe" 2>/dev/null)" || exit 0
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
  menu_args=()
  for ((i = 0; i < ${#rows[@]}; i += 2)); do
    menu_args+=("${rows[i + 1]}|${rows[i]}|${rows[i + 1]}")
  done
  exe="$(tools_dialog --title "Raptor Proton Tools, Add app" \
    --menu "${menu_args[@]}" 2>/dev/null)" || exit 0
  [[ -n "$exe" && -f "$exe" ]] || exit 0
fi

default_name="$(basename "$exe")"
default_name="${default_name%.[eE][xX][eE]}"
app_name="$(tools_dialog --title "Raptor Proton Tools" \
  --entry "Name to show in Raptor Proton Tools:" "$default_name" 2>/dev/null)" || exit 0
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
  application/x-msi \
  application/x-ms-shortcut; do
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
  if command -v raptor-winedialog >/dev/null 2>&1; then
    raptor-winedialog \
      --app-id "${RAPTOR_DOCTOR_APP_ID:-io.github.cerberus9dev.RaptorWine}" \
      --title "Raptor Wine / Proton diagnostics" --text "$tmp"
  elif command -v kdialog >/dev/null 2>&1; then
    kdialog --title "Raptor Wine / Proton diagnostics" --icon raptor-wine \
      --textbox "$tmp" 780 580
  elif command -v zenity >/dev/null 2>&1; then
    zenity --text-info --title="Raptor Wine / Proton diagnostics" \
      --window-icon=/usr/share/icons/hicolor/scalable/apps/raptor-wine.svg \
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
if raptor_find_wine; then
  say "  [ok] $RAPTOR_WINE_KIND: $RAPTOR_WINE_BIN"
  say "  version: ${RAPTOR_WINE_VERSION:-unknown}"
  [[ -z "${RAPTOR_WINE_PROBE_FAILED:-}" ]] || say "  note: $RAPTOR_WINE_PROBE_FAILED"
  say "  WINEPREFIX: ${WINEPREFIX:-$HOME/.wine}"
else
  if raptor_wine_pending_reboot; then
    missing "wine is installed in the staged deployment; reboot to finish installing it"
  else
    missing "wine (not found on PATH, /opt/wine-*, /usr/lib*/wine or Flatpak org.winehq.Wine; run raptor-wine-install to repair the system Wine packages)"
  fi
fi
if command -v winetricks >/dev/null 2>&1; then
  say "  [ok] winetricks: $(command -v winetricks)"
else
  say "  [optional] winetricks is not installed"
fi
if command -v cabextract >/dev/null 2>&1; then
  say "  [ok] cabextract: $(command -v cabextract)"
else
  say "  [optional] cabextract is not installed; winetricks needs it for many installers"
fi
if command -v 7z >/dev/null 2>&1 || command -v 7zz >/dev/null 2>&1 || command -v 7za >/dev/null 2>&1; then
  say "  [ok] 7-Zip helper available"
else
  say "  [optional] 7-Zip helper is not installed; some installers cannot extract archives"
fi

say ""
say "Proton / UMU"
if command -v umu-run >/dev/null 2>&1; then
  say "  [ok] $(command -v umu-run)"
  umu-run --version 2>&1 | sed 's/^/  /' || true
else
  missing "umu-run (install Protontricks & UMU from the Raptor App Picker)"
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
#!/usr/bin/env python3
"""Raptor Wine: a simple Wine program manager and launcher.

This window is only for Wine and its default prefix. Steam and Proton
prefixes live in Raptor Proton, which is a separate app with a different
layout, so the two tools no longer look or act like the same menu.
"""

import os
import subprocess
import sys
import threading
import time
import traceback
from pathlib import Path

APP_ID = "io.github.cerberus9dev.RaptorWine"
WINE_BIN = "/usr/bin/raptor-wine-bin"
WINE_OPEN = "/usr/bin/raptor-wine-open"
WINE_DOCTOR = "/usr/bin/raptor-wine-doctor"
WINE_INSTALL = "/usr/bin/raptor-wine-install"
SKIP_DIRS = {
    "windows", "$recycle.bin", "system volume information", "programdata",
    "users", "temp", "tmp", "cache", "cache2", "caches", "gpucache",
    "code cache", "crashdumps", "crashpad", "logs", "microsoft",
    "packages", "redist", "vcredist", "directx", "installer",
}
SKIP_PREFIXES = (
    "unins", "uninstall", "setup", "install", "update", "vcredist",
    "vc_redist", "dxsetup", "crash", "redist", "repair", "bootstrapper",
)


def wine_prefix():
    raw = os.environ.get("WINEPREFIX")
    if raw:
        return Path(os.path.expanduser(raw))
    return Path.home() / ".wine"


def state_dir():
    base = os.environ.get("XDG_STATE_HOME")
    root = Path(base) if base else Path.home() / ".local" / "state"
    folder = root / "raptor"
    try:
        folder.mkdir(parents=True, exist_ok=True, mode=0o700)
    except OSError:
        pass
    return folder


def detect_wine():
    try:
        result = subprocess.run(
            [WINE_BIN, "--version"], capture_output=True, text=True, timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        return False, str(exc) or "Wine could not be started."
    version = (result.stdout or "").strip().splitlines()
    if result.returncode == 0 and version:
        return True, version[0]
    detail = (result.stderr or result.stdout or "").strip()
    return False, detail or "No working Wine program was found."


def scan_programs(prefix):
    """Find launchable files in drive_c with a short time and size cap."""
    drive = Path(prefix) / "drive_c"
    if not drive.is_dir():
        return []
    deadline = time.monotonic() + 2.0
    stack = [str(drive)]
    seen = set()
    results = []
    visited = 0
    while stack and len(results) < 120 and visited < 12000 and time.monotonic() < deadline:
        folder = stack.pop()
        try:
            with os.scandir(folder) as iterator:
                entries = list(iterator)
        except OSError:
            continue
        for entry in entries:
            visited += 1
            if visited >= 12000 or time.monotonic() >= deadline:
                break
            try:
                if entry.is_symlink():
                    continue
                if entry.is_dir(follow_symlinks=False):
                    if entry.name.lower() in SKIP_DIRS:
                        continue
                    stack.append(entry.path)
                    continue
                if not entry.is_file(follow_symlinks=False):
                    continue
                lower = entry.name.lower()
                if not lower.endswith((".exe", ".bat", ".cmd", ".com")):
                    continue
                if lower.startswith(SKIP_PREFIXES):
                    continue
                info = entry.stat(follow_symlinks=False)
                if info.st_size < 48 * 1024:
                    continue
            except OSError:
                continue
            path = entry.path
            if path in seen:
                continue
            seen.add(path)
            name = Path(entry.name).stem.replace("_", " ").strip() or entry.name
            try:
                relative = os.path.relpath(path, drive)
            except ValueError:
                relative = path
            results.append((name, relative, path))
    results.sort(key=lambda item: (item[0].casefold(), item[1].casefold()))
    return results


def open_folder(path):
    for program, args in (("xdg-open", [str(path)]), ("gio", ["open", str(path)])):
        try:
            subprocess.Popen(
                [program] + args, stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                start_new_session=True, close_fds=True,
            )
            return True
        except OSError:
            continue
    return False


def show_error(message):
    text = " ".join(str(message).split())[:600]
    for program, args in (
        ("raptor-winedialog", ["--app-id", APP_ID, "--title", "Raptor Wine", "--error", text]),
        ("kdialog", ["--title", "Raptor Wine", "--icon", "raptor-wine", "--error", text]),
        ("zenity", ["--error", "--title=Raptor Wine", "--window-icon=raptor-wine", "--no-markup", "--text=" + text]),
    ):
        try:
            subprocess.run([program] + args, timeout=120, check=False)
            return
        except (OSError, subprocess.SubprocessError):
            continue


def run_gui():
    try:
        import gi
        gi.require_version("Gtk", "4.0")
        gi.require_version("Adw", "1")
        from gi.repository import Adw, Gio, GLib, Gtk
    except (ImportError, ValueError) as exc:
        show_error(f"The GTK 4 / Libadwaita interface is unavailable: {exc}")
        print(f"Raptor Wine: GTK 4 / Libadwaita is unavailable ({exc}).", file=sys.stderr)
        return 1

    class WineWindow(Adw.ApplicationWindow):
        def __init__(self, app):
            super().__init__(application=app)
            self._alive = True
            self._generation = 0
            self._wine_ok = False
            self._wine_detail = "Checking Wine…"
            self._programs = []
            self._prefix = wine_prefix()
            self.set_title("Raptor Wine")
            self.set_default_size(760, 660)
            self._build_ui()
            self.refresh()

        def _build_ui(self):
            root = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
            self.set_content(root)

            header = Adw.HeaderBar()
            title = Adw.WindowTitle()
            title.set_title("Raptor Wine")
            title.set_subtitle("Run Windows programs with Wine")
            header.set_title_widget(title)

            self.spinner = Gtk.Spinner()
            self.spinner.set_visible(False)
            self.spinner.set_tooltip_text("Checking Wine and the prefix")
            header.pack_start(self.spinner)
            self.refresh_button = Gtk.Button(icon_name="view-refresh-symbolic")
            self.refresh_button.add_css_class("flat")
            self.refresh_button.set_tooltip_text("Refresh Wine status and programs")
            self.refresh_button.connect("clicked", lambda *_args: self.refresh())
            header.pack_end(self.refresh_button)
            run_button = Gtk.Button(label="Run program…")
            run_button.add_css_class("suggested-action")
            run_button.set_tooltip_text("Choose a Windows program to run with Wine")
            run_button.connect("clicked", self._choose_program)
            header.pack_end(run_button)
            root.append(header)

            self.toast_overlay = Adw.ToastOverlay()
            self.toast_overlay.set_vexpand(True)
            root.append(self.toast_overlay)

            scroll = Gtk.ScrolledWindow()
            scroll.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
            scroll.set_vexpand(True)
            clamp = Adw.Clamp()
            clamp.set_maximum_size(760)
            clamp.set_tightening_threshold(560)
            self.content = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=18)
            self.content.set_margin_top(12)
            self.content.set_margin_bottom(24)
            self.content.set_margin_start(16)
            self.content.set_margin_end(16)
            clamp.set_child(self.content)
            scroll.set_child(clamp)
            self.toast_overlay.set_child(scroll)
            self._build_content()

        def _toast(self, message):
            toast = Adw.Toast.new(message)
            toast.set_timeout(3)
            self.toast_overlay.add_toast(toast)

        def _clear(self):
            child = self.content.get_first_child()
            while child is not None:
                following = child.get_next_sibling()
                self.content.remove(child)
                child = following

        def refresh(self, message=None):
            if not self._alive:
                return
            self._generation += 1
            generation = self._generation
            self.refresh_button.set_sensitive(False)
            self.spinner.set_visible(True)
            self.spinner.start()

            def worker():
                ok, detail = detect_wine()
                prefix = wine_prefix()
                programs = scan_programs(prefix)

                def deliver():
                    if not self._alive or generation != self._generation:
                        return False
                    self._wine_ok = ok
                    self._wine_detail = detail
                    self._prefix = prefix
                    self._programs = programs
                    self.spinner.stop()
                    self.spinner.set_visible(False)
                    self.refresh_button.set_sensitive(True)
                    self._build_content()
                    if message:
                        self._toast(message)
                    return False

                GLib.idle_add(deliver)

            threading.Thread(target=worker, name="raptor-wine-scan", daemon=True).start()

        def _make_row(self, title, subtitle, icon_name=None):
            row = Adw.ActionRow(title=title, subtitle=subtitle)
            if icon_name:
                icon = Gtk.Image.new_from_icon_name(icon_name)
                icon.set_pixel_size(20)
                row.add_prefix(icon)
            return row

        def _build_content(self):
            self._clear()
            prefix = self._prefix
            drive_c = prefix / "drive_c"
            ready = drive_c.is_dir()

            status_group = Adw.PreferencesGroup(title="Wine", description="Wine runs Windows programs on Raptor OS. This page only uses the default Wine prefix.")
            if self._wine_ok:
                wine_row = self._make_row("Wine is ready", self._wine_detail, "emblem-ok-symbolic")
            else:
                wine_row = self._make_row("Wine needs attention", self._wine_detail, "raptor-wine")
            status_group.add(wine_row)

            state = "C: drive ready" if ready else "No C: drive yet; it is created when the first program runs"
            prefix_row = self._make_row("Wine prefix", f"{prefix}  ·  {state}", "drive-harddisk-symbolic")
            open_drive = Gtk.Button(label="Open C: drive")
            open_drive.set_valign(Gtk.Align.CENTER)
            open_drive.set_sensitive(ready)
            open_drive.connect("clicked", lambda *_args: self._open_drive())
            prefix_row.add_suffix(open_drive)
            status_group.add(prefix_row)
            self.content.append(status_group)

            run_group = Adw.PreferencesGroup(title="Run a program", description="Choose an EXE, MSI installer, batch file or shortcut. Wine starts it in its own window.")
            run_row = Adw.ActionRow(title="Choose a Windows program…", subtitle="Browse for a file on this computer")
            run_row.set_activatable(True)
            run_icon = Gtk.Image.new_from_icon_name("document-open-symbolic")
            run_icon.set_pixel_size(20)
            run_row.add_prefix(run_icon)
            choose = Gtk.Button(label="Choose…")
            choose.add_css_class("suggested-action")
            choose.set_valign(Gtk.Align.CENTER)
            choose.connect("clicked", self._choose_program)
            run_row.add_suffix(choose)
            run_row.connect("activated", self._choose_program)
            run_group.add(run_row)
            self.content.append(run_group)

            programs_group = Adw.PreferencesGroup(title="Installed in this prefix", description="Programs found inside the prefix C: drive. Press Run to start one with Wine.")
            if self._programs:
                for name, relative, path in self._programs:
                    row = self._make_row(name, relative, "application-x-executable-symbolic")
                    folder_btn = Gtk.Button(icon_name="folder-open-symbolic")
                    folder_btn.add_css_class("flat")
                    folder_btn.set_valign(Gtk.Align.CENTER)
                    folder_btn.set_tooltip_text("Open program folder")
                    folder_btn.connect("clicked", lambda _b, p=path: self._open_folder(Path(p).parent))
                    row.add_suffix(folder_btn)
                    run_btn = Gtk.Button(label="Run")
                    run_btn.add_css_class("suggested-action")
                    run_btn.set_valign(Gtk.Align.CENTER)
                    run_btn.connect("clicked", lambda _b, p=path, n=name: self._run_path(p, n))
                    row.add_suffix(run_btn)
                    programs_group.add(row)
            else:
                empty_row = self._make_row("No programs found yet", "Run an installer or copy a program into C: drive, then press Refresh.")
                empty_row.set_activatable(False)
                programs_group.add(empty_row)
            self.content.append(programs_group)

            tools_group = Adw.PreferencesGroup(title="Wine tools")
            config_row = self._make_row("Wine configuration", "Open winecfg to change the Windows version, libraries and drives.", "preferences-system-symbolic")
            config_btn = Gtk.Button(label="Open")
            config_btn.set_valign(Gtk.Align.CENTER)
            config_btn.connect("clicked", self._open_config)
            config_row.add_suffix(config_btn)
            tools_group.add(config_row)

            diag_row = self._make_row("Diagnostics", "Check Wine, the prefix and graphics setup without changing anything.", "utilities-system-monitor-symbolic")
            diag_btn = Gtk.Button(label="Run")
            diag_btn.set_valign(Gtk.Align.CENTER)
            diag_btn.connect("clicked", self._open_diagnostics)
            diag_row.add_suffix(diag_btn)
            tools_group.add(diag_row)

            repair_row = self._make_row("Repair Wine packages", "Restore the Wine packages included in Raptor OS if Wine is missing.", "view-refresh-symbolic")
            repair_btn = Gtk.Button(label="Repair…")
            repair_btn.set_valign(Gtk.Align.CENTER)
            repair_btn.connect("clicked", self._repair_wine)
            repair_row.add_suffix(repair_btn)
            tools_group.add(repair_row)
            self.content.append(tools_group)

        def _spawn(self, args, label, env_extra=None):
            env = os.environ.copy()
            env.setdefault("WINEPREFIX", str(self._prefix))
            if env_extra:
                env.update(env_extra)
            log_path = state_dir() / "raptor-wine.log"
            try:
                with open(log_path, "a", encoding="utf-8") as log:
                    log.write(f"\n--- {label}: {' '.join(args)} ---\n")
                    log.flush()
                    subprocess.Popen(
                        args, stdin=subprocess.DEVNULL, stdout=log,
                        stderr=subprocess.STDOUT, env=env,
                        start_new_session=True, close_fds=True,
                    )
            except OSError as exc:
                self._toast(f"Could not start {label}: {exc}")
                return False
            self._toast(f"Started {label}.")
            return True

        def _run_path(self, path, name):
            if not os.path.isfile(path):
                self._toast("That program file no longer exists.")
                self.refresh()
                return
            self._spawn([WINE_OPEN, path], name or os.path.basename(path))

        def _choose_program(self, *_args):
            try:
                dialog = Gtk.FileDialog(title="Choose a Windows program", modal=True)
                file_filter = Gtk.FileFilter()
                file_filter.set_name("Windows programs")
                for pattern in ("*.exe", "*.EXE", "*.msi", "*.MSI", "*.bat", "*.cmd", "*.com", "*.lnk"):
                    file_filter.add_pattern(pattern)
                filters = Gio.ListStore.new(Gtk.FileFilter)
                filters.append(file_filter)
                dialog.set_filters(filters)
                dialog.set_default_filter(file_filter)
                dialog.set_initial_folder(Gio.File.new_for_path(str(Path.home())))
            except (AttributeError, TypeError, ValueError, GLib.Error):
                self._toast("This GTK version cannot show a file chooser. Run: raptor-wine-open FILE")
                return

            def finish(dlg, result):
                try:
                    chosen = dlg.open_finish(result)
                except (AttributeError, ValueError, GLib.Error):
                    return
                path = chosen.get_path() if chosen is not None else None
                if path:
                    self._run_path(path, Path(path).name)

            dialog.open(self, None, finish)

        def _open_drive(self):
            drive = self._prefix / "drive_c"
            if not drive.is_dir():
                self._toast("The prefix has no C: drive yet. Run a program once to create it.")
                return
            if not open_folder(drive):
                self._toast("No file manager was found to open the folder.")

        def _open_folder(self, folder):
            if not Path(folder).is_dir():
                self._toast("That folder no longer exists.")
                return
            if not open_folder(folder):
                self._toast("No file manager was found to open the folder.")

        def _open_config(self, *_args):
            self._spawn([WINE_BIN, "winecfg"], "Wine configuration")

        def _open_diagnostics(self, *_args):
            self._spawn(
                [WINE_DOCTOR, "--gui"], "Diagnostics",
                env_extra={"RAPTOR_DOCTOR_APP_ID": APP_ID},
            )

        def _repair_wine(self, *_args):
            self._spawn([WINE_INSTALL, "repair"], "Wine repair")
            self._toast("Wine repair started. Follow the system prompt and reboot if asked.")

    class WineApplication(Adw.Application):
        def __init__(self):
            super().__init__(application_id=APP_ID)
            self.window = None

        def do_activate(self):
            if self.window is None:
                self.window = WineWindow(self)
                self.window.connect("destroy", self._on_destroyed)
            self.window.present()

        def _on_destroyed(self, *_args):
            self.window = None

    GLib.set_application_name("Raptor Wine")
    try:
        Gtk.Window.set_default_icon_name("raptor-wine")
    except AttributeError:
        pass
    try:
        return WineApplication().run([sys.argv[0]])
    except Exception:  # noqa: BLE001
        detail = traceback.format_exc()
        show_error(detail)
        print("Raptor Wine: could not open the window:", file=sys.stderr)
        print(detail, file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(run_gui())
WINEMANAGER
cat <<'PROTONMANAGER' > /usr/bin/raptor-proton-manager
#!/usr/bin/env bash
set -euo pipefail
# Raptor Proton is the Steam and Proton game/app manager. It opens the full
# prefix manager window from raptor-proton-tools, branded as Raptor Proton.
# Raptor Wine is a separate, simpler app for the default Wine prefix.

# Remove an old per-user Proton Tools launcher that pointed at this wrapper.
stale_tools_entry="$HOME/.local/share/applications/raptor-proton-tools.desktop"
if [[ -f "$stale_tools_entry" ]] && grep -qE '^Exec=/usr/bin/raptor-proton-(manager|prefix-manager)$' "$stale_tools_entry" 2>/dev/null; then
  rm -f "$stale_tools_entry"
  command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database "$(dirname "$stale_tools_entry")" >/dev/null 2>&1 || true
fi

exec /usr/bin/raptor-proton-tools "$@"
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
"""Raptor Proton Tools: manage apps that live in Steam/Proton and UMU prefixes."""

import json
import os
import re
import shlex
import signal
import subprocess
import sys
import threading
import time
import traceback
from pathlib import Path

LAUNCHER = "/usr/bin/raptor-proton-prefix-open"
WINE_DETECT = "/usr/bin/raptor-wine-detect"
WINE_INSTALL = "/usr/bin/raptor-wine-install"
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


def detect_wine():
    """Return the Wine installation reported by the shared Raptor detector."""
    empty = {"ok": False, "kind": "", "binary": "", "version": "", "note": ""}
    try:
        proc = subprocess.run(
            [WINE_DETECT, "--json"], capture_output=True, text=True, timeout=45,
            check=False)
        raw = (proc.stdout or "").strip()
        if raw:
            data = json.loads(raw.splitlines()[-1])
            if isinstance(data, dict):
                return {
                    "ok": bool(data.get("ok")),
                    "kind": str(data.get("kind") or ""),
                    "binary": str(data.get("binary") or ""),
                    "version": str(data.get("version") or ""),
                    "note": str(data.get("probe_note") or data.get("note") or ""),
                }
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    return empty


def install_wine(timeout=900, progress=None):
    """Run the system Wine repair and stream live progress lines.

    The installer prints every rpm-ostree/dnf step. Each line is passed to
    progress() so the window shows what is happening instead of a silent
    wait. Returns (exit code, last output line).
    """
    last_line = ""
    try:
        proc = subprocess.Popen(
            [WINE_INSTALL],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            bufsize=1,
            start_new_session=True,
        )
    except OSError as exc:
        return 1, str(exc)
    timed_out = threading.Event()

    def watchdog():
        # The installer may be silent while pkexec/rpm-ostree waits. Reading
        # stdout alone would never reach the timeout, so a timer kills the
        # whole process group and closes the pipe.
        timed_out.set()
        try:
            os.killpg(proc.pid, signal.SIGTERM)
        except OSError:
            pass

        def hard_kill():
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except OSError:
                pass
        killer = threading.Timer(3.0, hard_kill)
        killer.daemon = True
        killer.start()

    timer = threading.Timer(timeout, watchdog)
    timer.daemon = True
    timer.start()
    try:
        if proc.stdout is not None:
            for raw_line in proc.stdout:
                if timed_out.is_set():
                    break
                line = raw_line.strip()
                if not line:
                    continue
                last_line = line[:300]
                if progress is not None:
                    try:
                        progress(last_line)
                    except (OSError, RuntimeError, TypeError, ValueError) as exc:
                        print(f"[raptor-proton-tools] progress callback failed: {exc}",
                              file=sys.stderr)
        try:
            returncode = proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            watchdog()
            returncode = proc.wait(timeout=5)
        if timed_out.is_set():
            return 1, ("Installing Wine took too long. Check your "
                       "connection and try again.")
        return returncode, last_line
    finally:
        timer.cancel()
        if proc.stdout is not None:
            proc.stdout.close()


def data_dir():
    return Path(os.environ.get("XDG_DATA_HOME") or str(home_dir() / ".local" / "share"))


def state_dir():
    return Path(os.environ.get("XDG_STATE_HOME") or str(home_dir() / ".local" / "state"))


def tools_file():
    return data_dir() / "raptor" / "proton-tools.json"


def bin_dir():
    return home_dir() / ".local" / "bin"


def human_path(value):
    """Shorten a path under the home folder to ~ for display."""
    text = str(value or "")
    home = str(home_dir())
    if text == home:
        return "~"
    if text.startswith(home + os.sep):
        return "~" + text[len(home):]
    return text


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


def _wrapper_path(entry):
    return bin_dir() / f"raptor-proton-{entry['slug']}"


def _preserve_corrupt_tools_file(exc):
    """Move an unreadable tool list aside so the next save cannot overwrite it."""
    path = tools_file()
    backup = path.with_name(f"{path.name}.corrupt")
    suffix = 1
    while backup.exists():
        backup = path.with_name(f"{path.name}.corrupt.{suffix}")
        suffix += 1
    try:
        path.replace(backup)
        print(
            f"[raptor-proton-tools] tool list was unreadable, kept a backup at {backup}: {exc}",
            file=sys.stderr,
        )
    except OSError as backup_error:
        print(
            f"[raptor-proton-tools] tool list was unreadable and could not be backed up "
            f"({exc}; {backup_error})",
            file=sys.stderr,
        )


def load_tools(import_legacy=True):
    path = tools_file()
    if import_legacy and not path.exists():
        import_legacy_tools()
    tools = []
    try:
        raw = path.read_text(encoding="utf-8")
    except FileNotFoundError:
        return tools
    except OSError as exc:
        print(f"[raptor-proton-tools] could not read {path}: {exc}", file=sys.stderr)
        return tools
    try:
        data = json.loads(raw)
    except ValueError as exc:
        _preserve_corrupt_tools_file(exc)
        return tools
    if isinstance(data, dict):
        data = data.get("tools", [])
    if not isinstance(data, list):
        _preserve_corrupt_tools_file(ValueError("tool list has an unexpected shape"))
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
    try:
        with temporary.open("w", encoding="utf-8") as stream:
            stream.write(payload)
            stream.flush()
            os.fsync(stream.fileno())
        os.chmod(temporary, 0o600)
        os.replace(temporary, path)
    except OSError:
        try:
            temporary.unlink(missing_ok=True)
        except OSError:
            pass
        raise


def write_wrapper(entry):
    bin_dir().mkdir(parents=True, exist_ok=True)
    wrapper = _wrapper_path(entry)
    temporary = wrapper.with_name(f".{wrapper.name}.tmp-{os.getpid()}")
    body = (
        "#!/bin/bash\n"
        f"# Raptor Proton tool: {entry['name']}\n"
        f"exec {LAUNCHER} {shlex.quote(entry['prefix'])} {shlex.quote(entry['exe'])} \"$@\"\n"
    )
    try:
        with temporary.open("w", encoding="utf-8") as stream:
            stream.write(body)
            stream.flush()
            os.fsync(stream.fileno())
        os.chmod(temporary, 0o755)
        os.replace(temporary, wrapper)
    except OSError:
        try:
            temporary.unlink(missing_ok=True)
        except OSError:
            pass
        raise


def _read_wrapper_snapshot(entry):
    wrapper = _wrapper_path(entry)
    try:
        return wrapper.read_text(encoding="utf-8") if wrapper.is_file() else None
    except OSError:
        return None


def _restore_wrapper_snapshot(entry, snapshot):
    wrapper = _wrapper_path(entry)
    try:
        if snapshot is None:
            wrapper.unlink(missing_ok=True)
        else:
            temporary = wrapper.with_name(f".{wrapper.name}.restore-{os.getpid()}")
            temporary.write_text(snapshot, encoding="utf-8")
            os.chmod(temporary, 0o755)
            os.replace(temporary, wrapper)
    except OSError as exc:
        print(f"[raptor-proton-tools] could not restore wrapper {wrapper}: {exc}", file=sys.stderr)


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
    real_prefix = os.path.realpath(prefix)
    real_exe = os.path.realpath(exe)
    try:
        inside_prefix = os.path.commonpath([real_prefix, real_exe]) == real_prefix
    except ValueError:
        inside_prefix = False
    if not inside_prefix:
        raise ValueError("The selected program must be inside this prefix.")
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
    snapshot = _read_wrapper_snapshot(entry)
    write_wrapper(entry)
    try:
        save_tools(tools)
    except OSError:
        _restore_wrapper_snapshot(entry, snapshot)
        raise
    return entry


def rename_tool(slug, name):
    display = " ".join(str(name or "").split())
    if not display:
        raise ValueError("Write a name first.")
    tools = load_tools(import_legacy=False)
    entry = next((item for item in tools if item.get("slug") == slug), None)
    if entry is None:
        return None
    entry["name"] = display
    snapshot = _read_wrapper_snapshot(entry)
    write_wrapper(entry)
    try:
        save_tools(tools)
    except OSError:
        _restore_wrapper_snapshot(entry, snapshot)
        raise
    return entry


def find_tool(slug):
    return next((item for item in load_tools() if item.get("slug") == slug), None)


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


def open_in_file_manager(path):
    """Open a folder with the desktop file manager."""
    target = Path(path)
    if not target.exists():
        raise ValueError("That folder does not exist yet.")
    for program, args in (("xdg-open", [str(target)]), ("gio", ["open", str(target)])):
        binary = shutil_which(program)
        if not binary:
            continue
        try:
            subprocess.Popen(
                [binary] + args,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
                close_fds=True,
            )
            return True
        except OSError:
            continue
    raise OSError("No file manager opener was found.")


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
        ("raptor-winedialog", ["--app-id", "io.github.cerberus9dev.RaptorProton", "--title", "Raptor Proton", "--error", text]),
        ("kdialog", ["--title", "Raptor Proton", "--icon", "raptor-proton", "--error", text]),
        ("zenity", ["--error", "--title=Raptor Proton", "--window-icon=/usr/share/icons/hicolor/scalable/apps/raptor-proton.svg", "--no-markup", "--text=" + text]),
    ):
        binary = shutil_which(program)
        if not binary:
            continue
        try:
            subprocess.run([binary] + args, timeout=120, check=False)
            break
        except (OSError, subprocess.SubprocessError):
            continue
    return log_path


def run_gui():
    clean_stale_desktop_entry()
    try:
        import gi
        gi.require_version("Gtk", "4.0")
        gi.require_version("Adw", "1")
        from gi.repository import Adw, Gio, GLib, Gtk
    except (ImportError, ValueError) as exc:
        report_gui_error(f"The GTK 4 / Libadwaita interface is unavailable: {exc}")
        print(f"Raptor Proton Tools: the GTK 4 / Libadwaita interface is unavailable ({exc}).", file=sys.stderr)
        return 1

    def esc(text):
        return GLib.markup_escape_text(str(text or ""))

    class ToolsWindow(Adw.ApplicationWindow):
        def __init__(self, app):
            super().__init__(application=app)
            self._alive = True
            self._scan_generation = 0
            self._tools = []
            self._prefixes = []
            self._apps_by_prefix = {}
            self._search_text = ""
            self._kind_filter = "all"
            self._loaded_once = False
            self._wine_info = None
            self._wine_installing = False
            self._wine_progress_text = ""
            self.wine_progress_row = None
            self.wine_install_btn = None
            self.connect("close-request", self._on_close_request)
            self.set_title("Raptor Proton")
            self.set_default_size(1040, 760)
            self._build_ui()
            self.refresh()

        def _on_close_request(self, _window):
            self._alive = False
            return False

        def _build_ui(self):
            root = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
            self.set_content(root)

            header = Adw.HeaderBar()
            proton_title = Adw.WindowTitle()
            proton_title.set_title("Raptor Proton")
            proton_title.set_subtitle("Steam, Proton and UMU app manager")
            header.set_title_widget(proton_title)
            self.spinner = Gtk.Spinner()
            self.spinner.set_visible(False)
            self.spinner.set_tooltip_text("Scanning prefixes")
            header.pack_start(self.spinner)
            self.refresh_button = Gtk.Button(icon_name="view-refresh-symbolic")
            self.refresh_button.add_css_class("flat")
            self.refresh_button.set_tooltip_text("Scan prefixes again (F5)")
            self.refresh_button.connect("clicked", lambda *_args: self.refresh())
            header.pack_end(self.refresh_button)
            header.pack_end(self._build_menu_button())
            root.append(header)

            self.toast_overlay = Adw.ToastOverlay()
            self.toast_overlay.set_vexpand(True)
            root.append(self.toast_overlay)
            main = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=0)
            self.toast_overlay.set_child(main)

            self.error_banner = Adw.Banner.new("")
            self.error_banner.set_button_label("Dismiss")
            self.error_banner.connect("button-clicked", lambda *_args: self.error_banner.set_revealed(False))
            self.error_banner.set_revealed(False)
            main.append(self.error_banner)

            toolbar = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
            toolbar.set_margin_top(10)
            toolbar.set_margin_bottom(6)
            toolbar.set_margin_start(14)
            toolbar.set_margin_end(14)
            main.append(toolbar)

            self.search_entry = Gtk.SearchEntry()
            self.search_entry.set_placeholder_text("Search tools, games or prefixes")
            self.search_entry.set_hexpand(True)
            self.search_entry.set_tooltip_text("Search (Ctrl+F)")
            self.search_entry.connect("search-changed", self._on_search_changed)
            toolbar.append(self.search_entry)

            self.kind_combo = Gtk.ComboBoxText()
            self.kind_combo.append("all", "All prefixes")
            self.kind_combo.append("steam", "Steam prefixes")
            self.kind_combo.append("umu", "UMU prefixes")
            self.kind_combo.set_active_id("all")
            self.kind_combo.set_tooltip_text("Filter prefixes by type")
            self.kind_combo.set_size_request(160, -1)
            self.kind_combo.connect("changed", self._on_kind_changed)
            toolbar.append(self.kind_combo)

            self.summary_label = Gtk.Label(xalign=0)
            self.summary_label.add_css_class("caption")
            self.summary_label.add_css_class("dim-label")
            self.summary_label.set_margin_start(16)
            self.summary_label.set_margin_end(16)
            self.summary_label.set_margin_bottom(6)
            main.append(self.summary_label)

            self.stack = Gtk.Stack()
            self.stack.set_vexpand(True)
            main.append(self.stack)

            loading = Adw.StatusPage()
            loading.set_icon_name("view-refresh-symbolic")
            loading.set_title("Looking for Steam and Proton prefixes…")
            loading.set_description("Checking your Steam libraries and UMU folder. This can take a moment on a large library.")
            loading_spinner = Gtk.Spinner()
            loading_spinner.set_size_request(32, 32)
            loading_spinner.start()
            loading.set_child(loading_spinner)
            self.stack.add_named(loading, "loading")

            self.content_scroll = Gtk.ScrolledWindow()
            self.content_scroll.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
            self.content_scroll.set_vexpand(True)
            clamp = Adw.Clamp()
            clamp.set_maximum_size(980)
            clamp.set_tightening_threshold(760)
            self.content = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=16)
            self.content.set_margin_top(6)
            self.content.set_margin_bottom(20)
            self.content.set_margin_start(16)
            self.content.set_margin_end(16)
            clamp.set_child(self.content)
            self.content_scroll.set_child(clamp)
            self.stack.add_named(self.content_scroll, "content")
            self.stack.set_visible_child_name("loading")

            controller = Gtk.ShortcutController()
            controller.set_scope(Gtk.ShortcutScope.LOCAL)
            for trigger, callback in (
                ("F5", self._shortcut_refresh),
                ("<Ctrl>f", self._shortcut_search),
            ):
                controller.add_shortcut(Gtk.Shortcut.new(
                    Gtk.ShortcutTrigger.parse_string(trigger),
                    Gtk.CallbackAction.new(callback, None),
                ))
            self.add_controller(controller)

        def _build_menu_button(self):
            menu_btn = Gtk.MenuButton()
            menu_btn.set_icon_name("open-menu-symbolic")
            menu_btn.add_css_class("flat")
            menu_btn.set_tooltip_text("Main menu")
            popover = Gtk.Popover()
            box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2)
            for side in ("top", "bottom", "start", "end"):
                getattr(box, f"set_margin_{side}")(6)

            def add_item(label, callback):
                button = Gtk.Button(label=label)
                button.add_css_class("flat")
                button.set_halign(Gtk.Align.FILL)
                button.connect("clicked", lambda _b, p=popover, cb=callback: (p.popdown(), cb()))
                box.append(button)

            add_item("Refresh", lambda: self.refresh())
            add_item("Run program with Proton…", lambda: self._choose_proton_file("run"))
            add_item("Install a Windows app…", lambda: self._choose_proton_file("install"))
            add_item("Run diagnostics", self._open_diagnostics)
            add_item("Open UMU prefixes folder", self._open_umu_folder)
            add_item("Open logs folder", self._open_logs_folder)
            popover.set_child(box)
            menu_btn.set_popover(popover)
            return menu_btn

        def _shortcut_refresh(self, *_args):
            self.refresh()
            return True

        def _shortcut_search(self, *_args):
            self.search_entry.grab_focus()
            return True

        def _on_search_changed(self, entry):
            self._search_text = entry.get_text().strip().casefold()
            if self._loaded_once:
                self._rebuild()

        def _on_kind_changed(self, combo):
            value = combo.get_active_id() or "all"
            self._kind_filter = value if value in ("all", "steam", "umu") else "all"
            if self._loaded_once:
                self._rebuild()

        def _toast(self, message, button_label=None, on_button=None):
            toast = Adw.Toast.new(message)
            toast.set_timeout(5 if button_label else 2)
            if button_label:
                toast.set_button_label(button_label)
                if on_button is not None:
                    toast.connect("button-clicked", lambda *_args: on_button())
            self.toast_overlay.add_toast(toast)

        def _set_summary(self, tool_count, prefix_count, app_count):
            tools_word = "tool" if tool_count == 1 else "tools"
            prefixes_word = "prefix" if prefix_count == 1 else "prefixes"
            apps_word = "app" if app_count == 1 else "apps"
            self.summary_label.set_text(
                f"{tool_count} {tools_word}  •  {prefix_count} {prefixes_word}  •  {app_count} {apps_word} found"
            )

        def refresh(self, message=None):
            """Scan prefixes in a worker thread so the window responds at once.

            Walking every Steam/Proton drive_c and matching game manifests can
            take many seconds on a large library. The UI opens immediately and
            fills in when the scan finishes.
            """
            if not self._alive:
                return
            self._scan_generation += 1
            generation = self._scan_generation
            self.refresh_button.set_sensitive(False)
            self.spinner.set_visible(True)
            self.spinner.start()
            if not self._loaded_once:
                self.stack.set_visible_child_name("loading")

            def worker():
                try:
                    tools = load_tools()
                    prefixes = discover_prefixes()
                    apps_by_prefix = {
                        prefix["prefix"]: find_apps(prefix["prefix"])
                        for prefix in prefixes
                    }
                    # Wine status lives in the separate Raptor Wine app.
                    wine_info = None
                    error = ""
                except Exception as exc:  # noqa: BLE001
                    tools, prefixes, apps_by_prefix = [], [], {}
                    wine_info = None
                    error = f"{type(exc).__name__}: {exc}"

                def deliver():
                    if not self._alive or generation != self._scan_generation:
                        return False
                    self._apply_scan(message, tools, prefixes, apps_by_prefix, error, wine_info)
                    return False

                GLib.idle_add(deliver)

            threading.Thread(target=worker, name="raptor-proton-scan", daemon=True).start()

        def _apply_scan(self, message, tools, prefixes, apps_by_prefix, error="", wine_info=None):
            self._tools = tools
            self._prefixes = prefixes
            self._apps_by_prefix = apps_by_prefix
            if wine_info is not None:
                self._wine_info = wine_info
            self._loaded_once = True
            self.spinner.stop()
            self.spinner.set_visible(False)
            self.refresh_button.set_sensitive(True)
            if error:
                self.error_banner.set_title(f"Scan finished with a problem: {error}")
                self.error_banner.set_revealed(True)
            else:
                self.error_banner.set_revealed(False)
            self.stack.set_visible_child_name("content")
            self._rebuild()
            if message:
                self._toast(message)

        def _clear_content(self):
            child = self.content.get_first_child()
            while child is not None:
                following = child.get_next_sibling()
                self.content.remove(child)
                child = following

        def _matches(self, *parts):
            terms = self._search_text.split()
            if not terms:
                return True
            haystack = " ".join(str(part or "").casefold() for part in parts)
            return all(term in haystack for term in terms)

        def _rebuild(self):
            self._clear_content()
            total_apps = sum(len(apps) for apps in self._apps_by_prefix.values())
            self._set_summary(len(self._tools), len(self._prefixes), total_apps)

            terms = self._search_text.split()
            tools = [
                tool for tool in self._tools
                if self._matches(tool["name"], tool["exe"], "tool")
            ]
            prefix_items = []
            for prefix in self._prefixes:
                kind_key = prefix["kind"].casefold()
                if self._kind_filter != "all" and kind_key != self._kind_filter:
                    continue
                apps = list(self._apps_by_prefix.get(prefix["prefix"], []))
                prefix_hit = self._matches(
                    prefix["name"], prefix["kind"], prefix.get("appid", ""), prefix["prefix"]
                )
                if terms and not prefix_hit:
                    apps = [
                        (name, path) for name, path in apps
                        if self._matches(name, path)
                    ]
                if terms and not prefix_hit and not apps:
                    continue
                prefix_items.append((prefix, apps))

            if not tools and not prefix_items:
                empty = Adw.StatusPage()
                if terms or self._kind_filter != "all":
                    empty.set_icon_name("edit-find-symbolic")
                    empty.set_title("No matches")
                    empty.set_description("Try another search or change the prefix filter.")
                else:
                    empty.set_icon_name("applications-games-symbolic")
                    empty.set_title("No Proton prefixes found yet")
                    empty.set_description(
                        "Start a game through Steam, or run a Windows program with "
                        "Raptor Proton, then press Refresh."
                    )
                self._append_actions_group()
                self.content.append(empty)
                return

            self._append_actions_group()

            if tools or (not terms and self._kind_filter == "all"):
                group = Adw.PreferencesGroup(title="Your tools")
                group.set_description("Apps you added from a prefix. Run them here or from ~/.local/bin.")
                if tools:
                    for tool in tools:
                        row = Adw.ActionRow(
                            title=esc(tool["name"]),
                            subtitle=esc(human_path(tool["exe"])),
                        )
                        icon = Gtk.Image.new_from_icon_name("applications-games-symbolic")
                        icon.set_pixel_size(20)
                        row.add_prefix(icon)
                        run_btn = Gtk.Button(label="Run")
                        run_btn.add_css_class("suggested-action")
                        run_btn.set_valign(Gtk.Align.CENTER)
                        run_btn.set_tooltip_text(f"Run {tool['name']}")
                        run_btn.connect("clicked", lambda _b, item=tool: self._launch_tool(item))
                        row.add_suffix(run_btn)
                        row.add_suffix(self._tool_menu_button(tool))
                        group.add(row)
                else:
                    empty_row = Adw.ActionRow(
                        title="No tools yet",
                        subtitle="Add an app from a prefix below to keep it here for one-click runs.",
                    )
                    empty_row.set_activatable(False)
                    group.add(empty_row)
                self.content.append(group)

            for prefix, apps in prefix_items:
                group = Adw.PreferencesGroup()
                meta_parts = [f"{prefix['kind']} prefix"]
                if prefix.get("appid"):
                    meta_parts.append(f"Steam App ID {prefix['appid']}")
                meta_parts.append(human_path(prefix["prefix"]))
                header_row = Adw.ActionRow(
                    title=esc(prefix["name"]),
                    subtitle=esc("  •  ".join(meta_parts)),
                )
                header_row.set_activatable(False)
                icon = Gtk.Image.new_from_icon_name("drive-harddisk-symbolic")
                icon.set_pixel_size(20)
                header_row.add_prefix(icon)
                count = Gtk.Label(label=str(len(apps)))
                count.add_css_class("caption")
                count.add_css_class("dim-label")
                header_row.add_suffix(count)
                open_btn = Gtk.Button(icon_name="folder-open-symbolic")
                open_btn.add_css_class("flat")
                open_btn.set_valign(Gtk.Align.CENTER)
                open_btn.set_tooltip_text(f"Open the C: drive for {prefix['name']}")
                open_btn.connect("clicked", lambda _b, item=prefix: self._open_prefix_folder(item))
                header_row.add_suffix(open_btn)
                group.add(header_row)

                if not apps:
                    if terms:
                        message = "No matching apps in this prefix."
                        subtitle = "Try another search or add a program with Browse."
                    else:
                        message = "No Windows apps were found automatically in this prefix."
                        subtitle = "Use Browse to choose a program inside its drive_c folder."
                    empty_row = Adw.ActionRow(title=message, subtitle=subtitle)
                    empty_row.set_activatable(False)
                    group.add(empty_row)
                else:
                    tool_pairs = [(item["prefix"], item["exe"]) for item in self._tools]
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
                        row = Adw.ActionRow(title=esc(app_name), subtitle=esc(relative))
                        app_icon = Gtk.Image.new_from_icon_name("application-x-executable-symbolic")
                        app_icon.set_pixel_size(18)
                        row.add_prefix(app_icon)
                        run_btn = Gtk.Button(icon_name="media-playback-start-symbolic")
                        run_btn.add_css_class("flat")
                        run_btn.set_valign(Gtk.Align.CENTER)
                        run_btn.set_tooltip_text(f"Run {app_name} in this prefix")
                        run_btn.connect(
                            "clicked",
                            lambda _b, p=prefix["prefix"], path=app_path, n=app_name: self._launch_from_prefix(p, path, n),
                        )
                        row.add_suffix(run_btn)
                        add_btn = Gtk.Button(label="Added" if already else "Add")
                        add_btn.set_valign(Gtk.Align.CENTER)
                        if already:
                            add_btn.set_sensitive(False)
                        else:
                            add_btn.add_css_class("suggested-action")
                            add_btn.connect(
                                "clicked",
                                lambda _b, p=prefix["prefix"], path=app_path: self._prompt_add(p, path),
                            )
                        row.add_suffix(add_btn)
                        group.add(row)

                browse_row = Adw.ActionRow(
                    title="Add another app",
                    subtitle="Choose a .exe inside this prefix.",
                )
                browse_row.set_activatable(False)
                browse_btn = Gtk.Button(label="Browse…")
                browse_btn.set_valign(Gtk.Align.CENTER)
                browse_btn.connect("clicked", lambda _b, p=prefix["prefix"]: self._browse(p))
                browse_row.add_suffix(browse_btn)
                group.add(browse_row)
                self.content.append(group)

        def _append_actions_group(self):
            group = Adw.PreferencesGroup(title="Proton actions")
            group.set_description(
                "Run or install a Windows program with UMU/Proton, or check the setup. "
                "Your tools and Proton prefixes are listed below."
            )
            run_row = Adw.ActionRow(
                title="Run a program with Proton",
                subtitle="Choose an .exe; Raptor Proton starts it with UMU/Proton and picks a prefix.",
            )
            run_row.set_activatable(False)
            run_icon = Gtk.Image.new_from_icon_name("media-playback-start-symbolic")
            run_icon.set_pixel_size(20)
            run_row.add_prefix(run_icon)
            run_btn = Gtk.Button(label="Run…")
            run_btn.add_css_class("suggested-action")
            run_btn.set_valign(Gtk.Align.CENTER)
            run_btn.connect("clicked", lambda *_args: self._choose_proton_file("run"))
            run_row.add_suffix(run_btn)
            group.add(run_row)

            install_row = Adw.ActionRow(
                title="Install a Windows app",
                subtitle="Choose an installer; when setup ends, the new app is added to your tools.",
            )
            install_row.set_activatable(False)
            install_icon = Gtk.Image.new_from_icon_name("document-new-symbolic")
            install_icon.set_pixel_size(20)
            install_row.add_prefix(install_icon)
            install_btn = Gtk.Button(label="Install…")
            install_btn.set_valign(Gtk.Align.CENTER)
            install_btn.connect("clicked", lambda *_args: self._choose_proton_file("install"))
            install_row.add_suffix(install_btn)
            group.add(install_row)

            diag_row = Adw.ActionRow(
                title="Diagnostics",
                subtitle="Check Wine, Proton, prefixes and graphics setup without changing anything.",
            )
            diag_row.set_activatable(False)
            diag_icon = Gtk.Image.new_from_icon_name("utilities-system-monitor-symbolic")
            diag_icon.set_pixel_size(20)
            diag_row.add_prefix(diag_icon)
            diag_btn = Gtk.Button(label="Run")
            diag_btn.set_valign(Gtk.Align.CENTER)
            diag_btn.connect("clicked", self._open_diagnostics)
            diag_row.add_suffix(diag_btn)
            group.add(diag_row)
            self.content.append(group)

        def _choose_proton_file(self, mode):
            try:
                dialog = Gtk.FileDialog(
                    title="Choose a Windows installer" if mode == "install" else "Choose a Windows program",
                    modal=True,
                )
                file_filter = Gtk.FileFilter()
                file_filter.set_name("Windows installers" if mode == "install" else "Windows programs")
                patterns = ("*.exe", "*.EXE", "*.msi", "*.MSI") if mode == "install" else (
                    "*.exe", "*.EXE", "*.msi", "*.MSI", "*.bat", "*.cmd",
                )
                for pattern in patterns:
                    file_filter.add_pattern(pattern)
                filters = Gio.ListStore.new(Gtk.FileFilter)
                filters.append(file_filter)
                dialog.set_filters(filters)
                dialog.set_default_filter(file_filter)
                dialog.set_initial_folder(Gio.File.new_for_path(str(home_dir())))
            except (AttributeError, TypeError, ValueError, GLib.Error):
                self._toast("This GTK version cannot show a file chooser. Start it with: raptor-proton-open FILE")
                return

            def finish(dlg, result):
                try:
                    chosen = dlg.open_finish(result)
                except (AttributeError, ValueError, GLib.Error):
                    return
                path = chosen.get_path() if chosen is not None else None
                if path:
                    self._launch_proton_external(path, mode)

            dialog.open(self, None, finish)

        def _launch_proton_external(self, path, mode):
            if not os.path.isfile(path):
                self._toast("The selected program no longer exists.")
                return
            env = os.environ.copy()
            env["RAPTOR_PROTON_REGISTER_AFTER"] = "1" if mode == "install" else "0"
            log_path = state_dir() / "raptor-proton-tools.log"
            try:
                log_path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
                with open(log_path, "a", encoding="utf-8") as log:
                    log.write(f"\n--- {mode}: {path} ---\n")
                    log.flush()
                    subprocess.Popen(
                        ["/usr/bin/raptor-proton-open", path],
                        stdin=subprocess.DEVNULL, stdout=log,
                        stderr=subprocess.STDOUT, env=env,
                        start_new_session=True, close_fds=True,
                    )
            except OSError as exc:
                self._toast(f"Could not start the program: {exc}")
                return
            label = "installer" if mode == "install" else os.path.basename(path)
            self._toast(f"Started {label}. Raptor Proton runs it with UMU/Proton.")

        def _open_diagnostics(self, *_args):
            env = os.environ.copy()
            env["RAPTOR_DOCTOR_APP_ID"] = "io.github.cerberus9dev.RaptorProton"
            log_path = state_dir() / "raptor-proton-tools.log"
            try:
                log_path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
                with open(log_path, "a", encoding="utf-8") as log:
                    subprocess.Popen(
                        ["/usr/bin/raptor-wine-doctor", "--gui"],
                        stdin=subprocess.DEVNULL, stdout=log,
                        stderr=subprocess.STDOUT, env=env,
                        start_new_session=True, close_fds=True,
                    )
            except OSError as exc:
                self._toast(f"Could not start diagnostics: {exc}")

        def _append_wine_group(self):
            self.wine_install_btn = None
            self.wine_progress_row = None
            wine_group = Adw.PreferencesGroup(title="Wine")
            wine_group.set_description(
                "Wine runs Windows programs and is included in Raptor OS. "
                "Raptor Wine uses the system Wine packages and can repair them "
                "when they are missing."
            )
            info = self._wine_info
            if info is None:
                wine_title = "Checking Wine…"
                wine_subtitle = "Looking for an existing Wine installation."
                wine_ok = False
                show_button = False
            elif info.get("ok"):
                kind = info.get("kind") or "native"
                where = "Flatpak org.winehq.Wine" if kind == "flatpak" else human_path(info.get("binary") or "")
                version = info.get("version") or "version unknown"
                wine_title = "Wine detected"
                wine_subtitle = f"{version} · {kind} · {where}"
                wine_ok = True
                show_button = True
            elif info.get("note"):
                wine_title = "Wine needs attention"
                wine_subtitle = info.get("note") or ""
                wine_ok = False
                show_button = True
            else:
                wine_title = "Wine not available"
                wine_subtitle = (
                    "Wine is included in Raptor OS, but no working Wine program "
                    "was found. Repair the system Wine packages to continue."
                )
                wine_ok = False
                show_button = True
            wine_row = Adw.ActionRow(title=esc(wine_title), subtitle=esc(wine_subtitle))
            wine_icon = Gtk.Image.new_from_icon_name(
                "emblem-ok-symbolic" if wine_ok else "raptor-wine")
            wine_icon.set_pixel_size(20)
            wine_row.add_prefix(wine_icon)
            if show_button:
                self.wine_install_btn = Gtk.Button(
                    label="Repair Wine" if not wine_ok else "Check Wine")
                if not wine_ok:
                    self.wine_install_btn.add_css_class("suggested-action")
                self.wine_install_btn.set_valign(Gtk.Align.CENTER)
                if self._wine_installing:
                    self.wine_install_btn.set_sensitive(False)
                    self.wine_install_btn.set_label("Installing…")
                self.wine_install_btn.connect("clicked", self._on_install_wine)
                wine_row.add_suffix(self.wine_install_btn)
            wine_group.add(wine_row)
            if self._wine_installing:
                self.wine_progress_row = Adw.ActionRow(
                    title="Installing system Wine…",
                    subtitle=esc(self._wine_progress_text or "Starting the system Wine installer…"),
                )
                spinner = Gtk.Spinner()
                spinner.start()
                self.wine_progress_row.add_prefix(spinner)
                wine_group.add(self.wine_progress_row)
            self.content.append(wine_group)

        def _on_install_wine(self, _button=None):
            if self._wine_installing:
                return
            self._wine_installing = True
            self._wine_progress_text = "Starting the system Wine installer…"
            if self.wine_install_btn is not None:
                self.wine_install_btn.set_sensitive(False)
                self.wine_install_btn.set_label("Installing…")
            if self.wine_progress_row is not None:
                self.wine_progress_row.set_subtitle(self._wine_progress_text)
                self.wine_progress_row.set_visible(True)
            else:
                self._rebuild()
            self._toast("Installing system Wine. Progress is shown in the Wine section…")

            def on_progress(line):
                def update_row():
                    self._wine_progress_text = line
                    if self._alive and self.wine_progress_row is not None:
                        self.wine_progress_row.set_subtitle(esc(line))
                    return False
                GLib.idle_add(update_row)

            def worker():
                status, detail = install_wine(progress=on_progress)
                info = detect_wine()

                def deliver():
                    self._wine_installing = False
                    if not self._alive:
                        return False
                    self._wine_info = info
                    if status == 0 and info.get("ok"):
                        self._toast("Wine is ready.")
                    elif status == 2:
                        self._toast(detail or "Reboot to finish installing Wine.")
                    elif info.get("note"):
                        self._toast(info.get("note") or detail or "Wine needs attention.")
                    else:
                        self._toast(detail or "Wine could not be installed.")
                    self._rebuild()
                    return False

                GLib.idle_add(deliver)

            threading.Thread(
                target=worker, name="raptor-wine-install", daemon=True).start()

        def _tool_menu_button(self, tool):
            menu_btn = Gtk.MenuButton()
            menu_btn.set_icon_name("view-more-symbolic")
            menu_btn.add_css_class("flat")
            menu_btn.set_valign(Gtk.Align.CENTER)
            menu_btn.set_tooltip_text("Tool actions")
            popover = Gtk.Popover()
            box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2)
            for side in ("top", "bottom", "start", "end"):
                getattr(box, f"set_margin_{side}")(6)

            def add_item(label, callback, destructive=False):
                button = Gtk.Button(label=label)
                button.add_css_class("flat")
                button.set_halign(Gtk.Align.FILL)
                if destructive:
                    button.add_css_class("destructive-action")
                button.connect("clicked", lambda _b, p=popover, cb=callback: (p.popdown(), cb()))
                box.append(button)

            add_item("Rename…", lambda: self._prompt_rename(tool))
            add_item("Open program folder", lambda: self._open_program_folder(tool))
            add_item("Open prefix folder", lambda: self._open_prefix_folder({"prefix": tool["prefix"]}))
            add_item("Remove", lambda: self._confirm_remove(tool), destructive=True)
            popover.set_child(box)
            menu_btn.set_popover(popover)
            return menu_btn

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

        def _prompt_name(self, title, default_name, on_accept, accept_label="Add"):
            dialog, area = self._dialog(title)
            area.append(Gtk.Label(label="Name shown in Raptor Proton:", xalign=0))
            entry = Gtk.Entry()
            entry.set_text(default_name)
            entry.set_activates_default(True)
            area.append(entry)
            dialog.add_button("Cancel", Gtk.ResponseType.CANCEL)
            add_button = dialog.add_button(accept_label, Gtk.ResponseType.OK)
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
                    self._toast(f"Could not add the app: {exc}")
                    return
                self.refresh(f"Added {entry['name']} to Raptor Proton.")

            self._prompt_name("Add app to Raptor Proton", default_name, accept, accept_label="Add")

        def _prompt_rename(self, tool):
            def accept(name):
                try:
                    entry = rename_tool(tool["slug"], name)
                except (OSError, ValueError) as exc:
                    self._toast(f"Could not rename the tool: {exc}")
                    return
                if entry is None:
                    self._toast("That tool was already removed.")
                    self.refresh()
                    return
                self.refresh(f"Renamed to {entry['name']}.")

            self._prompt_name("Rename tool", tool["name"], accept, accept_label="Rename")

        def _confirm_remove(self, tool):
            def accept():
                try:
                    removed = remove_tool(tool["slug"])
                except OSError as exc:
                    self._toast(f"Could not remove {tool['name']}: {exc}")
                    return
                if removed:
                    self.refresh(f"Removed {tool['name']}.")
                else:
                    self.refresh(f"{tool['name']} was already removed.")

            self._confirm(
                f"Remove {tool['name']}?",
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
            except (AttributeError, TypeError, ValueError, GLib.Error):
                dialog = None
            if dialog is None:
                self._toast("This GTK version cannot open a file chooser. Add the app with raptor-proton-tools --add.")
                return

            def finish(dlg, result):
                try:
                    chosen = dlg.open_finish(result)
                except (AttributeError, ValueError, GLib.Error):
                    return
                path = chosen.get_path() if chosen is not None else None
                if path:
                    self._prompt_add(prefix, path)

            dialog.open(self, None, finish)

        def _check_launch(self, name, process, log_path):
            if not self._alive:
                return False
            if process.poll() is None:
                return False
            if process.returncode:
                self._toast(f"{name} did not start (exit {process.returncode}). Check {log_path}.")
            return False

        def _launch_tool(self, tool):
            try:
                process, log_path = launch_tool(tool)
            except (OSError, ValueError) as exc:
                self._toast(f"Could not start {tool['name']}: {exc}")
                return
            self._toast(f"Started {tool['name']}. If nothing opens, check {log_path}.")
            GLib.timeout_add(1200, self._check_launch, tool["name"], process, log_path)

        def _launch_from_prefix(self, prefix, exe, name):
            tool = {"name": name, "prefix": prefix, "exe": exe, "slug": "preview"}
            try:
                process, log_path = launch_tool(tool)
            except (OSError, ValueError) as exc:
                self._toast(f"Could not start {name}: {exc}")
                return
            self._toast(f"Started {name}. If nothing opens, check {log_path}.")
            GLib.timeout_add(1200, self._check_launch, name, process, log_path)

        def _open_folder_path(self, path, missing_message):
            try:
                if not os.path.exists(path):
                    raise ValueError(missing_message)
                open_in_file_manager(path)
            except (OSError, ValueError) as exc:
                self._toast(f"Could not open the folder: {exc}")

        def _open_prefix_folder(self, prefix):
            drive = os.path.join(prefix["prefix"], "drive_c")
            target = drive if os.path.isdir(drive) else prefix["prefix"]
            self._open_folder_path(target, "That prefix folder no longer exists.")

        def _open_program_folder(self, tool):
            target = os.path.dirname(tool["exe"]) or tool["prefix"]
            self._open_folder_path(target, "The program folder no longer exists.")

        def _open_logs_folder(self, *_args):
            try:
                state_dir().mkdir(parents=True, exist_ok=True, mode=0o700)
            except OSError:
                pass
            self._open_folder_path(str(state_dir()), "The logs folder is not available yet.")

        def _open_umu_folder(self, *_args):
            self._open_folder_path(
                str(home_dir() / "Games" / "umu"),
                "No UMU prefixes folder exists yet. Launch a Proton program once to create it.",
            )

    class ToolsApplication(Adw.Application):
        def __init__(self):
            super().__init__(application_id="io.github.cerberus9dev.RaptorProton")
            self.window = None

        def do_activate(self):
            if self.window is None:
                self.window = ToolsWindow(self)
                self.window.connect("destroy", self._on_destroyed)
            self.window.present()

        def _on_destroyed(self, *_args):
            self.window = None

    GLib.set_application_name("Raptor Proton")
    try:
        Gtk.Window.set_default_icon_name("raptor-proton")
    except AttributeError:
        pass
    try:
        application = ToolsApplication()
        return application.run([sys.argv[0]])
    except Exception:  # noqa: BLE001
        detail = traceback.format_exc()
        report_gui_error(detail)
        print("Raptor Proton Tools: could not open the window:", file=sys.stderr)
        print(detail, file=sys.stderr)
        return 1


def main(argv):
    args = list(argv)
    if not args:
        try:
            return run_gui()
        except Exception:  # noqa: BLE001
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
        try:
            removed = remove_tool(args[1])
        except OSError as exc:
            print(f"raptor-proton-tools: {exc}", file=sys.stderr)
            return 1
        return 0 if removed else 1
    if command == "--run":
        if len(args) < 2:
            print("Usage: raptor-proton-tools --run SLUG", file=sys.stderr)
            return 2
        tool = find_tool(args[1])
        if tool is None:
            print(f"raptor-proton-tools: no tool with slug '{args[1]}'", file=sys.stderr)
            return 1
        try:
            _process, log_path = launch_tool(tool)
        except (OSError, ValueError) as exc:
            print(f"raptor-proton-tools: {exc}", file=sys.stderr)
            return 1
        print(f"Started {tool['name']}. Log: {log_path}")
        return 0
    if command in ("--help", "-h"):
        print("Usage: raptor-proton-tools [--add PREFIX EXE [NAME] | --list | --remove SLUG | --run SLUG]")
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
# ── Raptor Wine family icons ─────────────────────────────────────────────────
# Matched badge family (same ring and ticks as Cortex/Wallpaper) so Raptor
# Wine, Raptor Proton and Raptor Proton Tools have real icons in menus instead
# of the generic orange "W" or gamepad placeholders.
mkdir -p /usr/share/icons/hicolor/scalable/apps
cat <<'SVGEOF' > /usr/share/icons/hicolor/scalable/apps/raptor-wine.svg
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
  <defs>
    <radialGradient id="bg" cx="50%" cy="50%" r="50%">
      <stop offset="0%" stop-color="#3ddc84"/>
      <stop offset="100%" stop-color="#07170f"/>
    </radialGradient>
  </defs>
  <circle cx="32" cy="32" r="30" fill="url(#bg)"/>
  <circle cx="32" cy="32" r="24" fill="none" stroke="#86efac" stroke-width="1.5" stroke-dasharray="12 4" stroke-linecap="round"/>
  <line x1="32" y1="10" x2="32" y2="18" stroke="#d1fae5" stroke-width="2" stroke-linecap="round"/>
  <line x1="32" y1="46" x2="32" y2="54" stroke="#d1fae5" stroke-width="2" stroke-linecap="round"/>
  <line x1="10" y1="32" x2="18" y2="32" stroke="#d1fae5" stroke-width="2" stroke-linecap="round"/>
  <line x1="46" y1="32" x2="54" y2="32" stroke="#d1fae5" stroke-width="2" stroke-linecap="round"/>
  <path d="M24 21 H40 L38 32 Q37 38 32 38 Q27 38 26 32 Z" fill="white" opacity="0.95"/>
  <path d="M25.5 26 H38.5 Q38 33 32 33 Q26 33 25.5 26 Z" fill="#0b3b24"/>
  <rect x="31" y="38" width="2" height="8" fill="white" opacity="0.95"/>
  <path d="M26 46 H38" stroke="white" stroke-width="2.4" stroke-linecap="round"/>
</svg>
SVGEOF
cat <<'SVGEOF' > /usr/share/icons/hicolor/scalable/apps/raptor-proton.svg
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
  <defs>
    <radialGradient id="bg" cx="50%" cy="50%" r="50%">
      <stop offset="0%" stop-color="#b07cff"/>
      <stop offset="100%" stop-color="#120a24"/>
    </radialGradient>
  </defs>
  <circle cx="32" cy="32" r="30" fill="url(#bg)"/>
  <circle cx="32" cy="32" r="24" fill="none" stroke="#d8b4fe" stroke-width="1.5" stroke-dasharray="12 4" stroke-linecap="round"/>
  <line x1="32" y1="10" x2="32" y2="18" stroke="#ede9fe" stroke-width="2" stroke-linecap="round"/>
  <line x1="32" y1="46" x2="32" y2="54" stroke="#ede9fe" stroke-width="2" stroke-linecap="round"/>
  <line x1="10" y1="32" x2="18" y2="32" stroke="#ede9fe" stroke-width="2" stroke-linecap="round"/>
  <line x1="46" y1="32" x2="54" y2="32" stroke="#ede9fe" stroke-width="2" stroke-linecap="round"/>
  <ellipse cx="32" cy="32" rx="11" ry="5" fill="none" stroke="white" stroke-width="2.2"/>
  <ellipse cx="32" cy="32" rx="11" ry="5" fill="none" stroke="white" stroke-width="2.2" transform="rotate(60 32 32)"/>
  <ellipse cx="32" cy="32" rx="11" ry="5" fill="none" stroke="white" stroke-width="2.2" transform="rotate(120 32 32)"/>
  <circle cx="32" cy="32" r="3" fill="#fef08a"/>
</svg>
SVGEOF
cat <<'SVGEOF' > /usr/share/icons/hicolor/scalable/apps/raptor-proton-tools.svg
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
  <defs>
    <radialGradient id="bg" cx="50%" cy="50%" r="50%">
      <stop offset="0%" stop-color="#f0a43a"/>
      <stop offset="100%" stop-color="#221305"/>
    </radialGradient>
  </defs>
  <circle cx="32" cy="32" r="30" fill="url(#bg)"/>
  <circle cx="32" cy="32" r="24" fill="none" stroke="#fcd34d" stroke-width="1.5" stroke-dasharray="12 4" stroke-linecap="round"/>
  <line x1="32" y1="10" x2="32" y2="18" stroke="#fef3c7" stroke-width="2" stroke-linecap="round"/>
  <line x1="32" y1="46" x2="32" y2="54" stroke="#fef3c7" stroke-width="2" stroke-linecap="round"/>
  <line x1="10" y1="32" x2="18" y2="32" stroke="#fef3c7" stroke-width="2" stroke-linecap="round"/>
  <line x1="46" y1="32" x2="54" y2="32" stroke="#fef3c7" stroke-width="2" stroke-linecap="round"/>
  <rect x="21" y="27" width="22" height="15" rx="2.5" fill="white" opacity="0.95"/>
  <rect x="27" y="23" width="10" height="5" rx="1.5" fill="none" stroke="white" stroke-width="2.2"/>
  <rect x="21" y="32" width="22" height="2" fill="#7c4a12"/>
  <rect x="30" y="30" width="4" height="6" rx="1" fill="#f0a43a"/>
</svg>
SVGEOF
gtk-update-icon-cache /usr/share/icons/hicolor 2>/dev/null || true

# The desktop filenames match the dialog helper's application IDs so
# Wayland, KDE and Xfce link the running window to its Raptor icon.
cat <<'DESKTOP' > /usr/share/applications/io.github.cerberus9dev.RaptorWine.desktop
[Desktop Entry]
Type=Application
Version=1.1
Name=Raptor Wine
GenericName=Wine program launcher
Comment=Run and manage Windows programs in the default Wine prefix
Exec=raptor-wine-manager
Icon=raptor-wine
Terminal=false
Categories=X-RaptorOS;System;Utility;
StartupNotify=true
StartupWMClass=io.github.cerberus9dev.RaptorWine
DESKTOP
cat <<'PROTONDESKTOP' > /usr/share/applications/io.github.cerberus9dev.RaptorProton.desktop
[Desktop Entry]
Type=Application
Version=1.1
Name=Raptor Proton
GenericName=Steam and Proton game manager
Comment=Run, install and manage Windows games and apps in Proton prefixes
Exec=raptor-proton-manager
Icon=raptor-proton
Terminal=false
Categories=X-RaptorOS;Game;
StartupNotify=true
StartupWMClass=io.github.cerberus9dev.RaptorProton
PROTONDESKTOP
cat <<'PROTONTOOLSDESKTOP' > /usr/share/applications/io.github.cerberus9dev.RaptorProtonTools.desktop
[Desktop Entry]
Type=Application
Version=1.1
Name=Raptor Proton Tools
GenericName=Steam and Proton prefix apps
Comment=Manage and launch apps installed in Steam, Proton and UMU prefixes
Exec=/usr/bin/raptor-proton-tools
TryExec=/usr/bin/raptor-proton-tools
Icon=raptor-proton-tools
Terminal=false
NoDisplay=true
Categories=X-RaptorOS;Game;Utility;
StartupNotify=true
StartupWMClass=io.github.cerberus9dev.RaptorProton
PROTONTOOLSDESKTOP
cat <<'OPENHANDLER' > /usr/share/applications/raptor-wine-open.desktop
[Desktop Entry]
Type=Application
Version=1.1
Name=Raptor Wine
Exec=raptor-wine-open %f
Icon=raptor-wine
Terminal=false
NoDisplay=true
MimeType=application/x-ms-dos-executable;application/x-msi;application/vnd.microsoft.portable-executable;application/x-msdownload;application/x-ms-shortcut;
OPENHANDLER
cat <<'PROTONHANDLER' > /usr/share/applications/raptor-proton-open.desktop
[Desktop Entry]
Type=Application
Version=1.1
Name=Raptor Proton
Exec=raptor-proton-open %f
Icon=raptor-proton
Terminal=false
NoDisplay=true
MimeType=application/x-ms-dos-executable;application/vnd.microsoft.portable-executable;application/x-msdownload;application/x-msi;application/x-ms-shortcut;
PROTONHANDLER
mkdir -p /usr/share/kio/servicemenus
cat <<'SERVICE' > /usr/share/kio/servicemenus/raptor-wine.desktop
[Desktop Entry]
Type=Service
X-KDE-ServiceTypes=KonqPopupMenu/Plugin
MimeType=application/x-ms-dos-executable;application/x-msi;application/vnd.microsoft.portable-executable;application/x-msdownload;application/x-ms-shortcut;
Actions=raptorWineRun;raptorProtonRun;
X-KDE-Priority=TopLevel

[Desktop Action raptorWineRun]
Name=Raptor Wine
Icon=raptor-wine
Exec=raptor-wine-open %f

[Desktop Action raptorProtonRun]
Name=Raptor Proton
Icon=raptor-proton
Exec=raptor-proton-open %f
SERVICE

update-desktop-database /usr/share/applications >/dev/null 2>&1 || true

for required in /usr/lib/raptor/wine-common.sh /usr/bin/raptor-winedialog /usr/bin/raptor-wine-detect /usr/bin/raptor-wine-install /usr/bin/raptor-wine /usr/bin/raptor-wine-proton /usr/bin/raptor-wine-open /usr/bin/raptor-proton-open /usr/bin/raptor-wine-doctor /usr/bin/raptor-proton-tools /usr/bin/raptor-proton-register-apps /usr/bin/raptor-proton-launch-installed /usr/bin/raptor-proton-prefix-manager /usr/bin/raptor-proton-prefix-open /usr/lib/raptor/launch-windows-app /usr/bin/raptor-wine-associations /usr/lib/systemd/user/raptor-wine-associations.service /usr/share/applications/io.github.cerberus9dev.RaptorWine.desktop /usr/share/applications/io.github.cerberus9dev.RaptorProton.desktop /usr/share/applications/io.github.cerberus9dev.RaptorProtonTools.desktop /usr/share/applications/raptor-wine-open.desktop /usr/share/applications/raptor-proton-open.desktop /usr/share/kio/servicemenus/raptor-wine.desktop /usr/share/icons/hicolor/scalable/apps/raptor-wine.svg /usr/share/icons/hicolor/scalable/apps/raptor-proton.svg /usr/share/icons/hicolor/scalable/apps/raptor-proton-tools.svg; do
  [[ -s "$required" ]] || { echo "RAPTOR_WINE_PAYLOAD_MISSING:$required" >&2; exit 1; }
done
bash -n /usr/lib/raptor/wine-common.sh
bash -n /usr/bin/raptor-wine-detect
bash -n /usr/bin/raptor-wine-install
bash -n /usr/bin/raptor-wine
bash -n /usr/bin/raptor-wine-proton
bash -n /usr/bin/raptor-wine-doctor
bash -n /usr/lib/raptor/launch-windows-app
bash -n /usr/bin/raptor-wine-open
bash -n /usr/bin/raptor-proton-open
bash -n /usr/bin/raptor-proton-register-apps
bash -n /usr/bin/raptor-proton-launch-installed
bash -n /usr/bin/raptor-wine-associations
bash -n /usr/bin/raptor-proton-manager
bash -n /usr/bin/raptor-proton-prefix-manager
bash -n /usr/bin/raptor-proton-prefix-open
python3 - <<'PY' || { echo "PROTON_TOOLS_PYTHON_SYNTAX_ERROR" >&2; exit 1; }
import ast
for path in ("/usr/bin/raptor-winedialog", "/usr/bin/raptor-wine-manager", "/usr/bin/raptor-proton-tools"):
    with open(path, encoding="utf-8") as source:
        ast.parse(source.read(), filename=path)
PY
echo "RAPTOR_WINE_READY: Wine plus UMU/Proton, Proton Tools, installer registration and application launchers"
