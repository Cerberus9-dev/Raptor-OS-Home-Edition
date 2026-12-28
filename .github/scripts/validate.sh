#!/bin/bash
set -euo pipefail

echo "=== Validating installer scripts ==="

# Check all installer scripts exist and have valid syntax
for script in files/scripts/*/install.sh; do
    if ! bash -n "$script"; then
        echo "FAIL: $script has syntax error"
        exit 1
    fi
    echo "OK: $script"
done

# Check system files
for script in files/system_files/raptor-*.sh; do
    if ! bash -n "$script"; then
        echo "FAIL: $script has syntax error"
        exit 1
    fi
    echo "OK: $script"
done

# Check recipe.yml references existing scripts (only the script section).
# Both recipes are checked: the Plasma recipe and the Xfce variant recipe.
echo "=== Checking recipe script references ==="
for recipe_file in recipes/recipe.yml recipes/recipe-xfce.yml; do
in_scripts_section=false
while IFS= read -r line; do
    if [[ "$line" =~ "Custom build scripts" ]]; then
        in_scripts_section=true
        continue
    fi
    if [[ "$in_scripts_section" == true ]]; then
        if [[ "$line" =~ ^[[:space:]]*-[[:space:]]*type:[[:space:]]*systemd ]]; then
            break
        fi
        if [[ "$line" =~ -[[:space:]]*(raptor-) ]]; then
            script_name=$(echo "$line" | sed 's/.*- //')
            if [[ ! -f "files/scripts/$script_name" ]]; then
                echo "FAIL: $recipe_file references missing script: $script_name"
                exit 1
            fi
        fi
    fi
done < "$recipe_file"
done

# Check every file the recipes copy into the image exists in the repo. A missing source
# aborts the whole image build at the 'files' module ("does not exist in /tmp/files").
echo "=== Checking recipe file sources exist ==="
missing=0
for recipe_file in recipes/recipe.yml recipes/recipe-xfce.yml; do
while IFS= read -r src; do
    [[ -z "$src" ]] && continue
    if [[ ! -e "files/$src" ]]; then
        echo "FAIL: $recipe_file copies a file that is not in the repo: $src"
        missing=1
    fi
done < <(grep -E '^[[:space:]]*-?[[:space:]]*source:' "$recipe_file" | sed -E "s/.*source:[[:space:]]*//; s/[\"']//g")
done
if [[ "$missing" -ne 0 ]]; then
    exit 1
fi

# Guard the cross-component contracts that keep low-memory, audio, gaming,
# power-profile, update and ISO behavior working together.
assert_contains() {
    local file="$1" needle="$2"
    if ! grep -Fq -- "$needle" "$file"; then
        echo "FAIL: expected '$needle' in $file"
        exit 1
    fi
}
assert_not_contains() {
    local file="$1" needle="$2"
    if grep -Fq -- "$needle" "$file"; then
        echo "FAIL: unexpected '$needle' in $file"
        exit 1
    fi
}

echo "=== Checking power-profile and Cortex contracts ==="
assert_contains recipes/recipe.yml "- power-profiles-daemon.service"
# Cortex Storage page: optional backup switches, storage use, and Backup Manager.
assert_contains files/scripts/raptor-cortex/install.sh 'storage_content = add_page("storage", "Storage")'
assert_contains files/scripts/raptor-cortex/install.sh 'def _build_storage_page'
assert_contains files/scripts/raptor-cortex/install.sh 'def _on_backup_switch_toggled'
assert_contains files/scripts/raptor-cortex/install.sh 'def _finish_backup_switch'
assert_contains files/scripts/raptor-cortex/install.sh '"set-user-permission"'
assert_contains files/scripts/raptor-cortex/install.sh 'from raptor_privilege import run_privileged_wait'
assert_contains files/scripts/raptor-cortex/install.sh 'run_privileged_wait(BACKUP_HELPER, args)'
assert_not_contains files/scripts/raptor-cortex/install.sh 'launchers.append'
assert_contains files/scripts/raptor-cortex/install.sh '_storage_status_generation'
assert_contains files/scripts/raptor-cortex/install.sh 'total_bytes_text'
assert_contains files/scripts/raptor-cortex/install.sh 'bytes_text'
assert_not_contains files/scripts/raptor-cortex/install.sh 'def read_backup_permissions'
assert_not_contains files/scripts/raptor-cortex/install.sh 'def write_backup_permission'
assert_not_contains files/scripts/raptor-cortex/install.sh 'BACKUP_SETTINGS_FILE'
assert_not_contains files/scripts/raptor-cortex/install.sh 'format_storage_size'
assert_not_contains files/scripts/raptor-cortex/install.sh '_on_system_backup_switch'
assert_not_contains files/scripts/raptor-cortex/install.sh 'backup_steam_games_enabled'
assert_not_contains files/scripts/raptor-cortex/install.sh 'backup_steam_config_enabled'
assert_not_contains files/scripts/raptor-cortex/install.sh 'backup_apps_enabled'
assert_contains files/scripts/raptor-cortex/install.sh 'set-system-config'
assert_contains files/scripts/raptor-cortex/install.sh 'raptor-update", "--backups"'
assert_contains files/scripts/raptor-cortex/install.sh 'def _on_repair_steam_clicked'
assert_contains files/scripts/raptor-cortex/install.sh 'def _finish_steam_repair'
assert_contains files/scripts/raptor-cortex/install.sh '"--repair-downloads"'
assert_not_contains files/scripts/raptor-cortex/install.sh 'pkexec", "--action'
assert_contains files/scripts/raptor-cortex/install.sh "def _sync_external_power_mode"
assert_contains files/scripts/raptor-cortex/install.sh "def _do_one_click_boost"
assert_contains files/scripts/raptor-cortex/install.sh "ACTUAL_PROFILE"
assert_contains files/scripts/raptor-cortex/install.sh '"drkonqi"'

echo "=== Checking memory, audio and browser contracts ==="
# ZRAM defaults are validated below against the low-CPU LZ4 configuration.
# systemd-oomd is permanently disabled per user request (2026-11-18). Masking
# only systemd-oomd.service is not enough: the base image ships an unmasked
# dbus-org.freedesktop.oom1.service alias (D-Bus activation starts oomd even
# when the canonical unit is masked), an enabled systemd-oomd.socket, and
# Fedora's 90-default.preset enables both unless the Raptor preset overrides
# it. Both recipes must mask the service and socket, run raptor-disable-oomd,
# remove the systemd-oomd-defaults kill policy, and ship the preset and slice
# drop-in.
for recipe_file in recipes/recipe.yml recipes/recipe-xfce.yml; do
    assert_contains "$recipe_file" "- systemd-oomd.service"
    assert_contains "$recipe_file" "- systemd-oomd.socket"
    assert_contains "$recipe_file" "raptor-disable-oomd/install.sh"
    assert_contains "$recipe_file" "/etc/systemd/system-preset/00-raptor-disable-oomd.preset"
    assert_contains "$recipe_file" "/etc/systemd/system/slice.d/99-raptor-no-oomd.conf"
    assert_contains "$recipe_file" "/etc/systemd/user/slice.d/99-raptor-no-oomd.conf"
done
assert_contains files/scripts/raptor-remove-packages/install.sh "systemd-oomd-defaults"
assert_contains files/scripts/raptor-disable-oomd/install.sh "dbus-org.freedesktop.oom1.service"
assert_contains files/scripts/raptor-disable-oomd/install.sh "systemd-oomd.socket"
assert_contains files/scripts/raptor-disable-oomd/install.sh "ln -sfn /dev/null"
assert_contains files/scripts/raptor-disable-oomd/install.sh "*.wants/*"
assert_contains files/scripts/raptor-disable-oomd/install.sh "readlink"
assert_contains files/system_files/00-raptor-disable-oomd.preset "disable systemd-oomd.service"
assert_contains files/system_files/00-raptor-disable-oomd.preset "disable systemd-oomd.socket"
assert_contains files/system_files/99-raptor-no-oomd.conf "ManagedOOMMemoryPressure=auto"
assert_contains files/system_files/99-raptor-no-oomd.conf "ManagedOOMSwap=auto"
# DrKonqi is masked at the crash-processor level (2026-12-01): the old HUD
# suppression wrote a kcrashrc KCrash never reads and masked a user unit that
# does not exist on Plasma 6, so it never worked. The mask is the real fix.
assert_contains recipes/recipe.yml "- drkonqi-coredump-processor@.service"
assert_not_contains files/scripts/raptor-hud/install.sh "AlwaysDirectly"
assert_not_contains files/scripts/raptor-hud/install.sh "mask --now drkonqi.service"
assert_contains files/system_files/99-raptor-wireplumber-alsa.conf "resample.quality                = 10"
# Bluetooth headsets expose a microphone (2026-12-06): the earlier A2DP-only
# policy removed the input entirely, so every app reported that the earbuds had
# no microphone. WirePlumber's demand-driven switch is on again, with its
# persistent headset state off (that memory is why the switch used to stick)
# and the headset roles listed explicitly so no drop-in can remove HFP.
assert_not_contains files/system_files/99-raptor-wireplumber-alsa.conf "bluez5.autoswitch-profile = false"
assert_contains files/system_files/99-raptor-wireplumber-alsa.conf "bluez5.roles              = [ a2dp_sink a2dp_source bap_sink bap_source hfp_hf hsp_hs hfp_ag ]"
assert_contains files/system_files/99-raptor-wireplumber-alsa.conf "bluez5.enable-sbc-xq      = true"
assert_contains files/system_files/99-raptor-wireplumber-alsa.conf "bluez5.enable-msbc        = true"
assert_contains files/system_files/11-bluetooth-policy.conf "bluetooth.autoswitch-to-headset-profile = true"
assert_contains files/system_files/11-bluetooth-policy.conf "bluetooth.autoswitch-switch-timeout = 500"
assert_contains files/system_files/11-bluetooth-policy.conf "bluetooth.autoswitch-restore-timeout = 4000"
assert_contains files/system_files/11-bluetooth-policy.conf "bluetooth.use-persistent-storage = false"
assert_contains recipes/recipe.yml "11-bluetooth-policy.conf"
assert_contains files/scripts/raptor-gaming/install.sh "org.mozilla.firefox/.mozilla/firefox"
assert_contains files/scripts/raptor-gaming/install.sh "flatpak run com.brave.Browser"
assert_not_contains files/scripts/raptor-gaming/install.sh "ln -sf /dev/null /etc/systemd/system/ModemManager.service"
assert_contains files/scripts/raptor-gaming/install.sh "cat << 'BRAVELAUNCHER'"
assert_contains files/scripts/raptor-gaming/install.sh "cat << 'TRIMMER'"
for marker in "cat << 'BRAVELAUNCHER'" "cat << 'TRIMMER'" 'echo "GAMING_READY'; do
    count="$(grep -Fc -- "$marker" files/scripts/raptor-gaming/install.sh)"
    if [[ "$count" -ne 1 ]]; then
        echo "FAIL: expected exactly one '$marker' marker in raptor-gaming installer; found $count"
        exit 1
    fi
done

echo "=== Checking Wine moved to the App Picker (low-end round, 2026-12-01) ==="
# The Wine stack is no longer in the base image: it lives in the first-run
# App Picker instead, so machines that never run Windows software don't carry
# it. Steam and Proton are unaffected, they ship their own runtime.
assert_not_contains recipes/recipe.yml "- wine"
assert_not_contains recipes/recipe.yml "- wine-mono"
assert_not_contains recipes/recipe.yml "- mingw32-wine-gecko"
assert_not_contains recipes/recipe.yml "- mingw64-wine-gecko"
assert_not_contains recipes/recipe.yml "- winetricks"
assert_not_contains recipes/recipe.yml "- umu-launcher"
# The app catalogue (incl. the rpm:wine entry) lives in a shared file that
# both the first-boot picker and the installer-time picker source.
assert_contains files/system_files/raptor-app-catalog.sh "rpm:wine wine-mono mingw32-wine-gecko mingw64-wine-gecko winetricks protontricks umu-launcher"
assert_contains files/system_files/raptor-app-choice.sh "raptor-app-catalog.sh"
assert_contains files/system_files/raptor-app-catalog.sh "APP_CATALOGUE=("
# The catalog must be installed into the image by both editions so the picker
# can source it at runtime.
assert_contains recipes/recipe.yml "raptor-app-catalog.sh"
assert_contains recipes/recipe-xfce.yml "raptor-app-catalog.sh"

# Pre-install app picker: runs in the installer before first boot, reuses the
# shared catalogue, and must generate correct manifests (flatpak ids and
# multi-package rpm ids preserved, not flattened) and apply them.
test -f files/system_files/raptor-preinstall-apps.sh
bash -n files/system_files/raptor-preinstall-apps.sh
grep -q 'raptor-preinstall-apps.sh' recipes/recipe.yml
grep -q 'raptor-preinstall-apps.sh' recipes/recipe-xfce.yml
grep -q 'raptor-preinstall-apps.sh select' .github/iso/raptor-ks.cfg
grep -q 'raptor-preinstall-apps.sh apply' .github/iso/raptor-ks.cfg
# Manifest logic: a flatpak id and a multi-package rpm id must both survive
# (the rpm list must not be flattened into one token).
pi_test="$(mktemp -d)"
RAPTOR_APP_CATALOG="$PWD/files/system_files/raptor-app-catalog.sh" \
    bash -c '
        source "$1"                       # preinstall script (defines build_manifest; source guard prevents dispatch)
        load_catalog
        tidx=0; widx=0
        for i in "${!APP_CATALOGUE[@]}"; do
            IFS="|" read -r _ _ id _ <<< "${APP_CATALOGUE[$i]}"
            if [[ "$id" == org.telegram.desktop ]]; then tidx=$((i+1)); fi
            if [[ "$id" == rpm:wine* ]]; then widx=$((i+1)); fi
        done
        build_manifest "$tidx $widx" "$2"
        grep -qxF "flatpak org.telegram.desktop" "$2"
        grep -qE "^rpm wine wine-mono mingw32-wine-gecko mingw64-wine-gecko winetricks protontricks umu-launcher$" "$2"
    ' bash "$PWD/files/system_files/raptor-preinstall-apps.sh" "$pi_test/manifest.list" \
    || { echo "FAIL: preinstall manifest generation (flatpak/rpm ids)"; rm -rf "$pi_test"; exit 1; }
rm -rf "$pi_test"
echo "Pre-install app picker contracts passed."
# All wrappers launch through the single detector-backed entry point, so
# native and Flatpak Wine both work.
assert_contains files/scripts/raptor-wine/install.sh 'exec /usr/bin/raptor-wine-bin'
assert_contains files/scripts/raptor-wine/install.sh 'exec "$RAPTOR_WINE_BIN" "$@"'
assert_contains files/scripts/raptor-wine/install.sh 'umu-run "${launch_command[@]}"'
assert_contains files/scripts/raptor-wine/install.sh 'umu-run ""'
assert_contains files/scripts/raptor-wine/install.sh 'target="$1"'
assert_not_contains files/scripts/raptor-wine/install.sh 'RAPTOR_WINE_ERROR: UMU is not installed'
assert_contains files/scripts/raptor-wine/install.sh '*.msi)'
assert_contains files/scripts/raptor-wine/install.sh 'msiexec.exe'
assert_not_contains files/scripts/raptor-wine/install.sh 'exec umu-run wine msiexec'
assert_contains files/scripts/raptor-wine/install.sh 'shift'
assert_contains files/scripts/raptor-wine/install.sh 'raptor-wine-proton program.exe [arguments...]'
# Visible app-menu entries launch a file picker; hidden desktop handlers own MIME opens.
assert_contains files/scripts/raptor-wine/install.sh 'Exec=raptor-wine-manager'
assert_contains files/scripts/raptor-wine/install.sh 'Exec=raptor-proton-manager'
assert_contains files/scripts/raptor-wine/install.sh 'Exec=/usr/bin/raptor-proton-tools'
assert_contains files/scripts/raptor-wine/install.sh 'TryExec=/usr/bin/raptor-proton-tools'
assert_contains files/scripts/raptor-wine/install.sh 'Exec=raptor-wine-open %f'
assert_contains files/scripts/raptor-wine/install.sh 'Exec=raptor-proton-open %f'
assert_contains files/scripts/raptor-wine/install.sh 'protontricks-launch --appid'
assert_contains files/scripts/raptor-wine/install.sh 'raptor-proton-prefix-open'
assert_contains files/scripts/raptor-wine/install.sh 'raptor-proton-tools --add'
assert_contains files/scripts/raptor-wine/install.sh 'Name=Raptor Proton Tools'
assert_not_contains files/scripts/raptor-wine/install.sh 'Comment=Launch Raptor Proton tools (prefixes)'
assert_contains files/scripts/raptor-wine/install.sh 'raptor-wine-associations'
# One Wine detector: Flatpak's list output starts with the display name, so a
# leading application-ID match never worked. Native WineHQ /opt/wine-* builds
# and Flatpak Wine must both be found.
assert_contains files/scripts/raptor-wine/install.sh '. /usr/lib/raptor/wine-common.sh'
assert_contains files/scripts/raptor-wine/install.sh 'flatpak info org.winehq.Wine'
assert_contains files/scripts/raptor-wine/install.sh '/opt/wine*/bin/wine'
assert_not_contains files/scripts/raptor-wine/install.sh 'flatpak list --app'
# Launch diagnostics must use the same detector as every wrapper and the doctor.
assert_contains files/scripts/raptor-wine/install.sh 'flatpak run org.winehq.Wine --version'
assert_not_contains files/scripts/raptor-wine/install.sh 'command -v wine 2>/dev/null || echo MISSING'
assert_contains files/scripts/raptor-wine/install.sh 'def remove_wrappers_for'
assert_contains files/scripts/raptor-wine/install.sh 'NoDisplay=true'
assert_contains files/scripts/raptor-wine/install.sh "zenity"
assert_not_contains files/scripts/raptor-wine/install.sh "wineboot -u"
assert_not_contains files/scripts/raptor-wine/install.sh "winetricks --unattended"
assert_contains files/system_files/raptor-mimeapps.list "application/x-ms-dos-executable=raptor-wine-open.desktop"
assert_contains files/system_files/raptor-mimeapps.list "application/x-msi=raptor-wine-open.desktop"
assert_not_contains files/system_files/10-raptor-wine.conf "WINEESYNC=1"
assert_not_contains files/system_files/10-raptor-wine.conf "WINEFSYNC=1"
assert_contains files/system_files/10-raptor-wine.conf "WINEDEBUG=-all,+err"
assert_contains files/scripts/raptor-wine/install.sh 'export UMU_LOG="${UMU_LOG:-1}"'
assert_contains files/scripts/raptor-wine/install.sh "Raptor compatibility launch diagnostics"
assert_contains files/scripts/raptor-wine/install.sh 'log="$state_dir/${mode}-${stamp}-$$.log"'

# The old raptor-proton-prefix-tool helper was never wired into the image;
# keep it removed so no dead prefix tooling returns.
assert_not_contains files/scripts/raptor-wine/install.sh 'raptor-proton-prefix-tool'
assert_not_contains files/scripts/raptor-wine/install.sh 'PREFIXTOOL'
assert_contains files/scripts/raptor-wine/install.sh 'raptor-proton-prefix-manager'

# Flatpak display sockets: system-wide Wayland + X11 (XWayland) for Flatpak apps
# (Prism Launcher / Sober / MissionCenter / Nook fix). Must be a system
# override (not --user), must grant BOTH wayland and x11 (fallback-x11 would not
# expose the X11 socket on a Wayland session, breaking xcb-forced or X11-only
# apps), must NOT force Prism to xcb (it fails to open that way on Wayland and
# should use Wayland natively), must not weaken with other permissions, and the
# provisioning script must merge idempotently and write a trailing newline.
# The canonical copy lives in files/system_files and is installed by the recipe;
# validate that copy and the recipe wiring.
test -f files/system_files/flatpak-display-sockets.sh
bash -n files/system_files/flatpak-display-sockets.sh
test -f files/system_files/raptor-flatpak-display-sockets.service
grep -q 'flatpak-display-sockets.service' recipes/recipe.yml
grep -q 'flatpak-display-sockets.sh' recipes/recipe.yml
grep -qE 'sockets=wayland;x11' files/system_files/flatpak-display-sockets.sh
# Must not use a per-user override (task requires system-wide for all users).
if grep -qE 'flatpak override --user|--user' files/system_files/flatpak-display-sockets.sh; then
  echo "FAIL: flatpak display provisioning uses a per-user override"
  exit 1
fi
# Logic test: fresh create, idempotent re-run, and non-destructive merge into an
# existing global override that has other keys.
fp_root="$(mktemp -d)"
FLATPAK_OVERRIDES_DIR="$fp_root" bash files/system_files/flatpak-display-sockets.sh >/dev/null 2>&1
test -f "$fp_root/global" && test -f "$fp_root/org.prismlauncher.PrismLauncher"
grep -q 'sockets=wayland;x11' "$fp_root/global"
grep -q 'sockets=wayland;x11' "$fp_root/org.prismlauncher.PrismLauncher"
# Prism override must NOT contain the xcb forcing (it should use Wayland natively).
if grep -q 'QT_QPA_PLATFORM=xcb' "$fp_root/org.prismlauncher.PrismLauncher"; then
  echo "FAIL: Prism override still forces QT_QPA_PLATFORM=xcb"
  exit 1
fi
# idempotent: second run leaves content unchanged
before_sum="$(cat "$fp_root/global")"
FLATPAK_OVERRIDES_DIR="$fp_root" bash files/system_files/flatpak-display-sockets.sh >/dev/null 2>&1
test "$(cat "$fp_root/global")" = "$before_sum"
# merge preserves other keys and adds sockets into [Context]
printf '[Context]\nfilesystems=xdg-config/gtk-3.0:ro;\n[Environment]\nFOO=bar\n' > "$fp_root/global"
FLATPAK_OVERRIDES_DIR="$fp_root" bash files/system_files/flatpak-display-sockets.sh >/dev/null 2>&1
grep -q 'filesystems=xdg-config/gtk-3.0:ro' "$fp_root/global"
grep -q 'FOO=bar' "$fp_root/global"
grep -q 'sockets=wayland;x11' "$fp_root/global"
# and the sockets must be in the [Context] section, not a stray duplicate section
python3 - "$fp_root/global" <<'PY'
import sys
lines = open(sys.argv[1]).read().splitlines()
ctx = False
sockets_in_ctx = False
for line in lines:
    s = line.strip()
    if s.startswith('[') and s.endswith(']'):
        ctx = s.lower() == '[context]'
    elif ctx and s.lower().startswith('sockets') and '=' in s:
        sockets_in_ctx = True
assert sockets_in_ctx, "sockets not present in [Context]"
PY
# Override files must end with a newline (the provisioning writer must not emit
# a final line lacking LF, which some Flatpak parsers reject).
for f in "$fp_root/global" "$fp_root/org.prismlauncher.PrismLauncher"; do
  [[ "$(tail -c1 "$f" | xxd -p)" == "0a" ]] || { echo "FAIL: $f missing trailing newline"; exit 1; }
done
rm -rf "$fp_root"
echo "Flatpak display-sockets provisioning contracts passed."

# Ordering: the override must be in place before the graphical session / display
# manager starts, so a Flatpak launched right after boot sees fresh sockets.
assert_contains files/system_files/raptor-flatpak-display-sockets.service 'After=sysinit.target'
assert_contains files/system_files/raptor-flatpak-display-sockets.service 'graphical.target'
assert_contains files/system_files/raptor-flatpak-display-sockets.service 'display-manager.service'
# Best-effort reload hint so flatpakd re-reads overrides without waiting for the
# next app launch (fixes intermittent "won't open after fresh reboot").
assert_contains files/system_files/flatpak-display-sockets.sh 'try-restart'
assert_contains files/system_files/flatpak-display-sockets.sh 'flatpak-system-helper.service'
assert_contains files/system_files/flatpak-display-sockets.sh 'flatpak-system-setup.service'
assert_contains files/scripts/raptor-wine/install.sh 'chmod 600 "$log"'
assert_not_contains files/scripts/raptor-wine/install.sh '${stamp}-$.log"'
assert_contains files/scripts/raptor-wine/install.sh '"$RAPTOR_WINE_BIN" --version'
assert_contains files/scripts/raptor-wine/install.sh 'flatpak run org.winehq.Wine --version'
assert_contains files/scripts/raptor-wine/install.sh "umu-run --version"
assert_contains files/scripts/raptor-wine/install.sh "stat -Lc 'Permissions: %A (%a)  Size: %s bytes'"

echo "=== Checking Plasma/Xfce Raptor app parity ==="
# Every shared Raptor app must be installed by both recipes. Desktop-only
# scripts (Raptor HUD, Dolphin stability, Xfce setup/theme/Thunar) stay in
# their own recipe; the apps themselves are shared.
for app in \
    raptor-cortex \
    raptor-gpu-profile \
    raptor-gaming \
    raptor-update \
    raptor-wallpaper-manager \
    raptor-wine \
    raptor-cheatsheet \
    raptor-tasks \
    raptor-gaming-devices \
    raptor-hardware-fixes \
    raptor-music; do
    assert_contains recipes/recipe.yml "- $app/install.sh"
    assert_contains recipes/recipe-xfce.yml "- $app/install.sh"
done
# Raptor Wine and Raptor Proton are Raptor OS menu entries on both desktops.
assert_contains files/scripts/raptor-wine/install.sh 'Categories=X-RaptorOS;System;Utility;'
assert_contains files/scripts/raptor-wine/install.sh 'Categories=X-RaptorOS;Game;'
# Prefixes are exposed as TOOLS (CLI wrappers in ~/.local/bin plus one shared
# "Raptor Proton Tools" launcher), not as per-app application-menu entries.
assert_contains files/scripts/raptor-wine/install.sh 'raptor-proton-' 
assert_contains files/scripts/raptor-wine/install.sh 'Raptor Proton Tools'
assert_contains files/scripts/raptor-wine/install.sh 'raptor-proton-launch-installed'
assert_not_contains files/scripts/raptor-wine/install.sh 'raptor-proton-apps'
# The Thunar port launches the same wrappers as Dolphin's servicemenu.
assert_contains files/scripts/raptor-xfce-thunar-actions/install.sh 'raptor-wine-open %F'
assert_contains files/scripts/raptor-xfce-thunar-actions/install.sh 'raptor-proton-open %F'
# Desktop switch helper is available on both editions.
assert_contains recipes/recipe.yml '- raptor-desktop-switch/install.sh'
assert_contains recipes/recipe-xfce.yml '- raptor-desktop-switch/install.sh'
test -f files/scripts/raptor-desktop-switch/install.sh
bash -n files/scripts/raptor-desktop-switch/install.sh
# Low-memory Plasma defaults are staged on the Plasma edition and its user
# service is enabled so existing Plasma users get them at login.
assert_contains recipes/recipe.yml '- raptor-plasma-lowmem/install.sh'
assert_contains recipes/recipe.yml 'raptor-plasma-lowmem.service'
test -f files/system_files/raptor-plasma-lowmem.service
bash -n files/system_files/raptor-plasma-lowmem.service 2>/dev/null || true
test -f files/scripts/raptor-plasma-lowmem/install.sh
bash -n files/scripts/raptor-plasma-lowmem/install.sh

echo "=== Checking Raptor Music providers and playback engine ==="
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/providers/spotify.rs 'https://api-partner.spotify.com/pathfinder/v1/query'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/providers/spotify.rs 'PlaybackAccess::ExternalHandoff'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/providers/youtube.rs 'ytdlp::search_video_ids_page'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/providers/youtube.rs 'PlaybackAccess::DirectStream'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/providers/bandcamp.rs 'PlaybackAccess::DirectStream'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/source/resolver.rs 'Bandcamp playback must start from a public bandcamp.com track page'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/engine/output.rs 'CpalOutputFactory'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/engine/mod.rs 'raptor-playback-engine'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/source/resolver.rs 'MAX_STREAM_BYTES'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/source/resolver.rs '64 * 1024'
# YouTube audio always goes through yt-dlp: direct googlevideo range requests
# were unreliable (HTTP 403) and left Raptor Music silent. The yt-dlp install
# includes yt-dlp-ejs locally so YouTube extraction does not fetch it at play time.
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/source/resolver.rs 'YouTube audio is unavailable'
assert_contains files/scripts/raptor-music/install.sh 'yt-dlp-ejs'
if awk '/^fn resolve_youtube\(/,/^}/' files/scripts/raptor-music/crates/raptor-audio/src/source/resolver.rs | grep -q -E 'best_audio_url|HttpStream'; then
    echo "FAIL: YouTube resolution must not use direct googlevideo streams" >&2
    exit 1
fi
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/engine/channel.rs '(2, 8) =>'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/engine/channel.rs 'stereo_to_seven_one_plays_on_eight_channel_outputs'
assert_not_contains files/scripts/raptor-music/crates/raptor-audio/Cargo.toml 'rodio'
# Playback offsets: gapless MP3/AAC trimming, MP4 edit-list priming, Vorbis
# seek pre-roll, decoder-derived channel count and millisecond skip position.
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/engine/decoder.rs 'enable_gapless: true'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/engine/decoder.rs 'fn prime_first_packet'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/engine/decoder.rs 'mp4_audio_trak_priming'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/player.rs 'position_millis'
assert_contains files/scripts/raptor-music/crates/raptor-audio/tests/playback_offsets.rs 'fn m4a_playback_starts_and_seeks_without_priming_offset'
assert_contains files/scripts/raptor-music/crates/raptor-audio/tests/playback_offsets.rs 'fn ogg_playback_starts_and_seeks_without_overlap_offset'

echo "=== Checking Raptor Music provider authorization contracts ==="
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/provider_auth.rs "fetch_spotify_playlist_pages"
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/provider_auth.rs "fetch_youtube_playlist_pages"
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/provider_auth.rs "pub fn youtube_data_web_login"
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/provider_auth.rs "fn wait_for_oauth_callback"
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/provider_auth.rs "RAPTOR_GOOGLE_CLIENT_SECRET"
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs "on_connect_youtube_clicked"
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs "youtube_data_import_creates_playable_youtube_tracks"
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint "callback connect_youtube_clicked();"
# The four catalogues that could not play in the app are gone, not hidden.
# Their source kinds stay in the model so old library rows still load, and
# the app refuses those rows at play time.
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs "search_jamendo_tracks"
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs "parse_jamendo_tracks"
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs "RAPTOR_JAMENDO_CLIENT_ID"
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs "RAPTOR_APPLE_MUSIC_DEVELOPER_TOKEN"
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/provider_auth.rs "Self::Tidal"
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs "provider_apple_catalog_enabled"
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs "provider_jamendo_catalog_enabled"
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs "if apple_catalog_enabled"
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs "if jamendo_catalog_enabled"
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint "CheckBox { text: \"Apple Music catalogue\""
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint "CheckBox { text: \"Jamendo catalogue\""
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint "Connect Apple Music"
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint "Connect TIDAL"
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint "Connect YouTube Music"
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs "start_apple_music_connection"
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs "start_apple_music_library_refresh"
assert_not_contains files/scripts/raptor-music/crates/raptor-audio/src/player.rs "download_jamendo_track"
assert_not_contains files/scripts/raptor-music/crates/raptor-audio/src/player.rs "is_jamendo_stream_url"
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/player.rs 'pub struct AudioPlayer'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/player.rs 'pub use crate::engine::LOAD_TIMEOUT;'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'if root.active_view == "home" : VerticalLayout {'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'placeholder-text: "Search songs, artists, albums";'
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint "visible: root.active_view == \"settings\""
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs "search_spotify_tracks"
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs "search_youtube_tracks"
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs "search_soundcloud_tracks"
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs "search_bandcamp_tracks"
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs "merge_provider_tracks"
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/search_text.rs "pub fn fuzzy_matches"
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs "search_text::fuzzy_matches"
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint "Open YouTube Music"
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint "Open TIDAL"
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint "Open Jamendo"
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint "Open Audius"

assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/provider_auth.rs "parse_authorization_callback"
# Apple's MusicKit bridge is deleted along with the rest of the provider.
if [[ -f files/scripts/raptor-music/crates/raptor-desktop/src/apple_music_auth.rs ]]; then
    echo "FAIL: expected the Apple Music sign-in bridge to be removed"
    exit 1
fi
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs "fetch_apple_music_library_import"
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs "apple_music_pagination_url"
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs "apple_music_pagination_only_accepts_https_api_paths_without_credentials_or_custom_ports"
assert_contains files/scripts/raptor-music/crates/raptor-library/tests/database_regression_tests.rs "library_refresh_updates_the_existing_connected_profile"
assert_contains files/scripts/raptor-music/crates/raptor-library/tests/database_regression_tests.rs "assert_eq!(version, 6)"
assert_contains files/scripts/raptor-music/crates/raptor-library/src/lib.rs "idx_playlist_tracks_playlist"

assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs "Music-User-Token"
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/token_store.rs "save_music_user_token"

assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/token_store.rs "set_password"
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/token_store.rs "get_password"
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/token_store.rs "delete_credential"
assert_contains files/scripts/raptor-music/crates/raptor-desktop/Cargo.toml 'keyring = { version = "3.6.3"'

