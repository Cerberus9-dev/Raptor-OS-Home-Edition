#!/bin/bash
# raptor-app-choice.sh
# First-boot optional-app selection dialog.
# v2.0: fixed declare -A, user stamp path, Wayland-safe (no DISPLAY requirement),
#       additive-only (does NOT re-offer apps already installed by default).
# v2.1: graphical sudo askpass for the RPM entries (the first-boot service has
#       no tty), and the launcher is grouped under Raptor OS in the menu.
#
# Runs as a user service (raptor-firstboot.service) once the desktop session is up.
# Stamp at ~/.local/share/raptor/app-choice-done prevents re-running.

set -euo pipefail

STAMP_FILE="${HOME}/.local/share/raptor/app-choice-done"
LOG_TAG="raptor-app-choice"
REOPEN=0
[[ "${1:-}" == "--reopen" ]] && REOPEN=1

log() { logger -t "${LOG_TAG}" -- "$*"; }
err() { logger -t "${LOG_TAG}" -p user.err -- "$*"; }

# Keep the catalogue available after first boot. The first-boot service runs
# without arguments and is protected by the completion stamp; the desktop
# launcher passes --reopen so users can install optional apps later.
mkdir -p "${HOME}/.local/share/applications"
cat > "${HOME}/.local/share/applications/raptor-app-picker.desktop" <<'DESKTOP'
[Desktop Entry]
Type=Application
Name=Raptor App Picker
GenericName=Optional Software
Comment=Browse and install optional Raptor OS applications
Exec=/usr/bin/raptor-app-choice.sh --reopen
Icon=system-software-install
Terminal=false
Categories=X-RaptorOS;System;Settings;
StartupNotify=true
DESKTOP
command -v kbuildsycoca6 >/dev/null 2>&1 && kbuildsycoca6 --noincremental >/dev/null 2>&1 || true

# ── Guard ─────────────────────────────────────────────────────────────────────
if [[ -f "${STAMP_FILE}" && "${REOPEN}" -ne 1 ]]; then
    log "First-boot app selection already done, skipping."
    exit 0
fi

# ── Prerequisite check ────────────────────────────────────────────────────────
if ! command -v zenity &>/dev/null; then
    err "zenity not found, app selection deferred; it will retry on the next login."
    exit 0
fi

if ! command -v flatpak &>/dev/null; then
    err "Flatpak is unavailable, app selection deferred; it will retry on the next login."
    exit 0
fi

# ── Graphical sudo helper ─────────────────────────────────────────────────────
# The first-boot service runs without a terminal, so plain `sudo` has no tty
# to prompt on. `sudo -A` reads the password from this zenity askpass instead.
# The helper lives in the user's runtime dir and is removed on exit.
SUDO_ASKPASS_SCRIPT="$(mktemp "${XDG_RUNTIME_DIR:-/tmp}/raptor-sudo-askpass.XXXXXX")"
cat > "${SUDO_ASKPASS_SCRIPT}" <<'ASKPASS'
#!/bin/bash
exec zenity --password --title="Raptor OS, Administrator password"
ASKPASS
chmod 0700 "${SUDO_ASKPASS_SCRIPT}"
trap 'rm -f "${SUDO_ASKPASS_SCRIPT}"' EXIT
sudo_run() { SUDO_ASKPASS="${SUDO_ASKPASS_SCRIPT}" sudo -A "$@"; }

# ── Per-user app configuration ─────────────────────────────────────────────────
# Runs unconditionally, even if the user clicks Skip on the app selection
# dialog below. Handles anything that must live in per-user directories and
# therefore can't be set at image build time (Flatpak user data, ~/.mozilla).
# Previously lived in raptor-appconfig.sh + raptor-appconfig.service; merged
# here to eliminate redundant files and service units.

# Apply a conservative Chromium renderer ceiling only on low-memory systems.
# Four renderers still leave room for the main UI, server views, and voice/video
# surfaces; do not cap V8 heaps, disable GPU acceleration, or interfere with WebRTC.
CHAT_RAM_KB="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)"
CHAT_LOW_MEMORY=0
if [[ "$CHAT_RAM_KB" =~ ^[0-9]+$ ]] && (( CHAT_RAM_KB > 0 && CHAT_RAM_KB <= 8388608 )); then
    CHAT_LOW_MEMORY=1
fi
# Eight GB and below uses four renderers (--renderer-process-limit=4); the low
# tier (4 GB) keeps two so Chromium chat clients leave more RAM for the desktop.
CHAT_RENDERER_LIMIT=4
if grep -qx 'ram_tier=low' /run/raptor/resource-tier 2>/dev/null; then
    CHAT_RENDERER_LIMIT=2
