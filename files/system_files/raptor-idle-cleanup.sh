#!/bin/bash
set -u

# =============================================================================
# Raptor OS: one-time per-user autostart cleanup.
#
# New users do not get Bazzite's Steam or Bazzite Portal autostart entries:
# the image removes them from /etc/skel. Existing users created on an older
# image still have copies in ~/.config/autostart. This runs once per user at
# login and deletes only the stock entries (matched by their Exec line), so
# custom user entries are left alone.
#
# It also removes per-user Flatpak proxy overrides left by Shroudly. Shroudly's
# Games and apps mode wrote SHROUDLY_APP_PROXY and the proxy variables into the
# override of known Flatpaks (Vinegar, Sober, Discord, ...). If Shroudly ended
# without a clean quit, those overrides stayed and pointed the apps at
# Shroudly's local proxy, which was no longer listening. Only marked values
# are removed; a proxy the user set itself is left alone.
# =============================================================================

if [ -z "${HOME:-}" ]; then
    exit 0
fi

STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/raptor"
STATE="$STATE_DIR/idle-cleanup.v1"
SHROUDLY_STATE="$STATE_DIR/shroudly-cleanup.v1"
SHROUDLY_MARK="SHROUDLY_APP_PROXY"

remove_stock_autostart() {
    local name="$1"
    local pattern="$2"
    local file="$HOME/.config/autostart/$name"

    [ -f "$file" ] || return 0
    if grep -Fq -- "$pattern" "$file" 2>/dev/null; then
        rm -f -- "$file"
    fi
}

# The [Environment] lines of `flatpak override --user --show <app>`.
flatpak_env_lines() {
    local show="$1"
    local line in_env=0
    while IFS= read -r line; do
        line="${line%$'\r'}"
        line="${line#"${line%%[![:space:]]*}"}"
        if [[ "$line" =~ ^\[.*\]$ ]]; then
            if [[ "${line,,}" == "[environment]" ]]; then
                in_env=1
            else
                in_env=0
            fi
            continue
        fi
        [ "$in_env" -eq 1 ] || continue
        [ -n "$line" ] || continue
        printf '%s\n' "$line"
    done <<< "$show"
}

# Is nothing of ours left in what `--show` returned?
flatpak_override_cleaned() {
    local show="$1"
    local mark="$2"
    shift 2
    local line var in_env=0
    while IFS= read -r line; do
        line="${line%$'\r'}"
        line="${line#"${line%%[![:space:]]*}"}"
        if [[ "$line" =~ ^\[.*\]$ ]]; then
            if [[ "${line,,}" == "[environment]" ]]; then
                in_env=1
            else
                in_env=0
            fi
            continue
        fi
        [ "$in_env" -eq 1 ] || continue
        if [ "$line" = "$SHROUDLY_MARK=$mark" ]; then
            return 1
        fi
        for var in "$@"; do
            if [ "$line" = "$var=$mark" ]; then
                return 1
            fi
        done
    done <<< "$show"
    return 0
}

clean_shroudly_flatpak_overrides() {
    command -v flatpak >/dev/null 2>&1 || return 1

    local app show line mark var installed
    local sweep_failed=0
    local -a known_apps=(
        org.vinegarhq.Sober
        org.vinegarhq.Vinegar
        com.discordapp.Discord
        dev.vencord.Vesktop
        io.github.spacingbat3.webcord
        com.valvesoftware.Steam
    )
    local -a proxy_vars=(
        http_proxy
        https_proxy
        HTTP_PROXY
        HTTPS_PROXY
    )
    local -a env_lines vars unset_cmd empty_cmd

    installed="$(flatpak list --app --columns=application 2>/dev/null)" || return 1

    for app in "${known_apps[@]}"; do
        printf '%s\n' "$installed" | grep -qxF -- "$app" || continue
        if ! show="$(flatpak override --user --show "$app" 2>/dev/null)"; then
            sweep_failed=1
            continue
        fi
        env_lines=()
        while IFS= read -r line; do
            [ -n "$line" ] && env_lines+=("$line")
        done < <(flatpak_env_lines "$show")
        [ "${#env_lines[@]}" -gt 0 ] || continue

        mark=""
        for line in "${env_lines[@]}"; do
            case "$line" in
                "$SHROUDLY_MARK="*) mark="${line#*=}" ;;
            esac
        done
        [ -n "$mark" ] || continue

        vars=()
        for var in "${proxy_vars[@]}"; do
            for line in "${env_lines[@]}"; do
                if [ "$line" = "$var=$mark" ]; then
                    vars+=("$var")
                    break
                fi
            done
        done

        unset_cmd=(override --user "$app")
        for var in "${vars[@]}"; do
            unset_cmd+=("--unset-env=$var")
        done
        unset_cmd+=("--unset-env=$SHROUDLY_MARK")
        flatpak "${unset_cmd[@]}" >/dev/null 2>&1 || true

        if ! show="$(flatpak override --user --show "$app" 2>/dev/null)"; then
            sweep_failed=1
            continue
        fi
        if ! flatpak_override_cleaned "$show" "$mark" "${vars[@]}"; then
            # Flatpak before 1.12 has no --unset-env: empty our values so the
            # app reads no proxy instead of a dead one.
            empty_cmd=(override --user "$app")
            for var in "${vars[@]}"; do
                empty_cmd+=("--env=$var=")
            done
            empty_cmd+=("--env=$SHROUDLY_MARK=")
            flatpak "${empty_cmd[@]}" >/dev/null 2>&1 || true
            if ! show="$(flatpak override --user --show "$app" 2>/dev/null)" \
                || ! flatpak_override_cleaned "$show" "$mark" "${vars[@]}"; then
                sweep_failed=1
            fi
        fi
    done

    [ "$sweep_failed" -eq 0 ] || return 1
    return 0
}

if [ ! -e "$STATE" ]; then
    # Bazzite starts Steam hidden at every login. Raptor starts Steam only when
    # the user opens it.
    remove_stock_autostart steam.desktop 'Exec=/usr/bin/bazzite-steam -silent %U'
    # Bazzite Portal (yafti) is Bazzite's own first-run app picker; Raptor has
    # its own first-boot chooser.
    remove_stock_autostart bazzite-portal.desktop 'Exec=yafti_gtk.py /usr/share/yafti/yafti.yml'

    mkdir -p -- "$STATE_DIR" 2>/dev/null || true
    : > "$STATE" 2>/dev/null || true
fi

# Separate marker: profiles that already ran the older cleanup, and images
# built before this fix, still get the stale Shroudly overrides removed.
if [ ! -e "$SHROUDLY_STATE" ]; then
    if clean_shroudly_flatpak_overrides; then
        mkdir -p -- "$STATE_DIR" 2>/dev/null || true
        : > "$SHROUDLY_STATE" 2>/dev/null || true
    fi
fi
exit 0