echo "=== Checking first-boot recovery contracts ==="
assert_contains files/system_files/raptor-browser-choice.sh "browser choice deferred; it will retry on the next login"
assert_contains files/system_files/raptor-chat-choice.sh "chat client choice deferred; it will retry on the next login"
assert_contains files/system_files/raptor-app-choice.sh "app selection deferred; it will retry on the next login"
bash -n files/system_files/raptor-app-choice.sh
assert_contains files/system_files/raptor-app-choice.sh 'Exec=/usr/bin/raptor-app-choice.sh --reopen'
assert_contains files/system_files/raptor-app-choice.sh 'if [[ -f "${STAMP_FILE}" && "${REOPEN}" -ne 1 ]]'
assert_contains files/system_files/raptor-app-choice.sh 'if [[ "${REOPEN}" -ne 1 ]]; then touch "${STAMP_FILE}"; fi'
assert_contains files/system_files/raptor-app-choice.sh '--search-column=3'
assert_contains files/system_files/raptor-app-catalog.sh 'org.kde.kdeconnect'
# The picker's own launcher belongs in the Raptor OS menu on both desktops.
assert_contains files/system_files/raptor-app-choice.sh 'Categories=X-RaptorOS;System;Settings;'
# The first-boot service has no tty; sudo must use the zenity askpass.
assert_contains files/system_files/raptor-app-choice.sh 'SUDO_ASKPASS'
assert_contains files/system_files/raptor-app-choice.sh 'sudo_run()'
assert_not_contains files/system_files/raptor-browser-choice.sh "Writing stamp to avoid loop"
assert_not_contains files/system_files/raptor-chat-choice.sh "Writing stamp to avoid loop"
assert_not_contains files/system_files/raptor-app-choice.sh "Writing stamp to avoid loop"
assert_not_contains files/system_files/raptor-firstboot.service "SuccessExitStatus=0 1"

echo "=== Checking Update Manager contracts ==="
assert_contains files/scripts/raptor-update/install.sh "from queue import Queue, Empty"
# The update manager updates system Flatpaks through the privileged helper;
# user Flatpaks are updated by the GUI as the logged-in user.
assert_contains files/scripts/raptor-update/install.sh 'exec flatpak update --system --noninteractive --assumeyes'
assert_contains files/scripts/raptor-update/install.sh 'FLATPAK_UPDATE_HELPER = "/usr/lib/raptor/flatpak-update-helper"'
assert_contains files/scripts/raptor-update/install.sh "rpm-ostree update 2>&1 | tee"
assert_not_contains files/scripts/raptor-update/install.sh "RAPTOR_UPDATE_MAX_ATTEMPTS"
assert_not_contains files/scripts/raptor-update/install.sh "check_network"
assert_contains files/scripts/raptor-update/install.sh "UPDATE_MANAGER_SHELL_SYNTAX_ERROR"
assert_contains files/scripts/raptor-update/install.sh "def stream_process"
assert_contains files/scripts/raptor-update/install.sh "ThreadPoolExecutor(max_workers=2)"
assert_contains files/scripts/raptor-update/install.sh "timeout=8"
# The update flow is manual: staging an update shows a separate Reboot Now
# button and never starts an automatic reboot countdown.
assert_contains files/scripts/raptor-update/install.sh "Update installed, press Reboot when you're ready."
assert_contains files/scripts/raptor-update/install.sh 'Gtk.Button(label="Reboot Now")'
assert_contains files/scripts/raptor-update/install.sh 'def _show_reboot_button(self):'
assert_not_contains files/scripts/raptor-update/install.sh 'self._countdown('
assert_contains files/scripts/raptor-update/install.sh "start_new_session=True"
assert_contains files/scripts/raptor-update/install.sh "os.killpg"
assert_contains files/scripts/raptor-update/install.sh "timeout=3 * 60 * 60"
assert_contains files/scripts/raptor-update/install.sh 'rpm-ostree update 2>&1 | tee "$out"'
assert_contains files/scripts/raptor-update/install.sh 'No upgrade available'
assert_contains files/scripts/raptor-update/install.sh 'No change'
assert_contains files/scripts/raptor-update/install.sh 'exit 77'
assert_contains files/scripts/raptor-update/install.sh 'staged no deployment'
assert_contains files/scripts/raptor-update/install.sh "keep_wifi_awake"
assert_contains files/scripts/raptor-update/install.sh "restore_wifi_power_save"
assert_contains files/scripts/raptor-update/install.sh "_stop_process_group(proc)"
assert_contains files/scripts/raptor-update/install.sh "/etc/rpm-ostreed.conf"
assert_contains files/scripts/raptor-update/install.sh "AutomaticUpdatePolicy=check"
# Nothing updates in the background: the automatic timer stays disabled.
assert_not_contains files/scripts/raptor-update/install.sh "systemctl enable rpm-ostreed-automatic.timer"
assert_contains files/scripts/raptor-update/install.sh "systemctl disable --now rpm-ostreed-automatic.timer"
assert_not_contains files/scripts/raptor-update/install.sh "rpm-ostreed.conf.d"
# Broken third-party repos (e.g. Cloudflare WARP's 404'd pkg.cloudflareclient.com)
# abort every rpm-ostree transaction. The Update Manager repairs them, protecting
# Fedora and RPM Fusion repos from being auto-disabled.
assert_contains files/scripts/raptor-update/install.sh "repo-repair-helper"
assert_contains files/scripts/raptor-update/install.sh "io.github.cerberus9dev.raptorupdate.repair"
assert_contains files/scripts/raptor-update/install.sh "def _repair_broken_repositories"
assert_contains files/scripts/raptor-update/install.sh "__repo_error__"
assert_contains files/scripts/raptor-update/install.sh "PROTECTED_RE="
assert_contains files/scripts/raptor-update/install.sh "RAPTOR_YUM_REPOS_DIR"

echo "=== Checking optional Backup Manager contracts ==="
test -f files/scripts/raptor-update/backup-helper.py
python3 -c 'import ast, sys; ast.parse(open(sys.argv[1], encoding="utf-8").read())' files/scripts/raptor-update/backup-helper.py
assert_contains files/scripts/raptor-update/backup-helper.py 'FORMAT_VERSION = 1'
assert_contains files/scripts/raptor-update/backup-helper.py '"kind": "ostree-pinned-deployment"'
assert_contains files/scripts/raptor-update/backup-helper.py 'ostree admin pin'
assert_contains files/scripts/raptor-update/backup-helper.py '"enabled": False'
assert_contains files/scripts/raptor-update/backup-helper.py 'def _write_user_settings'
assert_contains files/scripts/raptor-update/backup-helper.py 'fcntl.flock'
assert_contains files/scripts/raptor-update/backup-helper.py '"set-user-permission"'
assert_contains files/scripts/raptor-update/backup-helper.py '"set-user-destination"'
assert_contains files/scripts/raptor-update/backup-helper.py '"update-user-settings"'
assert_contains files/scripts/raptor-update/backup-helper.py '"total_bytes_text"'
assert_contains files/scripts/raptor-update/backup-helper.py '"show_whats_new_on_boot": True'
for shared_recipe in recipes/recipe.yml recipes/recipe-xfce.yml; do
    assert_contains "$shared_recipe" '../files/scripts/raptor-update/raptor_privilege.py'
    assert_contains "$shared_recipe" 'destination: /usr/lib/raptor/raptor_privilege.py'
done
assert_contains files/scripts/raptor-update/install.sh 'BACKUP_HELPER         = "/usr/lib/raptor/backup-helper"'
assert_contains files/scripts/raptor-update/install.sh 'io.github.cerberus9dev.raptorupdate.backup'
assert_contains files/scripts/raptor-update/install.sh 'NOPASSWD: /usr/lib/raptor/backup-helper'
assert_contains files/scripts/raptor-update/install.sh 'run_system_image_backup'
assert_contains files/scripts/raptor-update/install.sh '/usr/lib/raptor/backup-helper system-backup --reason update --confirm'
assert_contains files/scripts/raptor-update/install.sh 'if ! /usr/lib/raptor/backup-helper system-backup'
assert_contains files/scripts/raptor-update/install.sh 'self.backup_btn = Gtk.Button(label="Backup Manager")'
assert_contains files/scripts/raptor-update/install.sh 'self.switch_image_btn = Gtk.Button(label="Switch Image")'
assert_contains files/scripts/raptor-update/install.sh 'btn_box.append(backup_slot)'
assert_not_contains files/scripts/raptor-update/install.sh 'btn_box.append(self.desktop_switch_btn)'
assert_contains files/scripts/raptor-update/install.sh 'GLib.timeout_add(2000, self._backup_path_poll_tick)'
assert_contains files/scripts/raptor-update/install.sh 'def _apply_backup_path_state'
assert_contains files/scripts/raptor-update/install.sh 'def _confirm_system_switch'
assert_contains files/scripts/raptor-update/install.sh 'def _cancel_backup_operation'
assert_contains files/scripts/raptor-update/install.sh 'def _backup_helper_write'
assert_contains files/scripts/raptor-update/install.sh 'def _backup_helper_write_async'
assert_contains files/scripts/raptor-update/install.sh 'def _save_backup_selection'
assert_contains files/scripts/raptor-update/install.sh '"set-user-permission"'
assert_contains files/scripts/raptor-update/install.sh '"set-user-destination"'
assert_contains files/scripts/raptor-update/install.sh '"update-user-settings"'
assert_contains files/scripts/raptor-update/install.sh '["user-settings"]'
assert_not_contains files/scripts/raptor-update/install.sh '"backup_steam_games_enabled"'
assert_not_contains files/scripts/raptor-update/install.sh '"backup_apps_enabled"'
assert_not_contains files/scripts/raptor-update/install.sh 'SETTINGS_FILE'
assert_not_contains files/scripts/raptor-update/install.sh 'def read_settings('
assert_not_contains files/scripts/raptor-update/install.sh 'def write_settings('
assert_contains files/scripts/raptor-update/install.sh 'from raptor_privilege import run_privileged_stream'
assert_contains files/scripts/raptor-update/install.sh 'run_privileged_stream(helper_path, args)'
assert_not_contains files/scripts/raptor-update/install.sh 'action_id'
# `raptor-update --backups` opens Backup Manager directly (Cortex Storage button).
assert_contains files/scripts/raptor-update/install.sh 'from gi.repository import Gtk, Adw, GLib, Gio'
assert_contains files/scripts/raptor-update/install.sh 'flags=Gio.ApplicationFlags.HANDLES_COMMAND_LINE'
assert_contains files/scripts/raptor-update/install.sh 'self.connect("command-line", self.on_command_line)'
assert_contains files/scripts/raptor-update/install.sh 'self._pending_backups = "--backups" in arguments'
assert_contains files/scripts/raptor-update/install.sh 'def _open_pending_backups'
# pkexec has no --action option; the policy maps each helper path to its action.
assert_contains files/scripts/raptor-update/install.sh 'org.freedesktop.policykit.exec.path">/usr/lib/raptor/backup-helper'
test -f files/scripts/raptor-update/raptor_privilege.py
python3 -c 'import ast, sys; ast.parse(open(sys.argv[1], encoding="utf-8").read())' files/scripts/raptor-update/raptor_privilege.py
assert_contains files/scripts/raptor-update/raptor_privilege.py '["pkexec", helper_path]'
assert_contains files/scripts/raptor-update/raptor_privilege.py 'def run_privileged_wait'
assert_not_contains files/scripts/raptor-update/raptor_privilege.py '--action'
assert_not_contains files/scripts/raptor-update/install.sh '["--action", action_id]'
for backup_recipe in recipes/recipe.yml recipes/recipe-xfce.yml; do
    assert_contains "$backup_recipe" '../files/scripts/raptor-update/backup-helper.py'
    assert_contains "$backup_recipe" 'destination: /usr/lib/raptor/backup-helper'
done
test -f .github/scripts/test-backup-helper.py
python3 .github/scripts/test-backup-helper.py
test -f .github/scripts/test-backup-gui-smoke.py
python3 .github/scripts/test-backup-gui-smoke.py
test -f .github/scripts/test-cortex-storage-smoke.py
python3 .github/scripts/test-cortex-storage-smoke.py

# The system update helper must run the terminal command directly. Exercise the
# embedded helper with a fake rpm-ostree: a no-op must exit 77 so the GUI skips
# the reboot, and a real failure must keep its exit code.
update_helper_tmp="$(mktemp)"
update_helper_bin="$(mktemp -d)"
awk "/^cat << 'EOF' > \\/usr\\/lib\\/raptor\\/update-helper$/ { inside=1; next } /^EOF$/ && inside { exit } inside { print }" files/scripts/raptor-update/install.sh > "$update_helper_tmp"
test -s "$update_helper_tmp"
cat > "$update_helper_bin/rpm-ostree" <<'RAPTOR_FAKE_RPMOSTREE'
#!/bin/bash
if [ "${1:-}" = "status" ]; then
    if [ "${FAKE_STATUS_STAGED:-0}" = "1" ]; then
        printf '%s\n' '{"deployments": [{"booted": true, "staged": false}, {"staged": true}]}'
    elif [ "${FAKE_STATUS_STAGED_NO_FLAG:-0}" = "1" ]; then
        # Some rpm-ostree builds omit `staged`; the new first deployment is
        # still the next boot, and must count as a staged update.
        printf '%s\n' '{"deployments": [{"booted": false, "staged": false}, {"booted": true}]}'
    elif [ "${FAKE_STATUS_PINNED:-0}" = "1" ]; then
        printf '%s\n' '{"deployments": [{"booted": false, "pinned": true}, {"booted": true}]}'
    elif [ "${FAKE_STATUS_BROKEN:-0}" = "1" ]; then
        exit 1
    else
        printf '%s\n' '{"deployments": [{"booted": true, "staged": false}]}'
    fi
    exit 0
fi
if [ "${1:-}" != "update" ]; then
    echo "unexpected rpm-ostree command: $*" >&2
    exit 99
fi
printf '%s\n' "${FAKE_UPDATE_OUTPUT:-}"
exit "${FAKE_UPDATE_RC:-0}"
RAPTOR_FAKE_RPMOSTREE
chmod +x "$update_helper_bin/rpm-ostree"
# Keep the What's New writer from touching /var/lib during the success cases.
cat > "$update_helper_bin/install" <<'RAPTOR_FAKE_INSTALL'
#!/bin/bash
exit 1
RAPTOR_FAKE_INSTALL
chmod +x "$update_helper_bin/install"
run_update_helper() {
    if PATH="$update_helper_bin:$PATH" env "$@" \
        bash "$update_helper_tmp" >/dev/null 2>&1; then
        update_helper_status=0
    else
        update_helper_status=$?
    fi
}
run_update_helper FAKE_UPDATE_OUTPUT="No upgrade available."
test "$update_helper_status" -eq 77
# Container no-ops are reported as "No change." or with no output at all.
run_update_helper FAKE_UPDATE_OUTPUT="No change."
test "$update_helper_status" -eq 77
run_update_helper FAKE_UPDATE_OUTPUT="No updates available."
test "$update_helper_status" -eq 77
run_update_helper FAKE_UPDATE_OUTPUT="No update available."
test "$update_helper_status" -eq 77
run_update_helper FAKE_UPDATE_OUTPUT=""
test "$update_helper_status" -eq 77
# Exit 0 alone is not success: without a staged deployment it is a real error.
run_update_helper FAKE_UPDATE_OUTPUT="Updating image registry..."
test "$update_helper_status" -eq 1
# An update staged by an earlier run still makes rpm-ostree answer "No upgrade
# available.", but the helper must report success so the GUI offers the reboot.
run_update_helper FAKE_UPDATE_OUTPUT="No upgrade available." FAKE_STATUS_STAGED=1
test "$update_helper_status" -eq 0
# A successful update that stages a deployment is a success.
run_update_helper FAKE_UPDATE_OUTPUT="Updating image registry..." FAKE_STATUS_STAGED=1
test "$update_helper_status" -eq 0
# An unreadable status with explicit no-op output is still nothing to install.
run_update_helper FAKE_UPDATE_OUTPUT="No upgrade available." FAKE_STATUS_BROKEN=1
test "$update_helper_status" -eq 77
# A real failure keeps its exit code.
run_update_helper FAKE_UPDATE_OUTPUT="error: nope" FAKE_UPDATE_RC=1
test "$update_helper_status" -eq 1
# A build that omits `staged` still staged the new first deployment; reporting
# that as "staged no deployment" would tell the user a real update failed.
run_update_helper FAKE_UPDATE_OUTPUT="Updating image registry..." FAKE_STATUS_STAGED_NO_FLAG=1
test "$update_helper_status" -eq 0
# A pinned rollback above the booted deployment is not a pending update.
run_update_helper FAKE_UPDATE_OUTPUT="No upgrade available." FAKE_STATUS_PINNED=1
test "$update_helper_status" -eq 77
rm -f "$update_helper_tmp"
rm -rf "$update_helper_bin"

# The authoritative check helper must use upgrade's own tristate flag.
# `--unchanged-exit-77` is the deploy spelling; passing it to `upgrade` makes
# real rpm-ostree reject the check. The fake exposes only the correct flag,
# and also covers the older --preview fallback.
check_helper_tmp="$(mktemp)"
check_helper_bin="$(mktemp -d)"
check_helper_log="$(mktemp)"
check_helper_out="$(mktemp)"
awk "/^cat << 'EOF' > \\/usr\\/lib\\/raptor\\/check-helper$/ { inside=1; next } /^EOF$/ && inside { exit } inside { print }" files/scripts/raptor-update/install.sh > "$check_helper_tmp"
test -s "$check_helper_tmp"
bash -n "$check_helper_tmp"
if grep -Fq 'rpm-ostree update' "$check_helper_tmp"; then
    echo "check-helper must never run a deploying rpm-ostree update" >&2
    exit 1
fi
cat > "$check_helper_bin/rpm-ostree" <<'RAPTOR_FAKE_CHECK_RPMOSTREE'
#!/bin/bash
printf '%s\n' "$*" >> "${FAKE_CHECK_ARGS_LOG:-/dev/null}"
mode="${FAKE_CHECK_MODE:-no-update}"
if [ "$1" = "upgrade" ] && { [ "$2" = "--help" ] || [ "$2" = "-h" ]; }; then
    case "$mode" in
        old|preview-update)
            printf '%s\n' 'Usage: rpm-ostree upgrade [OPTION...]' \
                '  --preview       Just preview package differences'
            ;;
        *)
            printf '%s\n' 'Usage: rpm-ostree upgrade [OPTION...]' \
                '  --download-only             Just download latest ostree and RPM data' \
                '  --upgrade-unchanged-exit-77 If no upgrade is available, exit 77'
            ;;
    esac
    exit 0
fi
if [ "$1" = "upgrade" ] && [ "$2" = "--preview" ]; then
    case "$mode" in
        old) printf '%s\n' 'No upgrade available.'; exit 0 ;;
        preview-update) printf '%s\n' 'Upgrading: example-package'; exit 0 ;;
        *) printf '%s\n' "unexpected --preview in $mode mode" >&2; exit 2 ;;
    esac
fi
case "$mode" in
    no-update|update)
        case " $* " in *' --download-only '*) ;; *)
            printf '%s\n' "missing --download-only: $*" >&2; exit 2 ;; esac
        case " $* " in *' --upgrade-unchanged-exit-77 '*) ;; *)
            printf '%s\n' "wrong upgrade no-update flag: $*" >&2; exit 2 ;; esac
        if [ "$mode" = "no-update" ]; then
            printf '%s\n' 'No upgrade available.'
            exit 77
        fi
        printf '%s\n' 'Pulling manifest: ostree-image-signed:docker://ghcr.io/owner/image:latest'
        exit 0
        ;;
    fail)
        printf '%s\n' 'error: network unreachable' >&2
        exit 1
        ;;
esac
RAPTOR_FAKE_CHECK_RPMOSTREE
chmod +x "$check_helper_bin/rpm-ostree"
run_check_helper() {
    if PATH="$check_helper_bin:$PATH" \
        RAPTOR_CHECK_MAX_ATTEMPTS=1 \
        RAPTOR_CHECK_ATTEMPT_TIMEOUT=20 \
        RAPTOR_CHECK_RETRY_SLEEP=0 \
        FAKE_CHECK_ARGS_LOG="$check_helper_log" \
        FAKE_CHECK_MODE="$1" \
        bash "$check_helper_tmp" >"$check_helper_out" 2>&1; then
        check_helper_status=0
    else
        check_helper_status=$?
    fi
}
run_check_helper no-update
test "$check_helper_status" -eq 0
grep -Fq 'No upgrade available.' "$check_helper_out"
run_check_helper update
test "$check_helper_status" -eq 0
grep -Fq 'AvailableUpdate:' "$check_helper_out"
run_check_helper fail
test "$check_helper_status" -eq 1
grep -Fq 'Update resolution failed' "$check_helper_out"
grep -Fq 'upgrade --download-only --upgrade-unchanged-exit-77' "$check_helper_log"
if grep -Fq 'upgrade --download-only --unchanged-exit-77' "$check_helper_log"; then
    echo "check-helper passed the deploy-only flag to upgrade" >&2
    exit 1
fi
run_check_helper old
test "$check_helper_status" -eq 0
grep -Fq 'No upgrade available.' "$check_helper_out"
run_check_helper preview-update
test "$check_helper_status" -eq 0
grep -Fq 'AvailableUpdate:' "$check_helper_out"
grep -Fq 'upgrade --preview' "$check_helper_log"
rm -f "$check_helper_tmp" "$check_helper_log" "$check_helper_out"
rm -rf "$check_helper_bin"

# Exercise the exact embedded config writer against a temporary rpm-ostreed.conf.
ostree_config_tmp="$(mktemp)"
ostree_script_tmp="$(mktemp --suffix=.py)"
cat > "$ostree_config_tmp" <<'OSTREE_TEST_CONFIG'
[Daemon]
#AutomaticUpdatePolicy=none
IdleExitTimeout=60

[Experimental]
Feature=true
OSTREE_TEST_CONFIG
awk "/^python3 - <<'RAPTOR_OSTREE_CONFIG'$/ { inside=1; next } /^RAPTOR_OSTREE_CONFIG$/ && inside { exit } inside { print }" files/scripts/raptor-update/install.sh > "$ostree_script_tmp"
test -s "$ostree_script_tmp"
RAPTOR_RPM_OSTREED_CONFIG="$ostree_config_tmp" python3 "$ostree_script_tmp"
test "$(grep -Fc 'AutomaticUpdatePolicy=check' "$ostree_config_tmp")" -eq 1
grep -Fxq 'IdleExitTimeout=60' "$ostree_config_tmp"
grep -Fxq '[Experimental]' "$ostree_config_tmp"
grep -Fxq 'Feature=true' "$ostree_config_tmp"
rm -f "$ostree_script_tmp" "$ostree_config_tmp"
# The shared app payload builds in its own job and is fetched as a small
# artifact; the combined job name stays as the single PR check.
assert_contains .github/workflows/build-images.yml 'name: Build and test Raptor Music'
assert_contains .github/workflows/build-images.yml 'pattern: raptor-*-payload'
assert_contains .github/workflows/build-images.yml 'Verify the payload job succeeded'
assert_contains .github/workflows/build-images.yml 'The shared Raptor app payload job did not succeed'
assert_contains .github/workflows/build-images.yml 'cancel-in-progress: true'
assert_contains .github/workflows/build-images.yml 'timeout-minutes: 75'
assert_contains .github/workflows/build-images.yml 'cargo build --release --workspace --manifest-path files/scripts/raptor-music/Cargo.toml'
assert_contains .github/workflows/build-images.yml 'cargo test --workspace --manifest-path files/scripts/raptor-music/Cargo.toml'
assert_contains .github/workflows/build-images.yml 'test -x files/staging/raptor-music'
assert_contains .github/workflows/build-images.yml 'Verify the apps inside the published image'
assert_not_contains .github/workflows/build-images.yml 'validation only: built Raptor Music without staging it into the image.'
# A cached app is not proof that the current source was built. The build and
# the tests must run on every image build; only compile and download caches
# stay, so a source-only change can never ship a stale binary.
assert_not_contains .github/workflows/build-images.yml 'cache-hit'
assert_not_contains .github/workflows/build-images.yml 'actions/cache/restore@v4'
assert_not_contains .github/workflows/build-images.yml 'actions/cache/save@v4'
# The published image check covers every shared Raptor app, not only the
# compiled payload, plus the Raptor OS category and the desktop-specific port.
for app in raptor-cortex raptor-update raptor-tasks raptor-wallpaper raptor-cheatsheet raptor-wine raptor-wine-proton raptor-proton-open raptor-music; do
    assert_contains .github/workflows/build-images.yml "/usr/bin/$app"
done
assert_contains .github/workflows/build-images.yml 'MISSING_RAPTOR_CATEGORY'
assert_contains .github/workflows/build-images.yml '/usr/share/applications/raptor-wine-manager.desktop'
assert_contains .github/workflows/build-images.yml 'raptor-os-xfce'
assert_contains .github/workflows/build-images.yml '/etc/xdg/Thunar/uca.xml'
assert_contains .github/workflows/build-images.yml '/usr/share/color-schemes/RaptorOS.colors'
assert_not_contains files/scripts/raptor-update/install.sh "for line in user_proc.stdout"
assert_not_contains files/scripts/raptor-update/install.sh "for line in fp_proc.stdout"

echo "=== Checking Raptor Music desktop experience ==="
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'preferred-width: 1240px;'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'preferred-height: 800px;'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'import { CheckBox, LineEdit, ListView, ScrollView, Slider } from "std-widgets.slint";'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'component Button inherits Rectangle {'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'in property <string> text'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'LineEdit {'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'placeholder-text: "Search songs, artists, albums";'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'min-width: 940px;'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'text: "Home";'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'in-out property <string> active_view: "home";'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'root.active_view = "library";'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'Your library is empty. Import a folder of music to play it offline.'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'Nothing queued'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'if ui.get_active_view() != "home"'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs "This result has no audio that Raptor Music can play"
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/providers/audius.rs '"/users/search"'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'ui.on_artist_selected'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'fetch_audius_artist_profile'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/providers/audius.rs 'for page in 0..4'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/providers/audius.rs 'for page in 0..6'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/providers/audius.rs 'seen_album_ids'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'Connect Spotify'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'callback connect_spotify_clicked();'
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'approval pending'
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'Connect YouTube account'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'Connect YouTube Music'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'avatar: image'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'source: p.avatar;'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'fn cache_profile_avatar'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'is_approved_profile_artwork_host'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'profile_artwork_host_allowlist_accepts_provider_cdns_without_suffix_spoofing'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'host.ends_with(".googleusercontent.com")'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'slint::Image::load_from_path'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'fetch_spotify_profile_extras'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'on_connect_spotify_clicked'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs '("Spotify", "spotify", provider_auth::OAuthProvider::Spotify)'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'save_imported_profile'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'search_soundcloud_tracks'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'artist_profile_bio'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'online_artist_list'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint "Search artist names, song titles or keywords"
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'vertical-stretch: 1;'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/providers/audius.rs 'fn parse_audius_tracks'

echo "=== Checking low-memory application defaults ==="
assert_contains files/scripts/raptor-gaming/install.sh '"Value": 32768,'
assert_contains files/scripts/raptor-gaming/install.sh '"Value": 2,'
assert_contains files/scripts/raptor-gaming/install.sh 'user_pref("dom.ipc.processCount", 2);'
assert_contains files/system_files/raptor-app-choice.sh '--renderer-process-limit=4'
assert_contains files/system_files/raptor-app-choice.sh 'discord-flags.conf'
assert_contains files/system_files/raptor-app-choice.sh 'touch "$VESKTOP_FLAGS"'
assert_contains files/system_files/raptor-app-choice.sh 'touch "$EQUIBOP_CFG"'
assert_contains files/system_files/raptor-app-choice.sh "grep -q '^--renderer-process-limit='"
assert_contains files/system_files/raptor-app-choice.sh 'Raptor OS low-memory renderer default'
assert_contains files/system_files/raptor-app-choice.sh 'DISCORD_FLAGS="$DISCORD_CFG/discord-flags.conf"'
assert_contains files/system_files/raptor-app-choice.sh '.var/app/org.mozilla.firefox/.mozilla/firefox'
assert_contains files/system_files/raptor-app-choice.sh 'Raptor OS low-memory process defaults'
assert_contains files/scripts/raptor-wine/install.sh 'cleanup_idle_wineserver'
assert_contains files/scripts/raptor-wine/install.sh 'umu-run wineboot -k'
assert_contains files/scripts/raptor-wine/install.sh 'pid="${proc##*/}"'
assert_not_contains files/scripts/raptor-wine/install.sh 'WINEPREFIX="$WINEPREFIX" wineserver -k'
assert_contains files/scripts/raptor-cortex/install.sh 'GLib.timeout_add_seconds(15, self._refresh_stats)'

echo "=== Checking ISO and requirements documentation ==="
assert_not_contains .github/workflows/build-iso.yml "jasonn3/build-container-installer"
assert_contains .github/workflows/build-iso.yml "iso: raptor-os-home-edition.iso"
assert_contains .github/workflows/build-iso.yml "iso: raptor-os-xfce-edition.iso"
assert_contains .github/workflows/build-iso.yml "image: raptor-os-xfce"
# The ISO is a full installer built from Fedora's netinst with mkksiso. The
# verified image is embedded as an unpacked OCI layout directory, so the
# install is offline and bootc does not unpack an archive into /var/tmp.
assert_contains .github/workflows/build-iso.yml "mkksiso"
assert_contains .github/workflows/build-iso.yml "skopeo copy --all"
assert_contains .github/workflows/build-iso.yml '"oci:/work/${OCI_DIR}:raptor"'
assert_contains .github/workflows/build-iso.yml 'skopeo inspect --raw "oci:/work/${OCI_DIR}:raptor"'
assert_contains .github/workflows/build-iso.yml '--add "/work/${OCI_DIR}"'
assert_contains .github/workflows/build-iso.yml 'index.json'
assert_contains .github/workflows/build-iso.yml 'oci-layout'
assert_not_contains .github/workflows/build-iso.yml "oci-archive"
assert_not_contains .github/workflows/build-iso.yml "OCI_ARCHIVE"
# The container build script is wrapped in bash -lc with a quoted string. A single quote
# inside it closes the wrapper early and breaks the build after the long
# ISO step, so check that the script has no single quote and is valid bash.
iso_build_body="$(python3 - .github/workflows/build-iso.yml <<'PY'
import pathlib, re, sys
text = pathlib.Path(sys.argv[1]).read_text()
match = re.search(r"bash -lc '\n(.*?)\n            '\n", text, re.S)
if not match:
    raise SystemExit("container build script not found")
body = match.group(1)
if "'" in body:
    raise SystemExit("the container build script contains a single quote inside bash -lc '...'")
print(body)
PY
)"
test -n "$iso_build_body"
printf '%s\n' "$iso_build_body" > /tmp/raptor-iso-build-check.sh
bash -n /tmp/raptor-iso-build-check.sh
rm -f /tmp/raptor-iso-build-check.sh
assert_contains .github/workflows/build-iso.yml 'FEDORA_GPG_FINGERPRINT: "4F50A6114CD5C6976A7F1179655A4B02F577861E"'
assert_contains .github/workflows/build-iso.yml "gpgv --keyring ./fedora.gpg --status-fd 1"
assert_contains .github/workflows/build-iso.yml 'ghcr.io/cerberus9-dev/${IMAGE}:latest'
# One single file: the ISO. Its checksum goes in the run summary, not into
# a second file next to the ISO.
assert_contains .github/workflows/build-iso.yml 'sha256sum "$ISO"'
assert_contains .github/workflows/build-iso.yml 'GITHUB_STEP_SUMMARY'
assert_not_contains .github/workflows/build-iso.yml '.sha256'
assert_not_contains .github/workflows/build-iso.yml 'checksum.txt'
assert_contains .github/workflows/build-iso.yml 'retention-days: 14'
# Everything travels inside the ISO: the image, the kickstart and the
# installer script. No separate helper artifact is uploaded.
assert_contains .github/workflows/build-iso.yml '/work/.github/iso/install-raptor.sh'
assert_contains .github/workflows/build-iso.yml 'path: output/${{ matrix.iso }}'
assert_not_contains .github/workflows/build-iso.yml "image-digest"
assert_not_contains .github/workflows/build-iso.yml "sigstore/cosign-installer"
assert_not_contains .github/workflows/build-iso.yml 'boot-from-iso.sh'
assert_not_contains .github/workflows/build-iso.yml "quay.io/centos-bootc/bootc-image-builder"
assert_not_contains .github/workflows/build-iso.yml 'ostreecontainer --url'
# The boot menu is a Raptor installer, and both firmware boot records are
# checked before the ISO is uploaded.
assert_contains .github/workflows/build-iso.yml '--replace "Install Fedora'
assert_contains .github/workflows/build-iso.yml '--volid "$VOLID"'
assert_contains .github/workflows/build-iso.yml "report_el_torito"
assert_contains .github/workflows/build-iso.yml "BIOS +y"
assert_contains .github/workflows/build-iso.yml "UEFI +y"