fi

# Vesktop: on a Wayland session use native Wayland integration; on an
# X11 session (including the Xfce image) let Electron pick its backend.
# Forcing the Wayland Ozone backend on X11 leaves Electron with no display
# to connect to. The renderer limit is session-neutral and always applies.
VESKTOP_CFG="${HOME}/.var/app/dev.vencord.Vesktop/config/vesktop"
if flatpak info dev.vencord.Vesktop &>/dev/null 2>&1; then
    mkdir -p "${VESKTOP_CFG}"
    # Four renderers leave room for the UI, server views and call surfaces.
    # Do not cap V8 heaps, disable GPU acceleration, or disable WebRTC.
    VESKTOP_FLAGS="${VESKTOP_CFG}/flags.txt"
    touch "$VESKTOP_FLAGS"
    if [[ "${XDG_SESSION_TYPE:-}" == "wayland" ]]; then
        if ! grep -Fxq -- '--ozone-platform=wayland' "$VESKTOP_FLAGS"; then
            printf '%s\n' '--ozone-platform=wayland' >> "$VESKTOP_FLAGS"
        fi
        if ! grep -Fxq -- '--enable-wayland-ime' "$VESKTOP_FLAGS"; then
            printf '%s\n' '--enable-wayland-ime' >> "$VESKTOP_FLAGS"
        fi
        flatpak override --user dev.vencord.Vesktop \
            --env=OZONE_PLATFORM=wayland \
            --env=ELECTRON_OZONE_PLATFORM_HINT=auto \
            2>/dev/null || true
        log "Vesktop: Wayland and low-memory defaults applied."
    else
        # X11 session: drop any Wayland forcing left over from another
        # session so Electron auto-selects X11.
        sed -i '/^--ozone-platform=wayland$/d; /^--enable-wayland-ime$/d' "$VESKTOP_FLAGS" 2>/dev/null || true
        flatpak override --user dev.vencord.Vesktop \
            --unset-env=OZONE_PLATFORM \
            2>/dev/null || true
        log "Vesktop: X11 session, Wayland forcing removed, Electron auto-selects."
    fi
    if [[ "$CHAT_LOW_MEMORY" == "1" ]] && ! grep -q '^--renderer-process-limit=' "$VESKTOP_FLAGS"; then
        printf '\n%s\n' '# Raptor OS low-memory renderer default' "--renderer-process-limit=${CHAT_RENDERER_LIMIT}" >> "$VESKTOP_FLAGS"
    fi
fi

# Equibop's documented persistent Chromium flags file.
if flatpak info org.equicord.equibop >/dev/null 2>&1; then
    EQUIBOP_CFG="${HOME}/.var/app/org.equicord.equibop/config/equibop-flags.conf"
    if [[ "$CHAT_LOW_MEMORY" == "1" ]]; then
        mkdir -p "$(dirname "$EQUIBOP_CFG")"
        touch "$EQUIBOP_CFG"
        if ! grep -q '^--renderer-process-limit=' "$EQUIBOP_CFG"; then
            printf '\n%s\n' '# Raptor OS low-memory profile. GPU acceleration and WebRTC remain enabled.' "--renderer-process-limit=${CHAT_RENDERER_LIMIT}" >> "$EQUIBOP_CFG"
        fi
        log "Equibop: low-memory renderer limit configured."
    elif grep -q 'Raptor OS low-memory profile' "$EQUIBOP_CFG" 2>/dev/null; then
        rm -f "$EQUIBOP_CFG"
        log "Equibop: removed the Raptor low-memory override on this higher-memory system."
    fi
fi

# The official Discord Flatpak supports discord-flags.conf, one Chromium
# switch per line. Preserve any user options and only add our low-memory limit
# when the user has not already chosen a renderer limit.
if flatpak info com.discordapp.Discord >/dev/null 2>&1 && [[ "$CHAT_LOW_MEMORY" == "1" ]]; then
    DISCORD_CFG="${HOME}/.var/app/com.discordapp.Discord/config"
    DISCORD_FLAGS="$DISCORD_CFG/discord-flags.conf"
    mkdir -p "$DISCORD_CFG"
    if [[ ! -f "$DISCORD_FLAGS" ]] || ! grep -q '^--renderer-process-limit=' "$DISCORD_FLAGS"; then
        {
            printf '%s\n' '# Raptor OS low-memory renderer default'
            printf '%s\n' "--renderer-process-limit=${CHAT_RENDERER_LIMIT}"
        } >> "$DISCORD_FLAGS"
        log "Discord: low-memory renderer limit configured."
    fi