iso_kickstart=.github/iso/raptor-ks.cfg
test -s "$iso_kickstart"
assert_contains "$iso_kickstart" "bootc --source-imgref=oci:/run/install/repo/@OCI_DIR@:raptor"
assert_not_contains "$iso_kickstart" "oci-archive"
assert_contains "$iso_kickstart" "--target-imgref=ghcr.io/cerberus9-dev/@IMAGE@:latest"
assert_contains "$iso_kickstart" "%pre"
assert_contains "$iso_kickstart" "mount -t tmpfs"
assert_contains "$iso_kickstart" "umount -l /run/install/repo"
assert_contains "$iso_kickstart" "losetup -d"
assert_contains "$iso_kickstart" 'restorecon -R "$path"'
assert_contains "$iso_kickstart" "@VARIANT@"
assert_contains "$iso_kickstart" "@IMAGE@"
assert_contains "$iso_kickstart" "@OCI_DIR@"
assert_not_contains "$iso_kickstart" "@OCI_ARCHIVE@"
# A USB install keeps its repo on the removable device. Only the one-disk
# file boot copies the ISO to RAM.
assert_contains "$iso_kickstart" "SOURCE_REMOVABLE"
assert_contains "$iso_kickstart" "no RAM copy is made"
assert_contains "$iso_kickstart" "no ISO file on a fixed disk"
assert_contains "$iso_kickstart" "REPO_TYPE"
assert_contains "$iso_kickstart" "optical drive"
# A short or failed RAM copy must keep the install going. Exiting non-zero
# makes Anaconda report "Kickstart insufficient" and hide the real reason.
# The block must also be valid bash: a lost quote once broke every install.
pre_body="$(/tmp/raptor-yamlcheck/bin/python - "$iso_kickstart" <<'PY' 2>/dev/null || python3 - "$iso_kickstart" <<'PY2'
import pathlib, re, sys
text = pathlib.Path(sys.argv[1]).read_text()
print(re.search(r'^%pre[^\n]*\n(.*?)^%end$', text, re.S | re.M).group(1))
PY
import pathlib, re, sys
text = pathlib.Path(sys.argv[1]).read_text()
print(re.search(r'^%pre[^\n]*\n(.*?)^%end$', text, re.S | re.M).group(1))
PY2
)"
test -n "$pre_body"
printf '%s\n' "$pre_body" > /tmp/raptor-pre-check.sh
bash -n /tmp/raptor-pre-check.sh
rm -f /tmp/raptor-pre-check.sh
if printf '%s\n' "$pre_body" | grep -Fq 'exit 1'; then
    echo "FAIL: the kickstart %pre must not fail the install when the RAM copy cannot be made"
    exit 1
fi
# The ISO kickstart is an automated kickstart, so Anaconda shows
# "Kickstart insufficient" until it has a root device. Give it the
# clear-and-autopart layout so the hub does not show that status before
# the user picks the disk. The user still chooses the disk in the
# storage spoke.
assert_contains "$iso_kickstart" "zerombr"
assert_contains "$iso_kickstart" "clearpart --all --initlabel"
assert_contains "$iso_kickstart" "autopart --type=btrfs --noswap"

iso_helper=.github/iso/install-raptor.sh
test -s "$iso_helper"
assert_contains "$iso_helper" "inst.stage2=hd:UUID="
assert_contains "$iso_helper" "inst.repo=hd:UUID="
assert_contains "$iso_helper" "inst.ks=hd:UUID="
assert_contains "$iso_helper" "loopback loop"
assert_contains "$iso_helper" "grub2-mkconfig"
assert_contains "$iso_helper" "raptor-ks-*.cfg"
# The helper no longer adds a second copy of the wipe directives: the ISO
# kickstart has them.
assert_not_contains "$iso_helper" "clearpart --all --initlabel"
assert_not_contains "$iso_helper" "autopart --type=btrfs --noswap"
# Opening the ISO and starting the script finds the ISO file behind the
# mount, so the direct-run path needs no typed path. A password prompt makes
# it behave like a normal installer started from a file manager.
assert_contains "$iso_helper" "losetup -no BACK-FILE"
assert_contains "$iso_helper" 'exec sudo -- bash'
assert_contains "$iso_helper" "Run this file from the mounted ISO"
# LVM, RAID and LUKS sources are handled by copying the ISO to a plain
# partition, so the helper never refuses a normal encrypted install.
assert_contains "$iso_helper" "grub_readable"
assert_contains "$iso_helper" "fs_subvol"
assert_contains "$iso_helper" "fs_writable"
assert_contains "$iso_helper" "search --no-floppy --fs-uuid --set=root"
assert_contains "$iso_helper" "Install Raptor OS (from ISO file)"
# The direct path writes the real GRUB config, not the EFI stub, and checks
# that the entry landed. Debian and Ubuntu use grub-mkconfig and /boot/grub.
assert_contains "$iso_helper" 'command -v grub-mkconfig'
assert_contains "$iso_helper" '"$GRUB_MKCONFIG" -o "$GRUB_CFG"'
assert_contains "$iso_helper" "/boot/grub2/grub.cfg"
assert_contains "$iso_helper" "/boot/grub/grub.cfg"
assert_contains "$iso_helper" "The GRUB entry did not land"
assert_not_contains "$iso_helper" "EFI_VENDOR"
assert_not_contains "$iso_helper" "LUKS and loop devices are refused"
assert_not_contains "$iso_helper" "@VARIANT@"
assert_not_contains "$iso_helper" "second disk"
# The image build must restore the mode that upload-artifact drops.
assert_contains README.md "raptor-os-xfce-edition.iso"
assert_contains README.md "built from Fedora 45's netinst"
assert_contains README.md "image embedded"
assert_contains README.md "Install without a USB drive"
assert_contains README.md "install-raptor.sh"
assert_contains README.md "one single ISO file"
assert_contains README.md "SATA"
assert_contains README.md "NVMe"
assert_contains README.md "### Requirements by image"
assert_contains README.md "| Component | Plasma | Xfce |"
assert_contains README.md "**Minimum:**"
assert_contains README.md "**Recommended:**"
# Both image columns in the 9-row table must keep their labels and line break.
test "$(grep -oF '**Minimum:**' README.md | wc -l)" -eq 18
test "$(grep -oF '**Recommended:**' README.md | wc -l)" -eq 18
test "$(grep -oF '<br>**Recommended:**' README.md | wc -l)" -eq 18
assert_contains README.md "Intel Core i5-8250U"
assert_contains README.md "Vulkan 1.3+"
assert_contains README.md "Intel Core i3-6100"
assert_contains README.md "Intel Processor N200"
assert_contains README.md "### What to expect on 4 GB and low-power CPUs"
assert_contains README.md "lowers the memory floor to 4 GB"
assert_contains README.md "**Minimum:** 8 GB"
assert_contains README.md "**Minimum:** 4 GB"
assert_contains README.md "### What makes the Xfce 4 GB profile work"
assert_contains README.md "32 MiB free-page reserve"
assert_contains README.md "Baloo indexing is off by default"
assert_contains README.md "Wine is not in the base image."
assert_contains README.md "Wine (with Protontricks, Winetricks and UMU)"
assert_contains changelog.md "## [v3.0.0] - 2026-11-12"

echo "=== Raptor Tasks installer and embedded Python validation ==="
bash -n files/scripts/raptor-tasks/install.sh
tasks_tmp="$(mktemp --suffix=.py)"
awk "/^cat << 'PYEOF' > \/usr\/bin\/raptor-tasks$/ { inside=1; next } /^PYEOF$/ && inside { exit } inside { print }" files/scripts/raptor-tasks/install.sh > "$tasks_tmp"
test -s "$tasks_tmp"
python3 -c 'import ast, sys; ast.parse(open(sys.argv[1], encoding="utf-8").read())' "$tasks_tmp"
grep -Fq 'Gtk.ShortcutController()' "$tasks_tmp"
grep -Fq 'os.fsync(stream.fileno())' "$tasks_tmp"
grep -Fq 'CONFIG_FILE.replace(backup)' "$tasks_tmp"
grep -Fq 'set_placeholder(self.empty_page)' "$tasks_tmp"
grep -Fq 'Search tasks' "$tasks_tmp"
grep -Fq 'self.status_combo' "$tasks_tmp"
grep -Fq 'No matching tasks' "$tasks_tmp"
grep -Fq 'return False' "$tasks_tmp"
grep -Fq 'if self._on_save(saved) is not False:' "$tasks_tmp"
grep -Fq 'stream.write("\n")' "$tasks_tmp"
rm -f "$tasks_tmp"

echo "=== Raptor Wallpaper installer and embedded Python validation ==="
bash -n files/scripts/raptor-wallpaper-manager/install.sh
wallpaper_tmp="$(mktemp --suffix=.py)"
awk "/^cat << 'PYEOF' > \/usr\/bin\/raptor-wallpaper$/ { inside=1; next } /^PYEOF$/ && inside { exit } inside { print }" files/scripts/raptor-wallpaper-manager/install.sh > "$wallpaper_tmp"
test -s "$wallpaper_tmp"
python3 -c 'import ast, sys; ast.parse(open(sys.argv[1], encoding="utf-8").read())' "$wallpaper_tmp"
python3 - "$wallpaper_tmp" <<'PY'
import ast
import json
import math
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import time
from urllib.parse import quote, unquote

tree = ast.parse(open(sys.argv[1], encoding="utf-8").read())
wanted = {
    node.name: node for node in ast.walk(tree)
    if isinstance(node, ast.FunctionDef)
    and node.name in {"_sanitize_crop", "_sanitize_crops", "_clamp_crop", "_crop_source_rect", "_smart_layout", "_scale_pixbuf_high_quality", "_cover_pixbuf", "_soft_backdrop", "_smart_frame", "load_config", "save_config", "remember_applied", "_migrate_saved_conversion", "_lockscreen_points_at_applied", "_crop_key", "_own_legacy_crop", "load_crop", "save_crop", "clear_crop", "_kde_config_home", "_file_uri_path", "_lockscreen_live_images", "_plasma_live_images", "_desktop_live_images", "_desktop_points_at_applied", "_desktop_points_at_raptor", "_plasma_points_at", "_paths_equal", "_xfce_last_image_properties", "_set_xfce_backdrop"}
}
base = {"FILL_MODE_VERSION": 2, "CONVERT_MODE_VERSION": 6, "quote": quote, "unquote": unquote,
        "time": time, "subprocess": subprocess, "re": re,
        "DEFAULT_CONVERT_MODE": "smart",
        "math": math, "CROP_MIN_ZOOM": 1.0, "CROP_MAX_ZOOM": 5.0,
        "DEFAULT_CROP": {"zoom": 1.0, "cx": 0.5, "cy": 0.5},
        "FILL_MODES": [("Fill", 2), ("Fit", 1), ("Stretch", 0), ("Center", 6), ("Tile", 3)],
        "CONVERT_MODES": [("Crop", "crop"), ("Smart", "smart"), ("Fill", "fill"), ("Original", "original"), ("Stretch", "stretch")],
        "_LEGACY_FILL_MODES": {0: 2, 1: 0, 2: 1, 3: 6, 4: 3},
        "json": json, "os": os, "sys": sys, "Path": pathlib.Path,
        "is_xfce_session": lambda: False}
with tempfile.TemporaryDirectory() as tmp:
    scope = dict(base, CONFIG_FILE=pathlib.Path(tmp) / "settings.json")
    for name in ("_sanitize_crop", "_sanitize_crops", "_clamp_crop", "_crop_source_rect", "save_config", "load_config", "remember_applied", "_smart_layout", "_migrate_saved_conversion", "_lockscreen_points_at_applied", "_crop_key", "_own_legacy_crop", "load_crop", "save_crop", "clear_crop", "_kde_config_home", "_file_uri_path", "_lockscreen_live_images", "_plasma_live_images", "_desktop_live_images", "_desktop_points_at_applied", "_desktop_points_at_raptor", "_plasma_points_at", "_paths_equal", "_xfce_last_image_properties", "_set_xfce_backdrop"):
        exec(compile(ast.Module(body=[wanted[name]], type_ignores=[]), "<wallpaper>", "exec"), scope)
    # Crop geometry must stay inside the source, preserve the screen aspect
    # ratio, and clamp drags at every supported zoom. This is the math the
    # interactive editor and the renderer share, tested without a display.
    crop_rect = scope["_crop_source_rect"]
    for source_width, source_height in (
        (1920, 1080), (2400, 2400), (800, 600), (4000, 3000),
    ):
        for zoom in (1.0, 1.5, 5.0):
            for cx, cy in ((0.5, 0.5), (0.0, 0.0), (1.0, 1.0)):
                x, y, width, height, clamped = crop_rect(
                    source_width, source_height, 1920, 1080,
                    {"zoom": zoom, "cx": cx, "cy": cy},
                )
                assert width >= 1 and height >= 1, (source_width, source_height, zoom)
                assert 0 <= x <= source_width - width, (x, source_width, width)
                assert 0 <= y <= source_height - height, (y, source_height, height)
                assert abs(width / height - 1920 / 1080) <= 0.02, (width, height)
                assert 0.0 <= clamped["cx"] <= 1.0
                assert 0.0 <= clamped["cy"] <= 1.0
    edge = scope["_clamp_crop"](
        {"zoom": 1.0, "cx": -5.0, "cy": 9.0},
        2400, 2400, (1920, 1080),
    )
    assert 0.0 <= edge["cx"] <= 1.0 and 0.0 <= edge["cy"] <= 1.0
    # Per-target framing: one source can be framed one way on the desktop and
    # another on the lock screen, and the old one-crop-per-image entry is
    # inherited by both without coming back after a clear.
    save_crop = scope["save_crop"]
    load_crop = scope["load_crop"]
    clear_crop = scope["clear_crop"]
    source = pathlib.Path(tmp) / "art.png"
    source.write_bytes(b"png")
    assert save_crop(source, {"zoom": 2.0, "cx": 0.25, "cy": 0.5}, "desktop")
    assert save_crop(source, {"zoom": 1.5, "cx": 0.75, "cy": 0.5}, "lock")
    assert load_crop(source, "desktop")["zoom"] == 2.0
    assert load_crop(source, "lock")["zoom"] == 1.5
    assert clear_crop(source, "lock")
    assert load_crop(source, "lock") is None
    assert load_crop(source, "desktop")["zoom"] == 2.0
    legacy = os.path.abspath(os.fspath(source))
    stored = scope["load_config"]()
    stored["crops"] = {legacy: {"zoom": 1.25, "cx": 0.5, "cy": 0.5}}
    assert scope["save_config"](stored)
    assert load_crop(source, "lock")["zoom"] == 1.25
    assert save_crop(source, {"zoom": 3.0, "cx": 0.5, "cy": 0.5}, "desktop")
    assert load_crop(source, "desktop")["zoom"] == 3.0
    assert load_crop(source, "lock")["zoom"] == 1.25
    assert clear_crop(source, "lock")
    assert load_crop(source, "lock") is None
    layout = scope["_smart_layout"]
    # The whole artwork is scaled up to fill a matching screen: no 100% cap and
    # no dark border for the screenshots this was reported with.
    assert layout(1600, 900, 1920, 1080) == (1920, 1080, 0, 0)
    assert layout(1200, 1200, 1920, 1080) == (1080, 1080, 420, 0)
    assert layout(4000, 3000, 1920, 1080) == (1440, 1080, 240, 0)

    # The frame renderer itself, with a recording stand-in for GdkPixbuf.
    # This is the code every "Whole artwork" desktop and lock screen runs:
    # the complete artwork is enlarged once into the frame (never cropped,
    # stretched, tiled or regenerated), and the space beside it is the same
    # artwork blurred and darkened. The fake records the real calls so the
    # assertions hold without a display or GDK installed.
    # Every stand-in shares one log, so the scrim's fill is recorded too.
    frame_ops = []

    class FakePixbuf:
        def __init__(self, width, height):
            self.width = max(1, int(width))
            self.height = max(1, int(height))
            self.ops = frame_ops

        def get_width(self):
            return self.width

        def get_height(self):
            return self.height

        def scale_simple(self, width, height, interp):
            self.ops.append(
                ("scale", (self.width, self.height), (width, height), int(interp))
            )
            return FakePixbuf(width, height)

        def new_subpixbuf(self, x, y, width, height):
            self.ops.append(("subpixbuf", (x, y, width, height)))
            return FakePixbuf(width, height)

        def fill(self, value):
            self.ops.append(("fill", value))

        def composite(self, dest, dest_x, dest_y, dest_width, dest_height,
                      offset_x, offset_y, scale_x, scale_y, interp, alpha):
            self.ops.append((
                "composite", (dest_x, dest_y, dest_width, dest_height),
                (dest.width, dest.height), int(interp), alpha,
            ))

    class FakePixbufModule:
        Pixbuf = FakePixbuf

        class Colorspace:
            RGB = 0

        class InterpType:
            NEAREST = 0
            BILINEAR = 1
            HYPER = 2

    FakePixbuf.new = staticmethod(lambda *args: FakePixbuf(args[3], args[4]))
    frame_scope = dict(scope, GdkPixbuf=FakePixbufModule)
    for name in ("_scale_pixbuf_high_quality", "_cover_pixbuf", "_soft_backdrop",
                 "_smart_layout", "_smart_frame"):
        exec(compile(ast.Module(body=[wanted[name]], type_ignores=[]),
                     "<wallpaper>", "exec"), frame_scope)

    def render_whole_art(source_width, source_height, screen=(1920, 1080)):
        frame_ops.clear()
        art = FakePixbuf(source_width, source_height)
        frame = frame_scope["_smart_frame"](art, *screen)
        assert (art.width, art.height) == (source_width, source_height), "the source must not be modified"
        recorded = list(frame_ops)
        composites = [op for op in recorded if op[0] == "composite"]
        assert composites, "the artwork was never composited"
        # The scrim and the artwork; nothing else may be drawn over the frame.
        assert len(composites) == 2, composites
        return frame, composites[1], recorded

    # A 16:9 painting fills a 16:9 screen exactly, at full resolution.
    frame, art, ops = render_whole_art(1600, 900)
    assert (frame.width, frame.height) == (1920, 1080)
    assert art[1] == (0, 0, 1920, 1080), art
    assert art[2] == (1920, 1080), art
    # The scrim is the documented 60% dark, not a black bar or a tinted fill.
    assert [op[1] for op in ops if op[0] == "fill"] == [0x080c1199], ops

    # A square painting keeps every edge: full height, centred, and the art
    # itself is 1080x1080 inside a 1920x1080 frame.
    frame, art, _ops = render_whole_art(1200, 1200)
    assert art[1] == (420, 0, 1080, 1080), art
    assert art[2] == (1080, 1080), art

    # A portrait painting keeps its full height and every edge too.
    frame, art, _ops = render_whole_art(900, 1600)
    assert art[1][1] == 0 and art[1][3] == 1080, art
    assert 650 <= art[1][0] <= 660, art
    assert abs(art[1][2] / art[1][3] - 900 / 1600) <= 0.01, art

    # An ultrawide painting fills the width and is completed top and bottom.
    frame, art, _ops = render_whole_art(3440, 1440)
    assert art[1][0] == 0 and art[1][2] == 1920, art
    assert 800 <= art[1][3] <= 810, art
    assert abs(art[1][2] / art[1][3] - 3440 / 1440) <= 0.01, art

    # 4K: a 4:3 photo is enlarged to 2160 tall, not left small or cropped.
    frame, art, _ops = render_whole_art(4000, 3000, (3840, 2160))
    assert (frame.width, frame.height) == (3840, 2160)
    assert art[1] == (480, 0, 2880, 2160), art

    # Deterministic: same file, same screen, byte-identical call sequence.
    first = render_whole_art(1600, 900)[2]
    second = render_whole_art(1600, 900)[2]
    assert first == second, "the renderer must not be random"
    assert {op[0] for op in first} <= {"scale", "subpixbuf", "fill", "composite"}
    # A v2.0 config needs its FillMode numbers translated, and that save must
    # carry convert_mode_version 1 forward so the applied PNG is rebuilt.
    scope["CONFIG_FILE"].write_text(json.dumps({
        "image": "/tmp/old-art.png", "fill_mode": 2, "fill_mode_version": 0,
        "convert_mode": "smart", "convert_mode_version": 1}), encoding="utf-8")
    loaded = scope["load_config"]()
    written = json.loads(scope["CONFIG_FILE"].read_text(encoding="utf-8"))
    assert loaded["convert_mode_version"] == 1, loaded
    assert written["convert_mode_version"] == 1, written
    # A normal save without that field means the current renderer.
    scope["save_config"]({"image": "/tmp/old-art.png", "fill_mode": 2, "convert_mode": "smart"})
    assert json.loads(scope["CONFIG_FILE"].read_text(encoding="utf-8"))["convert_mode_version"] == 6
    # The lock screen is rebuilt only while it still points at Raptor's file.
    scope["APPLIED_DIR"] = pathlib.Path(tmp) / "raptor-wallpaper"
    scope["APPLIED_DIR"].mkdir()
    (scope["APPLIED_DIR"] / "lockscreen.png").write_bytes(b"png")
    config_home = pathlib.Path(tmp) / "config"
    config_home.mkdir()
    lock_config = config_home / "kscreenlockerrc"
    old_config_home = os.environ.get("XDG_CONFIG_HOME")
    os.environ["XDG_CONFIG_HOME"] = str(config_home)
    try:
        lock_config.write_text(f"Image=file://{scope['APPLIED_DIR']}/lockscreen.png", encoding="utf-8")
        assert scope["_lockscreen_points_at_applied"]() is True
        lock_config.write_text("Image=file:///home/me/Pictures/other.png", encoding="utf-8")
        assert scope["_lockscreen_points_at_applied"]() is False
    finally:
        if old_config_home is None:
            os.environ.pop("XDG_CONFIG_HOME", None)
        else:
            os.environ["XDG_CONFIG_HOME"] = old_config_home
    # Every live Plasma image counts. A config with the old source and the
    # prepared file must not report success, and a mix of Raptor's own images
    # must still be repaired; an unrelated wallpaper must stop the migration
    # from overwriting what the user set elsewhere.
    applied_desktop = scope["APPLIED_DIR"] / "desktop.png"
    applied_desktop.write_bytes(b"png")
    plasma_config = config_home / "plasma-org.kde.plasma.desktop-appletsrc"
    source = pathlib.Path(tmp) / "portrait art.png"
    source.write_bytes(b"png")
    old_config_home = os.environ.get("XDG_CONFIG_HOME")
    os.environ["XDG_CONFIG_HOME"] = str(config_home)
    wallpaper_section = "[Containments][1][Wallpaper][org.kde.image][General]"

    def write_plasma(*lines, section=wallpaper_section):
        plasma_config.write_text("\n".join((section, *lines)) + "\n", encoding="utf-8")

    try:
        source_line = f"Image=file://{quote(str(source))}"
        applied_line = f"Image=file://{quote(str(applied_desktop))}"
        write_plasma(source_line)
        assert scope["_desktop_points_at_applied"]() is False
        assert scope["_desktop_points_at_raptor"](source) is True
        assert scope["_plasma_points_at"](applied_desktop, source, attempts=1) is False

        write_plasma(applied_line)
        assert scope["_desktop_points_at_applied"]() is True
        assert scope["_desktop_points_at_raptor"](source) is False
        assert scope["_plasma_points_at"](applied_desktop, source, attempts=1) is True

        write_plasma(source_line, applied_line)
        assert scope["_desktop_points_at_applied"]() is False
        assert scope["_desktop_points_at_raptor"](source) is True
        assert scope["_plasma_points_at"](applied_desktop, source, attempts=1) is False

        # An old Raptor prepared file still live on another desktop is not the
        # one this apply wrote, so it must not count as success either.
        old_applied = scope["APPLIED_DIR"] / "desktop-old.png"
        old_applied.write_bytes(b"png")
        write_plasma(applied_line, f"Image=file://{quote(str(old_applied))}")
        assert scope["_plasma_points_at"](applied_desktop, source, attempts=1) is False

        # An applet's Image= is not a desktop wallpaper and must not make the
        # app think the source is still live.
        write_plasma(
            source_line,
            section="[Containments][2][Applets][3][Configuration][General]",
        )
        assert scope["_plasma_live_images"]() == []
        assert scope["_desktop_points_at_raptor"](source) is False

        # A panel containment's wallpaper group is not a desktop either.
        plasma_config.write_text(
            "[Containments][1]\nplugin=org.kde.desktopcontainment\n\n"
            f"{wallpaper_section}\n{source_line}\n\n"
            "[Containments][2]\nplugin=org.kde.panel\n\n"
            f"{wallpaper_section.replace('[1]', '[2]')}\n{applied_line}\n",
            encoding="utf-8",
        )
        images = scope["_plasma_live_images"]()
        assert len(images) == 1, images
        assert scope["_paths_equal"](images[0], source), images

        # A stale legacy appletsrc must not outvote the current file.
        legacy_config = config_home / "plasma-org.kde.plasma-appletsrc"
        legacy_config.write_text(
            f"{wallpaper_section}\n{source_line}\n", encoding="utf-8"
        )
        write_plasma(applied_line)
        assert scope["_desktop_points_at_applied"]() is True
        assert scope["_plasma_points_at"](applied_desktop, source, attempts=1) is True
        assert scope["_desktop_points_at_raptor"](source) is False
        legacy_config.unlink()

        write_plasma("Image=file:///home/me/Pictures/other.png")
        assert scope["_desktop_points_at_applied"]() is False
        assert scope["_desktop_points_at_raptor"](source) is False
    finally:
        if old_config_home is None:
            os.environ.pop("XDG_CONFIG_HOME", None)
        else:
            os.environ["XDG_CONFIG_HOME"] = old_config_home
    # A lock-screen apply must not replace the desktop's saved source, and a
    # desktop apply must not replace the lock screen's.
    scope["CONFIG_FILE"].write_text(json.dumps({
        "image": "/tmp/desktop-A.png", "fill_mode": 2, "fill_mode_version": 2,
        "convert_mode": "smart", "convert_mode_version": 2,
        "lock_image": "/tmp/lock-B.png", "lock_fill_mode": 2, "lock_convert_mode": "smart"}),
        encoding="utf-8")
    assert scope["remember_applied"]("/tmp/lock-C.png", 0, "stretch", "lock")
    after_lock = json.loads(scope["CONFIG_FILE"].read_text(encoding="utf-8"))
    assert after_lock["image"] == "/tmp/desktop-A.png", after_lock
    assert after_lock["lock_image"] == "/tmp/lock-C.png", after_lock
    assert after_lock["lock_fill_mode"] == 0 and after_lock["lock_convert_mode"] == "stretch", after_lock
    assert scope["remember_applied"]("/tmp/desktop-D.png", 1, "smart")
    after_desktop = json.loads(scope["CONFIG_FILE"].read_text(encoding="utf-8"))
    assert after_desktop["image"] == "/tmp/desktop-D.png", after_desktop
    assert after_desktop["lock_image"] == "/tmp/lock-C.png", after_desktop
    # The migration rebuilds each target from its own source, never one
    # artwork for both. The apply functions are recorded, not run.
    desktop_a = pathlib.Path(tmp) / "desktop-A.png"
    lock_b = pathlib.Path(tmp) / "lock-B.png"
    desktop_a.write_bytes(b"a")
    lock_b.write_bytes(b"b")
    scope["CONFIG_FILE"].write_text(json.dumps({
        "image": str(desktop_a), "fill_mode": 1, "fill_mode_version": 2,
        "convert_mode": "smart", "convert_mode_version": 1,
        "lock_image": str(lock_b), "lock_fill_mode": 0, "lock_convert_mode": "stretch"}),
        encoding="utf-8")
    calls = []
    scope["apply_wallpaper"] = lambda image, fill, convert, screen: (calls.append(("desktop", image, fill, convert)), (True, ""))[1]
    scope["apply_lockscreen_wallpaper"] = lambda image, fill, convert, screen: (calls.append(("lock", image, fill, convert)), (True, ""))[1]
    scope["_desktop_points_at_applied"] = lambda: False
    scope["_lockscreen_points_at_applied"] = lambda: True
    scope["_desktop_points_at_raptor"] = lambda _image: True
    scope["_lockscreen_points_at_source"] = lambda _image: False
    paper = type("Paper", (), {})()
    paper._cfg = json.loads(scope["CONFIG_FILE"].read_text(encoding="utf-8"))
    paper._set_convert_mode = lambda mode: setattr(paper, "_convert_mode", mode)
    paper._fill_mode = 1
    paper._convert_mode = "smart"
    paper._lock_fill_mode = 0
    paper._lock_convert_mode = "stretch"
    paper._screen_size = (1920, 1080)
    scope["_migrate_saved_conversion"](paper)
    assert calls == [
        ("desktop", str(desktop_a), 1, "smart"),
        ("lock", str(lock_b), 0, "stretch"),
    ], calls
    migrated = json.loads(scope["CONFIG_FILE"].read_text(encoding="utf-8"))
    assert migrated["convert_mode_version"] == 6, migrated
    assert migrated["image"] == str(desktop_a) and migrated["lock_image"] == str(lock_b), migrated

    # One failing Xfce monitor must not be reported as a successful apply.
    xfconf = pathlib.Path(tmp) / "xfconf-query"
    xfconf.write_text("""#!/bin/sh
case \"$*\" in
  *" -l"*)
    printf '/backdrop/screen0/monitor0/workspace0/last-image\\n/backdrop/screen0/monitor1/workspace0/last-image\\n'
    exit 0
    ;;
  *monitor1*) exit 1 ;;
  *) exit 0 ;;
esac
""", encoding="utf-8")
    xfconf.chmod(0o755)
    assert scope["_xfce_last_image_properties"](str(xfconf)) == [
        "/backdrop/screen0/monitor0/workspace0/last-image",
        "/backdrop/screen0/monitor1/workspace0/last-image",
    ]
    assert scope["_set_xfce_backdrop"](str(xfconf), "/tmp/prepared.png", 5) is False
    xfconf.write_text("#!/bin/sh\nexit 1\n", encoding="utf-8")
    assert scope["_xfce_last_image_properties"](str(xfconf)) == []
    assert scope["_set_xfce_backdrop"](str(xfconf), "/tmp/prepared.png", 5) is False
    xfconf.write_text("""#!/bin/sh
case \"$*\" in
  *" -l"*)
    printf '/backdrop/screen0/monitor0/workspace0/last-image\\n/backdrop/screen0/monitor1/workspace0/last-image\\n'
    exit 0
    ;;
  *) exit 0 ;;
esac
""", encoding="utf-8")
    assert scope["_set_xfce_backdrop"](str(xfconf), "/tmp/prepared.png", 5) is True

    # Upgrading from the crop default: a target with no saved framing switches
    # to Whole artwork, while a crop the user actually positioned is kept.
    for keep_crop, expected in ((False, "smart"), (True, "crop")):
        crops = (
            {os.path.abspath(str(desktop_a)): {"zoom": 2.0, "cx": 0.5, "cy": 0.5}}
            if keep_crop else {}
        )
        scope["CONFIG_FILE"].write_text(json.dumps({
            "image": str(desktop_a), "fill_mode": 1, "fill_mode_version": 2,
            "convert_mode": "crop", "convert_mode_version": 4, "crops": crops,
        }), encoding="utf-8")
        calls.clear()
        paper = type("Paper", (), {})()
        paper._cfg = json.loads(scope["CONFIG_FILE"].read_text(encoding="utf-8"))
        paper._set_convert_mode = lambda mode, p=paper: setattr(p, "_convert_mode", mode)
        paper._fill_mode = 1
        paper._convert_mode = "crop"
        paper._lock_fill_mode = 1
        paper._lock_convert_mode = "smart"
        paper._screen_size = (1920, 1080)
        scope["_migrate_saved_conversion"](paper)
        desktop_calls = [call for call in calls if call[0] == "desktop"]
        assert desktop_calls == [("desktop", str(desktop_a), 1, expected)], calls
        upgraded = json.loads(scope["CONFIG_FILE"].read_text(encoding="utf-8"))
        assert upgraded["convert_mode"] == expected, upgraded
        assert upgraded["convert_mode_version"] == 6, upgraded
PY
grep -Fq 'os.fsync(stream.fileno())' "$wallpaper_tmp"
grep -Fq 'CONFIG_FILE.replace(backup)' "$wallpaper_tmp"
grep -Fq 'if not os.path.isfile(image_path)' "$wallpaper_tmp"
grep -Fq 'Search wallpapers' "$wallpaper_tmp"
grep -Fq 'load_picture_async(self.preview,' "$wallpaper_tmp"
grep -Fq 'selected_path = self._selected_path' "$wallpaper_tmp"
grep -Fq 'Choose a supported image file' "$wallpaper_tmp"
grep -Fq 'CONVERT_MODE_VERSION = 6' "$wallpaper_tmp"
grep -Fq 'def _plasma_points_at' "$wallpaper_tmp"
grep -Fq 'allDesktops.length;' "$wallpaper_tmp"
grep -Fq 'or _desktop_points_at_raptor(desktop_image)' "$wallpaper_tmp"
grep -Fq 'raptorWallpaperRunner' files/scripts/raptor-wallpaper-manager/install.sh
grep -Fq 'onTriggered: root.raptorOpenWallpaper()' files/scripts/raptor-wallpaper-manager/install.sh
# Desktop-background right-click: a KHotMenu for the desktop background that
# opens the picker and can set a chosen image, plus the Dolphin image
# servicemenu. Assert both are installed and the KHotMenu has both actions
# and no silent batch extraction.
grep -Fq '/usr/share/khotmenu/raptor-wallpaper.desktop' files/scripts/raptor-wallpaper-manager/install.sh
grep -Fq 'X-KDE-ServiceTypes=KonqPopupMenu/Plugin' files/scripts/raptor-wallpaper-manager/install.sh
grep -Fq 'Name=Open Raptor Wallpaper' files/scripts/raptor-wallpaper-manager/install.sh
grep -Fq 'Name=Set as Wallpaper' files/scripts/raptor-wallpaper-manager/install.sh
grep -Fq '/usr/share/kio/servicemenus/raptor-set-wallpaper.desktop' files/scripts/raptor-wallpaper-manager/install.sh
grep -Fq '/usr/share/khotmenu/raptor-wallpaper.desktop' files/scripts/raptor-wallpaper-manager/install.sh
grep -Fq 'xfdesktop-settings.raptor-real' files/scripts/raptor-wallpaper-manager/install.sh
grep -Fq -- '--socket-id' files/scripts/raptor-wallpaper-manager/install.sh
grep -Fq 'def _desktop_points_at_raptor' "$wallpaper_tmp"
grep -Fq 'def _plasma_points_at(image_path, source_path=None' "$wallpaper_tmp"
grep -Fq '_plasma_points_at(image_path, source_image)' "$wallpaper_tmp"
grep -Fq 'if not style_ok:' "$wallpaper_tmp"
grep -Fq 'plugin=org.kde.desktopcontainment' "$wallpaper_tmp"
grep -Fq 'DEFAULT_CONVERT_MODE = "smart"' "$wallpaper_tmp"
grep -Fq 'Whole artwork, scale to fit' "$wallpaper_tmp"
grep -Fq 'def _soft_backdrop' "$wallpaper_tmp"
grep -Fq 'def _smart_frame' "$wallpaper_tmp"
grep -Fq 'def _crop_key' "$wallpaper_tmp"
grep -Fq 'load_crop(source, target)' "$wallpaper_tmp"
grep -Fq 'load_crop(path, target)' "$wallpaper_tmp"
grep -Fq '"convert_mode": DEFAULT_CONVERT_MODE' "$wallpaper_tmp"
grep -Fq 'Wallpapers in use' "$wallpaper_tmp"
grep -Fq 'def _make_current_card' "$wallpaper_tmp"
grep -Fq 'def _refresh_current' "$wallpaper_tmp"
grep -Fq 'def _edit_current' "$wallpaper_tmp"
grep -Fq 'self._crop_target = target' "$wallpaper_tmp"
grep -Fq 'def _sync_fill_row' "$wallpaper_tmp"
grep -Fq 'def _set_convert_mode' "$wallpaper_tmp"
grep -Fq '("FillMode", str(lock_fill))' "$wallpaper_tmp"
grep -Fq 'def _smart_layout' "$wallpaper_tmp"
grep -Fq 'def _migrate_saved_conversion' "$wallpaper_tmp"
grep -Fq 'def _desktop_points_at_applied' "$wallpaper_tmp"
grep -Fq 'def _lockscreen_points_at_applied' "$wallpaper_tmp"
grep -Fq 'def _xfce_last_image_properties' "$wallpaper_tmp"
grep -Fq 'def _set_xfce_backdrop' "$wallpaper_tmp"
grep -Fq 'apply_embedded_orientation' "$wallpaper_tmp"
grep -Fq 'Use original' "$wallpaper_tmp"
grep -Fq 'def _on_restore_original' "$wallpaper_tmp"
grep -Fq 'def _crop_math_self_test' "$wallpaper_tmp"
grep -Fq 'def _scale_self_test' "$wallpaper_tmp"
grep -Fq -- '--self-test' "$wallpaper_tmp"
grep -Fq 'if lock:' "$wallpaper_tmp"
grep -Fq 'or _desktop_points_at_raptor(desktop_image)' "$wallpaper_tmp"
grep -Fq 'self._migrate_saved_conversion()' "$wallpaper_tmp"
grep -Fq 'convert_mode_version' "$wallpaper_tmp"
assert_not_contains files/scripts/raptor-wallpaper-manager/install.sh 'scale = min(1.0,'
grep -Fq 'stream.write("\n")' "$wallpaper_tmp"
rm -f "$wallpaper_tmp"

echo "All validations passed."

echo "=== Checking v3.0.0 release integration ==="
assert_contains .github/workflows/build-images.yml 'REF_NAME: ${{ github.ref_name }}'
assert_contains files/scripts/raptor-cortex/install.sh 'auto|on)'
assert_contains files/scripts/raptor-cortex/install.sh '/sys/class/nvme/nvme*/power/control'
assert_not_contains files/scripts/raptor-cortex/install.sh '_apply_nvme_power      min_power'
assert_not_contains files/scripts/raptor-cortex/install.sh '_apply_nvme_power      max_performance'
assert_contains files/scripts/raptor-gpu-profile/install.sh '_set_intel_gpu_power_mode'
assert_contains files/system_files/99-raptor-wireplumber-alsa.conf 'api.alsa.period-size            = 512'
assert_contains files/system_files/raptor-chat-choice.sh 'Equibop'
assert_contains files/system_files/raptor-chat-choice.sh 'GoofCord'
assert_contains files/system_files/raptor-chat-choice.sh 'flatpak remote-add --user --if-not-exists flathub'
assert_contains files/system_files/raptor-chat-choice.sh 'flatpak install --user -y --noninteractive flathub'
assert_contains files/system_files/raptor-chat-choice.sh 'flatpak info --user'
assert_contains files/system_files/raptor-app-catalog.sh "org.localsend.localsend_app"
assert_contains files/system_files/raptor-app-catalog.sh 'it.mijorus.gearlever'
assert_contains files/system_files/raptor-app-catalog.sh 'net.nokyan.Resources'
assert_contains recipes/recipe.yml "raptor-bt-name.service"
assert_contains files/scripts/raptor-hardware-fixes/install.sh 'bluetoothctl list'
assert_contains files/scripts/raptor-hardware-fixes/install.sh 'mapfile -t controllers'
assert_contains files/scripts/raptor-hardware-fixes/install.sh 'for mac in "${controllers[@]}"'
assert_contains files/scripts/raptor-hardware-fixes/install.sh 'alias="Raptor OS Bluetooth"'
assert_contains files/scripts/raptor-hardware-fixes/install.sh 'alias+=" (${mac})"'
assert_not_contains files/scripts/raptor-hardware-fixes/install.sh 'select hci0'
assert_contains files/scripts/raptor-hardware-fixes/install.sh "Description=Set a friendly Raptor OS Bluetooth adapter name"
# Resume hook must re-bind keyboards/mice after wake (2026-11-18): screen wakes
# fine but input dies and Caps Lock sticks flashing, same class as the touchpad
# rebind, extended to serio/i2c/hid/usb keyboards and mice.
assert_contains files/scripts/raptor-hardware-fixes/install.sh "rebind_keyboards_mice"
# Bluetooth resume (2026-12-01): the adapter alias must be re-applied on resume,
# not just at boot, or KDE shows the kernel name (hci0) after opening the lid.
assert_contains files/scripts/raptor-hardware-fixes/install.sh "set_name() { [[ -x /usr/lib/raptor/bt-name ]]"
assert_contains files/scripts/raptor-hardware-fixes/install.sh "set_name; log \"\$MODE: Bluetooth healthy\""
assert_contains files/system_files/raptor-browser-choice.sh 'Zen Browser'
assert_contains files/system_files/raptor-browser-choice.sh 'Floorp'
assert_contains files/system_files/raptor-browser-choice.sh 'Waterfox'
assert_not_contains files/system_files/raptor-browser-choice.sh 'Helium'

assert_contains files/scripts/raptor-cortex/install.sh 'gamemode-desktop-start'
assert_contains files/scripts/raptor-cortex/install.sh 'gamemode-desktop-end'
assert_contains files/scripts/raptor-hardware-fixes/install.sh 'Raptor Proton'
assert_contains files/scripts/raptor-hardware-fixes/install.sh 'standard Wine'

echo "=== Raptor Wine and Proton desktop integration ==="
assert_contains files/scripts/raptor-wine/install.sh 'RAPTOR_PROTON_REGISTER_AFTER'
assert_contains files/scripts/raptor-wine/install.sh 'STEAM_COMPAT_LIBRARY_PATHS'
assert_contains files/scripts/raptor-wine/install.sh 'comm -z -13'
assert_contains files/scripts/raptor-wine/install.sh 'raptor-proton-register-apps'
assert_contains files/scripts/raptor-wine/install.sh 'raptor-proton-launch-installed'
assert_contains files/scripts/raptor-wine/install.sh 'Name=Raptor Proton'
assert_contains files/scripts/raptor-wine/install.sh 'Name=Raptor Wine'
assert_contains files/scripts/raptor-wine/install.sh 'MimeType=application/x-ms-dos-executable;application/vnd.microsoft.portable-executable;application/x-msdownload;application/x-msi;'
assert_contains files/scripts/raptor-wine/install.sh 'UMU_RUNTIME_UPDATE=0'
assert_contains files/scripts/raptor-wine/install.sh 'Categories=X-RaptorOS;Game;'
assert_contains files/scripts/raptor-wine/install.sh 'Categories=X-RaptorOS;System;Utility;'
assert_not_contains files/scripts/raptor-wine/install.sh 'Name=Run with Raptor Proton'
assert_contains files/system_files/zram-generator.conf 'compression-algorithm = lz4'

# Parse the scripts generated by the Wine installer, not just the outer heredoc
# container. This catches syntax errors hidden inside embedded launchers.
wine_tmp="$(mktemp -d)"
awk "/^cat <<'PROTON' > \/usr\/bin\/raptor-wine-proton$/ { inside=1; next } /^PROTON$/ && inside { exit } inside { print }" files/scripts/raptor-wine/install.sh > "$wine_tmp/proton.sh"
awk "/^cat <<'REGISTER' > \/usr\/bin\/raptor-proton-register-apps$/ { inside=1; next } /^REGISTER$/ && inside { exit } inside { print }" files/scripts/raptor-wine/install.sh > "$wine_tmp/register.sh"
awk "/^cat <<'PREFIXLAUNCH' > \/usr\/bin\/raptor-proton-launch-installed$/ { inside=1; next } /^PREFIXLAUNCH$/ && inside { exit } inside { print }" files/scripts/raptor-wine/install.sh > "$wine_tmp/prefix-launch.sh"
awk "/^cat <<'LAUNCH' > \/usr\/lib\/raptor\/launch-windows-app$/ { inside=1; next } /^LAUNCH$/ && inside { exit } inside { print }" files/scripts/raptor-wine/install.sh > "$wine_tmp/launch.sh"
awk "/^cat <<'OPENPROTON' > \/usr\/bin\/raptor-proton-open$/ { inside=1; next } /^OPENPROTON$/ && inside { exit } inside { print }" files/scripts/raptor-wine/install.sh > "$wine_tmp/proton-open.sh"
awk "/^cat <<'PROTONMANAGER' > \/usr\/bin\/raptor-proton-manager$/ { inside=1; next } /^PROTONMANAGER$/ && inside { exit } inside { print }" files/scripts/raptor-wine/install.sh > "$wine_tmp/proton-manager.sh"
awk "/^cat <<'WINEMANAGER' > \/usr\/bin\/raptor-wine-manager$/ { inside=1; next } /^WINEMANAGER$/ && inside { exit } inside { print }" files/scripts/raptor-wine/install.sh > "$wine_tmp/wine-manager.sh"
for embedded in "$wine_tmp"/*.sh; do
  test -s "$embedded"
  bash -n "$embedded"
done
awk "/^cat <<'WINECOMMON' > \\/usr\\/lib\\/raptor\\/wine-common\\.sh$/ { inside=1; next } /^WINECOMMON$/ && inside { exit } inside { print }" files/scripts/raptor-wine/install.sh > "$wine_tmp/wine-common.sh"
test -s "$wine_tmp/wine-common.sh"
bash -n "$wine_tmp/wine-common.sh"
awk "/^cat <<'PROTONTOOLS' > \\/usr\\/bin\\/raptor-proton-tools$/ { inside=1; next } /^PROTONTOOLS$/ && inside { exit } inside { print }" files/scripts/raptor-wine/install.sh > "$wine_tmp/proton-tools.py"
test -s "$wine_tmp/proton-tools.py"
python3 -m py_compile "$wine_tmp/proton-tools.py"
python3 "$wine_tmp/proton-tools.py" --self-test
rm -rf "$wine_tmp"
test -f .github/scripts/test-proton-tools-gui-smoke.py
python3 .github/scripts/test-proton-tools-gui-smoke.py

assert_contains files/scripts/raptor-music/install.sh 'RAPTOR_MUSIC_PAYLOAD_MISSING'
assert_contains .github/workflows/build-images.yml 'git add -f -- files/staging'
assert_contains .github/workflows/build-images.yml 'Verify the apps inside the published image'
assert_contains .github/workflows/build-images.yml '/usr/bin/raptor-music'
echo "All custom Raptor app release contracts passed."


# Wi-Fi watchdog must bound NetworkManager calls and recover stalled activation safely.
assert_contains files/scripts/raptor-hardware-fixes/install.sh 'flock -n 9 || exit 0'
assert_contains files/scripts/raptor-hardware-fixes/install.sh 'timeout 25 nmcli -w 20 device connect'
assert_contains files/scripts/raptor-hardware-fixes/install.sh 'wifi-busy-count-$dev'
assert_contains files/scripts/raptor-hardware-fixes/install.sh 'activation remained stuck'
assert_contains files/scripts/raptor-hardware-fixes/install.sh 'automatic driver reload skipped for safety'
assert_not_contains files/scripts/raptor-hardware-fixes/install.sh 'known_in_range && level3 "$dev"'
assert_contains files/scripts/raptor-hardware-fixes/install.sh 'nmcli_status() { timeout 5 nmcli'
assert_contains files/scripts/raptor-hardware-fixes/install.sh 'count++ < 8'
assert_contains files/scripts/raptor-hardware-fixes/install.sh 'timeout 10 modprobe'
assert_not_contains files/scripts/raptor-hardware-fixes/install.sh 'nmcli radio wifi 2>/dev/null'
assert_not_contains files/scripts/raptor-hardware-fixes/install.sh 'nmcli device set "$d" autoconnect yes 2>/dev/null'

echo "=== Checking first-login welcome and hardware telemetry ==="
assert_contains files/scripts/raptor-hardware-fixes/install.sh 'Welcome to Raptor OS Home'
assert_contains files/scripts/raptor-hardware-fixes/install.sh 'bash -n /usr/bin/raptor-welcome.sh'
assert_contains files/system_files/raptor-firstboot.service 'welcome-done'
assert_contains files/system_files/raptor-firstboot.service 'ExecStart=/usr/bin/raptor-welcome.sh'
assert_contains files/scripts/raptor-cortex/install.sh 'title="Graphics Processor"'
assert_contains files/scripts/raptor-cortex/install.sh 'def get_gpu_memory():'
assert_contains files/scripts/raptor-cortex/install.sh 'Telemetry unavailable, check the graphics driver'
# The fan feature was removed; keep it out so the monitor stays honest.
assert_not_contains files/scripts/raptor-cortex/install.sh 'def get_fan_info'
assert_contains files/scripts/raptor-cortex/install.sh 'vendor == "0x1002"'
assert_contains files/scripts/raptor-cortex/install.sh 'vendor == "0x8086"'
assert_contains files/scripts/raptor-cortex/install.sh 'NVIDIA GPU {index}'
assert_not_contains files/scripts/raptor-cortex/install.sh '/etc/modules-load.d/raptor-hwmon.conf'
assert_contains recipes/recipe.yml 'acpi_enforce_resources=lax'
assert_contains recipes/recipe-xfce.yml 'acpi_enforce_resources=lax'
# Advanced memory is automatic: no manual switches, one shared policy for
# 1-tap and the scheduled cleanup.
assert_contains files/scripts/raptor-cortex/install.sh 'AUTO_MEMORY_ARGS = ("1", "0", "1", "1", "0", "0", "0", "0")'
assert_not_contains files/scripts/raptor-cortex/install.sh 'Advanced Options'
assert_not_contains files/scripts/raptor-cortex/install.sh 'self.opt_caches'
echo "=== Shell syntax: Raptor Cortex installer ==="
bash -n files/scripts/raptor-cortex/install.sh
echo "=== Python syntax: embedded Raptor Cortex application ==="
cortex_tmp="$(mktemp --suffix=.py)"
awk "/^cat << 'PYEOF' > \\/usr\\/bin\\/raptor-cortex$/ { inside=1; next } /^PYEOF$/ && inside { exit } inside { print }" files/scripts/raptor-cortex/install.sh > "$cortex_tmp"
test -s "$cortex_tmp"
python3 -c 'import ast, sys; ast.parse(open(sys.argv[1], encoding="utf-8").read())' "$cortex_tmp"
python3 - "$cortex_tmp" <<'PY'
import ast
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from types import SimpleNamespace

source = Path(sys.argv[1]).read_text(encoding="utf-8")
tree = ast.parse(source)
top_imports = {
    alias.name
    for node in tree.body if isinstance(node, ast.Import)
    for alias in node.names
}
assert "re" in top_imports, "Cortex must import re at module scope for GPU discovery"

wanted = {"get_gpu_usage", "get_gpu_summary", "_read_int_file"}
functions = [
    node for node in tree.body
    if isinstance(node, ast.FunctionDef) and node.name in wanted
]
assert {node.name for node in functions} == wanted, "GPU telemetry functions missing"

class FakeSubprocess:
    class TimeoutExpired(Exception):
        pass

    @staticmethod
    def run(*_args, **_kwargs):
        return SimpleNamespace(returncode=1, stdout="")

namespace = {"os": os, "re": re, "shutil": shutil, "json": json, "subprocess": FakeSubprocess}
exec(compile(ast.Module(body=functions, type_ignores=[]), "<cortex-telemetry>", "exec"), namespace)

# Exercise real AMD sysfs parsing, including the regex-dependent card matcher.
with tempfile.TemporaryDirectory() as tmp:
    dev = Path(tmp) / "class/drm/card0/device"
    dev.mkdir(parents=True)
    (dev / "vendor").write_text("0x1002")
    (dev / "gpu_busy_percent").write_text("37")
    (dev / "pp_dpm_sclk").write_text("0: 800Mhz\n1: 1600Mhz *")
    assert namespace["get_gpu_usage"](tmp) == (37, 1600)

# GPU summary must compose model and available metrics without crashing.
namespace["get_gpu_name"] = lambda: "Test GPU"
namespace["get_gpu_usage"] = lambda: (37, 1600)
namespace["get_gpu_memory"] = lambda: "512 / 4096 MB"
summary = namespace["get_gpu_summary"]()
assert "Test GPU" in summary and "Load 37%" in summary and "1600 MHz" in summary

print("Cortex GPU telemetry regression tests passed.")
PY
rm -f "$cortex_tmp"


echo "=== Checking Dolphin and archive backends ==="
assert_contains recipes/recipe.yml '      - ark'
assert_contains recipes/recipe.yml '      - 7zip'
assert_contains recipes/recipe.yml '      - unzip'
assert_contains files/system_files/raptor-mimeapps.list 'application/x-zip-compressed=org.kde.ark.desktop'
assert_contains files/system_files/raptor-mimeapps.list 'application/x-cbz=org.kde.ark.desktop'
assert_contains files/system_files/raptor-mimeapps.list 'application/x-zstd=org.kde.ark.desktop'
assert_contains files/system_files/raptor-mimeapps.list 'application/x-cpio=org.kde.ark.desktop'
assert_contains files/system_files/raptor-mimeapps.list 'application/vnd.ms-cab-compressed=org.kde.ark.desktop'

assert_contains files/scripts/raptor-dolphin-stability/install.sh 'command -v ark'
assert_contains files/scripts/raptor-dolphin-stability/install.sh 'command -v unzip'
assert_contains files/scripts/raptor-dolphin-stability/install.sh 'set -euo pipefail'
echo "=== Shell syntax: archive stability installer ==="
bash -n files/scripts/raptor-dolphin-stability/install.sh
assert_contains files/scripts/raptor-dolphin-stability/install.sh 'raptor-ark-extract.desktop'
assert_contains files/scripts/raptor-dolphin-stability/install.sh 'ark --autodestination --autosubfolder %F'
assert_contains files/scripts/raptor-dolphin-stability/install.sh 'ark --dialog %F'
assert_contains files/scripts/raptor-dolphin-stability/install.sh 'ark --add %F'
assert_contains files/scripts/raptor-dolphin-stability/install.sh 'chmod 0755 "$SERVICE_MENU_DIR/raptor-ark-create.desktop"'

# ARK extraction safety: Raptor does not reimplement extraction; it drives
# Ark's own CLI (interactive, so progress/completion and overwrite prompts are
# shown by Ark), and Ark/libarchive handles path traversal, unicode filenames,
# and overwrite prompts. Assert we never bypass Ark with an unsafe raw
# extractor and that the Dolphin freeze/crash workaround is intact.
assert_contains files/scripts/raptor-dolphin-stability/install.sh 'ark --autodestination --autosubfolder %F'
assert_contains files/scripts/raptor-dolphin-stability/install.sh 'ark --dialog %F'
assert_contains files/scripts/raptor-dolphin-stability/install.sh 'ark --add %F'
assert_contains files/scripts/raptor-dolphin-stability/install.sh 'kfilemetadata'
assert_contains files/scripts/raptor-dolphin-stability/install.sh 'extractfileitemaction'
assert_not_contains files/scripts/raptor-dolphin-stability/install.sh 'ark --batch'
# No Raptor script should pipe an archive into a raw extractor that bypasses
# Ark's safety checks (the supported path is Ark itself).
if grep -rlE 'unzip .*-o |tar -xf .*/\.|bsdtar -xf' files/scripts/raptor-dolphin-stability/ 2>/dev/null | grep -q .; then
  echo "FAIL: raptor-dolphin-stability bypasses Ark with a raw extractor"
  exit 1
fi


echo "=== Checking Cortex multi-page control center ==="
assert_contains files/scripts/raptor-cortex/install.sh 'Adw.ViewStack()'
assert_contains files/scripts/raptor-cortex/install.sh 'add_page("overview", "Overview")'
assert_contains files/scripts/raptor-cortex/install.sh 'add_page("graphics", "Graphics")'
assert_contains files/scripts/raptor-cortex/install.sh 'title="GPU telemetry"'
assert_contains files/scripts/raptor-cortex/install.sh 'graphics_content.append(gpu_telemetry_group)'
assert_contains files/scripts/raptor-cortex/install.sh 'gpu_telemetry_group.add(self.gpu_info_row)'

assert_contains files/scripts/raptor-cortex/install.sh 'add_page("games", "Games")'
assert_contains files/scripts/raptor-cortex/install.sh 'add_page("optimize", "Optimize")'
assert_contains files/scripts/raptor-cortex/install.sh 'add_page("settings", "Settings")'
assert_contains files/scripts/raptor-cortex/install.sh 'GLib.timeout_add_seconds(15, self._refresh_stats)'

echo "=== Checking memory compression defaults ==="
assert_contains files/system_files/zram-generator.conf 'zram-size = min(ram, 8192)'
assert_contains files/system_files/zram-generator.conf 'compression-algorithm = lz4'
assert_not_contains files/system_files/zram-generator.conf 'compression-algorithm = zstd'


echo "=== Raptor Update Manager cached update detection and reboot validation ==="
bash -n files/scripts/raptor-update/install.sh
# The authoritative check must use rpm-ostree's real transaction with
# --download-only: it can never stage a deployment, but it catches the OCI
# case where `upgrade --check` says nothing is available. It runs only when
# the cheap registry comparison cannot confirm the image state.
assert_contains files/scripts/raptor-update/install.sh 'cat << '\''EOF'\'' > /usr/lib/raptor/check-helper'
assert_contains files/scripts/raptor-update/install.sh '--upgrade-unchanged-exit-77'
assert_contains files/scripts/raptor-update/install.sh 'def _privileged_update_check'
assert_contains files/scripts/raptor-update/install.sh 'def _needs_authoritative_check'
assert_contains files/scripts/raptor-update/install.sh 'def _booted_version'
assert_contains files/scripts/raptor-update/install.sh 'Installed: '
assert_contains files/scripts/raptor-update/install.sh 'def _looks_like_connectivity_failure'
assert_contains files/scripts/raptor-update/install.sh 'CHECK_TIMEOUT'
assert_contains files/scripts/raptor-update/install.sh 'NOPASSWD: /usr/lib/raptor/check-helper'
assert_contains files/scripts/raptor-update/install.sh 'def _read_ostree_status'
assert_contains files/scripts/raptor-update/install.sh 'The rpm-ostreed automatic check timer refreshes remote metadata'
assert_contains files/scripts/raptor-update/install.sh 'ThreadPoolExecutor(max_workers=2)'
assert_contains files/scripts/raptor-update/install.sh "Update installed, press Reboot when you're ready."
assert_contains files/scripts/raptor-update/install.sh 'self._show_reboot_button()'
assert_not_contains files/scripts/raptor-update/install.sh 'self._countdown('
# A quiet check-only answer on a container image is confirmed against the
# published tag: rpm-ostree --check can say "no update" while an ordinary
# upgrade finds the newer image (the terminal updated, the app did not).
assert_contains files/scripts/raptor-update/install.sh 'def _registry_has_newer_image'
assert_contains files/scripts/raptor-update/install.sh 'def _registry_tag_digests'
assert_contains files/scripts/raptor-update/install.sh 'def _quiet_update_verdict'
assert_contains files/scripts/raptor-update/install.sh 'Docker-Content-Digest'
assert_contains files/scripts/raptor-update/install.sh 'return _quiet_update_verdict(status, emit)'
assert_contains files/scripts/raptor-update/install.sh 'live_has, live_msg = _live_ostree_check(status, emit)'

# The embedded app must still parse and preserve its persistent history.
update_tmp="$(mktemp --suffix=.py)"
awk "/^cat << 'PYEOF' > \/usr\/bin\/raptor-update$/ { inside=1; next } /^PYEOF$/ && inside { exit } inside { print }" files/scripts/raptor-update/install.sh > "$update_tmp"
test -s "$update_tmp"
python3 -c 'import ast, sys; ast.parse(open(sys.argv[1], encoding="utf-8").read())' "$update_tmp"
python3 - "$update_tmp" <<'PY'
import ast
import os
import stat
import sys
import tempfile
import time

tree = ast.parse(open(sys.argv[1], encoding="utf-8").read())
function = next(
    node for node in tree.body
    if isinstance(node, ast.FunctionDef) and node.name == "append_update_history"
)
with tempfile.TemporaryDirectory() as directory:
    history_dir = os.path.join(directory, "state", "raptor-update")
    namespace = {
        "os": os,
        "time": time,
        "UPDATE_HISTORY_DIR": history_dir,
        "UPDATE_HISTORY_FILE": os.path.join(history_dir, "history.log"),
        "UPDATE_HISTORY_MAX_BYTES": 4096,
        "UPDATE_HISTORY_MAX_ENTRY_CHARS": 2048,
    }
    exec(compile(ast.Module(body=[function], type_ignores=[]),
                 "<update-history-test>", "exec"), namespace)
    append = namespace["append_update_history"]
    assert append("Flatpak update completed", "app.one updated") is None
    assert append("System update staged", "package-a upgraded") is None
    with open(namespace["UPDATE_HISTORY_FILE"], encoding="utf-8") as history:
        content = history.read()
    assert "Flatpak update completed" in content
    assert "System update staged" in content
    assert "app.one updated" in content
    assert stat.S_IMODE(os.stat(namespace["UPDATE_HISTORY_FILE"]).st_mode) == 0o600
    append("Unicode history cap", "é" * 3000)
    assert os.path.getsize(namespace["UPDATE_HISTORY_FILE"]) <= namespace["UPDATE_HISTORY_MAX_BYTES"]
    assert not os.path.exists(namespace["UPDATE_HISTORY_FILE"] + ".tmp")
print("Persistent update-history write, append, and permissions tests passed.")
PY
python3 - "$update_tmp" <<'PY'
import ast
import sys

tree = ast.parse(open(sys.argv[1], encoding="utf-8").read())
function = next(
    node for node in tree.body
    if isinstance(node, ast.FunctionDef) and node.name == "_local_update_signal"
)
namespace = {}
exec(compile(ast.Module(body=[function], type_ignores=[]), "<update-manager-check>", "exec"), namespace)
check = namespace["_local_update_signal"]
assert check({"cached-update": {"ref-has-new-commit": True}, "deployments": [{"booted": True}]})[0]
assert not check({"cached-update": None, "deployments": [{"booted": True}]})[0]
assert check({"cached-update": None, "deployments": [{"booted": False}, {"booted": True}]})[0]
# A staged deployment is a reboot, not another install. It must win over the
# cached-update flag, which can still say "new commit" after staging.
staged_has, staged_message = check({
    "cached-update": {"ref-has-new-commit": True},
    "deployments": [{"booted": False, "staged": True}, {"booted": True}],
})
assert staged_has and "reboot" in staged_message.lower(), (staged_has, staged_message)
# A pinned rollback above the booted deployment is not a pending update.
assert not check({
    "cached-update": None,
    "deployments": [{"booted": False, "pinned": True}, {"booted": True}],
})[0]
PY
# A 404'd third-party repo must surface as its own signal (so the GUI can
# repair it), not as a generic "could not check" error.
python3 - "$update_tmp" <<'PY'
import ast
import re
import sys
import time
from types import SimpleNamespace

tree = ast.parse(open(sys.argv[1], encoding="utf-8").read())
function = next(
    node for node in tree.body
    if isinstance(node, ast.FunctionDef) and node.name == "_live_ostree_check"
)

class FakeSubprocess:
    fail_output = ""

    class TimeoutExpired(Exception):
        pass

    @staticmethod
    def run(*_args, **_kwargs):
        return SimpleNamespace(returncode=1, stdout="", stderr=FakeSubprocess.fail_output)

namespace = {
    "re": re, "time": time, "subprocess": FakeSubprocess, "LIVE_CHECK_SECS": 5,
}
exec(compile(ast.Module(body=[function], type_ignores=[]), "<update-manager-repo>", "exec"), namespace)
check = namespace["_live_ostree_check"]

FakeSubprocess.fail_output = (
    "error: Loading sack: Updating rpm-md repo 'cloudflare-warp': cannot update "
    "repo 'cloudflare-warp': repodata/repomd.xml - Status code: 404 for "
    "https://pkg.cloudflareclient.com/rpm/repodata/repomd.xml"
)
assert check() == ("__repo_error__", "cloudflare-warp"), check()

FakeSubprocess.fail_output = "error: Loading sack: Updating rpm-md repo 'updates': timeout"
assert check()[0] == "__repo_error__", check()

FakeSubprocess.fail_output = "error: some unrelated failure"
assert check()[0] is None, check()
PY
# Registry digest cross-check: its whole job is to catch the container-image
# case where rpm-ostree reports "no update" and an upgrade finds one. The
# registry itself is faked, so this runs offline and deterministically.
python3 - "$update_tmp" <<'PY'
import ast
import re
import sys
import time
from types import SimpleNamespace

wanted = ("_container_image_ref", "_booted_image_digests",
          "_registry_has_newer_image", "_looks_like_connectivity_failure",
          "_quiet_update_verdict", "_live_ostree_check")
tree = ast.parse(open(sys.argv[1], encoding="utf-8").read())
nodes = [node for node in tree.body
         if isinstance(node, ast.FunctionDef) and node.name in wanted]
assert len(nodes) == len(wanted), sorted(node.name for node in nodes)

namespace = {"re": re, "time": time, "LIVE_CHECK_SECS": 5}
exec(compile(ast.Module(body=nodes, type_ignores=[]),
             "<update-manager-registry>", "exec"), namespace)

ref = namespace["_container_image_ref"]
assert ref("ostree-image-signed:docker://ghcr.io/cerberus9-dev/raptor-os:latest") == (
    "ghcr.io", "cerberus9-dev/raptor-os", "latest"), ref(
        "ostree-image-signed:docker://ghcr.io/cerberus9-dev/raptor-os:latest")
assert ref("ostree-unverified-registry:ghcr.io/owner/image") == (
    "ghcr.io", "owner/image", "latest")
assert ref("ostree-image-signed:docker://ghcr.io/owner/image") == (
    "ghcr.io", "owner/image", "latest")
assert ref("fedora:fedora/42/x86_64/kinoite") is None
assert ref("ostree-image-signed:docker://ghcr.io/owner/image@sha256:" + "0" * 64) is None
assert ref("") is None

digests = namespace["_booted_image_digests"]
assert digests({"container-image-reference-digest": "sha256:" + "a" * 64}) == {
    "sha256:" + "a" * 64}
# rpm-ostree has shipped values with surrounding whitespace; they must still
# compare equal to the registry's digest instead of silently skipping the check.
assert digests({"container-image-reference-digest": "  sha256:" + "a" * 64 + "\n"}) == {
    "sha256:" + "a" * 64}
# A digest-pinned origin is a valid local source of truth too.
assert digests({"container-image-reference": "ostree-image-signed:docker://ghcr.io/o/i@sha256:" + "d" * 64}) == {
    "sha256:" + "d" * 64}
assert digests({"base-commit-meta": {"ostree.manifest-digest": "sha256:" + "b" * 64}}) == {
    "sha256:" + "b" * 64}
assert digests({"base-commit-meta": {"ostree.manifest.digest": "sha256:" + "e" * 64}}) == {
    "sha256:" + "e" * 64}
assert digests({}) == set()

status = {"deployments": [{
    "booted": True,
    "origin": "ostree-image-signed:docker://ghcr.io/cerberus9-dev/raptor-os:latest",
    "container-image-reference-digest": "sha256:" + "a" * 64,
}]}
newer = namespace["_registry_has_newer_image"]
namespace["_registry_tag_digests"] = lambda *args: ({"sha256:" + "c" * 64}, "")
assert newer(status) == (True, ""), newer(status)
namespace["_registry_tag_digests"] = lambda *args: ({"sha256:" + "a" * 64}, "")
assert newer(status) == (False, ""), newer(status)
namespace["_registry_tag_digests"] = lambda *args: (set(), "the registry answered HTTP 401")
assert newer(status) == (None, "the registry answered HTTP 401"), newer(status)
assert newer(None)[0] is None
assert newer({"deployments": [
    {"booted": True, "origin": "fedora:fedora/42/x86_64/kinoite"}]})[0] is None
assert newer({"deployments": [
    {"booted": True, "origin": "ostree-image-signed:docker://ghcr.io/o/i:latest"}]})[0] is None

verdict = namespace["_quiet_update_verdict"]
namespace["_registry_tag_digests"] = lambda *args: ({"sha256:" + "c" * 64}, "")
assert verdict(status) == (True, (
    "A system update is available, the published image is newer than this one.")), verdict(status)
namespace["_registry_tag_digests"] = lambda *args: ({"sha256:" + "a" * 64}, "")
assert verdict(status, None)[0] is False, verdict(status, None)
namespace["_registry_tag_digests"] = lambda *args: (set(), "offline")
assert verdict(status)[0] is False, verdict(status)
assert verdict(status)[1].startswith("Could not verify"), verdict(status)