fi

# Use Electron's automatic Wayland backend selection for optional chat clients.
# Do not impose global V8 heap limits or disable GPU/WebRTC.
if command -v flatpak >/dev/null 2>&1; then
    for chat_app in com.discordapp.Discord dev.vencord.Vesktop org.equicord.equibop io.github.milkshiift.GoofCord; do
        if flatpak info "$chat_app" >/dev/null 2>&1; then
            flatpak override --user "$chat_app" \
                --env=ELECTRON_OZONE_PLATFORM_HINT=auto \
                >/dev/null 2>&1 || log "Could not apply Wayland hint to $chat_app"
        fi
    done
fi

# Firefox stores Flatpak profiles below ~/.var/app/org.mozilla.firefox, not
# ~/.mozilla. Seed a Raptor profile on first launch when none exists, then
# apply only memory preferences that the user has not already set.
FF_SKEL_NATIVE="/etc/skel/.mozilla/firefox/raptor-default/user.js"
FF_SKEL_FLATPAK="/etc/skel/.var/app/org.mozilla.firefox/.mozilla/firefox/raptor-default/user.js"
FF_PROFILE_ROOTS=(
    "${HOME}/.mozilla/firefox"
    "${HOME}/.var/app/org.mozilla.firefox/.mozilla/firefox"
)

for profile_root in "${FF_PROFILE_ROOTS[@]}"; do
    if [[ "$profile_root" == *"/.var/app/org.mozilla.firefox/"* ]]; then
        ff_skel="$FF_SKEL_FLATPAK"
        firefox_installed=0
        flatpak info org.mozilla.firefox >/dev/null 2>&1 && firefox_installed=1
    else
        ff_skel="$FF_SKEL_NATIVE"
        firefox_installed=0
        command -v firefox >/dev/null 2>&1 && firefox_installed=1
    fi
    [[ "$firefox_installed" == "1" ]] || continue
    mkdir -p "$profile_root"

    # A new Firefox install has no profiles.ini yet. Create a normal default
    # profile so its first launch receives the tuned, editable user.js.
    if [[ ! -s "$profile_root/profiles.ini" ]]; then
        mkdir -p "$profile_root/raptor-default"
        if [[ -f "$ff_skel" && ! -f "$profile_root/raptor-default/user.js" ]]; then
            cp "$ff_skel" "$profile_root/raptor-default/user.js"
        fi
        cat > "$profile_root/profiles.ini" <<'FFPROFILE'
[General]
StartWithLastProfile=1
Version=2

[Profile0]
Name=Raptor Default
IsRelative=1
Path=raptor-default
Default=1
FFPROFILE
        log "Firefox: created the Raptor Default profile in $profile_root"
    fi

    while IFS= read -r -d '' profdir; do
        [[ -f "$profdir/prefs.js" ]] || continue
        [[ -f "$profdir/user.js" ]] || : > "$profdir/user.js"
        if ! grep -q 'Raptor OS low-memory process defaults' "$profdir/user.js"; then
            printf '\n%s\n' '// Raptor OS low-memory process defaults (user values are preserved).' >> "$profdir/user.js"
        fi
        for pref in \
            'browser.cache.memory.capacity|32768' \
            'dom.ipc.processCount|2' \
            'dom.ipc.processCount.webIsolated|1' \
            'browser.tabs.unloadOnLowMemory|true' \
            'media.memory_cache_max_size|16384'; do
            key="${pref%%|*}"
            value="${pref#*|}"
            if ! grep -Fq "user_pref(\"$key\"" "$profdir/user.js" \
                && ! grep -Fq "user_pref(\"$key\"" "$profdir/prefs.js"; then
                printf 'user_pref("%s", %s);\n' "$key" "$value" >> "$profdir/user.js"
            fi
        done
        log "Firefox low-memory defaults checked for profile: $(basename "$profdir")"
    done < <(find "$profile_root" -mindepth 1 -maxdepth 1 -type d -print0 2>/dev/null)
done

# Flatpak: ensure the user-level Flathub remote exists so app installs below work.
if command -v flatpak &>/dev/null; then
    flatpak remote-add --user --if-not-exists flathub \
        https://dl.flathub.org/repo/flathub.flatpakrepo 2>/dev/null || true
fi