connectivity = namespace["_looks_like_connectivity_failure"]
assert connectivity("Could not resolve host: ghcr.io")
assert connectivity("The live update check timed out.")
assert not connectivity("rpm-ostree transaction in progress")


class FakeSubprocess:
    class TimeoutExpired(Exception):
        pass

    @staticmethod
    def run(*_args, **_kwargs):
        return SimpleNamespace(returncode=0, stdout="No upgrade available.", stderr="")


namespace["subprocess"] = FakeSubprocess
namespace["_registry_tag_digests"] = lambda *args: ({"sha256:" + "c" * 64}, "")
assert namespace["_live_ostree_check"](status)[0] is True
namespace["_registry_tag_digests"] = lambda *args: ({"sha256:" + "a" * 64}, "")
assert namespace["_live_ostree_check"](status)[0] is False
print("Registry digest cross-check tests passed.")
PY
# A quiet/inconclusive registry answer must fall through to the authoritative
# transaction. A clearly offline check must not start a long download attempt.
python3 - "$update_tmp" <<'PY'
import ast
import sys

tree = ast.parse(open(sys.argv[1], encoding="utf-8").read())
wanted = {"_container_image_ref", "_needs_authoritative_check",
          "check_for_updates"}
nodes = [
    node for node in tree.body
    if isinstance(node, ast.FunctionDef) and node.name in wanted
]
namespace = {}
exec(compile(ast.Module(body=nodes, type_ignores=[]),
             "<update-manager-fallback>", "exec"), namespace)
check = namespace["check_for_updates"]
namespace["_looks_like_connectivity_failure"] = lambda message: (
    "timed out" in (message or "").lower()
)

calls = []
namespace["_read_ostree_status"] = lambda: ({"deployments": [{"booted": True}]}, "")
namespace["_local_update_signal"] = lambda _status: (False, "")
namespace["_repair_broken_repositories"] = lambda _emit=None: False
namespace["_ensure_rpm_ostree_daemon"] = lambda *_args, **_kwargs: None

def fallback(_emit=None):
    calls.append(True)
    return True, "A system update is available, authoritative fallback."

namespace["_live_ostree_check"] = lambda _status=None, _emit=None: (
    False, "Could not verify whether a system update is available: registry offline.")
namespace["_privileged_update_check"] = fallback
assert check() == (True, "A system update is available, authoritative fallback.")
assert calls == [True], calls

calls.clear()
namespace["_live_ostree_check"] = lambda _status=None, _emit=None: (
    None, "The live update check timed out.")
has_update, message = check()
assert has_update is False, (has_update, message)
assert "timed out" in message.lower(), message
assert calls == [], calls

calls.clear()
namespace["_live_ostree_check"] = lambda _status=None, _emit=None: (
    None, "Live update check failed: rpm-ostree transaction in progress")
namespace["_privileged_update_check"] = lambda _emit=None: (
    False, "No system update is available, checked just now.")
assert check() == (False, "No system update is available, checked just now.")

# The reported screenshot: an OCI image answers "No system update" while a
# real rpm-ostree transaction still has layers to fetch. A plain quiet answer
# on a container image must reach the authoritative transaction, not return
# "up to date" just because the base digest matched.
calls.clear()
oci_status = {"deployments": [{
    "booted": True,
    "origin": "ostree-image-signed:docker://ghcr.io/cerberus9-dev/raptor-os:latest",
}]}
namespace["_read_ostree_status"] = lambda: (oci_status, "")
namespace["_live_ostree_check"] = lambda _status=None, _emit=None: (
    False, "No system update is available, checked just now.")
namespace["_privileged_update_check"] = fallback
assert namespace["_needs_authoritative_check"](oci_status)
assert check() == (True, "A system update is available, authoritative fallback.")
assert calls == [True], calls

# A classic, untouched OSTree ref can still trust the cheap check; do not
# download a transaction on every check for those systems.
calls.clear()
classic_status = {"deployments": [{
    "booted": True,
    "origin": "fedora:fedora/45/x86_64/silverblue",
}]}
namespace["_read_ostree_status"] = lambda: (classic_status, "")
assert not namespace["_needs_authoritative_check"](classic_status)
assert check() == (False, "No system update is available, checked just now.")
assert calls == [], calls

# Layered RPMs are also a case where check-only is not authoritative.
layered_status = {"deployments": [{
    "booted": True,
    "origin": "fedora:fedora/45/x86_64/silverblue",
    "requested-packages": ["nano"],
}]}
assert namespace["_needs_authoritative_check"](layered_status)

# Unknown local state must not turn a quiet live answer into "up to date".
calls.clear()
namespace["_read_ostree_status"] = lambda: (None, "the daemon is busy")
namespace["_live_ostree_check"] = lambda _status=None, _emit=None: (
    False, "No system update is available, checked just now.")
namespace["_privileged_update_check"] = fallback
assert check() == (True, "A system update is available, authoritative fallback.")
assert calls == [True], calls
print("Update-check fallback, OCI, unknown-state and offline tests passed.")
PY
# The system row must show the booted version from local status, not a guess.
python3 - "$update_tmp" <<'PY'
import ast
import sys

tree = ast.parse(open(sys.argv[1], encoding="utf-8").read())
function = next(
    node for node in tree.body
    if isinstance(node, ast.FunctionDef) and node.name == "_booted_version"
)
namespace = {}
exec(compile(ast.Module(body=[function], type_ignores=[]),
             "<update-version>", "exec"), namespace)
version = namespace["_booted_version"]
assert version({"deployments": [{"booted": True, "version": "42.20251201.0"}]}) == "42.20251201.0"
assert version({"deployments": [{"booted": True, "base-version": "42.20251101.0"}]}) == "42.20251101.0"
assert version({"deployments": [{"booted": True, "checksum": "abcdef0123456789ffff"}]}) == "abcdef0123456789"
assert version({"deployments": [{"booted": False, "version": "99"}]}) == ""
assert version(None) == ""
print("Installed deployment version test passed.")
PY
grep -Fq 'ROLLBACK_HELPER       = "/usr/lib/raptor/rollback-helper"' "$update_tmp"
grep -Fq 'def on_rollback_clicked(self, _btn):' "$update_tmp"
grep -Fq 'def _run_rollback(self):' "$update_tmp"
# A staged rollback must leave the user with the working reboot action:
# the manual Reboot Now button, not a relabel of the Update button.
grep -A25 'def _on_rollback_done(self, rc, error):' "$update_tmp" \
    | grep -Fq 'self._show_reboot_button()'
grep -A30 'def _show_reboot_button(self):' "$update_tmp" \
    | grep -Fq 'self.reboot_btn.set_visible(True)'
grep -A30 'def _show_reboot_button(self):' "$update_tmp" \
    | grep -Fq 'self.update_btn.set_sensitive(False)'
# A check already in flight must not overwrite the rollback's Reboot Now.
grep -A15 'def _on_rollback_confirmed(self, _dialog, response):' "$update_tmp" \
    | grep -Fq 'self._rollback_running = True'
grep -A15 'def _on_rollback_confirmed(self, _dialog, response):' "$update_tmp" \
    | grep -Fq 'self._check_generation += 1'
grep -A12 'def _on_check_done(self, ostree_has, ostree_msg, fp_has, fp_msg,' "$update_tmp" \
    | grep -Fq 'generation != self._check_generation'
grep -Fq 'GLib.idle_add(self._set_rollback_available, available)' "$update_tmp"
grep -Fq 'Rollback is ready; restart when you are ready.' "$update_tmp"
rm -f "$update_tmp"

# Name-resolution smoke test (2026-12-01): ast.parse cannot see a NameError.
# The Update Manager shipped with an undefined CHECK_HELPER that crashed it
# on every launch. This flags any name that is read but never defined in the
# embedded app Pythons (Update Manager, Tasks, Wallpaper).
namecheck_tmp="$(mktemp --suffix=.py)"
cat > "$namecheck_tmp" <<'NAMECHECK'
import builtins
import symtable
import sys

BUILTINS = set(dir(builtins))


def module_defined(table):
    defined = set()
    for sym in table.get_symbols():
        if (
            sym.is_assigned()
            or sym.is_imported()
            or sym.is_parameter()
            or sym.is_namespace()
        ):
            defined.add(sym.get_name())
    return defined


def check_table(table, defined, path, problems):
    for sym in table.get_symbols():
        ident = sym.get_name()
        if sym.is_namespace():
            continue
        if sym.is_free():
            continue
        if (
            sym.is_referenced()
            and not sym.is_assigned()
            and not sym.is_parameter()
            and not sym.is_imported()
        ):
            if ident not in defined and ident not in BUILTINS and not ident.startswith("__"):
                problems.append(
                    f"{path}:{table.get_lineno()}: undefined name '{ident}'"
                )
    for child in table.get_children():
        check_table(child, defined, path, problems)


def main(files):
    problems = []
    for fname in files:
        src = open(fname, encoding="utf-8").read()
        table = symtable.symtable(src, fname, "exec")
        check_table(table, module_defined(table), fname, problems)
    if problems:
        print("\n".join(sorted(set(problems))), file=sys.stderr)
        return 1
    print("No undefined names.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
NAMECHECK
update_nc_tmp="$(mktemp --suffix=.py)"
tasks_nc_tmp="$(mktemp --suffix=.py)"
wallpaper_nc_tmp="$(mktemp --suffix=.py)"
awk "/^cat << 'PYEOF' > \/usr\/bin\/raptor-update$/ { inside=1; next } /^PYEOF$/ && inside { exit } inside { print }" files/scripts/raptor-update/install.sh > "$update_nc_tmp"
awk "/^cat << 'PYEOF' > \/usr\/bin\/raptor-tasks$/ { inside=1; next } /^PYEOF$/ && inside { exit } inside { print }" files/scripts/raptor-tasks/install.sh > "$tasks_nc_tmp"
awk "/^cat << 'PYEOF' > \/usr\/bin\/raptor-wallpaper$/ { inside=1; next } /^PYEOF$/ && inside { exit } inside { print }" files/scripts/raptor-wallpaper-manager/install.sh > "$wallpaper_nc_tmp"
test -s "$update_nc_tmp"
test -s "$tasks_nc_tmp"
test -s "$wallpaper_nc_tmp"
python3 "$namecheck_tmp" "$update_nc_tmp" "$tasks_nc_tmp" "$wallpaper_nc_tmp"
rm -f "$namecheck_tmp" "$update_nc_tmp" "$tasks_nc_tmp" "$wallpaper_nc_tmp"
echo "Embedded app Python name-resolution checks passed."
assert_contains files/scripts/raptor-update/install.sh 'cat << '\''EOF'\'' > /usr/lib/raptor/rollback-helper'
assert_contains files/scripts/raptor-update/install.sh 'rpm-ostree rollback'
assert_contains files/scripts/raptor-update/install.sh 'io.github.cerberus9dev.raptorupdate.rollback'
assert_contains files/scripts/raptor-update/install.sh '/usr/lib/raptor/rollback-helper'
assert_contains files/scripts/raptor-update/install.sh 'cat << '\''EOF'\'' > /usr/lib/raptor/desktop-switch-helper'
assert_contains files/scripts/raptor-update/install.sh 'DESKTOP_SWITCH_HELPER'
assert_contains files/scripts/raptor-update/install.sh 'io.github.cerberus9dev.raptorupdate.desktop-switch'
assert_contains files/scripts/raptor-update/install.sh '/usr/lib/raptor/desktop-switch-helper'
assert_contains files/scripts/raptor-update/install.sh 'raptor-desktop-switch backup'
assert_contains files/scripts/raptor-update/install.sh 'raptor-desktop-switch restore'
assert_contains files/scripts/raptor-update/install.sh 'Switch Desktop Edition'
assert_contains files/scripts/raptor-update/install.sh 'on_desktop_switch_clicked'
assert_contains files/scripts/raptor-update/install.sh '_check_desktop_switch_available'
assert_contains files/scripts/raptor-wallpaper-manager/install.sh 'def apply_lockscreen_wallpaper(image_path, fill_mode=2, convert_mode="crop",'
assert_contains files/scripts/raptor-wallpaper-manager/install.sh 'kwriteconfig6'
assert_contains files/scripts/raptor-wallpaper-manager/install.sh 'WallpaperPlugin'
assert_contains files/scripts/raptor-wallpaper-manager/install.sh 'PreviewImage'
assert_contains files/scripts/raptor-wallpaper-manager/install.sh 'Apply to Lock Screen'
assert_contains files/scripts/raptor-wallpaper-manager/install.sh 'import shutil'
# Wallpaper crash + fit-mode fixes (2026-12-01): FlowBox has no set_placeholder
# (that one call killed the window on launch), and the fill-mode numbers are
# Qt's QQuickImage::FillMode values with a v2 migration for old configs.
assert_not_contains files/scripts/raptor-wallpaper-manager/install.sh 'flow_box.set_placeholder'
assert_contains files/scripts/raptor-wallpaper-manager/install.sh 'FILL_MODE_VERSION = 2'
assert_contains files/scripts/raptor-wallpaper-manager/install.sh '_LEGACY_FILL_MODES = {0: 2, 1: 0, 2: 1, 3: 6, 4: 3}'
assert_contains files/scripts/raptor-wallpaper-manager/install.sh 'Gdk.Display.get_default()'
assert_contains files/scripts/raptor-wallpaper-manager/install.sh 'ADW_DISABLE_PORTAL=1'
assert_contains files/scripts/raptor-wallpaper-manager/install.sh 'org.raptor.wallpaper'
echo "Raptor recovery and lock-screen contracts passed."

echo "=== Checking GPU vendor-safe defaults ==="
assert_contains files/scripts/raptor-gpu-profile/install.sh 'NVAPI_VAR="PROTON_ENABLE_NVAPI=1"'
assert_not_contains files/scripts/raptor-gpu-profile/install.sh 'AMD_VULKAN_ICD=RADV'
assert_not_contains files/scripts/raptor-gpu-profile/install.sh 'MESA_LOADER_DRIVER_OVERRIDE=iris'
assert_not_contains files/scripts/raptor-gpu-profile/install.sh 'VKD3D_CONFIG='
assert_not_contains files/scripts/raptor-gpu-profile/install.sh 'VKD3D_FEATURE_LEVEL='
assert_not_contains files/scripts/raptor-gpu-profile/install.sh 'RADV_PERFTEST=gpl'
assert_not_contains files/scripts/raptor-gpu-profile/install.sh '__GL_SHADER_DISK_CACHE_SKIP_CLEANUP=1'
assert_not_contains files/scripts/raptor-gpu-profile/install.sh '__GL_THREADED_OPTIMIZATIONS='
echo "GPU vendor-safe defaults passed."

echo "=== Checking the image tag and generated app payload staging ==="
assert_contains .github/workflows/build-images.yml 'IMAGE_VERSION_SUFFIX="${IMAGE_VERSION##*-}"'
assert_contains .github/workflows/build-images.yml 'IMAGE_TAG="pr-$PR_NUMBER-$IMAGE_VERSION_SUFFIX"'
assert_contains .github/workflows/build-images.yml 'IMAGE_TAG="${GITHUB_SHA:0:7}-$IMAGE_VERSION_SUFFIX"'
assert_contains .github/workflows/build-images.yml 'BlueBuild publishes the short commit-SHA tag for push,'
assert_not_contains .github/workflows/build-images.yml 'IMAGE_TAG="${REF_TAG}-$IMAGE_VERSION_SUFFIX"'
assert_contains files/scripts/raptor-music/install.sh 'if [[ ! -x "$SRC_BIN" && -x "/tmp/files/staging/raptor-music" ]]; then'
assert_contains files/scripts/raptor-music/install.sh 'STAGE_DIR="/tmp/files/staging"'
echo "Image tagging and payload staging contracts passed."

echo "=== Checking boot-time GPU detection safety ==="
gpu_tmp="$(mktemp --suffix=.sh)"
awk "/^cat << 'DETECT' > \/usr\/lib\/raptor\/gpu-detect.sh$/ { inside=1; next } /^DETECT$/ && inside { exit } inside { print }" files/scripts/raptor-gpu-profile/install.sh > "$gpu_tmp"
test -s "$gpu_tmp"
bash -n "$gpu_tmp"
grep -Fq 'GPU_PCI_INFO="$(timeout 3s lspci -nn' "$gpu_tmp"
grep -Fq 'timeout 3s lspci -v' "$gpu_tmp"
grep -Fq 'timeout 3s nvidia-smi' "$gpu_tmp"
grep -Fq 'timeout 2s loginctl list-users' "$gpu_tmp"
if grep -Fq 'sysctl --system' "$gpu_tmp"; then
  echo "GPU profile must not re-run the global sysctl loader during boot" >&2
  exit 1
fi
rm -f "$gpu_tmp"
echo "Boot-time GPU detection contracts passed."

echo "=== Checking Raptor Music profile migration parser ==="
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'mod profile_import;'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/profile_import.rs 'pub fn parse_profile_export'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/profile_import.rs 'parse_spotify_playlists'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/profile_import.rs 'parse_spotify_library'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/profile_import.rs 'parse_spotify_history'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/profile_import.rs 'master_metadata_track_name'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/profile_import.rs 'ms_played: Option<u64>'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/profile_import.rs 'fn parses_spotify_extended_streaming_history_array'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/profile_import.rs 'fn skips_non_music_rows_in_spotify_history'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/profile_import.rs 'safe_https_url'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/profile_import.rs 'fn parses_profile_identity_and_all_collection_types'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/profile_import.rs 'fn parses_spotify_playlist_export_and_preserves_order'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/profile_import.rs 'fn parses_spotify_your_library_export_string_fields'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/profile_import.rs 'fn spotify_playlist_export_accepts_playlist_ids_and_merges_duplicate_ids'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/profile_import.rs 'fn playlists_without_stable_ids_are_not_collapsed_by_name'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/profile_import.rs 'library_artists'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/profile_import.rs 'older_saved_profiles_without_library_artists_remain_readable'

echo "Raptor Music profile migration parser contracts passed."

assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'callback import_profile_clicked();'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'Button { text: "Import profile file";'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'profile_import_status'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'pick_files()'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'profile_import::parse_profile_export'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'Preview only; nothing has been added to your library yet.'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/profile_import.rs 'pub fn merge(&mut self, mut other: ImportedProfile)'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/profile_import.rs 'fn merges_multiple_export_documents_without_duplicate_tracks_or_artists'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/profile_import.rs 'Serialize, Deserialize'
assert_contains files/scripts/raptor-music/crates/raptor-library/src/lib.rs 'CREATE TABLE IF NOT EXISTS imported_profiles'
assert_contains files/scripts/raptor-music/crates/raptor-library/src/lib.rs 'pub fn save_imported_profile'
assert_contains files/scripts/raptor-music/crates/raptor-library/src/lib.rs 'pub fn get_imported_profiles'
assert_contains files/scripts/raptor-music/crates/raptor-library/src/lib.rs 'pub fn delete_imported_profile'
assert_contains files/scripts/raptor-music/crates/raptor-library/src/lib.rs 'imported_profiles_persist_separately_and_can_be_replaced_or_removed'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'ui.on_confirm_profile_import_clicked'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'serde_json::to_string(&profile)'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'Confirm profile import'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'root.confirm_profile_import_clicked();'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'text: root.profile_import_status;'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'callback confirm_profile_import_clicked();'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'Text { text: "Music services";'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'imported_profile_selected'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'refresh_imported_profile_list'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'get_imported_profile_payload'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'on_delete_imported_profile_clicked'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'Confirm removal: click Remove once more'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'delete_imported_profile(profile_id)'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'Button { text: "Remove";'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'callback delete_imported_profile_clicked();'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'Button { text: "Add imported playlists";'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'on_add_imported_playlists_clicked'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'materialize_imported_profile'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'add_derived_albums'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'add_derived_artists'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'is_removed_catalogue'

echo "=== Checking embedded Raptor Cortex Python ==="
cortex_tmp="$(mktemp --suffix=.py)"
awk "/^cat << 'PYEOF' > \/usr\/bin\/raptor-cortex$/ { inside=1; next } /^PYEOF$/ && inside { exit } inside { print }" files/scripts/raptor-cortex/install.sh > "$cortex_tmp"
test -s "$cortex_tmp"
python3 -c 'import ast, sys; ast.parse(open(sys.argv[1], encoding="utf-8").read())' "$cortex_tmp"
rm -f "$cortex_tmp"

echo "=== Checking boot ordering for known latency traps ==="
if grep -R -n 'systemd-udev-settle\.service' recipes files/system_files files/scripts; then
  echo "Do not add a global udev-settle dependency to the boot path" >&2
  exit 1
fi
assert_contains recipes/recipe.yml "- power-profiles-daemon.service"
assert_not_contains recipes/recipe.yml 'raptor-powerprofile.service'
assert_not_contains recipes/recipe.yml 'raptor-ensure-services.service'
test ! -e files/system_files/raptor-powerprofile.service
test ! -e files/system_files/raptor-ensure-services.service
assert_contains files/scripts/raptor-gpu-profile/install.sh 'GPU_PCI_INFO="$(timeout 3s lspci -nn'
echo "Boot latency regression checks passed."

echo "=== Checking user-controlled Wi-Fi power management ==="
assert_not_contains files/system_files/91-raptor-network.conf 'wifi.powersave=2'
assert_not_contains files/system_files/91-raptor-network.conf 'wifi.scan-rand-mac-address=no'
assert_contains files/scripts/raptor-cortex/install.sh 'wifi-powersave)'
assert_contains files/scripts/raptor-cortex/install.sh 'Disable Wi-Fi power saving'
assert_contains files/scripts/raptor-cortex/install.sh '91-raptor-wifi-powersave.conf'
assert_contains files/scripts/raptor-cortex/install.sh 'NetworkManager default'
wifi_helper_tmp="$(mktemp --suffix=.sh)"
awk "/^cat << 'EOF' > \/usr\/lib\/raptor\/cortex-helper$/ { inside=1; next } /^EOF$/ && inside { exit } inside { print }" files/scripts/raptor-cortex/install.sh > "$wifi_helper_tmp"
test -s "$wifi_helper_tmp"
bash -n "$wifi_helper_tmp"
grep -Fq "printf '[connection]" "$wifi_helper_tmp"
wifi_test_dir="$(mktemp -d)"
mkdir -p "$wifi_test_dir/bin"
cat > "$wifi_test_dir/bin/nmcli" <<'NMCLI'
#!/bin/sh
exit "${RAPTOR_TEST_NMCLI_EXIT:-0}"
NMCLI
chmod +x "$wifi_test_dir/bin/nmcli"
export PATH="$wifi_test_dir/bin:$PATH"
export RAPTOR_NM_CONF_DIR="$wifi_test_dir/conf"
export RAPTOR_TEST_NMCLI_EXIT=0
bash "$wifi_helper_tmp" wifi-powersave disable
wifi_conf="$RAPTOR_NM_CONF_DIR/91-raptor-wifi-powersave.conf"
grep -Fxq '[connection]' "$wifi_conf"
grep -Fxq 'wifi.powersave=2' "$wifi_conf"
bash "$wifi_helper_tmp" wifi-powersave default
test ! -e "$wifi_conf"
printf '[connection]\nwifi.powersave=3\n' > "$wifi_conf"
export RAPTOR_TEST_NMCLI_EXIT=1
if bash "$wifi_helper_tmp" wifi-powersave disable; then
  echo "Wi-Fi helper unexpectedly succeeded when NetworkManager reload failed" >&2
  exit 1
fi
grep -Fxq 'wifi.powersave=3' "$wifi_conf"
unset RAPTOR_NM_CONF_DIR RAPTOR_TEST_NMCLI_EXIT
rm -f "$wifi_helper_tmp"
rm -rf "$wifi_test_dir"
echo "Wi-Fi power-management contracts passed."

echo "=== Checking conservative gaming defaults ==="
# Old Raptor images copied a steam_dev.cfg that disabled HTTP/2 and forced
# download tweaks; it left Steam downloads stuck on "No internet connection".
# The installer must not recreate it, and its repair helper removes only those
# exact legacy keys from existing homes while keeping user settings.
assert_not_contains files/scripts/raptor-gaming/install.sh '> /etc/skel/.steam/steam/steam_dev.cfg'
assert_contains files/scripts/raptor-gaming/install.sh 'rm -f /etc/skel/.steam/steam/steam_dev.cfg'
assert_contains files/scripts/raptor-gaming/install.sh "cat <<'STEAMREPAIR' > /usr/lib/raptor/steam-config-repair"
assert_contains files/scripts/raptor-gaming/install.sh 'ExecStart=/usr/lib/raptor/steam-config-repair'
assert_contains files/scripts/raptor-gaming/install.sh 'WantedBy=default.target'
assert_contains files/scripts/raptor-gaming/install.sh 'resolvectl flush-caches'
assert_contains files/scripts/raptor-gaming/install.sh 'systemctl --global enable raptor-steam-config-repair.service'
steam_repair_tmp="$(mktemp --suffix=.sh)"
awk "/^cat <<'STEAMREPAIR' > \\/usr\\/lib\\/raptor\\/steam-config-repair$/ { inside=1; next } /^STEAMREPAIR$/ && inside { exit } inside { print }" files/scripts/raptor-gaming/install.sh > "$steam_repair_tmp"
test -s "$steam_repair_tmp"
bash -n "$steam_repair_tmp"
steam_test_home="$(mktemp -d)"
mkdir -p "$steam_test_home/.steam/steam" "$steam_test_home/.var/app/com.valvesoftware.Steam/data/Steam"
printf '@nClientDownloadEnableHTTP2PlatformLinux 0\n@fDownloadRateImprovementToAddAnotherConnection 1.0\n@cMaxFileSystemWriteBufferSizeBytes 4194304\n@bEnableShaderPreCaching 1\n' > "$steam_test_home/.steam/steam/steam_dev.cfg"
printf '@bEnableShaderPreCaching 1\n@bKeepThis 9\n' > "$steam_test_home/.var/app/com.valvesoftware.Steam/data/Steam/steam_dev.cfg"
HOME="$steam_test_home" bash "$steam_repair_tmp" >/dev/null
test ! -e "$steam_test_home/.steam/steam/steam_dev.cfg"
grep -Fxq '@bKeepThis 9' "$steam_test_home/.var/app/com.valvesoftware.Steam/data/Steam/steam_dev.cfg"
if grep -q '@bEnableShaderPreCaching' "$steam_test_home/.var/app/com.valvesoftware.Steam/data/Steam/steam_dev.cfg"; then
    echo "FAIL: Steam repair left a legacy override behind" >&2
    exit 1
fi
# --repair-downloads clears partial download data and web cache for native,
# Flatpak and extra library folders, but leaves installed games and saves.
mkdir -p "$steam_test_home/.local/share/Steam/steamapps/downloading/123" \
    "$steam_test_home/.local/share/Steam/steamapps/temp" \
    "$steam_test_home/.local/share/Steam/appcache/httpcache" \
    "$steam_test_home/.local/share/Steam/steamapps/common/My Game" \
    "$steam_test_home/.local/share/Steam/userdata/123/remote" \
    "$steam_test_home/ExtraLibrary/steamapps/downloading/456" \
    "$steam_test_home/ExtraLibrary/steamapps/common/Other"
printf '"libraryfolders"\n{\n\t"0"\n\t{\n\t\t"path"\t\t"%s"\n\t}\n}\n' "$steam_test_home/ExtraLibrary" > "$steam_test_home/.local/share/Steam/steamapps/libraryfolders.vdf"
printf 'partial' > "$steam_test_home/.local/share/Steam/steamapps/downloading/123/part.tmp"
printf 'chunk' > "$steam_test_home/.local/share/Steam/steamapps/temp/chunk.tmp"
printf 'web' > "$steam_test_home/.local/share/Steam/appcache/httpcache/cache.bin"
printf 'game' > "$steam_test_home/.local/share/Steam/steamapps/common/My Game/game.bin"
printf 'save' > "$steam_test_home/.local/share/Steam/userdata/123/remote/save.sav"
printf 'partial' > "$steam_test_home/ExtraLibrary/steamapps/downloading/456/part.tmp"
printf 'game' > "$steam_test_home/ExtraLibrary/steamapps/common/Other/other.bin"
steam_repair_out="$(HOME="$steam_test_home" bash "$steam_repair_tmp" --repair-downloads)"
grep -Fqi 'cleared 4 cache folder(s)' <<<"$steam_repair_out"
for empty_dir in \
    "$steam_test_home/.local/share/Steam/steamapps/downloading" \
    "$steam_test_home/.local/share/Steam/steamapps/temp" \
    "$steam_test_home/.local/share/Steam/appcache/httpcache" \
    "$steam_test_home/ExtraLibrary/steamapps/downloading"; do
    if [[ -n "$(find "$empty_dir" -mindepth 1 -print -quit)" ]]; then
        echo "FAIL: Steam download cache was not cleared in $empty_dir" >&2
        exit 1
    fi
done
test -f "$steam_test_home/.local/share/Steam/steamapps/common/My Game/game.bin"
test -f "$steam_test_home/.local/share/Steam/userdata/123/remote/save.sav"
test -f "$steam_test_home/ExtraLibrary/steamapps/common/Other/other.bin"
# Steam open: repair refuses (exit 2) and changes nothing.
mkdir -p "$steam_test_home/ExtraLibrary/steamapps/downloading/456"
printf 'partial' > "$steam_test_home/ExtraLibrary/steamapps/downloading/456/part.tmp"
printf '%s\n' "$$" > "$steam_test_home/.local/share/Steam/steam.pid"
set +e
HOME="$steam_test_home" bash "$steam_repair_tmp" --repair-downloads >/dev/null 2>&1
steam_open_rc=$?
set -e
if [[ "$steam_open_rc" -ne 2 ]]; then
    echo "FAIL: Steam repair must refuse while Steam is open (got $steam_open_rc)" >&2
    exit 1
fi
test -f "$steam_test_home/ExtraLibrary/steamapps/downloading/456/part.tmp"
rm -rf "$steam_test_home" "$steam_repair_tmp"
echo "Steam override and download-cache repair passed."
assert_not_contains files/scripts/raptor-gaming/install.sh 'apply_gpu_optimisations=accept-responsibility'
assert_not_contains files/scripts/raptor-gaming/install.sh 'amd_performance_level=high'
assert_not_contains files/scripts/raptor-gaming/install.sh 'nv_powermizer_mode=1'
assert_not_contains files/scripts/raptor-gaming/install.sh 'ATTR{power/autosuspend}="-1"'
assert_not_contains files/scripts/raptor-gaming/install.sh 'ATTR{power/control}="on"'
assert_contains files/scripts/raptor-gaming/install.sh 'KERNEL=="uinput"'
assert_contains files/scripts/raptor-gaming/install.sh 'ATTRS{name}=="Xbox*"'
echo "Conservative gaming defaults passed."

echo "=== Checking suspend/resume service ownership ==="
assert_not_contains recipes/recipe.yml 'raptor-resume-trigger.service'
assert_not_contains recipes/recipe.yml 'raptor-lid-open-fix.service'
assert_not_contains recipes/recipe.yml 'raptor-cpugovernor.service'
assert_contains files/scripts/raptor-hardware-fixes/install.sh "cat << 'EOF' > /usr/lib/systemd/system-sleep/raptor-resume"
assert_contains files/scripts/raptor-hardware-fixes/install.sh 'post) rebind_touchpads'
test ! -e files/system_files/raptor-resume-trigger.service
test ! -e files/system_files/raptor-lid-open-fix.service
test ! -e files/system_files/raptor-cpugovernor.service
echo "Suspend/resume ownership checks passed."

# Raptor Flight Deck Plasma panel preset
assert_contains files/system_files/plasma-layout-templates/raptor-flightdeck/metadata.json 'org.raptor.flightdeck'
assert_contains files/system_files/plasma-layout-templates/raptor-flightdeck/contents/layout.js 'org.kde.plasma.taskmanager'
assert_contains files/system_files/plasma-layout-templates/raptor-flightdeck/contents/layout.js 'org.kde.plasma.systemtray'
assert_contains recipes/recipe.yml 'org.raptor.flightdeck'

echo "=== Checking Raptor Music one-tap controls ==="
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'root.online_track_selected(index); root.play_clicked();'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'root.track_selected(index); root.play_clicked();'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'callback track_menu_action(string, string, int);'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'callback balance_changed(float);'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'callback tone_changed(string, float);'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'player_tone_bass'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'mod search_text;'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'fallback_provider_tracks'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/engine/processor.rs 'ToneProcessor'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'callback rename_playlist_clicked();'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'remove_track_from_playlist(playlist.id, row)'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'move_track_in_playlist(playlist.id, row, row + offset)'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'track_count: int,'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'player_balance'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/engine/processor.rs 'apply_output_gain'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'text: "Song options"'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'text: "Save to library"'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'text: "Go to artist"'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'text: "Play next"'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'action == "next"'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'ui.on_clear_queue_clicked'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'ui.on_add_to_queue_clicked'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'get_unified_track(selected_id)'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'let tracks = db_l.get_all_unified_tracks()'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'let a_tracks = db_l2.get_all_unified_tracks()'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'callback clear_queue_clicked();'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs '"next" => {'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'will play next'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'text: "Go to album"'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'ui.invoke_search_changed(query.into())'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'if action == "library"'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'root.skip_backward_clicked();'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'root.skip_forward_clicked();'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'ui.on_track_menu_action'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'if direct_selection'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'ui.on_skip_backward_clicked'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'ui.on_skip_forward_clicked'

echo "=== Checking Raptor Music provider integrations ==="
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/providers/audius.rs 'fn interleave_discovery'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/providers/audius.rs 'independent_discovery_interleaves_and_deduplicates_sources'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'text: "Independent"'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/providers/audius.rs 'fn first_page_entities'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/providers/audius.rs 'artist_search_page_filters_invalid_rows_and_deduplicates_across_pages'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/providers/audius.rs 'fn fetch_artist_album_pages'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/providers/audius.rs 'artist_search_page_rejects_unexpected_response_shape'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'All provider workers have now completed.'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'if generation.load(Ordering::Acquire) == request_generation'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'if generation_state.load(Ordering::Acquire) == request_generation'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs '*tracks_state.lock().unwrap() = tracks_for_ui;'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'fn search_audius_collections'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/providers/audius.rs 'fn parse_collections'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'fn fetch_audius_collection_tracks'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'catalog_continuation_tests'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'Albums & playlists'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'callback collection_selected(int);'
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'fn search_apple_music_tracks'
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'fn parse_apple_music_collections'
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'fn search_apple_music_collections'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'collection.provider == "search"'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'collection_provider_label(&item.provider)'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'fn collection_provider_label(provider: &str)'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'collection_rows_name_the_actual_catalog_provider'
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'fn search_musicbrainz_artists'
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'fn search_musicbrainz_collections'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/providers/audius.rs 'for page in 0..6'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/providers/audius.rs 'seen_track_ids.insert(key)'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/providers/audius.rs 'fn parse_artist_albums'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/providers/audius.rs 'parses_and_deduplicates_audius_artist_albums'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'text: "Search";'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'root.collection_selected(index)'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/providers/audius.rs '("sort", "date")'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/providers/audius.rs 'self.search_collections(query, cancel)'
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'fn parse_musicbrainz_release_groups'
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'fn musicbrainz_artist_discography'
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'fn musicbrainz_search_page'
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'fn apple_music_artist_discography'
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'fn apple_music_catalog_pagination_url'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'for offset in [0_u32, 50]'
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'fn apple_music_catalog_search_pages'
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'fn apple_music_search_pagination_url'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'artist.provider == "search"'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'Loading releases and tracks'
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'musicbrainz_web_url'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'TrackData contains slint::Image which is not Send'
assert_contains README.md 'MusicBrainz, Apple Music and Jamendo are not playable catalogues'
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'fn search_apple_music_artists'
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'apple_music_preview'
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'fn fetch_apple_music_collection_tracks'
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'fn apple_music_collection_tracks_url'
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'fn parse_apple_music_tracks'
assert_not_contains files/scripts/raptor-music/crates/raptor-audio/src/player.rs 'fn download_apple_music_preview'
assert_not_contains files/scripts/raptor-music/crates/raptor-audio/src/player.rs 'is_apple_preview_url'
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'Music providers'
assert_not_contains README.md 'short previews when a developer token is configured'
echo "Raptor Music provider checks passed."

echo "=== Checking Raptor Music Discord Rich Presence ==="
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'text: "Discord Rich Presence"'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'discord_client_id'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'discord_details_template'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'discord_state_template'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'discord_custom_phrase'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'Text { text: "Details template";'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'discord_custom_phrase'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'fn send_discord_presence'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'append_discord_socket_candidates'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'DISCORD_IPC_PATH'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'fn read_discord_frame'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'response.get("evt")'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'response.get("nonce")'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'std::fs::read_dir(app_root)'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'mod discord_rpc_tests'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs '.replace("{status}", playback_state)'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'discord_presence_templates_replace_playback_state'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'discord_rpc_frames_round_trip_json_payloads'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'Could not save Rich Presence settings'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint "discord_presence_preview"
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'Text { text: "Discord Rich Presence";'
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'chars().count() < 2'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'fn update_discord_from_database'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'discord_presence_templates_replace_track_placeholders'

echo "=== Checking Raptor Music provider authorization foundation ==="
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'mod provider_auth;'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/provider_auth.rs 'pub fn create_pkce_pair'
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'OAuthProvider::Tidal'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/provider_auth.rs 'pub fn begin_authorization'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/provider_auth.rs 'pub fn exchange_authorization_code'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/provider_auth.rs 'pub fn parse_authorization_callback'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/provider_auth.rs 'pub fn refresh_access_token'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/provider_auth.rs 'pub fn fetch_provider_profile'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/provider_auth.rs 'pub fn fetch_provider_playlists'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/provider_auth.rs 'spotify_recent_history_uses_backward_cursor_for_older_pages'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/provider_auth.rs 'optional_provider_collection_failure_does_not_discard_other_collections'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/provider_auth.rs 'parse_spotify_playlists'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/provider_auth.rs 'parse_youtube_playlists'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/provider_auth.rs 'CallbackError::InvalidState'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/provider_auth.rs 'OAuthTokenResponse'
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/provider_auth.rs 'RAPTOR_TIDAL_SCOPES'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/provider_auth.rs 'pub fn validate_callback_state'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/provider_auth.rs 'Self::Spotify'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/provider_auth.rs 'Self::YoutubeData'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/provider_auth.rs 'code_challenge_method'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/provider_auth.rs 'InvalidCallbackState'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/Cargo.toml 'sha2 = "0.10"'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/provider_auth.rs 'RAPTOR_GOOGLE_CLIENT_ID'
echo "Raptor Music provider authorization foundation contracts passed."

echo "=== Checking Windows-like window behaviour defaults ==="
# Shipped as default config files (2026-12-01): KWin and KDE defaults staged
# to /etc/xdg (system defaults) and /etc/skel (new-user skeleton), so the
# behaviour is in place from the first login. Scope is the windowing only.
# no taskbar or Start-style launcher, and no installer or first-boot script.
assert_contains recipes/recipe.yml "raptor-windows-kwinrc"
assert_contains recipes/recipe.yml "/etc/xdg/kwinrc"
assert_contains recipes/recipe.yml "/etc/skel/.config/kwinrc"
assert_contains recipes/recipe.yml "raptor-windows-kdeglobals"
assert_contains recipes/recipe.yml "/etc/xdg/kdeglobals"
assert_contains recipes/recipe.yml "/etc/skel/.config/kdeglobals"
assert_not_contains recipes/recipe.yml "raptor-windows-desktop"
assert_contains files/system_files/raptor-windows-kwinrc "ButtonsOnLeft=M"
assert_contains files/system_files/raptor-windows-kwinrc "ButtonsOnRight=IAX"
assert_contains files/system_files/raptor-windows-kwinrc "BorderSnapZone=10"
assert_contains files/system_files/raptor-windows-kwinrc "WindowSnapZone=10"
assert_contains files/system_files/raptor-windows-kwinrc "CenterSnapZone=0"
assert_contains files/system_files/raptor-windows-kwinrc "SnapOnlyWhenOverlapping=false"
assert_contains files/system_files/raptor-windows-kwinrc "ElectricBorderMaximize=true"
assert_contains files/system_files/raptor-windows-kwinrc "ElectricBorderTiling=true"
assert_contains files/system_files/raptor-windows-kwinrc "FocusPolicy=ClickToFocus"
assert_contains files/system_files/raptor-windows-kwinrc "TitlebarDoubleClickCommand=Maximize"
assert_contains files/system_files/raptor-windows-kwinrc "BorderlessMaximizedWindows=false"
assert_contains files/system_files/raptor-windows-kwinrc "[Plugins]"
assert_contains files/system_files/raptor-windows-kwinrc "blurEnabled=false"
# Blur is the only heavy effect KWin 6.8 enables by default. The others are
# already off upstream and must not be overridden in the staged or one-time
# config.
assert_not_contains files/system_files/raptor-windows-kwinrc "diminactiveEnabled"
assert_not_contains files/system_files/raptor-windows-kwinrc "translucencyEnabled"
assert_not_contains files/system_files/raptor-windows-kwinrc "wobblywindowsEnabled"
assert_not_contains files/system_files/raptor-windows-kwinrc "fallapartEnabled"
assert_not_contains files/system_files/raptor-windows-kwinrc "sheetEnabled"
assert_not_contains files/system_files/raptor-windows-kwinrc "dimscreenEnabled"
assert_not_contains files/system_files/raptor-windows-kwinrc "slidingpopupsEnabled"
assert_not_contains files/system_files/raptor-windows-kwinrc "cubeSlideEnabled"
assert_not_contains files/system_files/raptor-windows-kwinrc "backgroundcontrastEnabled"
assert_not_contains files/system_files/raptor-windows-kwinrc "[Blur]"
assert_not_contains files/system_files/raptor-windows-kwinrc "[BehindBlur]"
assert_contains files/system_files/raptor-windows-kdeglobals "SingleClick=false"
assert_contains files/system_files/raptor-windows-kdeglobals "AnimationDurationFactor=0.25"
# The plasma low-memory service must write the KWin 6 [Plugins] blur key,
# reload KWin and leave the staged raptor-windows-kwinrc skeleton intact.
assert_contains files/scripts/raptor-plasma-lowmem/install.sh 'kwriteconfig6 --file kwinrc --group Plugins --key blurEnabled false'
assert_not_contains files/scripts/raptor-plasma-lowmem/install.sh 'for effect in'
assert_contains files/scripts/raptor-plasma-lowmem/install.sh 'qdbus6 org.kde.KWin /KWin reconfigure'
assert_contains files/scripts/raptor-plasma-lowmem/install.sh 'plasma-lowmem.v2'
assert_contains files/scripts/raptor-plasma-lowmem/install.sh '--key backgroundcontrastEnabled false'
assert_contains files/scripts/raptor-plasma-lowmem/install.sh '--key slidingpopupsEnabled false'
assert_contains files/scripts/raptor-plasma-lowmem/install.sh '--key MaxFPS 30'
assert_contains files/scripts/raptor-plasma-lowmem/install.sh '--key AnimationDurationFactor 0.25'
assert_not_contains files/scripts/raptor-plasma-lowmem/install.sh 'Effect-'
assert_not_contains files/scripts/raptor-plasma-lowmem/install.sh 'cube'
assert_not_contains files/scripts/raptor-plasma-lowmem/install.sh '/etc/skel/.config/kwinrc'
# The staged kwinrc must not set the decoration library or theme: the Raptor
# HUD owns those at first login (Aurorae RaptorOS), and setting them here
# would fight it.
assert_not_contains files/system_files/raptor-windows-kwinrc "library="
assert_not_contains files/system_files/raptor-windows-kwinrc "theme="
# The staged kdeglobals keeps Bazzite's desktop preset keys verbatim, so
# staging the file does not drop the base fonts, look-and-feel, update
# restriction or Konsole profile.
assert_contains files/system_files/raptor-windows-kdeglobals "LookAndFeelPackage=com.valve.vapor.desktop"
assert_contains files/system_files/raptor-windows-kdeglobals "kcm_updates=false"
assert_contains files/system_files/raptor-windows-kdeglobals "font=Noto Sans,10,-1,5,50,0,0,0,0,0"
assert_contains files/system_files/raptor-windows-kdeglobals "fixed=Fira Code,10,-1,5,50,0,0,0,0,0"
assert_contains files/system_files/raptor-windows-kdeglobals "DefaultProfile=Vapor.profile"
assert_contains changelog.md "### Windows-like window behaviour"
echo "Windows-like window behaviour defaults checks passed."

echo "=== Checking Raptor OS (Xfce), the old-PC image ==="
# The Xfce image is a separate recipe on the same Bazzite base, with the
# Xfce desktop on X11 and the NVIDIA 470 driver for Kepler cards. Plasma
# is stripped out, and only desktop-agnostic Raptor scripts run on it.
assert_contains recipes/recipe-xfce.yml "name: raptor-os-xfce"
assert_contains recipes/recipe-xfce.yml "base-image: ghcr.io/ublue-os/bazzite"
assert_contains recipes/recipe-xfce.yml "image-version: stable-45"
# Xfce desktop (X11-native) and its GTK equivalents for the removed KDE apps.
assert_contains recipes/recipe-xfce.yml "- xfce4-session"
assert_contains recipes/recipe-xfce.yml "- xfwm4"
assert_contains recipes/recipe-xfce.yml "- xfce4-panel"
assert_contains recipes/recipe-xfce.yml "- Thunar"
assert_contains recipes/recipe-xfce.yml "- xfce4-whiskermenu-plugin"
assert_contains recipes/recipe-xfce.yml "- gnome-calculator"
assert_contains recipes/recipe-xfce.yml "- network-manager-applet"
# NVIDIA 470 legacy driver for Kepler (GTX 780): full 3D via reclocking,
# X11-only, Vulkan 1.2. Fedora 45 / Bazzite 45 images are plain bootc images,
# so the build installs packages with BlueBuild's dnf module; the module
# enables RPM Fusion free + nonfree (with their signing keys) for the driver
# packages. The hand-maintained repo files are gone.
assert_contains recipes/recipe.yml "image-version: stable-45"
assert_not_contains recipes/recipe.yml "- type: rpm-ostree"
assert_not_contains recipes/recipe-xfce.yml "- type: rpm-ostree"
assert_contains recipes/recipe-xfce.yml "- type: dnf"
assert_contains recipes/recipe-xfce.yml "nonfree: rpmfusion"
assert_not_contains recipes/recipe-xfce.yml "rpmfusion-free.repo"
assert_not_contains recipes/recipe-xfce.yml "RPM-GPG-KEY-rpmfusion"
test ! -e files/rpm-ostree/rpmfusion-free.repo
test ! -e files/rpm-ostree/rpmfusion-nonfree.repo
# The removal scripts must use dnf on a bootc image; rpm-ostree aborts the
# build container with "This system was not booted via libostree".
assert_contains files/scripts/raptor-remove-packages/install.sh 'DNF_REMOVE=("$DNF_BIN" -y remove --no-autoremove'
assert_not_contains files/scripts/raptor-remove-packages/install.sh "rpm-ostree override remove"
assert_contains files/scripts/raptor-xfce-plasma-removal/install.sh 'DNF_REMOVE=("$DNF_BIN" -y remove --no-autoremove'
assert_not_contains files/scripts/raptor-xfce-plasma-removal/install.sh "rpm-ostree override remove"
assert_contains recipes/recipe-xfce.yml "- akmod-nvidia-470xx"
assert_contains recipes/recipe-xfce.yml "- xorg-x11-drv-nvidia-470xx"
assert_contains recipes/recipe-xfce.yml "- xorg-x11-drv-nvidia-470xx-cuda"
# akmodsbuild refuses root when /var is writable, which is every
# container build. The driver packages must be installed in their own module
# AFTER the guard patch, or the akmod %post aborts the transaction.
test -f files/scripts/raptor-build-akmods/install.sh
assert_contains files/scripts/raptor-build-akmods/install.sh "if [[ -w /var ]] ; then"
assert_contains files/scripts/raptor-build-akmods/install.sh "akmodsbuild.raptor-orig"
assert_contains files/scripts/raptor-build-akmods/install.sh 'ERROR: akmodsbuild is missing after the akmods package install.'
assert_contains recipes/recipe-xfce.yml "- raptor-build-akmods/install.sh"
python3 - <<'PY'
from pathlib import Path
recipe = Path("recipes/recipe-xfce.yml").read_text()
akmods = recipe.index("\n        - akmods")
patch = recipe.index("\n      - raptor-build-akmods/install.sh")
driver = recipe.index("\n        - akmod-nvidia-470xx", patch)
assert akmods < patch < driver, "akmods must be installed first, then patched, before the NVIDIA driver install"
PY
# Low-end round pieces that carry over to Xfce.
assert_contains recipes/recipe-xfce.yml "- vulkan-tools"
assert_contains recipes/recipe-xfce.yml "11-bluetooth-policy.conf"
assert_contains recipes/recipe-xfce.yml "- raptor-xfce-plasma-removal/install.sh"
assert_contains recipes/recipe-xfce.yml "- raptor-xfce-setup/install.sh"
assert_contains recipes/recipe-xfce.yml "- raptor-cheatsheet/install.sh"
# Low-memory and slow-disk defaults are staged in BOTH images.
for _recipe in recipes/recipe.yml recipes/recipe-xfce.yml; do
    assert_contains "$_recipe" "99-raptor-memory.conf"
    assert_contains "$_recipe" "10-raptor-journal-size.conf"
    assert_contains "$_recipe" "10-raptor-timeouts.conf"
done
test -f files/system_files/99-raptor-memory.conf
assert_contains files/system_files/99-raptor-memory.conf "vm.swappiness = 180"
assert_contains files/system_files/99-raptor-memory.conf "vm.page-cluster = 0"
assert_contains files/system_files/baloofilerc "Indexing-Enabled=false"
# Background memory cleanup, KSM, autostart cuts and the Waydroid guard are
# staged on both images.
for _recipe in recipes/recipe.yml recipes/recipe-xfce.yml; do
    assert_contains "$_recipe" "- raptor-memory-cleanup/install.sh"
    assert_contains "$_recipe" "../files/system_files/99-raptor-ksm.conf"
    assert_contains "$_recipe" "../files/system_files/raptor-ksm-service.conf"
    assert_contains "$_recipe" "/etc/tmpfiles.d/99-raptor-ksm.conf"
    assert_contains "$_recipe" "/etc/systemd/system/user@.service.d/99-raptor-ksm.conf"
    assert_contains "$_recipe" "/etc/systemd/system/plasmalogin.service.d/99-raptor-ksm.conf"
    assert_not_contains "$_recipe" "/etc/systemd/user/service.d/99-raptor-ksm.conf"
    assert_not_contains "$_recipe" "sddm.service.d"
    assert_not_contains "$_recipe" "waydroid-container.service.d/99-raptor-ksm.conf"
    assert_contains "$_recipe" "../files/system_files/raptor-waydroid-memory.conf"
    assert_contains "$_recipe" "/etc/systemd/system/waydroid-container.service.d/99-raptor-memory.conf"
    assert_contains "$_recipe" "../files/system_files/raptor-waydroid-memory-guard"
    assert_contains "$_recipe" "/usr/lib/raptor/waydroid-memory-guard"
    assert_not_contains "$_recipe" "no-autostart.desktop"
    assert_contains "$_recipe" "../files/system_files/raptor-idle-cleanup.desktop"
    assert_contains "$_recipe" "/etc/xdg/autostart/raptor-idle-cleanup.desktop"
    assert_contains "$_recipe" "../files/system_files/raptor-idle-cleanup.sh"
    assert_contains "$_recipe" "/usr/lib/raptor/raptor-idle-cleanup.sh"
    assert_contains "$_recipe" "../files/system_files/baloofilerc"
    assert_contains "$_recipe" "- tuned.service"
    assert_contains "$_recipe" "- uupd.timer"
    assert_not_contains "$_recipe" "- rpm-ostreed-automatic.timer"
    assert_contains "$_recipe" "- dnf-makecache.timer"
    assert_contains "$_recipe" "- input-remapper.service"
    assert_contains "$_recipe" "- akonadi_control.service"
    assert_contains "$_recipe" "- kde-baloo.service"
    assert_contains "$_recipe" "- kde-baloo-idle-monitor.service"
    assert_contains "$_recipe" "- kdeconnectd.service"
    assert_contains "$_recipe" "- app-org.kde.kdeconnect.daemon@autostart.service"
    assert_contains "$_recipe" "- kunifiedpush-distributor.service"
done
# Waydroid: unit cgroup limits do not cover Android, so the real limits are
# LXC cgroup2 limits written by ExecStartPre. No ineffective service cap.
test -f files/system_files/raptor-waydroid-memory-guard
bash -n files/system_files/raptor-waydroid-memory-guard
assert_contains files/system_files/raptor-waydroid-memory-guard "lxc.cgroup2.memory.high"
assert_contains files/system_files/raptor-waydroid-memory-guard "lxc.cgroup2.memory.max"
assert_contains files/system_files/raptor-waydroid-memory-guard "config_raptor_memory"
assert_contains files/system_files/raptor-waydroid-memory-guard "lxc.include = \$GUARD"
assert_contains files/system_files/raptor-waydroid-memory.conf "MemoryKSM=yes"
assert_contains files/system_files/raptor-waydroid-memory.conf "ExecStartPre=-/usr/lib/raptor/waydroid-memory-guard"
assert_not_contains files/system_files/raptor-waydroid-memory.conf "MemoryHigh=25%"
assert_not_contains files/system_files/raptor-waydroid-memory.conf "MemoryAccounting=yes"
# Logical test of the guard: caps at 16 GB RAM, scales down on 4 GB, adds one
# include line, and is idempotent on the next start.
wd_test="$(mktemp -d)"
mkdir -p "$wd_test/lxc"
printf 'lxc.utsname = waydroid\n' > "$wd_test/lxc/config"
printf 'MemTotal:       16777216 kB\n' > "$wd_test/meminfo"
WAYDROID_LXC_DIR="$wd_test/lxc" RAPTOR_MEMINFO="$wd_test/meminfo" \
    bash files/system_files/raptor-waydroid-memory-guard >/dev/null
assert_contains "$wd_test/lxc/config_raptor_memory" "lxc.cgroup2.memory.high = 2147483648"
assert_contains "$wd_test/lxc/config_raptor_memory" "lxc.cgroup2.memory.max = 4294967296"
test "$(grep -Fc "lxc.include = $wd_test/lxc/config_raptor_memory" "$wd_test/lxc/config")" -eq 1
printf 'MemTotal:        3900000 kB\n' > "$wd_test/meminfo"
WAYDROID_LXC_DIR="$wd_test/lxc" RAPTOR_MEMINFO="$wd_test/meminfo" \
    bash files/system_files/raptor-waydroid-memory-guard >/dev/null
assert_contains "$wd_test/lxc/config_raptor_memory" "lxc.cgroup2.memory.high = 998400000"
assert_contains "$wd_test/lxc/config_raptor_memory" "lxc.cgroup2.memory.max = 1996800000"
test "$(grep -Fc "lxc.include = $wd_test/lxc/config_raptor_memory" "$wd_test/lxc/config")" -eq 1
rm -rf "$wd_test"
# Autostart cuts: hidden overrides are written by the last build script, so
# package removals cannot delete them; plus skel removal and one-time cleanup.
assert_contains files/scripts/raptor-memory-cleanup/install.sh "/etc/xdg/autostart/baloo_file.desktop"
assert_contains files/scripts/raptor-memory-cleanup/install.sh "/etc/xdg/autostart/org.kde.kunifiedpush-distributor.desktop"
assert_contains files/scripts/raptor-memory-cleanup/install.sh "/etc/xdg/autostart/org.kde.kdeconnect.daemon.desktop"
assert_contains files/scripts/raptor-memory-cleanup/install.sh "/etc/xdg/autostart/input-remapper-autoload.desktop"
assert_contains files/scripts/raptor-memory-cleanup/install.sh "Hidden=true"
assert_contains files/system_files/99-raptor-ksm.conf "plasmalogin"
test -f files/system_files/raptor-idle-cleanup.sh
bash -n files/system_files/raptor-idle-cleanup.sh
assert_contains files/system_files/raptor-idle-cleanup.desktop "Exec=/usr/lib/raptor/raptor-idle-cleanup.sh"
assert_contains files/system_files/raptor-idle-cleanup.sh "Exec=/usr/bin/bazzite-steam -silent %U"
assert_contains files/system_files/raptor-idle-cleanup.sh "Exec=yafti_gtk.py /usr/share/yafti/yafti.yml"
assert_contains files/system_files/raptor-idle-cleanup.sh "idle-cleanup.v1"
assert_contains files/system_files/raptor-idle-cleanup.sh "shroudly-cleanup.v1"
assert_contains files/system_files/raptor-idle-cleanup.sh "SHROUDLY_APP_PROXY"
assert_contains files/system_files/raptor-idle-cleanup.sh "org.vinegarhq.Vinegar"
assert_contains files/system_files/raptor-idle-cleanup.sh "org.vinegarhq.Sober"
assert_contains files/system_files/raptor-idle-cleanup.sh "--unset-env="
assert_contains files/system_files/raptor-idle-cleanup.sh "--env="
assert_contains files/system_files/raptor-idle-cleanup.sh "flatpak list --app --columns=application"
# Logical test of the user cleanup: stock Steam/Portal entries go away, custom
# entries stay, and the marker stops a second run.
idle_test="$(mktemp -d)"
mkdir -p "$idle_test/home/.config/autostart"
cat > "$idle_test/home/.config/autostart/steam.desktop" <<'EOF'
[Desktop Entry]
Exec=/usr/bin/bazzite-steam -silent %U
EOF
cat > "$idle_test/home/.config/autostart/bazzite-portal.desktop" <<'EOF'
[Desktop Entry]
Exec=yafti_gtk.py /usr/share/yafti/yafti.yml
EOF
cat > "$idle_test/home/.config/autostart/custom.desktop" <<'EOF'
[Desktop Entry]
Exec=/usr/bin/keep-me
EOF
HOME="$idle_test/home" XDG_STATE_HOME="$idle_test/home/.local/state" \
    bash files/system_files/raptor-idle-cleanup.sh
[[ ! -e "$idle_test/home/.config/autostart/steam.desktop" ]]
[[ ! -e "$idle_test/home/.config/autostart/bazzite-portal.desktop" ]]
[[ -f "$idle_test/home/.config/autostart/custom.desktop" ]]
[[ -e "$idle_test/home/.local/state/raptor/idle-cleanup.v1" ]]
# A user's own steam.desktop with a different Exec line is not stock.
rm -f "$idle_test/home/.local/state/raptor/idle-cleanup.v1"
cat > "$idle_test/home/.config/autostart/steam.desktop" <<'EOF'
[Desktop Entry]
Exec=/usr/bin/steam -silent
EOF
HOME="$idle_test/home" XDG_STATE_HOME="$idle_test/home/.local/state" \
    bash files/system_files/raptor-idle-cleanup.sh
[[ -f "$idle_test/home/.config/autostart/steam.desktop" ]]
rm -rf "$idle_test"
# Logical test of the stale Shroudly Flatpak cleanup: marked values go, a
# user's own proxy stays, and an old Flatpak without --unset-env gets empty
# values instead. An existing idle-cleanup marker does not stop it.
idle_shroudly_test="$(mktemp -d)"
mkdir -p "$idle_shroudly_test/bin" "$idle_shroudly_test/home/.local/state/raptor" "$idle_shroudly_test/overrides"
cat > "$idle_shroudly_test/bin/flatpak" <<'SHROUDLY_FAKE'
#!/bin/bash
set -u
dir="${SHROUDLY_FAKE_DIR:?}"
[ "${SHROUDLY_FAKE_FAIL:-0}" = "1" ] && exit 1
if [ "${1:-}" = "list" ]; then
    ls -1 "$dir"
    exit 0
fi
[ "${1:-}" = "override" ] && [ "${2:-}" = "--user" ] || exit 0
if [ "${3:-}" = "--show" ]; then
    printf '[Environment]\n'
    [ -f "$dir/$4" ] && cat "$dir/$4"
    exit 0
fi
app="$3"
shift 3
touch "$dir/$app"
python3 - "$dir/$app" "${SHROUDLY_FAKE_NO_UNSET:-0}" "$@" <<'PY'
import sys
path, no_unset = sys.argv[1], sys.argv[2] == '1'
args = sys.argv[3:]
try:
    lines = [l for l in open(path).read().splitlines() if l]
except FileNotFoundError:
    lines = []
for a in args:
    if a.startswith('--unset-env='):
        if no_unset:
            continue
        key = a[len('--unset-env='):]
        lines = [l for l in lines if l.split('=', 1)[0] != key]
    elif a.startswith('--env='):
        key, value = a[len('--env='):].split('=', 1)
        lines = [l for l in lines if l.split('=', 1)[0] != key]
        lines.append(f'{key}={value}')
with open(path, 'w') as f:
    for line in lines:
        f.write(line + '\n')
PY
exit 0
SHROUDLY_FAKE
chmod +x "$idle_shroudly_test/bin/flatpak"
# An older image already wrote its idle-cleanup marker; the Shroudly cleanup
# has its own marker and must still run.
: > "$idle_shroudly_test/home/.local/state/raptor/idle-cleanup.v1"
cat > "$idle_shroudly_test/overrides/org.vinegarhq.Vinegar" <<'EOF'
SHROUDLY_APP_PROXY=http://127.0.0.1:10809
http_proxy=http://127.0.0.1:10809
https_proxy=http://127.0.0.1:10809
EOF
cat > "$idle_shroudly_test/overrides/org.vinegarhq.Sober" <<'EOF'
SHROUDLY_APP_PROXY=http://127.0.0.1:10809
http_proxy=http://127.0.0.1:10809
https_proxy=http://10.0.0.1:3128
EOF
cat > "$idle_shroudly_test/overrides/com.discordapp.Discord" <<'EOF'
https_proxy=http://10.0.0.1:3128
EOF
PATH="$idle_shroudly_test/bin:$PATH" SHROUDLY_FAKE_DIR="$idle_shroudly_test/overrides" \
    HOME="$idle_shroudly_test/home" XDG_STATE_HOME="$idle_shroudly_test/home/.local/state" \
    bash files/system_files/raptor-idle-cleanup.sh
! grep -q '127\.0\.0\.1:10809' "$idle_shroudly_test/overrides/org.vinegarhq.Vinegar"
! grep -q '^SHROUDLY_APP_PROXY=' "$idle_shroudly_test/overrides/org.vinegarhq.Vinegar"
grep -qxF 'https_proxy=http://10.0.0.1:3128' "$idle_shroudly_test/overrides/org.vinegarhq.Sober"
! grep -q '127\.0\.0\.1:10809' "$idle_shroudly_test/overrides/org.vinegarhq.Sober"
! grep -q '^SHROUDLY_APP_PROXY=' "$idle_shroudly_test/overrides/org.vinegarhq.Sober"
grep -qxF 'https_proxy=http://10.0.0.1:3128' "$idle_shroudly_test/overrides/com.discordapp.Discord"
[[ -e "$idle_shroudly_test/home/.local/state/raptor/shroudly-cleanup.v1" ]]
# Old flatpak (no --unset-env): values are emptied, not left pointing at the dead port.
rm -f "$idle_shroudly_test/home/.local/state/raptor/shroudly-cleanup.v1"
rm -f "$idle_shroudly_test/overrides/org.vinegarhq.Sober" "$idle_shroudly_test/overrides/com.discordapp.Discord"
cat > "$idle_shroudly_test/overrides/org.vinegarhq.Vinegar" <<'EOF'
SHROUDLY_APP_PROXY=http://127.0.0.1:10809
https_proxy=http://127.0.0.1:10809
EOF
PATH="$idle_shroudly_test/bin:$PATH" SHROUDLY_FAKE_DIR="$idle_shroudly_test/overrides" SHROUDLY_FAKE_NO_UNSET=1 \
    HOME="$idle_shroudly_test/home" XDG_STATE_HOME="$idle_shroudly_test/home/.local/state" \
    bash files/system_files/raptor-idle-cleanup.sh
grep -qxF 'https_proxy=' "$idle_shroudly_test/overrides/org.vinegarhq.Vinegar"
grep -qxF 'SHROUDLY_APP_PROXY=' "$idle_shroudly_test/overrides/org.vinegarhq.Vinegar"
! grep -q '127\.0\.0\.1:10809' "$idle_shroudly_test/overrides/org.vinegarhq.Vinegar"
# A failed flatpak check must not write the one-time marker: the next login retries.
rm -f "$idle_shroudly_test/home/.local/state/raptor/shroudly-cleanup.v1"
rm -f "$idle_shroudly_test/overrides/org.vinegarhq.Vinegar"
cat > "$idle_shroudly_test/overrides/org.vinegarhq.Vinegar" <<'EOF'
SHROUDLY_APP_PROXY=http://127.0.0.1:10809
https_proxy=http://127.0.0.1:10809
EOF
PATH="$idle_shroudly_test/bin:$PATH" SHROUDLY_FAKE_DIR="$idle_shroudly_test/overrides" SHROUDLY_FAKE_FAIL=1 \
    HOME="$idle_shroudly_test/home" XDG_STATE_HOME="$idle_shroudly_test/home/.local/state" \
    bash files/system_files/raptor-idle-cleanup.sh
[[ ! -e "$idle_shroudly_test/home/.local/state/raptor/shroudly-cleanup.v1" ]]
grep -q '127\.0\.0\.1:10809' "$idle_shroudly_test/overrides/org.vinegarhq.Vinegar"
PATH="$idle_shroudly_test/bin:$PATH" SHROUDLY_FAKE_DIR="$idle_shroudly_test/overrides" \
    HOME="$idle_shroudly_test/home" XDG_STATE_HOME="$idle_shroudly_test/home/.local/state" \
    bash files/system_files/raptor-idle-cleanup.sh
[[ -e "$idle_shroudly_test/home/.local/state/raptor/shroudly-cleanup.v1" ]]
! grep -q '127\.0\.0\.1:10809' "$idle_shroudly_test/overrides/org.vinegarhq.Vinegar"
rm -rf "$idle_shroudly_test"
# KSM: drop-ins opt in the user manager, the real display manager (plasmalogin
# on both images) and Waydroid. Baloo stays off on both desktops too.
assert_contains files/system_files/99-raptor-ksm.conf "w /sys/kernel/mm/ksm/run - - - - 1"
assert_contains files/system_files/99-raptor-ksm.conf "w /sys/kernel/mm/ksm/use_zero_pages - - - - 1"
assert_contains files/system_files/99-raptor-ksm.conf "w /sys/kernel/mm/ksm/pages_to_scan - - - - 100"
assert_contains files/system_files/raptor-ksm-service.conf "MemoryKSM=yes"
assert_contains files/scripts/raptor-memory-cleanup/install.sh "tuned.service"
assert_contains files/scripts/raptor-memory-cleanup/install.sh "uupd.timer"
assert_not_contains files/scripts/raptor-memory-cleanup/install.sh "rpm-ostreed-automatic.timer"
assert_contains files/scripts/raptor-memory-cleanup/install.sh "dnf-makecache.timer"
assert_contains files/scripts/raptor-memory-cleanup/install.sh "input-remapper.service"
assert_contains files/scripts/raptor-memory-cleanup/install.sh "input-remapper-autoload.desktop"
assert_contains files/scripts/raptor-memory-cleanup/install.sh "akonadi_control.service"
assert_contains files/scripts/raptor-memory-cleanup/install.sh "kde-baloo.service"
assert_contains files/scripts/raptor-memory-cleanup/install.sh "kde-baloo-idle-monitor.service"
assert_contains files/scripts/raptor-memory-cleanup/install.sh "kunifiedpush-distributor.service"
assert_contains files/scripts/raptor-memory-cleanup/install.sh "kdeconnectd.service"
assert_contains files/scripts/raptor-memory-cleanup/install.sh "app-org.kde.kdeconnect.daemon@autostart.service"
assert_not_contains files/scripts/raptor-memory-cleanup/install.sh "IS_PLASMA"
assert_contains files/scripts/raptor-memory-cleanup/install.sh "/etc/skel/.config/autostart/steam.desktop"
assert_contains files/scripts/raptor-memory-cleanup/install.sh "/etc/skel/.config/autostart/bazzite-portal.desktop"
assert_contains files/scripts/raptor-memory-cleanup/install.sh "waydroid-memory-guard"
assert_contains files/scripts/raptor-memory-cleanup/install.sh "plasmalogin.service.d/99-raptor-ksm.conf"
assert_not_contains files/scripts/raptor-memory-cleanup/install.sh "sddm.service.d"
assert_not_contains files/scripts/raptor-memory-cleanup/install.sh "MemoryHigh=25%"
assert_contains files/scripts/raptor-memory-cleanup/install.sh "KSM"
assert_contains files/scripts/raptor-gaming/install.sh "mkdir -p /etc/systemd/user/kde-baloo.service.d"
assert_contains files/scripts/raptor-gaming/install.sh "MemoryHigh=192M"
assert_contains README.md "KSM deduplicates identical pages"
assert_contains README.md "Waydroid memory guard"
assert_contains README.md "uupd.timer"
assert_contains README.md "kde-baloo.service"
assert_contains files/system_files/10-raptor-journal-size.conf "SystemMaxUse=200M"
assert_contains files/system_files/10-raptor-timeouts.conf "DefaultTimeoutStartSec=120s"
assert_contains files/system_files/10-raptor-timeouts.conf "DefaultTimeoutStopSec=30s"
# Plasma-only installers must NOT run on the Xfce image.
assert_not_contains recipes/recipe-xfce.yml "raptor-hud/install.sh"
assert_not_contains recipes/recipe-xfce.yml "raptor-dolphin-stability/install.sh"
assert_not_contains recipes/recipe-xfce.yml "raptor-flightdeck"
assert_not_contains recipes/recipe-xfce.yml "raptor-flightdeck-plasmarc"
# Wine stays in the app picker, not the base image, on Xfce too.
assert_not_contains recipes/recipe-xfce.yml "- wine"
assert_not_contains recipes/recipe-xfce.yml "- wine-mono"
assert_not_contains recipes/recipe-xfce.yml "- umu-launcher"
# OOM stays off for gaming on Xfce; DrKonqi is KDE-only, so there is no
# DrKonqi mask on the Xfce image (nothing to suppress).
assert_contains recipes/recipe-xfce.yml "- systemd-oomd.service"
assert_contains recipes/recipe-xfce.yml "- systemd-oomd.socket"
assert_not_contains recipes/recipe-xfce.yml "drkonqi"
# The Xfce scripts exist (the first script module is not covered by the
# recipe-reference loop above, so check the files directly).
test -f files/scripts/raptor-xfce-plasma-removal/install.sh
test -f files/scripts/raptor-xfce-setup/install.sh
# Plasma removal is tolerant: every package is checked with rpm -q first,
# and a failed batch falls back to one-by-one removal.
assert_contains files/scripts/raptor-xfce-plasma-removal/install.sh 'rpm -q "$pkg"'
assert_contains files/scripts/raptor-xfce-plasma-removal/install.sh "plasma-desktop"
assert_contains files/scripts/raptor-xfce-plasma-removal/install.sh "dolphin"
assert_contains files/scripts/raptor-xfce-plasma-removal/install.sh "kwin"
# Xfce setup removes the Plasma session files and requires the Xfce one.
assert_contains files/scripts/raptor-xfce-setup/install.sh "rm -f /usr/share/xsessions/plasma.desktop"
assert_contains files/scripts/raptor-xfce-setup/install.sh "/usr/share/xsessions/xfce.desktop"
# Xfce compatibility (2026-12-01 audit): the first-boot service needs an
# Xfce autostart entry, since xfce4-session never raises
# graphical-session.target; file-roller backs the Thunar archive plugin;
# xfconf-query is what Raptor Wallpaper uses to set the backdrop.
assert_contains recipes/recipe-xfce.yml "raptor-firstboot-autostart.desktop"
assert_contains recipes/recipe-xfce.yml "- file-roller"
assert_contains recipes/recipe-xfce.yml "- xfconf"
assert_contains recipes/recipe-xfce.yml "- raptor-xfce-theme/install.sh"
test -f files/system_files/raptor-firstboot-autostart.desktop
test -f files/scripts/raptor-xfce-theme/install.sh
# The RaptorOS-GTK theme is applied on first login, not just installed.
assert_contains recipes/recipe-xfce.yml "raptor-xfce-theme-apply.desktop"
test -f files/system_files/raptor-xfce-theme-apply.desktop
assert_contains files/system_files/raptor-xfce-theme-apply.desktop "OnlyShowIn=XFCE;"
assert_contains files/scripts/raptor-xfce-theme/install.sh "raptor-xfce-theme-apply.sh"
# GNOME Disks is the Xfce port of the Plasma image's kde-partitionmanager.
assert_contains recipes/recipe-xfce.yml "- gnome-disk-utility"
assert_contains files/system_files/raptor-firstboot-autostart.desktop "OnlyShowIn=XFCE;"
assert_contains files/system_files/raptor-firstboot-autostart.desktop "systemctl --user start raptor-firstboot.service"
assert_not_contains files/system_files/raptor-firstboot.service "plasma-plasmashell"
# Vesktop must not be forced onto Wayland on an X11-only image: the picker
# gates the Wayland flags on the session type, and the build-time override
# is skipped when the Xfce session file exists.
assert_contains files/system_files/raptor-app-choice.sh 'XDG_SESSION_TYPE'
assert_contains files/scripts/raptor-gaming/install.sh "/usr/share/xsessions/xfce.desktop"
# The picker offers disk tools (the Plasma image ships them as base apps).
assert_contains files/system_files/raptor-app-catalog.sh "org.gnome.DiskUtility"
assert_contains files/system_files/raptor-app-catalog.sh "rpm:gparted"
# Wallpaper sets the backdrop on Xfce through xfconf now.
assert_contains files/scripts/raptor-wallpaper-manager/install.sh "xfconf-query"
assert_contains files/scripts/raptor-wallpaper-manager/install.sh "xfce4-desktop"
# The prefix manager is now the unified GTK Raptor Proton Tools app, so it no
# longer needs kdialog. Installer registration still uses zenity when present.
assert_contains files/scripts/raptor-wine/install.sh 'exec /usr/bin/raptor-proton-tools "$@"'
assert_contains files/scripts/raptor-wine/install.sh 'command -v zenity >/dev/null 2>&1 || exit 0'
assert_not_contains files/scripts/raptor-wine/install.sh "KDialog is required"
# The HUD theme and menu category ship on Xfce via the theme installer.
assert_contains files/scripts/raptor-xfce-theme/install.sh "RaptorOS-GTK"
assert_contains files/scripts/raptor-xfce-theme/install.sh "raptor-os.menu"
# Xfce porting (2026-12-01): the incompatible items, ported to Xfce's own
# format. Right-click Wine/Proton entries ship as Thunar custom actions;
# the power profiles as xfce4-power-manager defaults; the HUD terminal
# profile and panel layout as Xfce defaults; the Wallpaper lock-screen
# button and the GameMode compositor toggle work on Xfce now.
assert_contains recipes/recipe-xfce.yml "raptor-xfce-thunar-actions/install.sh"
assert_contains recipes/recipe-xfce.yml "xfce4-power-manager.xml"
assert_contains recipes/recipe-xfce.yml "xfce4-terminalrc"
assert_contains recipes/recipe-xfce.yml "xfce4-panel.xml"
test -f files/scripts/raptor-xfce-thunar-actions/install.sh
test -f files/system_files/xfce4-power-manager.xml
test -f files/system_files/xfce4-terminalrc
test -f files/system_files/xfce4-panel.xml
assert_contains files/scripts/raptor-xfce-thunar-actions/install.sh "/etc/xdg/Thunar/uca.xml"
assert_contains files/scripts/raptor-xfce-thunar-actions/install.sh "raptor-wine-open %F"
assert_contains files/scripts/raptor-xfce-thunar-actions/install.sh "raptor-proton-open %F"
assert_contains files/system_files/xfce4-power-manager.xml "lid-action-on-battery"
assert_contains files/system_files/xfce4-power-manager.xml "critical-power-action"
assert_contains files/system_files/xfce4-terminalrc "JetBrains Mono 11"
assert_contains files/system_files/xfce4-terminalrc "ColorPalette="
assert_contains files/system_files/xfce4-panel.xml "whiskermenu"
assert_contains files/system_files/xfce4-panel.xml "tasklist"
assert_contains files/scripts/raptor-wallpaper-manager/install.sh "On Xfce the lock screen shows the desktop wallpaper"
assert_contains files/scripts/raptor-cortex/install.sh "use_compositing"
# Windows-like windowing, ported to xfwm4 (2026-12-01, third follow-up):
# the title-bar buttons, snapping, drag-to-tile, click to focus,
# double-click to maximize, and maximized windows keeping their title
# bar, plus double-click to open in Thunar.
assert_contains recipes/recipe-xfce.yml "xfwm4.xml"
assert_contains recipes/recipe-xfce.yml "thunar.xml"
test -f files/system_files/xfwm4.xml
test -f files/system_files/thunar.xml
assert_contains files/system_files/xfwm4.xml 'name="button_layout" type="string" value="O|HMC"'
assert_contains files/system_files/xfwm4.xml 'name="snap_to_border" type="bool" value="true"'
assert_contains files/system_files/xfwm4.xml 'name="snap_to_windows" type="bool" value="true"'
assert_contains files/system_files/xfwm4.xml 'name="snap_width" type="int" value="10"'
assert_contains files/system_files/xfwm4.xml 'name="tile_on_move" type="bool" value="true"'
assert_contains files/system_files/xfwm4.xml 'name="click_to_focus" type="bool" value="true"'
assert_contains files/system_files/xfwm4.xml 'name="double_click_action" type="string" value="maximize"'
assert_contains files/system_files/xfwm4.xml 'name="borderless_maximize" type="bool" value="false"'
assert_contains files/system_files/xfwm4.xml 'name="titleless_maximize" type="bool" value="false"'
assert_contains files/system_files/thunar.xml 'name="misc-single-click" type="bool" value="false"'
# The image build covers both recipes through a matrix: Plasma builds
# recipe.yml as raptor-os, Xfce builds recipe-xfce.yml as raptor-os-xfce,
# each with its own image tag and the same quality gates.
assert_contains .github/workflows/build-images.yml "name: Build Raptor OS"
assert_contains .github/workflows/build-images.yml "recipe: recipe.yml"
assert_contains .github/workflows/build-images.yml "image: raptor-os"
assert_contains .github/workflows/build-images.yml "recipe: recipe-xfce.yml"
assert_contains .github/workflows/build-images.yml "image: raptor-os-xfce"
assert_contains .github/workflows/build-images.yml 'cargo build --release --workspace --manifest-path files/scripts/raptor-music/Cargo.toml'
assert_contains .github/workflows/build-images.yml 'cargo test --workspace --manifest-path files/scripts/raptor-music/Cargo.toml'
assert_contains .github/workflows/build-images.yml "Verify the apps inside the published image"
assert_contains .github/workflows/build-images.yml "/usr/bin/raptor-music"
# The split image builds and the one-time cosign bootstrap are gone.
test ! -e .github/workflows/build.yml
test ! -e .github/workflows/build-plasma.yml
test ! -e .github/workflows/build-xfce.yml
test ! -e .github/workflows/cosign.yml
# Changelog and README carry the Xfce image.
assert_contains changelog.md "### Raptor OS (Xfce), the old-PC image"
assert_contains README.md "The Xfce image is the 4 GB low-memory option"
assert_contains README.md "Build Raptor OS"
assert_contains README.md "raptor-os-xfce"
echo "Raptor OS (Xfce) checks passed."

echo "=== Checking Raptor Music playback diagnostics and queue progression ==="
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'track.artists.join(", ")'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'track.album.clone().unwrap_or_default()'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'if let Some(ui) = ui_weak.upgrade()'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'Use the same routing as one-tap playback'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'play_track_now('
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'manual_stopped_for_poll.store(false, Ordering::Release)'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'PlaybackFailed { session_token, error_message }'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'Playback failed: {}'

echo "=== Checking removed catalogue hand-offs ==="
# MusicBrainz, Apple Music, Jamendo and TIDAL were deleted from playable
# search and from the player. Old library rows that still name them are
# refused in the app, and the remaining services must not hand playback off
# to a browser.
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'fn is_removed_catalogue'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'old_provider_rows_still_deserialize_and_are_refused'
assert_not_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'musicbrainz_web_url'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'This result has no audio that Raptor Music can play'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'Start song radio'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'action == "radio"'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'Remove from queue'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'action == "remove"'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'spotify_web_login'

echo "=== Checking successful-playback listening history ==="
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'remember_recent_track(&db_l, track_id)'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'refresh_home_sections(&ui, &db_for_recent_refresh)'

echo "=== Checking Discord RPC client compatibility ==="
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'fn read_discord_response'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'write_discord_frame(stream, 4, &payload)'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'discord_rpc_automatically_answers_ping_during_handshake'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'Could not start Discord RPC handshake at {}'

echo "=== Checking Discord Rich Presence setup shortcut ==="
echo "=== Checking song options fit and play-now queue refresh ==="
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint "width: min(430px, parent.width - 28px);"
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint "height: min(600px, parent.height - 28px);"
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'refresh_queue_list(&ui, &db_for_track_menu)'

assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'Button { text: "Save & test";'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'discord_developer_portal'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'https://discord.com/developers/applications'

echo "=== Checking persistent completed-update history ==="
assert_contains files/scripts/raptor-update/install.sh 'UPDATE_HISTORY_FILE = os.path.join(UPDATE_HISTORY_DIR, "history.log")'
assert_contains files/scripts/raptor-update/install.sh 'def append_update_history(outcome, details):'
assert_contains files/scripts/raptor-update/install.sh 'os.replace(temporary, UPDATE_HISTORY_FILE)'
assert_contains files/scripts/raptor-update/install.sh 'Update History'
assert_contains files/scripts/raptor-update/install.sh 'def on_update_history_clicked(self, _btn):'
assert_contains files/scripts/raptor-update/install.sh 'def _record_update_history(self, outcome, extra_text=""):'
assert_contains files/scripts/raptor-update/install.sh 'System update staged, reboot required'
assert_contains files/scripts/raptor-update/install.sh 'self.on_update_history_clicked(None)'
assert_contains files/scripts/raptor-update/install.sh 'Flatpak update completed'

echo "=== Checking the Update Manager changelog panel ==="
assert_contains files/scripts/raptor-update/install.sh 'def read_cached_changelog():'
assert_contains files/scripts/raptor-update/install.sh 'def fetch_changelog():'
assert_contains files/scripts/raptor-update/install.sh 'raw.githubusercontent.com/Cerberus9-dev/Raptor-OS-Home-Edition/refs/heads/main/changelog.md'
assert_contains files/scripts/raptor-update/install.sh 'Adw.PreferencesGroup(title="Changelog")'
assert_contains files/scripts/raptor-update/install.sh 'threading.Thread(target=self._load_changelog, daemon=True).start()'
assert_contains files/scripts/raptor-update/install.sh 'https://github.com/Cerberus9-dev/Raptor-OS-Home-Edition/blob/main/changelog.md'

echo "=== Checking XFCE akmods build patch is removed before image publication ==="
test -f files/scripts/raptor-build-akmods/restore.sh
bash -n files/scripts/raptor-build-akmods/restore.sh
assert_contains files/scripts/raptor-build-akmods/restore.sh 'cp -p "$BACKUP" "$AKMODSBUILD"'
assert_contains files/scripts/raptor-build-akmods/restore.sh 'rm -f "$BACKUP"'
akmods_fixture="$(mktemp)"
akmods_backup="${akmods_fixture}.original"
cat > "$akmods_fixture" <<'AKMODS_FIXTURE'
#!/bin/bash
if [[ -w /var ]] ; then
    echo "ERROR: Not to be used as root" >&2
    exit 1
fi
exec "$@"
AKMODS_FIXTURE
cp -p "$akmods_fixture" "$akmods_backup"
grep -q '\[\[ -w /var \]\]' "$akmods_fixture"
sed -i '/if \[\[ -w \/var \]\] ; then/,/^[[:space:]]*fi$/d' "$akmods_fixture"
! grep -q '\[\[ -w /var \]\]' "$akmods_fixture"
cp -p "$akmods_backup" "$akmods_fixture"
rm -f "$akmods_backup"
cmp -s "$akmods_fixture" <(printf '%s\n' '#!/bin/bash' 'if [[ -w /var ]] ; then' '    echo "ERROR: Not to be used as root" >&2' '    exit 1' 'fi' 'exec "$@"')
rm -f "$akmods_fixture"

assert_contains recipes/recipe-xfce.yml "- raptor-build-akmods/restore.sh"
python3 - <<'PY'
from pathlib import Path
recipe = Path("recipes/recipe-xfce.yml").read_text()
patch = recipe.index("\n      - raptor-build-akmods/install.sh")
driver = recipe.index("\n        - akmod-nvidia-470xx", patch)
restore = recipe.index("\n      - raptor-build-akmods/restore.sh", driver)
assert patch < driver < restore, "temporary akmodsbuild patch must be restored after the driver transaction"
PY
echo "=== Checking Discord RPC connection status feedback ==="
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'ui: &slint::Weak<MainWindow>'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'Rich Presence is waiting: {error}'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'Connected to a compatible Discord client.'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'ui.set_discord_presence_status(status.into())'

assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'Button { text: "Save & test";'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'Button { text: "Turn off";'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'Connect YouTube Music'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'on_reset_discord_presence_clicked'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/src/main.rs 'discord_presence_preview'

echo "=== Checking the image package-removal policy ==="
# dnf resolves a removal across the dependency graph. Removing podman took
# bootc and rpm-ostree with it, so the kargs module aborted, and removing gcc
# or make took kernel-devel and kernel-devel-matched, which the base cannot
# reinstall because its dnf excludes kernel packages (the Xfce akmods install
# then failed to resolve). Keep them out of the removal list and keep the
# post-removal guard in both scripts that remove packages.
removal_script=files/scripts/raptor-remove-packages/install.sh
plasma_removal_script=files/scripts/raptor-xfce-plasma-removal/install.sh
for script in "$removal_script" "$plasma_removal_script"; do
    assert_contains "$script" "REQUIRED_AFTER_REMOVAL=(bootc rpm-ostree kernel-devel kernel-devel-matched)"
done
assert_contains "$removal_script" 'ERROR: $required disappeared during package removal'
assert_contains "$plasma_removal_script" 'ERROR: $required disappeared during Plasma removal'
python3 - "$removal_script" <<'PY'
import re
import sys
from pathlib import Path

text = Path(sys.argv[1]).read_text()
block = re.search(r"^REMOVE=\((.*?)^\)", text, re.S | re.M)
assert block, "REMOVE array missing from the removal script"
entries = {line.strip() for line in block.group(1).splitlines() if line.strip()}
protected = {"podman", "gcc", "make"}
overlap = entries & protected
assert not overlap, f"protected packages must not be removed: {sorted(overlap)}"
assert "podman-compose" in entries, "podman-compose should still be removed"
assert "tuned" in entries, "tuned should be removed when present"
PY
echo "=== Checking Wi-Fi weak links, Bluetooth duplicates and headset audio ==="
hardware_sh=files/scripts/raptor-hardware-fixes/install.sh
# Wi-Fi: a known profile is activated by name when the device reconnect does not
# happen by itself, and 802.11 power save is only dropped while a link is weak.
assert_contains "$hardware_sh" 'connect_known()'
assert_contains "$hardware_sh" 'activating the saved profile'
assert_contains "$hardware_sh" 'connect_known && return 0'
assert_contains "$hardware_sh" 'level1 "$dev" || connect_known'
assert_contains "$hardware_sh" 'tune_power_save()'
assert_contains "$hardware_sh" 'the link has been weak'
assert_contains "$hardware_sh" 'Wi-Fi power save back on'
assert_contains "$hardware_sh" 'tune_power_save "$dev"'
# Bluetooth: duplicate records are pruned, and the friendly adapter alias is
# re-applied from the minute timer so a controller never keeps showing hci0.
assert_contains "$hardware_sh" "cat << 'BTPRUNE' > /usr/lib/raptor/bt-prune"
assert_contains "$hardware_sh" 'removed the stale duplicate record'
assert_contains "$hardware_sh" 'has_keys '
assert_contains "$hardware_sh" 'ExecStart=-/usr/lib/raptor/bt-name'
assert_contains "$hardware_sh" 'ExecStart=-/usr/lib/raptor/bt-prune'
assert_contains "$hardware_sh" "cat << 'BTAUDIO' > /usr/lib/raptor/bt-audio-profile"
assert_contains "$hardware_sh" 'systemctl --global enable raptor-bt-audio-profile.timer'
# Resume: the pre-suspend sample is taken after NetworkManager has already
# dropped the link, so the hook falls back to the last time the link was seen;
# a resume with no record at all only activates a saved network in range.
assert_contains "$hardware_sh" 'date +%s > "$STATE_DIR/wifi-last-connected"'
assert_contains "$hardware_sh" 'no pre-suspend record; trying a saved network in range'
assert_contains "$hardware_sh" 'Count consecutive minutes'
# Bluetooth resume: the controller gets a bounded wait per step, a controller
# that answers is never reset, and the USB device is re-enumerated as a last
# resort. The health check must accept the indented Powered line.
assert_contains "$hardware_sh" 'wait_healthy()'
assert_contains "$hardware_sh" 're-enumerating the Bluetooth USB device'
assert_contains "$hardware_sh" 'recovered at L4'
assert_contains "$hardware_sh" '^[[:space:]]*Powered: yes$'
assert_contains "$hardware_sh" 'RAPTOR_BT_SLEEP'
# Headset audio: a move that does not stick, or a failed A2DP transport, ends in
# one rate-limited reconnect, the manual workaround.
assert_contains "$hardware_sh" 'reconnected after'
assert_contains "$hardware_sh" 'could not be reconnected'
assert_contains "$hardware_sh" 'def is_capture'
assert_contains "$hardware_sh" 'L4 could not re-bind the Bluetooth USB device'
assert_contains "$hardware_sh" 'finished re-binding the Bluetooth USB device'
assert_contains "$hardware_sh" 'connection.autoconnect'
assert_contains "$hardware_sh" 'errored_bluez_sink'
assert_contains "$hardware_sh" 'RAPTOR_BLUETOOTHCTL'
# Bluetooth microphone and connection helper (2026-12-06): the desktop does not
# explain a missing mic profile or a failed connect, so this tool reports what
# BlueZ and PipeWire actually say and gives the step that fixes each failure.
assert_contains "$hardware_sh" "cat << 'BTFIX' > /usr/bin/raptor-bt-fix"
assert_contains "$hardware_sh" 'chmod 0755 /usr/bin/raptor-bt-fix'
assert_contains "$hardware_sh" 'for wanted in ("headset-head-unit-msbc", "headset-head-unit")'
assert_contains "$hardware_sh" 'def is_duplex'
# The tool stays small: diagnose and connect only, with no manual profile or
# repair flows and no state files of their own.
assert_not_contains "$hardware_sh" 'def repair'
assert_not_contains "$hardware_sh" 'def switch_profile'
assert_not_contains "$hardware_sh" 'def pick_stereo'
assert_not_contains "$hardware_sh" 'bt-audio-manual'
assert_not_contains "$hardware_sh" 'bt-audio-capture-seen'
assert_not_contains "$hardware_sh" 'raptor-bt-fix mic'
assert_contains "$hardware_sh" 'def explain_failure'
assert_contains files/system_files/99-raptor-wireplumber-alsa.conf 'monitor.bluez.properties'
assert_contains files/system_files/99-raptor-wireplumber-alsa.conf 'bluez5.codecs             = [ ldac aac sbc_xq sbc ]'
assert_contains files/system_files/99-raptor-wireplumber-alsa.conf 'bluez5.enable-hw-volume   = true'
# The power-save default stays user-controlled: the weak-link handling above is
# runtime-only and must never turn into a global NetworkManager setting.
assert_not_contains files/system_files/91-raptor-network.conf 'wifi.powersave=2'

wifi_tmp="$(mktemp --suffix=.sh)"
bt_recover_tmp="$(mktemp --suffix=.sh)"
bt_prune_tmp="$(mktemp --suffix=.sh)"
audio_tmp="$(mktemp --suffix=.py)"
btfix_tmp="$(mktemp --suffix=.py)"
awk "/^cat << 'WIFI' > \/usr\/lib\/raptor\/wifi-recover$/ { inside=1; next } /^WIFI$/ && inside { exit } inside { print }" "$hardware_sh" > "$wifi_tmp"
awk "/^cat << 'BT' > \/usr\/lib\/raptor\/bt-recover$/ { inside=1; next } /^BT$/ && inside { exit } inside { print }" "$hardware_sh" > "$bt_recover_tmp"
awk "/^cat << 'BTPRUNE' > \/usr\/lib\/raptor\/bt-prune$/ { inside=1; next } /^BTPRUNE$/ && inside { exit } inside { print }" "$hardware_sh" > "$bt_prune_tmp"
awk "/^cat << 'BTAUDIO' > \/usr\/lib\/raptor\/bt-audio-profile$/ { inside=1; next } /^BTAUDIO$/ && inside { exit } inside { print }" "$hardware_sh" > "$audio_tmp"
awk "/^cat << 'BTFIX' > \/usr\/bin\/raptor-bt-fix$/ { inside=1; next } /^BTFIX$/ && inside { exit } inside { print }" "$hardware_sh" > "$btfix_tmp"
test -s "$wifi_tmp"; test -s "$bt_recover_tmp"; test -s "$bt_prune_tmp"; test -s "$audio_tmp"; test -s "$btfix_tmp"
bash -n "$wifi_tmp"
bash -n "$bt_recover_tmp"
bash -n "$bt_prune_tmp"
python3 -c 'import ast, sys; ast.parse(open(sys.argv[1], encoding="utf-8").read())' "$audio_tmp"
python3 -c 'import ast, sys; ast.parse(open(sys.argv[1], encoding="utf-8").read())' "$btfix_tmp"

# Pre-suspend decision: a link that is connected right now, or that the watchdog
# saw within the last fifteen minutes, is expected after resume; an older link,
# or no record at all, is not.
wifi_pre="$(mktemp -d)"
mkdir -p "$wifi_pre/bin" "$wifi_pre/run"
cat > "$wifi_pre/bin/nmcli" <<'NMCLI'
#!/bin/sh
case "$*" in
  "general status") printf 'connected\n' ;;
  "-t -f DEVICE,TYPE device") printf 'wlan0:wifi\n' ;;
  "-t -g GENERAL.STATE device show wlan0") printf '%s\n' "${FAKE_WIFI_STATE:-30 (disconnected)}" ;;