# ── App catalogue ─────────────────────────────────────────────────────────────
# Format: "CATEGORY|NAME|ID|DESCRIPTION"      (nothing is pre-selected)
#   ID is either a Flathub app ID, or "rpm:<pkg> [pkg...]" for native packages
#   layered with rpm-ostree. ID is the unique key, no duplicates allowed.
# Every Flatpak ID is re-checked against Flathub at install time
# (flatpak remote-info), so a wrong or delisted ID is reported by name instead
# of silently breaking the batch.
# Not listed here because the base image already ships them: mpv,
# ProtonUp-Qt, Steam. (The Plasma image also ships Ark and KCalc.)
# Browsers live in raptor-browser-choice.sh; Vesktop in raptor-chat-choice.sh.
# System Wine, winetricks and cabextract are included in the base image, so
# Wine is intentionally not listed as an optional App Picker item.
# Catalogue lives in a shared file so the installer-time picker uses the
# same list. Source it (path installed by the recipe).
if [[ -f /usr/share/raptor/raptor-app-catalog.sh ]]; then
    # shellcheck source=/dev/null
    source /usr/share/raptor/raptor-app-catalog.sh
else
    APP_CATALOGUE=()  # catalog missing; the picker will show no apps
fi


# ── Build zenity argument list (category order, then name) ─────────────────────
# Keep related categories together instead of sorting the whole catalogue
# alphabetically. That put Development before Communication and hid Music
# Production at the bottom of the Audio section. Any new category without an
# entry here sorts last rather than disappearing.
CATEGORY_ORDER=(
    "Communication"
    "Productivity"
    "Passwords & 2FA"
    "Privacy & Security"
    "De-Googled"
    "Graphics"
    "Screenshots & Capture"
    "Video & Streaming"
    "Audio & Players"
    "Music Production"
    "Gaming"
    "Emulators"
    "Devices & Accessibility"
    "Torrents"
    "Education & Science"
    "Development"
    "System & Utilities"
    "Fun & Reading"
)
declare -A CATEGORY_RANK
for _rank in "${!CATEGORY_ORDER[@]}"; do
    CATEGORY_RANK["${CATEGORY_ORDER[$_rank]}"]=$_rank
done
declare -A SEEN_ID
ZENITY_ARGS=()
while IFS='|' read -r _rank cat name id desc; do
    [[ -z "${id}" || -n "${SEEN_ID[${id}]:-}" ]] && continue
    SEEN_ID["${id}"]=1
    ZENITY_ARGS+=("FALSE" "${cat}" "${name}" "${id}" "${desc}")
done < <(
    for entry in "${APP_CATALOGUE[@]}"; do
        IFS='|' read -r cat name id desc <<< "${entry}"
        printf '%03d|%s|%s|%s|%s\n' \
            "${CATEGORY_RANK[${cat}]:-999}" "${cat}" "${name}" "${id}" "${desc}"
    done | sort -t'|' -k1,1n -k2,2f -k3,3f
)

# ── Show dialog ───────────────────────────────────────────────────────────────
SELECTED=$(
    zenity \
        --list \
        --title="Raptor OS, Optional Apps" \
        --text="<b>Pick the apps you want.</b> Nothing is selected until you tick it.\nSearch by name, or click the <b>Category</b> header to group by type. Everything here can be installed later from <b>Raptor App Picker</b> in the app menu." \
        --checklist \
        --column="Install" \
        --column="Category" \
        --column="Application" \
        --column="ID" \
        --column="Description" \
        --hide-column=4 \
        --print-column=4 \
        --separator="|" \
        "${ZENITY_ARGS[@]}" \
        --search-column=3 --width=1040 --height=720 \
        --ok-label="Install Selected" \
        --cancel-label="Skip, Install Nothing" \
        2>/dev/null
) || true

# ── Always write stamp so we never loop ───────────────────────────────────────
mkdir -p "$(dirname "${STAMP_FILE}")"
if [[ "${REOPEN}" -ne 1 ]]; then touch "${STAMP_FILE}"; fi

if [[ -z "${SELECTED:-}" ]]; then
    log "App selection skipped or nothing selected."
    exit 0
fi
log "User selected: ${SELECTED}"

declare -A ID_TO_NAME
for entry in "${APP_CATALOGUE[@]}"; do
    IFS='|' read -r _cat name id _desc <<< "${entry}"
    ID_TO_NAME["${id}"]="${name}"
done

INSTALL_LOG=/tmp/raptor-app-install.log
FAILED=()
NEEDS_REBOOT=0
IFS='|' read -ra TO_INSTALL <<< "${SELECTED}"