esac
exit 0
NMCLI
chmod +x "$wifi_pre/bin/nmcli"
pre_state() {  # pre_state <fake-state> [marker-epoch]
    rm -f "$wifi_pre/run/wifi-was-connected" "$wifi_pre/run/wifi-last-connected"
    if [ -n "${2:-}" ]; then printf '%s\n' "$2" > "$wifi_pre/run/wifi-last-connected"; fi
    PATH="$wifi_pre/bin:$PATH" FAKE_WIFI_STATE="$1" RAPTOR_STATE_DIR="$wifi_pre/run" \
        bash "$wifi_tmp" pre >/dev/null 2>&1
    cat "$wifi_pre/run/wifi-was-connected"
}
test "$(pre_state '100 (connected)')" = yes
test "$(pre_state '30 (disconnected)' "$(date +%s)")" = yes
test "$(pre_state '30 (disconnected)' "$(( $(date +%s) - 7200 ))")" = no
test "$(pre_state '30 (disconnected)')" = no
rm -rf "$wifi_pre"

# Resume decision: with Wi-Fi in use before suspend the device reconnect is
# attempted; with Wi-Fi off before suspend the radio is left alone.
wifi_resume="$(mktemp -d)"
mkdir -p "$wifi_resume/bin" "$wifi_resume/run" "$wifi_resume/state"
cat > "$wifi_resume/bin/nmcli" <<'NMCLI'
#!/bin/sh
case "$*" in
  "general status") printf 'connected\n' ;;
  "-t -f DEVICE,TYPE device") printf 'wlan0:wifi\n' ;;
  "-t -g GENERAL.STATE device show wlan0")
    if [ -e "$WIFI_STATE/connected" ]; then printf '100 (connected)\n'; else printf '30 (disconnected)\n'; fi ;;
  "-t -f TYPE connection show") printf '802-11-wireless\n' ;;
  "radio wifi") printf 'enabled\n' ;;
  *"device connect wlan0"*) : > "$WIFI_STATE/connected" ;;
  *"connection up Friends"*) : > "$WIFI_STATE/connected" ;;
  "-t -f SSID device wifi list") printf 'Friends\n' ;;
  "-t -f NAME,TYPE connection show") printf 'Friends:802-11-wireless\n' ;;
  "-g 802-11-wireless.ssid connection show Friends") printf 'Friends\n' ;;
  "-g connection.autoconnect connection show Friends")
    cat "$WIFI_STATE/autoconnect" 2>/dev/null || printf 'yes\n' ;;