for sel_id in "${TO_INSTALL[@]}"; do
    sel_id="${sel_id//\"/}"
    [[ -z "${sel_id}" ]] && continue
    app_name="${ID_TO_NAME[${sel_id}]:-${sel_id}}"
    log "Installing ${app_name} (${sel_id})"

    if [[ "${sel_id}" == rpm:* ]]; then
        RPM_PKG="${sel_id#rpm:}"
        case "${RPM_PKG}" in
            vscodium|vscodium-insiders)
                RPM_NAME="codium"; [ "${RPM_PKG}" = "vscodium-insiders" ] && RPM_NAME="codium-insiders"

                if ! command -v dnf &>/dev/null; then
                    err "dnf not available, cannot register the VSCodium repository."
                    FAILED+=("${app_name}")
                    continue
                fi

                # Writes /etc/yum.repos.d/VSCodium.repo. rpm-ostree does read
                # repo files from that directory, so this is the supported way
                # to reach a third-party repo.
                if ! sudo_run dnf config-manager addrepo \
                        --id=VSCodium \
                        --set=name=VSCodium \
                        --set=baseurl=https://paulcarroty.gitlab.io/vscodium-deb-rpm-repo/rpms/ \
                        --set=enabled=1 \
                        --set=gpgcheck=1 \
                        --set=gpgkey=https://gitlab.com/paulcarroty/vscodium-deb-rpm-repo/raw/master/pub.gpg \
                        --set=repo_gpgcheck=1 \
                        --set=metadata_expire=1h \
                        >> /tmp/raptor-app-install.log 2>&1; then
                    err "Failed to register the VSCodium repository."
                    FAILED+=("${app_name}")
                    continue
                fi

                # rpm-ostree keeps its own cached copy of the repo metadata and
                # will not see a repo added a moment ago without this refresh.
                # Skipping it is why this step used to fail with "no package
                # matched" while /etc/yum.repos.d/VSCodium.repo was present.
                if ! sudo_run rpm-ostree cleanup -m >> /tmp/raptor-app-install.log 2>&1; then
                    err "rpm-ostree metadata refresh failed, see /tmp/raptor-app-install.log"
                    FAILED+=("${app_name}")
                    continue
                fi

                if sudo_run rpm-ostree install --idempotent --allow-inactive "${RPM_NAME}" \
                        >> /tmp/raptor-app-install.log 2>&1; then
                    NEEDS_REBOOT=1
                    log "OK (rpm-ostree, native): ${app_name}"
                else
                    err "${app_name}: could not be layered. See /tmp/raptor-app-install.log, or install the Flatpak version instead."
                    FAILED+=("${app_name}")
                fi
                ;;
            *)
                # shellcheck disable=SC2086
                if sudo_run rpm-ostree install --idempotent --allow-inactive ${RPM_PKG} \
                        >> "${INSTALL_LOG}" 2>&1; then
                    NEEDS_REBOOT=1
                    log "OK (rpm-ostree): ${app_name}"
                else
                    err "${app_name}: rpm-ostree failed, see ${INSTALL_LOG}"
                    FAILED+=("${app_name} (system package)")
                fi
                ;;
        esac
    else
        # Verify the ID exists on Flathub first, a bad ID is reported by name.
        if ! flatpak remote-info --user flathub "${sel_id}" >> "${INSTALL_LOG}" 2>&1; then
            err "NOT ON FLATHUB: ${app_name} (${sel_id})"
            FAILED+=("${app_name} (not found on Flathub)")
            continue
        fi
        if flatpak install --user -y --noninteractive flathub "${sel_id}" \
                >> "${INSTALL_LOG}" 2>&1; then
            log "OK: ${app_name}"
        else
            err "FAILED: ${app_name} (${sel_id})"
            FAILED+=("${app_name}")
        fi
    fi
done

# ── Result dialog ─────────────────────────────────────────────────────────────
REBOOT_NOTE=""
[[ "${NEEDS_REBOOT}" -eq 1 ]] && REBOOT_NOTE="\n\nSystem packages were staged and appear after a reboot."

if [[ ${#FAILED[@]} -eq 0 ]]; then
    zenity --info --title="Raptor OS, Setup Complete" \
        --text="All selected applications were installed.${REBOOT_NOTE}" \
        --width=380 2>/dev/null || true
else
    FAIL_LIST=$(printf '  • %s\n' "${FAILED[@]}")
    zenity --warning --title="Some Apps Failed to Install" \
        --text="These could not be installed:\n\n${FAIL_LIST}${REBOOT_NOTE}\n\nDetails: ${INSTALL_LOG}" \
        --width=420 2>/dev/null || true
fi
log "App selection complete."