esac
exit 0
NMCLI
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> %s\n' "$wifi_resume/log" > "$wifi_resume/bin/logger"
chmod +x "$wifi_resume/bin"/*
wifi_resume_run() {
    PATH="$wifi_resume/bin:$PATH" WIFI_STATE="$wifi_resume/state" \
        RAPTOR_STATE_DIR="$wifi_resume/run" RAPTOR_WIFI_SETTLE=0 \
        bash "$wifi_tmp" resume >/dev/null 2>&1 || true
}
printf 'yes\n' > "$wifi_resume/run/wifi-was-connected"
wifi_resume_run
grep -Fq 'resume: wlan0 reconnected' "$wifi_resume/log"
test -e "$wifi_resume/state/connected"
rm -f "$wifi_resume/state/connected"
: > "$wifi_resume/log"
printf 'no\n' > "$wifi_resume/run/wifi-was-connected"
wifi_resume_run
grep -Fq 'not touching it' "$wifi_resume/log"
test ! -e "$wifi_resume/state/connected"
# No record at all: a saved network that is in range is tried, nothing else.
rm -f "$wifi_resume/state/connected" "$wifi_resume/run/wifi-was-connected"
: > "$wifi_resume/log"
wifi_resume_run
grep -Fq 'no pre-suspend record' "$wifi_resume/log"
grep -Fq 'resume: wlan0 reconnected' "$wifi_resume/log"
test -e "$wifi_resume/state/connected"
# A profile that is not allowed to come up on its own stays down.
printf 'no\n' > "$wifi_resume/state/autoconnect"
rm -f "$wifi_resume/state/connected" "$wifi_resume/run/wifi-was-connected"
: > "$wifi_resume/log"
wifi_resume_run
grep -Fq 'no pre-suspend record' "$wifi_resume/log"
test ! -e "$wifi_resume/state/connected"
rm -rf "$wifi_resume"

# Duplicate pruning: an empty record that shares a paired device's name is
# removed only when that paired device is currently connected and the empty
# record is genuinely stale (>2h); an empty record with its own name, and a
# RECENT empty duplicate (a device that may be reconnecting), are kept.
bt_store="$(mktemp -d)"
mkdir -p "$bt_store/bin" "$bt_store/AA:BB:CC:DD:EE:FF/11:22:33:44:55:66" \
         "$bt_store/AA:BB:CC:DD:EE:FF/11:22:33:44:55:77" \
         "$bt_store/AA:BB:CC:DD:EE:FF/11:22:33:44:55:88"
printf '[LinkKey]\nKey=abc\nName=Headset\n' > "$bt_store/AA:BB:CC:DD:EE:FF/11:22:33:44:55:66/info"
printf 'Name=Headset\n' > "$bt_store/AA:BB:CC:DD:EE:FF/11:22:33:44:55:77/info"
printf '\\nName=Keyboard\n' > "$bt_store/AA:BB:CC:DD:EE:FF/11:22:33:44:55:88/info"
touch -d '2 hours ago' "$bt_store/AA:BB:CC:DD:EE:FF/11:22:33:44:55:77/info" \
      "$bt_store/AA:BB:CC:DD:EE:FF/11:22:33:44:55:88/info"
# Device 66 is the connected paired device; device 77 is a stale duplicate
# and is pruned; device 88 has its own name and is kept.
cat > "$bt_store/bin/bluetoothctl" <<'BTCTL'
#!/bin/sh
if [ "$1" = "devices" ] && [ "$2" = "Connected" ]; then
  echo "Device 11:22:33:44:55:66"
fi
exit 0
BTCTL
chmod +x "$bt_store/bin/bluetoothctl"
PATH="$bt_store/bin:$PATH" RAPTOR_BT_STORE="$bt_store" bash "$bt_prune_tmp"
test ! -e "$bt_store/AA:BB:CC:DD:EE:FF/11:22:33:44:55:77"
test -e "$bt_store/AA:BB:CC:DD:EE:FF/11:22:33:44:55:66/info"
test -e "$bt_store/AA:BB:CC:DD:EE:FF/11:22:33:44:55:88"
# A RECENT empty duplicate of a connected device must be kept (reconnecting).
bt_recent="$(mktemp -d)"
mkdir -p "$bt_recent/AA:BB:CC:DD:EE:FF/11:22:33:44:55:66" \
         "$bt_recent/AA:BB:CC:DD:EE:FF/11:22:33:44:55:77"
printf '[LinkKey]\nKey=abc\nName=Headset\n' > "$bt_recent/AA:BB:CC:DD:EE:FF/11:22:33:44:55:66/info"
printf 'Name=Headset\n' > "$bt_recent/AA:BB:CC:DD:EE:FF/11:22:33:44:55:77/info"
touch "$bt_recent/AA:BB:CC:DD:EE:FF/11:22:33:44:55:77/info"
PATH="$bt_store/bin:$PATH" RAPTOR_BT_STORE="$bt_recent" bash "$bt_prune_tmp"
test -e "$bt_recent/AA:BB:CC:DD:EE:FF/11:22:33:44:55:77"
rm -rf "$bt_store" "$bt_recent"

# Headset audio: a card stuck on the phone profile is returned to A2DP while
# media plays, and never while something is capturing from the mic.
python3 - "$audio_tmp" <<'PY'
import json
import os
import subprocess
import sys
import tempfile

script = sys.argv[1]


def card(profile="headset-head-unit", api="bluez5",
         name="bluez_card.AA_BB_CC"):
    return {
        "id": 52,
        "type": "PipeWire:Interface:Device",
        "info": {
            "props": {
                "media.class": "Audio/Device",
                "device.api": api,
                "device.name": name,
                "device.profile.name": profile,
            },
            "params": {"EnumProfile": [
                {"index": 0, "name": "off"},
                {"index": 1, "name": "a2dp-sink"},
                {"index": 2, "name": "headset-head-unit"},
            ]},
        },
    }


def real_card(profile="headset-head-unit",
              name="bluez_card.09_3B_66_44_C5_23"):
    """Live-shaped card: the device node says off, the sink node is truth."""
    mac = "09:3B:66:44:C5:23"
    return [
        {"id": 52, "type": "PipeWire:Interface:Device",
         "info": {
             "props": {
                 "media.class": "Audio/Device",
                 "device.api": "bluez5",
                 "device.name": name,
                 "api.bluez5.address": mac,
                 "bluez5.profile": "off",
             },
             "params": {"EnumProfile": [
                 {"index": 0, "name": "off"},
                 {"index": 1, "name": "a2dp-sink"},
                 {"index": 2, "name": "headset-head-unit"},
             ]},
         }},
        {"id": 53, "type": "PipeWire:Interface:Node",
         "info": {
             "state": "running",
             "props": {
                 "media.class": "Audio/Sink",
                 "node.name": f"bluez_output.{mac.replace(':','_')}.1",
                 "api.bluez5.address": mac,
                 "api.bluez5.profile": profile,
             },
         }},
    ]


playback = {"id": 40, "type": "PipeWire:Interface:Node",
            "info": {"state": "running",
                     "props": {"media.class": "Stream/Output/Audio"}}}
capture = {"id": 41, "type": "PipeWire:Interface:Node",
           "info": {"state": "running",
                    "props": {"media.class": "Stream/Input/Audio"}}}


def run(objects, state=None, output=False, connect_ok=True, wpctl_fail=False):
    with tempfile.TemporaryDirectory() as directory:
        dump = os.path.join(directory, "pw-dump")
        calls = os.path.join(directory, "wpctl-calls")
        with open(dump, "w", encoding="utf-8") as handle:
            handle.write("#!/bin/sh\ncat <<'JSON'\n%s\nJSON\n" % json.dumps(objects))
        os.chmod(dump, 0o755)
        wpctl = os.path.join(directory, "wpctl")
        with open(wpctl, "w", encoding="utf-8") as handle:
            handle.write("#!/bin/sh\nprintf '%%s\\n' \"$*\" >> %s\n" % calls)
            handle.write("exit 1\n" if wpctl_fail else "exit 0\n")
        os.chmod(wpctl, 0o755)
        btctl = os.path.join(directory, "bluetoothctl")
        with open(btctl, "w", encoding="utf-8") as handle:
            handle.write("#!/bin/sh\nprintf '%%s\\n' \"$*\" >> %s\n" % calls)
            handle.write("[ \"$1\" = info ] && printf '  Connected: yes\\n'\n")
            if not connect_ok:
                handle.write("[ \"$1\" = connect ] && exit 1\n")
            handle.write("exit 0\n")
        os.chmod(btctl, 0o755)
        environment = dict(os.environ, RAPTOR_PW_DUMP=dump, RAPTOR_WPCTL=wpctl,
                           RAPTOR_BLUETOOTHCTL=btctl,
                           RAPTOR_STATE_DIR=state or os.path.join(directory, "run"))
        result = subprocess.run([sys.executable, script], env=environment,
                                capture_output=True, text=True, timeout=30)
        assert result.returncode == 0, result.stderr
        if output:
            return result.stdout
        if not os.path.exists(calls):
            return ""
        with open(calls, encoding="utf-8") as handle:
            return handle.read()


assert run([playback, card()]) == "set-profile 52 1\n", run([playback, card()])
assert run([playback, capture, card()]) == ""
assert run([card()]) == "set-profile 52 1\n", run([card()])  # connected on the phone profile: fixed before anything plays
assert run([playback, card(profile="a2dp-sink")]) == ""
assert run([playback, card(api="alsa",
                          name="alsa_card.pci-0000_00_1f.3")]) == ""
# A bluez card that reports no device.api at all is still handled by name.
assert run([playback, card(api="")]) == "set-profile 52 1\n"
# The live card's device node can say bluez5.profile="off" while a healthy
# sink is already on A2DP; the timer must not switch or reconnect it.
assert run([playback, *real_card(profile="a2dp-sink")]) == ""
# When the sink really is on the headset profile, the timer still moves it.
assert run([playback, *real_card(profile="headset-head-unit")]) == "set-profile 52 1\n"

# Escalation: when the move back to A2DP does not stick, the headset is
# disconnected and connected once, the workaround a person does by hand, and
# not again for ten minutes.
mac = "09:3B:66:44:C5:23"
broken = card(name="bluez_card.09_3B_66_44_C5_23")
with tempfile.TemporaryDirectory() as state:
    assert run([playback, broken], state=state) == "set-profile 52 1\n"
    calls = run([playback, broken], state=state)
    assert "set-profile 52 1" in calls, calls
    assert f"disconnect {mac}" in calls and f"connect {mac}" in calls, calls
    again = run([playback, broken], state=state)
    assert "disconnect" not in again, again

# A muted or paused capture still owns the mic: moving the card would leave the
# next recording without one.
paused_capture = {"id": 42, "type": "PipeWire:Interface:Node",
                  "info": {"state": "idle",
                           "props": {"media.class": "Stream/Input/Audio"}}}
assert run([playback, paused_capture, card()]) == ""

# A refused switch is named and still counted, so the two-strike reconnect runs.
with tempfile.TemporaryDirectory() as state:
    out = run([playback, broken], state=state, output=True, wpctl_fail=True)
    assert "could not switch headset-head-unit to a2dp-sink" in out, out
    assert "-> a2dp-sink" not in out, out
    with open(os.path.join(state, "bt-audio-tries-" + mac),
              encoding="utf-8") as handle:
        assert handle.read().strip() == "1", "the failed switch did not arm the repair"
    calls = run([playback, broken], state=state, wpctl_fail=True)
    assert f"disconnect {mac}" in calls and f"connect {mac}" in calls, calls

# A reconnect that fails is not reported as a repair.
with tempfile.TemporaryDirectory() as state:
    run([playback, broken], state=state)
    out = run([playback, broken], state=state, output=True, connect_ok=False)
    assert "could not be reconnected" in out, out
    assert "reconnected after" not in out, out

# A failed A2DP transport is repaired the same way, from the sink node that
# PipeWire left in error state.
errored = {"id": 60, "type": "PipeWire:Interface:Node",
           "info": {"state": "error",
                    "props": {"media.class": "Audio/Sink",
                              "node.name": "bluez_output.09_3B_66_44_C5_23.1"}}}
with tempfile.TemporaryDirectory() as state:
    assert run([playback, errored], state=state) == ""
    calls = run([playback, errored], state=state)
    assert f"disconnect {mac}" in calls and f"connect {mac}" in calls, calls
    with tempfile.TemporaryDirectory() as other:
        assert "disconnect" not in run([playback, capture, errored], state=other)

# An errored sink that is not a Bluetooth one is none of its business.
alsa_error = {"id": 61, "type": "PipeWire:Interface:Node",
              "info": {"state": "error",
                       "props": {"media.class": "Audio/Sink",
                                 "node.name": "alsa_output.pci-0000_00_1f.3.analog-stereo"}}}
with tempfile.TemporaryDirectory() as state:
    assert run([playback, alsa_error], state=state) == ""
    assert "disconnect" not in run([playback, alsa_error], state=state)

print("Bluetooth audio profile recovery tests passed.")
PY

# Bluetooth microphone and connection helper: a headset that offers HFP gets a
# microphone profile (mSBC first), stereo goes back to A2DP, a connect is only
# reported as success when BlueZ says Connected, and a page timeout is named
# with the headset-side causes instead of being counted as a repair.
python3 - "$btfix_tmp" <<'PY'
import json
import os
import subprocess
import sys
import tempfile

script = sys.argv[1]

with tempfile.TemporaryDirectory() as root:
    state = os.path.join(root, "state")
    bindir = os.path.join(root, "bin")
    os.makedirs(state)
    os.makedirs(bindir)

    def write(name, text, mode=0o755):
        path = os.path.join(bindir, name)
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(text)
        os.chmod(path, mode)
        return path

    write("bluetoothctl", r'''#!/bin/sh
state="$FAKE_BT_STATE"
case "$1" in
  show) printf 'Controller AA:BB:CC:DD:EE:FF Raptor OS Bluetooth [default]\n\tPowered: yes\n' ;;
  devices) printf 'Device 11:22:33:44:55:66 Earbuds\nDevice 11:22:33:44:55:77 Turtle Beach Stealth\n' ;;
  info)
    mac="$2"
    if [ "$mac" = "11:22:33:44:55:77" ]; then name="Turtle Beach Stealth"; else name=Earbuds; fi
    paired=no
    if [ "$(cat "$state/paired" 2>/dev/null)" = "$mac" ]; then paired=yes; fi
    printf 'Device %s\n\tName: %s\n\tPaired: %s\n\tTrusted: yes\n' "$mac" "$name" "$paired"
    if [ "$(cat "$state/connected" 2>/dev/null)" = "$mac" ]; then
      printf '\tConnected: yes\n'
    else
      printf '\tConnected: no\n'
    fi ;;
  pair)
    printf '%s' "$2" > "$state/paired"
    printf 'Pairing successful\n' ;;
  connect)
    printf '%s\n' "$2" >> "$state/connect-calls"
    if [ -f "$state/fail" ]; then
      printf 'Failed to connect: org.bluez.Error.Failed %s\n' "$(cat "$state/fail")"
      exit 1
    fi
    printf '%s' "$2" > "$state/connected"
    printf 'Connection successful\n' ;;
  disconnect) rm -f "$state/connected" ;;
  trust|power) : ;;
esac
exit 0
''')

    write("pw-dump", r'''#!/usr/bin/env python3
import json
import os

state = os.environ["FAKE_BT_STATE"]
try:
    online = open(os.path.join(state, "profile"), encoding="utf-8").read().strip()
except OSError:
    online = "a2dp-sink"
if os.environ.get("FAKE_BT_EMPTY"):
    print("[]")
else:
    profiles = [
        {"index": 0, "name": "off", "description": "Off",
         "available": True},
        {"index": 1, "name": "a2dp-sink",
         "description": "High Fidelity Playback (A2DP Sink)",
         "available": True},
        {"index": 2, "name": "headset-head-unit-msbc",
         "description": "Headset Head Unit (HSP/HFP, codec mSBC)",
         "available": True},
    ]
    if os.environ.get("FAKE_BT_DUPLEX"):
        profiles.append({"index": 3, "name": "a2dp-duplex",
                         "description": "High Fidelity Duplex (A2DP)",
                         "available": True})
    print(json.dumps([{
        "id": 52,
        "type": "PipeWire:Interface:Device",
        "info": {
            "props": {
                "media.class": "Audio/Device",
                "device.api": "bluez5",
                "device.name": "bluez_card.11_22_33_44_55_66",
                "device.description": "Earbuds",
                "api.bluez5.address": "11:22:33:44:55:66",
                "device.profile.name": online,
            },
            "params": {"EnumProfile": profiles},
        },
    }]))
''')

    write("lsusb", r'''#!/bin/sh
if [ -f "$FAKE_BT_STATE/turtlebeach" ]; then
  printf 'Bus 001 Device 004: ID 24f0:0140 Turtle Beach Stealth 600\n'
fi
exit 0
''')
    write("rfkill", "#!/bin/sh\nprintf '0: hci0: Bluetooth\\n\\tSoft blocked: no\\n'\n")

    environment = dict(os.environ,
                       PATH=bindir + os.pathsep + os.environ["PATH"],
                       FAKE_BT_STATE=state)
    environment.pop("FAKE_BT_EMPTY", None)

    def call(*arguments, extra=None):
        env = dict(environment)
        if extra:
            env.update(extra)
        return subprocess.run([sys.executable, script, *arguments], env=env,
                              capture_output=True, text=True, timeout=30,
                              stdin=subprocess.DEVNULL)

    with open(os.path.join(state, "paired"), "w", encoding="utf-8") as handle:
        handle.write("11:22:33:44:55:66")

    # connect is only reported as working when PipeWire has an audio card.
    result = call("connect", "Earbuds")
    assert result.returncode == 0, result.stdout
    assert "Audio card:" in result.stdout, result.stdout
    # A BlueZ connection without a PipeWire card is not called working audio.
    os.remove(os.path.join(state, "connected"))
    result = call("connect", "Earbuds", extra={"FAKE_BT_EMPTY": "1"})
    assert result.returncode == 1, result.stdout
    assert "no audio card" in result.stdout, result.stdout
    # An unpaired device is paired first, then connected.
    os.remove(os.path.join(state, "paired"))
    os.remove(os.path.join(state, "connected"))
    result = call("connect", "Earbuds")
    assert result.returncode == 0, result.stdout
    assert "is not paired yet" in result.stdout, result.stdout
    assert "Audio card:" in result.stdout, result.stdout
    assert os.path.exists(os.path.join(state, "paired")), "pair was not called"
    # A page timeout is named with the headset-side causes, not as success.
    with open(os.path.join(state, "fail"), "w", encoding="utf-8") as handle:
        handle.write("Page Timeout")
    os.remove(os.path.join(state, "connected"))
    with open(os.path.join(state, "connect-calls"), "w", encoding="utf-8"):
        pass
    result = call("connect", "Turtle Beach")
    assert result.returncode == 1, result.stdout
    assert "did not connect" in result.stdout, result.stdout
    assert "connected to another device" in result.stdout, result.stdout
    with open(os.path.join(state, "connect-calls"), encoding="utf-8") as handle:
        assert len(handle.read().split()) == 2, "connect should be attempted twice"
    os.remove(os.path.join(state, "fail"))
    # diagnose reports the microphone profile, the adapter name without the
    # [default] marker, and a Turtle Beach USB device.
    with open(os.path.join(state, "turtlebeach"), "w", encoding="utf-8"):
        pass
    result = call("diagnose")
    assert result.returncode == 0, result.stderr
    assert "Raptor OS Bluetooth" in result.stdout, result.stdout
    assert "[default]" not in result.stdout, result.stdout
    assert "headset-head-unit-msbc" in result.stdout, result.stdout
    assert "24f0" in result.stdout, result.stdout
    assert "transmitter" in result.stdout, result.stdout
    # An active duplex profile is reported as already microphone-capable.
    with open(os.path.join(state, "profile"), "w", encoding="utf-8") as handle:
        handle.write("a2dp-duplex")
    result = call("diagnose", extra={"FAKE_BT_DUPLEX": "1"})
    assert result.returncode == 0, result.stderr
    assert "Microphone: active on the current profile." in result.stdout, result.stdout
    # No Bluetooth card is reported instead of guessed.
    result = call("diagnose", extra={"FAKE_BT_EMPTY": "1"})
    assert result.returncode == 0, result.stderr
    assert "no Bluetooth audio card" in result.stdout, result.stdout
    # A dongle-only Turtle Beach is not sent to Bluetooth pairing mode.
    result = call("connect", "Nonexistent")
    assert result.returncode == 1, result.stdout
    assert "use its transmitter" in result.stdout, result.stdout
    # The manual and repair flows are gone.
    result = call("mic")
    assert result.returncode == 2, result.stdout
    assert "Unknown command" in result.stdout, result.stdout
    result = call("repair", "Earbuds")
    assert result.returncode == 2, result.stdout
    assert "Unknown command" in result.stdout, result.stdout

print("Bluetooth diagnosis and connection helper tests passed.")
PY

# Bluetooth resume: the controller is given time to come back, a controller that
# answers is never reset, and one that does not is recovered by re-enumerating
# the USB device it sits on, or reported honestly when that cannot work.
bt_setup() {  # bt_setup <dir> [broken]  ("broken" makes bind unusable)
    local dir="$1"
    mkdir -p "$dir/bin" "$dir/run" \
             "$dir/sys/bus/usb/drivers/usb" "$dir/sys/bus/usb/drivers/btusb" \
             "$dir/sys/bus/usb/devices/1-14" \
             "$dir/sys/devices/pci0000:00/0000:00:14.0/usb1/1-14/1-14:1.0"
    : > "$dir/sys/bus/usb/drivers/usb/unbind"
    if [ "${2:-}" = broken ]; then
        mkdir -p "$dir/sys/bus/usb/drivers/usb/bind"
    else
        : > "$dir/sys/bus/usb/drivers/usb/bind"
    fi
    ln -s ../../../../devices/pci0000:00/0000:00:14.0/usb1/1-14/1-14:1.0 \
          "$dir/sys/bus/usb/drivers/btusb/1-14:1.0"
    cat > "$dir/bin/bluetoothctl" <<'BTCTL'
#!/bin/sh
case "$1" in
  show)
    if [ -f "$FAKE_USB_BIND" ] && [ -s "$FAKE_USB_BIND" ]; then
      printf 'Controller C8:94:02:4A:4D:4A REDACTED [default]\n\tPowered: yes\n'
    else
      printf 'No default controller available\n'
    fi ;;
esac
exit 0
BTCTL
    printf '#!/bin/sh\nexit 0\n' > "$dir/bin/systemctl"
    printf '#!/bin/sh\nexit 0\n' > "$dir/bin/modprobe"
    printf '#!/bin/sh\nexit 0\n' > "$dir/bin/rfkill"
    printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> %s\n' "$dir/log" > "$dir/bin/logger"
    chmod +x "$dir/bin"/*
    printf 'yes\n' > "$dir/run/bt-was-powered"
}
bt_run() {
    PATH="$1/bin:$PATH" FAKE_USB_BIND="$1/sys/bus/usb/drivers/usb/bind" \
        RAPTOR_SYSFS="$1/sys" RAPTOR_STATE_DIR="$1/run" RAPTOR_BT_SLEEP=0 \
        bash "$bt_recover_tmp" resume >/dev/null 2>&1 || true
}

bt_fake="$(mktemp -d)"
bt_setup "$bt_fake"
bt_run "$bt_fake"
grep -Fq 'recovered at L4' "$bt_fake/log"
test "$(cat "$bt_fake/sys/bus/usb/drivers/usb/bind")" = 1-14
# A controller that answers immediately is reported healthy and never reset.
: > "$bt_fake/log"
: > "$bt_fake/sys/bus/usb/drivers/usb/unbind"
bt_run "$bt_fake"
grep -Fq 'resume: Bluetooth healthy' "$bt_fake/log"
test -z "$(cat "$bt_fake/sys/bus/usb/drivers/usb/unbind")"
# A bind that cannot work is reported, not counted as a recovery.
bt_broken="$(mktemp -d)"
bt_setup "$bt_broken" broken
bt_run "$bt_broken"
grep -Fq 'L4 could not re-bind the Bluetooth USB device' "$bt_broken/log"
grep -Fq 'still not working' "$bt_broken/log"
# The detached device is remembered and bound back on the next attempt instead of
# leaving Bluetooth dead until a reboot.
rmdir "$bt_broken/sys/bus/usb/drivers/usb/bind"
: > "$bt_broken/sys/bus/usb/drivers/usb/bind"
: > "$bt_broken/log"
bt_run "$bt_broken"
grep -Fq 'finished re-binding the Bluetooth USB device 1-14' "$bt_broken/log"
grep -Fq 'recovered at L4' "$bt_broken/log"
# A record for a device that is no longer there is dropped instead of retried
# forever.
bt_stale="$(mktemp -d)"
bt_setup "$bt_stale" broken
bt_run "$bt_stale"
rm -rf "$bt_stale/sys/bus/usb/devices/1-14"
rm -f "$bt_stale/sys/bus/usb/drivers/btusb/1-14:1.0"
: > "$bt_stale/log"
bt_run "$bt_stale"
grep -Fq 'dropping the record for the missing USB device 1-14' "$bt_stale/log"
test ! -e "$bt_stale/run/bt-usb-rebind"
rm -rf "$bt_fake" "$bt_broken" "$bt_stale"

rm -f "$wifi_tmp" "$bt_recover_tmp" "$bt_prune_tmp" "$audio_tmp" "$btfix_tmp"
echo "Wi-Fi weak-link, Bluetooth duplicate and headset audio contracts passed."

echo "=== Resource-aware tuning and follow-up fixes ==="
# Both editions install the resource-aware subsystem and enable boot detection.
for _recipe in recipes/recipe.yml recipes/recipe-xfce.yml; do
    assert_contains "$_recipe" "- raptor-resources/install.sh"
    assert_contains "$_recipe" "raptor-resource-detect.service"
done
test -f files/scripts/raptor-resources/install.sh
bash -n files/scripts/raptor-resources/install.sh
assert_contains files/scripts/raptor-resources/install.sh '/usr/lib/raptor/resource-tier'
assert_contains files/scripts/raptor-resources/install.sh '/usr/lib/raptor/resource-guard'
assert_contains files/scripts/raptor-resources/install.sh '/usr/lib/raptor/resource-tune'
assert_contains files/scripts/raptor-resources/install.sh '/usr/lib/raptor/resource-game-trim'
assert_contains files/scripts/raptor-resources/install.sh '/usr/lib/raptor/raptor-steam-launch'
assert_contains files/scripts/raptor-resources/install.sh 'raptor-resource-guard.timer'
# Memory guard finds native apps through /proc and isolates them safely from
# shared desktop session cgroups such as Xfce's session-N.scope. Stock logind
# keeps that scope root-owned, so a socket-activated root helper splits it
# into desktop and apps groups, enables memory control and hands the guard
# the files it needs for later moves and reclaims.
assert_contains files/scripts/raptor-resources/install.sh 'RAPTOR_PROC_ROOT'
assert_contains files/scripts/raptor-resources/install.sh 'def discover_processes(uid):'
assert_contains files/scripts/raptor-resources/install.sh 'def isolate_shared_cgroup(cg, pids):'
assert_contains files/scripts/raptor-resources/install.sh '"blocked": "shared-cgroup"'
assert_contains files/scripts/raptor-resources/install.sh 'NATIVE_APP_HELPERS'
assert_contains files/scripts/raptor-resources/install.sh 'def guard_role(path):'
assert_contains files/scripts/raptor-resources/install.sh 'def call_guard_helper(request):'
assert_contains files/scripts/raptor-resources/install.sh '/usr/lib/raptor/resource-guard-helper'
assert_contains files/scripts/raptor-resources/install.sh 'raptor-resource-guard-helper.socket'
assert_contains files/scripts/raptor-resources/install.sh 'raptor-resource-guard-helper@.service'
assert_contains files/scripts/raptor-resources/install.sh 'SO_PEERCRED'
assert_contains files/scripts/raptor-resources/install.sh 'def scope_delegated(scope):'
assert_contains files/scripts/raptor-resources/install.sh 'trusted.delegate'
assert_contains files/scripts/raptor-resources/install.sh 'user.delegate'
assert_contains files/scripts/raptor-resources/install.sh 'raptor-leader'
assert_contains files/scripts/raptor-resources/install.sh 'cgroup v2 keeps memory charges in the old cgroup'
assert_contains files/scripts/raptor-resources/install.sh 'def advise_pids(pids, budget, uid, guard, proc_root=None):'
assert_contains files/scripts/raptor-resources/install.sh 'MADV_PAGEOUT'
assert_contains files/scripts/raptor-resources/install.sh '"advised_bytes"'
assert_contains files/scripts/raptor-resources/install.sh '"freed_bytes"'
assert_contains files/scripts/raptor-resources/install.sh 'STEAM_GAME_SCOPE_RE'
assert_contains files/scripts/raptor-resources/install.sh 'def scan_scopes(base):'
assert_contains files/scripts/raptor-resources/install.sh '"protected_scopes"'
assert_contains files/scripts/raptor-resources/install.sh 'steam-game'
assert_contains README.md 'Manual check on a real Xfce login'
assert_contains README.md 'Memory Shortage Avoided'
assert_contains README.md 'freed_bytes'
assert_contains README.md 'protected_scopes'
assert_contains README.md 'app-steam-app'
# Game launch-option hints are generated for the detected RAM tier, so a 4 GB
# machine is never told to give Project Zomboid a 4 GB Java heap.
assert_contains files/scripts/raptor-gaming/install.sh 'cat > /usr/lib/raptor/game-launch-options <<'
assert_contains files/scripts/raptor-gaming/install.sh 'zombie_xmx=1536'
assert_contains files/scripts/raptor-gaming/install.sh 'zombie_xmx=3072'
assert_contains files/scripts/raptor-gaming/install.sh 'zombie_xmx=4096'
assert_contains files/scripts/raptor-gaming/install.sh 'unturned_gc=128'
assert_contains files/scripts/raptor-gaming/install.sh 'unturned_gc=512'
assert_not_contains files/scripts/raptor-gaming/install.sh '-Xmx4096m'
assert_contains files/scripts/raptor-resources/install.sh 'if [ -x /usr/lib/raptor/game-launch-options ]; then'
assert_contains files/scripts/raptor-resources/install.sh '/usr/lib/raptor/game-launch-options >/dev/null || true'
assert_contains README.md 'launch-options'
assert_contains files/scripts/raptor-resources/install.sh '/etc/systemd/system/session-.scope.d/99-raptor-resource-guard.conf'
assert_contains files/scripts/raptor-resources/install.sh 'Delegate=memory'
assert_contains files/scripts/raptor-resources/install.sh 'systemctl enable raptor-resource-guard-helper.socket'
for _recipe in recipes/recipe.yml recipes/recipe-xfce.yml; do
    assert_contains "$_recipe" "raptor-resource-guard-helper.socket"
done
assert_contains files/scripts/raptor-resources/install.sh 'raptor-resource-tune.service'
assert_contains files/scripts/raptor-resources/install.sh 'brave-flags.conf'
assert_contains files/scripts/raptor-resources/install.sh 'if [ "${real##*/}" = "flatpak" ]; then'
assert_contains files/scripts/raptor-resources/install.sh '0x10de)'
# Cortex GameMode hooks close heavy apps on limited-RAM systems during games.
assert_contains files/scripts/raptor-cortex/install.sh '/usr/lib/raptor/resource-game-trim start'
assert_contains files/scripts/raptor-cortex/install.sh '/usr/lib/raptor/resource-game-trim stop'
assert_contains files/scripts/raptor-cortex/install.sh 'self._resource_game_trim("start")'
assert_contains files/scripts/raptor-cortex/install.sh 'self._resource_game_trim("stop")'
# Background cleanup also masks ABRT, Tracker/LocalSearch and Evolution extras.
for _mask in abrtd.service localsearch-3.service tracker-miner-fs-3.service \
    evolution-addressbook-factory.service tracker-miner-fs.desktop evolution-alarm-notify.desktop; do
    assert_contains files/scripts/raptor-memory-cleanup/install.sh "$_mask"
done
# Chat clients get a stricter renderer cap on the 4 GB tier.
assert_contains files/system_files/raptor-app-choice.sh 'CHAT_RENDERER_LIMIT=2'
assert_contains files/system_files/raptor-app-choice.sh '--renderer-process-limit=${CHAT_RENDERER_LIMIT}'
# Wine checks user Flatpaks, stages auto-install and explains a pending reboot.
assert_contains files/scripts/raptor-wine/install.sh 'flatpak info --user org.winehq.Wine'
assert_contains files/scripts/raptor-wine/install.sh 'raptor_wine_ensure()'
assert_contains files/scripts/raptor-wine/install.sh 'raptor_wine_pending_reboot()'
assert_contains files/scripts/raptor-wine/install.sh 'wine-install.log'
assert_contains files/scripts/raptor-wine/install.sh "Wine is installed, but your system needs a reboot to finish installing it."
# Proton Tools opens its window at once and scans in a worker thread.
assert_contains files/scripts/raptor-wine/install.sh 'threading.Thread(target=worker, name="raptor-proton-scan", daemon=True).start()'
assert_contains files/scripts/raptor-wine/install.sh 'def report_gui_error(message):'
assert_contains files/scripts/raptor-wine/install.sh 'raptor-proton-tools.log'
assert_contains .github/scripts/test-proton-tools-gui-smoke.py 'class ImmediateThread'
# Update Manager: plain summaries, seen-on-boot only after the booted update,
# metadata-only fallback check, combined system+Flatpak update, one action slot.
assert_contains files/scripts/raptor-update/install.sh 'def _package_change_counts(payload):'
assert_contains files/scripts/raptor-update/install.sh 'def _payload_is_booted(payload):'
assert_contains files/scripts/raptor-update/install.sh 'def format_pending_whats_new():'
assert_contains files/scripts/raptor-update/install.sh 'def _show_update_button(self, enabled=True):'
assert_contains files/scripts/raptor-update/install.sh 'self.update_btn.set_visible(False)'
assert_contains files/scripts/raptor-update/install.sh 'mark_seen = installed or not str(payload.get("commit") or "").strip()'
assert_contains files/scripts/raptor-update/install.sh 'status, _status_error = _read_ostree_status()'
assert_contains files/scripts/raptor-update/install.sh '_live_ostree_check(status if isinstance(status, dict) else None, emit)'
assert_contains files/scripts/raptor-update/install.sh 'def _read_show_on_boot_setting(self):'
assert_contains files/scripts/raptor-update/install.sh 'def _save_show_on_boot_setting(self, enabled):'
assert_not_contains files/scripts/raptor-update/install.sh 'run_privileged(CHECK_HELPER)'
assert_contains files/scripts/raptor-update/install.sh 'Confirming with a metadata-only rpm-ostree check'
assert_contains files/scripts/raptor-update/install.sh 'GLib.idle_add(self._on_update_success, flatpak_rc, flatpak_error)'
# Cortex Storage page has per-category Delete buttons with confirmation.
assert_contains files/scripts/raptor-cortex/install.sh 'def _on_storage_delete_clicked(self, _button, key):'
assert_contains files/scripts/raptor-cortex/install.sh 'def _delete_storage_backup(self, key, backup_id):'
assert_contains files/scripts/raptor-cortex/install.sh '"system-delete", "--id", backup_id, "--confirm", "--force-last-recovery"'
assert_contains files/scripts/raptor-cortex/install.sh '"steam-delete" if key in ("steam_games", "steam_config") else "apps-delete"'
assert_contains files/scripts/raptor-cortex/install.sh 'Resource-aware limits'
assert_contains files/scripts/raptor-cortex/install.sh 'memory_guard_enabled'
assert_contains files/scripts/raptor-cortex/install.sh 'close_heavy_apps_on_game'
# Raptor Music: more output formats, local yt-dlp JS runtime, metadata merges,
# "Artist - Topic" dedup and FIFO cover prefetch.
MUSIC_AUDIO=files/scripts/raptor-music/crates/raptor-audio/src/engine/output.rs
assert_contains "$MUSIC_AUDIO" 'cpal::SampleFormat::F64'
assert_contains "$MUSIC_AUDIO" 'cpal::SampleFormat::I64'
assert_contains "$MUSIC_AUDIO" 'cpal::SampleFormat::U64'
assert_contains "$MUSIC_AUDIO" 'cpal::SampleFormat::I8'
assert_contains "$MUSIC_AUDIO" 'cpal::SampleFormat::U8'
assert_contains "$MUSIC_AUDIO" 'cpal::SampleFormat::U32'
assert_not_contains files/scripts/raptor-music/crates/raptor-audio/src/providers/ytdlp.rs '--remote-components'
assert_contains files/scripts/raptor-music/crates/raptor-audio/src/providers/ytdlp.rs '.args(["--js-runtimes", "node"])'
MUSIC_MAIN=files/scripts/raptor-music/crates/raptor-desktop/src/main.rs
assert_contains "$MUSIC_MAIN" 'fn fill_track_metadata(target: &mut UnifiedTrack, incoming: &UnifiedTrack)'
assert_contains "$MUSIC_MAIN" 'strip_suffix(" - Topic")'
assert_contains "$MUSIC_MAIN" 'VecDeque::from(urls)'
assert_contains "$MUSIC_MAIN" 'pop_front()'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'root.width >= 560px'
assert_contains files/scripts/raptor-music/crates/raptor-desktop/ui/main.slint 'horizontal-stretch: 1;'
bash .github/scripts/test-raptor-resources.sh .
echo "Resource-aware tuning and follow-up fix contracts passed."
