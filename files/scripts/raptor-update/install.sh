#!/bin/bash
set -e

# =============================================================================
# Raptor OS, Update Manager
# GTK4/Adwaita GUI: check for updates, show update history, update + reboot
# =============================================================================

# ── Polkit policy ─────────────────────────────────────────────────────────────
mkdir -p /usr/share/polkit-1/actions
cat << 'EOF' > /usr/share/polkit-1/actions/io.github.cerberus9dev.raptorupdate.policy
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE policyconfig PUBLIC
  "-//freedesktop//DTD PolicyKit Policy Configuration 1.0//EN"
  "http://www.freedesktop.org/standards/PolicyKit/1/policyconfig.dtd">
<policyconfig>

  <action id="io.github.cerberus9dev.raptorupdate.update">
    <description>Install Raptor OS system update</description>
    <message>Authentication required to install a system update</message>
    <defaults>
      <allow_any>auth_admin</allow_any>
      <allow_inactive>auth_admin</allow_inactive>
      <allow_active>yes</allow_active>
    </defaults>
    <annotate key="org.freedesktop.policykit.exec.path">/usr/lib/raptor/update-helper</annotate>
    <annotate key="org.freedesktop.policykit.exec.allow_gui">true</annotate>
  </action>

  <action id="io.github.cerberus9dev.raptorupdate.check">
    <description>Resolve the Raptor OS update transaction</description>
    <message>Authentication required to check for system updates</message>
    <defaults>
      <allow_any>auth_admin</allow_any>
      <allow_inactive>auth_admin</allow_inactive>
      <allow_active>yes</allow_active>
    </defaults>
    <annotate key="org.freedesktop.policykit.exec.path">/usr/lib/raptor/check-helper</annotate>
    <annotate key="org.freedesktop.policykit.exec.allow_gui">true</annotate>
  </action>

  <action id="io.github.cerberus9dev.raptorupdate.flatpak">
    <description>Update Flatpak applications</description>
    <message>Authentication required to update Flatpak applications</message>
    <defaults>
      <allow_any>auth_admin</allow_any>
      <allow_inactive>auth_admin</allow_inactive>
      <allow_active>yes</allow_active>
    </defaults>
    <annotate key="org.freedesktop.policykit.exec.path">/usr/lib/raptor/flatpak-update-helper</annotate>
    <annotate key="org.freedesktop.policykit.exec.allow_gui">true</annotate>
  </action>

  <action id="io.github.cerberus9dev.raptorupdate.reboot">
    <description>Reboot after Raptor OS system update</description>
    <message>Authentication required to reboot</message>
    <defaults>
      <allow_any>auth_admin</allow_any>
      <allow_inactive>auth_admin</allow_inactive>
      <allow_active>yes</allow_active>
    </defaults>
    <annotate key="org.freedesktop.policykit.exec.path">/usr/lib/raptor/reboot-helper</annotate>
    <annotate key="org.freedesktop.policykit.exec.allow_gui">true</annotate>
  </action>

  <action id="io.github.cerberus9dev.raptorupdate.rollback">
    <description>Roll back to the previous Raptor OS deployment</description>
    <message>Authentication required to stage a system rollback</message>
    <defaults>
      <allow_any>auth_admin</allow_any>
      <allow_inactive>auth_admin</allow_inactive>
      <allow_active>yes</allow_active>
    </defaults>
    <annotate key="org.freedesktop.policykit.exec.path">/usr/lib/raptor/rollback-helper</annotate>
    <annotate key="org.freedesktop.policykit.exec.allow_gui">true</annotate>
  </action>

  <action id="io.github.cerberus9dev.raptorupdate.desktop-switch">
    <description>Switch to the other Raptor OS desktop edition</description>
    <message>Authentication required to prepare a desktop edition switch</message>
    <defaults>
      <allow_any>auth_admin</allow_any>
      <allow_inactive>auth_admin</allow_inactive>
      <allow_active>yes</allow_active>
    </defaults>
    <annotate key="org.freedesktop.policykit.exec.path">/usr/lib/raptor/desktop-switch-helper</annotate>
    <annotate key="org.freedesktop.policykit.exec.allow_gui">true</annotate>
  </action>

  <action id="io.github.cerberus9dev.raptorupdate.repair">
    <description>Disable a broken third-party software repository</description>
    <message>Authentication required to repair software repositories</message>
    <defaults>
      <allow_any>auth_admin</allow_any>
      <allow_inactive>auth_admin</allow_inactive>
      <allow_active>yes</allow_active>
    </defaults>
    <annotate key="org.freedesktop.policykit.exec.path">/usr/lib/raptor/repo-repair-helper</annotate>
    <annotate key="org.freedesktop.policykit.exec.allow_gui">true</annotate>
  </action>

</policyconfig>
EOF

# ── Privileged helpers ────────────────────────────────────────────────────────
mkdir -p /usr/lib/raptor

cat << 'EOF' > /usr/lib/raptor/update-helper
#!/bin/bash
# Raptor OS, system update helper.
# Called by the Update Manager GUI via pkexec/sudo.
# All output goes to stdout for the GUI to stream.
#
# This is the plain terminal command. There is deliberately no network probe,
# retry loop or wrapper timeout around it: rpm-ostree already resumes layer
# downloads, and a wrapper that decides the connection is down can block an
# update rpm-ostree itself would have completed.
set -uo pipefail

command -v rpm-ostree >/dev/null 2>&1 || {
    echo "rpm-ostree is not installed on this system." >&2
    exit 1
}

# 0: a deployment is staged and waiting for a reboot; 1: nothing is staged;
# 2: the state could not be read. rpm-ostree still answers "No upgrade
# available." when an earlier run staged something, so callers must check.
has_staged_deployment() {
    command -v python3 >/dev/null 2>&1 || return 2
    local status_json rc
    status_json="$(timeout 20 rpm-ostree status --json 2>/dev/null)" || return 2
    printf '%s' "$status_json" | python3 -c '
import json
import sys

try:
    deployments = json.load(sys.stdin).get("deployments", [])
except Exception:
    sys.exit(2)
if any(item.get("staged") is True for item in deployments):
    sys.exit(0)
# Some rpm-ostree builds do not set `staged` on the new deployment. A
# non-booted first deployment is still the next boot, unless it is a pinned
# rollback. Do not report a successful update as failed on those builds.
booted = next((item for item in deployments if item.get("booted") is True), None)
first = deployments[0] if deployments else None
if (deployments and booted is not None and booted is not first
        and not (isinstance(first, dict) and first.get("pinned") is True)):
    sys.exit(0)
sys.exit(1)
' 2>/dev/null
    rc=$?
    case "$rc" in
        0) return 0 ;;
        1) return 1 ;;
        *) return 2 ;;
    esac
}

# Keep the Wi-Fi radio awake for the large image transfer, then put each
# interface back the way it was. A failed update must not leave a laptop in
# a different power state.
declare -A WIFI_POWER_STATE=()

keep_wifi_awake() {
    command -v iw >/dev/null 2>&1 || return 0
    local d state
    for d in $(iw dev 2>/dev/null | awk '$1=="Interface"{print $2}'); do
        state="$(iw dev "$d" get power_save 2>/dev/null | awk '{print $NF}')"
        case "$state" in
            on|off)
                WIFI_POWER_STATE["$d"]="$state"
                iw dev "$d" set power_save off 2>/dev/null || true
                ;;
        esac
    done
}

restore_wifi_power_save() {
    command -v iw >/dev/null 2>&1 || return 0
    local d
    for d in "${!WIFI_POWER_STATE[@]}"; do
        iw dev "$d" set power_save "${WIFI_POWER_STATE[$d]}" 2>/dev/null || true
    done
}

# Record exactly what the deployment that was just staged changed. The GUI
# reads this after the reboot to show a one-time "What's new" popup, and the
# project owner can read the same file to audit an update. Package details
# are best-effort: a diff failure must never turn a successful update into a
# failed one.
raptor_write_whats_new() {
    install -d -m 0755 /var/lib/raptor 2>/dev/null || return 0
    local staged_at status booted_commit staged_commit version diff_json diff_text summary packages tmp
    staged_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

    if ! command -v jq >/dev/null 2>&1; then
        printf '{"version":"","commit":"","staged_at":"%s","packages":[],"summary":"Package details unavailable: jq is not installed."}\n' \
            "$staged_at" > /var/lib/raptor/update-whats-new.json 2>/dev/null || true
        chmod 0644 /var/lib/raptor/update-whats-new.json 2>/dev/null || true
        echo "What's new: package details unavailable (jq is not installed)."
        return 0
    fi

    status="$(timeout 20 rpm-ostree status --json 2>/dev/null || true)"
    [ -n "$status" ] || status='{}'
    booted_commit="$(printf '%s' "$status" | jq -r 'first(.deployments[]? | select(.booted == true) | .checksum) // empty' 2>/dev/null || true)"
    staged_commit="$(printf '%s' "$status" | jq -r 'first(.deployments[]? | select(.staged == true) | .checksum) // first(([.deployments[]? | select(.booted != true)] | sort_by(.timestamp) | reverse)[]? | .checksum) // empty' 2>/dev/null || true)"
    version="$(printf '%s' "$status" | jq -r --arg commit "$staged_commit" 'first(.deployments[]? | select(.checksum == $commit) | .version) // empty' 2>/dev/null || true)"

    diff_json=""
    diff_text=""
    if [ -z "$booted_commit" ] || [ -z "$staged_commit" ]; then
        diff_text="Package details are unavailable: rpm-ostree could not identify the booted and newly staged deployments."
    elif [ "$booted_commit" = "$staged_commit" ]; then
        diff_text="No package changes were reported for the staged deployment."
    else
        diff_json="$(timeout 90 rpm-ostree db diff --format=json "$booted_commit" "$staged_commit" 2>/dev/null || true)"
        if [ -n "$diff_json" ] && ! printf '%s' "$diff_json" | jq -e . >/dev/null 2>&1; then
            diff_json=""
        fi
        if [ -z "$diff_json" ]; then
            diff_text="$(timeout 90 rpm-ostree db diff "$booted_commit" "$staged_commit" 2>&1 || true)"
        fi
    fi

    # Strip terminal colour codes and bound the saved record. A malicious or
    # broken repository must not be able to fill the user's state directory.
    diff_text="$(printf '%s' "$diff_text" | sed -r 's/\x1B\[[0-9;]*[A-Za-z]//g' | head -c 65536 || true)"
    if [ -n "$diff_json" ]; then
        # `--format=json` returns {ostree-commit-from, ostree-commit-to,
        # pkgdiff, advisories}. Each pkgdiff entry is [name, type, options],
        # where type 0 is added, 1 removed, 2 upgraded and 3 downgraded, and
        # the options carry PreviousPackage/NewPackage as [name, evr, arch].
        summary="$(printf '%s' "$diff_json" | jq -r '
          [ .pkgdiff[]?
            | .[0] as $name
            | .[1] as $type
            | .[2] as $options
            | if ($name | type) != "string" then empty
              elif $type == 0 then
                ($options.NewPackage[1] // "?") as $version
                | "added: \($name) (\($version))"
              elif $type == 1 then
                ($options.PreviousPackage[1] // "?") as $version
                | "removed: \($name) (\($version))"
              elif $type == 3 then
                ($options.PreviousPackage[1] // "?") as $old
                | ($options.NewPackage[1] // "?") as $new
                | "downgraded: \($name) (\($old) -> \($new))"
              else
                ($options.PreviousPackage[1] // "?") as $old
                | ($options.NewPackage[1] // "?") as $new
                | "upgraded: \($name) (\($old) -> \($new))"
              end
          ] | join("\n")' 2>/dev/null | head -c 65536 || true)"
        packages="$(printf '%s' "$diff_json" | jq -c '
          [ .pkgdiff[]? | .[0] | strings ] | unique | .[:2000]' 2>/dev/null || true)"
        # An unexpected shape must fall back to the plain diff rather than
        # leaving the popup with no package names at all. An empty pkgdiff is
        # a real "no package changes" answer, not a parse failure.
        pkgdiff_count="$(printf '%s' "$diff_json" | jq -r 'if (.pkgdiff | type) == "array" then (.pkgdiff | length) else -1 end' 2>/dev/null || true)"
        if [ "${pkgdiff_count:--1}" -lt 0 ] 2>/dev/null; then
            summary=""
            packages=""
        elif [ "$pkgdiff_count" -eq 0 ]; then
            summary="No package changes were reported for this update."
            packages='[]'
        fi
        if [ -z "$summary" ]; then
            diff_json=""
            diff_text="$(timeout 90 rpm-ostree db diff "$booted_commit" "$staged_commit" 2>&1 || true)"
            diff_text="$(printf '%s' "$diff_text" | sed -r 's/\x1B\[[0-9;]*[A-Za-z]//g' | head -c 65536 || true)"
        fi
    fi
    if [ -z "$diff_json" ]; then
        summary="$diff_text"
        packages="$(printf '%s\n' "$diff_text" | jq -R -s -c '
          split("\n")
          | map(gsub("^\\s+|\\s+$"; ""))
          | map(select(length > 0))
          | map(select((startswith("ostree diff commit") or endswith(":")) | not))
          | .[:2000]' 2>/dev/null || true)"
    fi
    if [ "$packages" = "null" ] || [ -z "$packages" ]; then
        packages='[]'
    fi
    if [ -z "$summary" ]; then
        summary='No package-level changes were reported.'
    fi

    tmp="$(mktemp /var/lib/raptor/.update-whats-new.XXXXXX 2>/dev/null || true)"
    if [ -z "$tmp" ]; then
        echo "What's new: could not create the saved package record."
        return 0
    fi
    if ! jq -n \
        --arg version "$version" \
        --arg commit "$staged_commit" \
        --arg staged_at "$staged_at" \
        --arg summary "$summary" \
        --argjson packages "$packages" \
        '{version:$version, commit:$commit, staged_at:$staged_at, packages:$packages, summary:$summary}' \
        > "$tmp" 2>/dev/null; then
        rm -f "$tmp"
        echo "What's new: could not encode the saved package record."
        return 0
    fi
    chmod 0644 "$tmp" 2>/dev/null || true
    if ! mv -f "$tmp" /var/lib/raptor/update-whats-new.json 2>/dev/null; then
        rm -f "$tmp"
        echo "What's new: could not save the package record."
        return 0
    fi

    # The GUI captures this output and stores it in Update History, so the
    # exact change list survives even if the JSON is later replaced.
    echo "── What changed in this update ──"
    if [ -n "$version" ]; then
        echo "Version: $version"
    fi
    printf '%s\n' "$summary" | head -c 16000
    echo
    return 0
}

# A third-party repo that 404s aborts the whole transaction before the image
# is fetched. Repair it once up front; this is a fast no-op when every repo
# loads, and the update below still runs even if the repair cannot help.
if [ -x /usr/lib/raptor/repo-repair-helper ]; then
    /usr/lib/raptor/repo-repair-helper || true
fi

# Run exactly what the terminal runs. Keeping the output lets the helper
# recognize rpm-ostree's own "nothing to do" answers, which it reports with a
# success exit code.
out="$(mktemp)"
trap 'rm -f "$out"; restore_wifi_power_save' EXIT
keep_wifi_awake
rpm-ostree update 2>&1 | tee "$out"
rc=${PIPESTATUS[0]}
if [ "$rc" -ne 0 ]; then
    exit "$rc"
fi

# A real update always stages a deployment. Do not trust exit 0 alone: a
# no-op on a container image can print "No change." or nothing at all.
no_change_text=0
if grep -qiE "No upgrade available|No update[s]? available|No change|already up to date" "$out"; then
    no_change_text=1
fi
empty_output=0
if ! grep -q '[^[:space:]]' "$out"; then
    empty_output=1
fi
has_staged_deployment
staged=$?
if [ "$staged" -eq 0 ]; then
    raptor_write_whats_new || true
    echo "✓ System update applied, reboot to finish."
    exit 0
fi
if [ "$staged" -eq 1 ]; then
    if [ "$no_change_text" -eq 1 ] || [ "$empty_output" -eq 1 ]; then
        echo "No system update is available, nothing to install."
        exit 77
    fi
    echo "rpm-ostree exited successfully but staged no deployment; check the output above." >&2
    exit 1
fi
# The staged state could not be read. An explicit no-op answer is still
# trustworthy; otherwise assume a deployment was staged rather than hide it.
if [ "$no_change_text" -eq 1 ]; then
    echo "No system update is available, nothing to install."
    exit 77
fi
raptor_write_whats_new || true
echo "✓ System update applied, reboot to finish."
exit 0
EOF
chmod +x /usr/lib/raptor/update-helper

cat << 'EOF' > /usr/lib/raptor/check-helper
#!/bin/bash
# Raptor OS, authoritative update check for container-native images.
#
# `rpm-ostree upgrade --check` (and --preview) can answer "no upgrade" on
# an OCI/bootc image while a real upgrade resolves a newer published image.
# That is an upstream limitation, not a local repo problem. This helper runs
# the same transaction the terminal runs, but with --download-only so it can
# never create a deployment, change the boot default, or reboot. The layers
# it downloads are reused by the update helper when the user installs.
#
# `upgrade` spells the no-update exit flag `--upgrade-unchanged-exit-77`;
# `--unchanged-exit-77` is the `deploy` spelling. Passing the wrong one makes
# rpm-ostree reject the entire check, which is worse than the false negative
# this helper exists to avoid. Detect the flags this build actually supports.
set -uo pipefail

command -v rpm-ostree >/dev/null 2>&1 || {
    echo "rpm-ostree is not installed on this system." >&2
    exit 1
}

UPGRADE_MODE="download-only"
UPGRADE_FLAGS=(upgrade --download-only)
upgrade_help="$(rpm-ostree upgrade --help 2>&1 || true)"
if grep -q -- '--download-only' <<<"$upgrade_help" \
    && grep -qE -- '--(upgrade-)?unchanged-exit-77' <<<"$upgrade_help"; then
    if grep -q -- '--upgrade-unchanged-exit-77' <<<"$upgrade_help"; then
        UPGRADE_FLAGS+=(--upgrade-unchanged-exit-77)
    else
        # Some older builds accepted the deploy spelling on upgrade too.
        UPGRADE_FLAGS+=(--unchanged-exit-77)
    fi
elif grep -q -- '--preview' <<<"$upgrade_help"; then
    # Very old rpm-ostree predates the tristate upgrade flag. --preview still
    # resolves metadata without creating a deployment, but it is trustworthy
    # only when it prints a real package difference.
    UPGRADE_MODE="preview"
    UPGRADE_FLAGS=(upgrade --preview)
else
    echo "This rpm-ostree build exposes neither --download-only with a no-update exit code nor --preview; refusing to guess whether an update exists." >&2
    exit 1
fi

MAX_ATTEMPTS="${RAPTOR_CHECK_MAX_ATTEMPTS:-2}"
ATTEMPT_TIMEOUT="${RAPTOR_CHECK_ATTEMPT_TIMEOUT:-900}"
RETRY_SLEEP="${RAPTOR_CHECK_RETRY_SLEEP:-5}"

for attempt in $(seq 1 "$MAX_ATTEMPTS"); do
    out="$(mktemp)"
    trap 'rm -f "$out"' EXIT
    timeout "$ATTEMPT_TIMEOUT" rpm-ostree "${UPGRADE_FLAGS[@]}" 2>&1 | tee "$out"
    rc=${PIPESTATUS[0]}

    if [ "$rc" -eq 77 ]; then
        echo "No upgrade available."
        exit 0
    fi
    if [ "$rc" -eq 0 ]; then
        if grep -qiE "No upgrade available|No update[s]? available|No change|already up to date" "$out"; then
            echo "No upgrade available."
            exit 0
        fi
        if [ "$UPGRADE_MODE" = "preview" ] \
            && ! grep -qiE "Upgrading|Upgraded|Added|Removed|Downgraded|Diff:" "$out"; then
            echo "The rpm-ostree preview showed no package difference, so this build cannot confirm whether an update is available." >&2
            exit 1
        fi
        echo "AvailableUpdate:"
        echo "A system update is available, rpm-ostree resolved a newer image. No deployment was created."
        exit 0
    fi

    if [ "$rc" -eq 124 ]; then
        echo "Update resolution timed out after ${ATTEMPT_TIMEOUT} seconds." >&2
    else
        echo "Update resolution failed (exit ${rc})." >&2
    fi
    tail -n 12 "$out" >&2 || true

    if [ "$attempt" -lt "$MAX_ATTEMPTS" ]; then
        rm -f "$out"
        echo "Retrying update resolution in ${RETRY_SLEEP} seconds" >&2
        sleep "$RETRY_SLEEP"
    fi
done

echo "Could not resolve the system update transaction. No deployment was changed." >&2
exit 1
EOF
chmod +x /usr/lib/raptor/check-helper

cat << 'EOF' > /usr/lib/raptor/flatpak-update-helper
#!/bin/bash
# This helper is invoked through sudo/pkexec, so it updates only the
# system installation. User-scoped Flatpaks are updated by the GUI as the
# logged-in user; root must not pretend to update another user's app refs.
exec flatpak update --system --noninteractive --assumeyes 2>&1
EOF
chmod +x /usr/lib/raptor/flatpak-update-helper

cat << 'EOF' > /usr/lib/raptor/reboot-helper
#!/bin/bash
exec systemctl reboot
EOF
chmod +x /usr/lib/raptor/reboot-helper

# Authoritative "is a deployment staged and waiting for a reboot?" query for
# the GUI. Mirrors the `has_staged_deployment` shell check used by the update
# helpers: exit 0 = staged, 1 = nothing staged, 2 = could not determine. The
# GUI uses this instead of grepping the update-check message for the word
# "reboot", so a staged deployment that doesn't mention "reboot" in its output
# still shows the Reboot Now button.
cat << 'EOF' > /usr/lib/raptor/has-staged-deployment
#!/bin/bash
command -v python3 >/dev/null 2>&1 || exit 2
status_json="$(timeout 20 rpm-ostree status --json 2>/dev/null)" || exit 2
printf '%s' "$status_json" | python3 -c '
import json
import sys

try:
    deployments = json.load(sys.stdin).get("deployments", [])
except Exception:
    sys.exit(2)
if any(item.get("staged") is True for item in deployments):
    sys.exit(0)
booted = next((item for item in deployments if item.get("booted") is True), None)
first = deployments[0] if deployments else None
if (deployments and booted is not None and booted is not first
        and not (isinstance(first, dict) and first.get("pinned") is True)):
    sys.exit(0)
sys.exit(1)
' 2>/dev/null
rc=$?
case "$rc" in
    0) exit 0 ;;
    1) exit 1 ;;
    *) exit 2 ;;
esac
EOF
chmod +x /usr/lib/raptor/has-staged-deployment

# Rollback only changes the next boot's default deployment. It does not reboot,
# delete user data, or alter the current deployment. Keep the helper conservative:
# require valid rpm-ostree JSON and at least two available deployments.
cat << 'EOF' > /usr/lib/raptor/rollback-helper
#!/bin/bash
set -euo pipefail
if ! command -v rpm-ostree >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
    echo "Rollback unavailable: rpm-ostree or jq is missing." >&2
    exit 1
fi
status="$(timeout 20 rpm-ostree status --json)"
count="$(printf '%s' "$status" | jq -er '.deployments | length')"
if [[ ! "$count" =~ ^[0-9]+$ ]] || (( count < 2 )); then
    echo "No previous deployment is available to roll back to." >&2
    exit 2
fi
if ! printf '%s' "$status" | jq -e '[.deployments[] | select(.booted == true)] | length == 1' >/dev/null; then
    echo "Could not identify exactly one currently booted deployment; refusing rollback." >&2
    exit 3
fi
echo "Staging rollback to the previous OSTree deployment"
rpm-ostree rollback
echo "Rollback staged. Restart the computer to boot the previous deployment."
EOF
chmod +x /usr/lib/raptor/rollback-helper

# Desktop switch helper: back up the current desktop's config so nothing is
# lost when the user reinstalls with the other edition (Plasma <-> Xfce).
# On an atomic/bootc image the desktop is part of the read-only image, so the
# actual edition change requires reinstalling with the other image while
# keeping /home; this helper stages the backup and reports what to expect.
cat << 'EOF' > /usr/lib/raptor/desktop-switch-helper
#!/bin/bash
set -uo pipefail

# Report which desktop is currently running.
current_desktop() {
    case "${XDG_CURRENT_DESKTOP:-}" in
        *KDE*|*Plasma*)   echo "plasma" ;;
        *XFCE*|*Xfce*)    echo "xfce" ;;
        *)                echo "unknown" ;;
    esac
}

other_desktop() {
    case "$(current_desktop)" in
        plasma) echo "Xfce" ;;
        xfce)   echo "Plasma" ;;
        *)      echo "the other edition" ;;
    esac
}

echo "Current desktop: $(current_desktop)"
echo "Other edition: $(other_desktop)"

# Back up desktop config and user data so nothing is lost when switching.
# This runs as the invoking user and writes only to the user's home.
if command -v raptor-desktop-switch >/dev/null 2>&1; then
    echo "Backing up desktop configuration before a possible edition switch…"
    if raptor-desktop-switch backup; then
        echo "Desktop configuration backed up."
    else
        echo "Desktop configuration backup failed or produced no backup." >&2
        exit 4
    fi
else
    echo "raptor-desktop-switch is not installed; nothing to back up." >&2
    exit 5
fi

echo "Desktop switch preparation complete."
echo "To actually change desktops, reinstall Raptor OS with the other edition,"
echo "keep your /home (personal files), then run: raptor-desktop-switch restore"
EOF
chmod +x /usr/lib/raptor/desktop-switch-helper

# rpm-ostree aborts every transaction ("Loading sack: Updating rpm-md repo 'x'")
# when one enabled repo cannot serve repodata/repomd.xml. A vendor repo whose
# URL has moved, Cloudflare WARP's pkg.cloudflareclient.com is the common case,
# it returns 404, therefore blocks all system updates even though it has nothing
# to do with Raptor OS. This helper asks rpm-ostree to load the repos; when it
# names a repo that fails permanently (404 / not found) the repo is disabled in
# /etc/yum.repos.d so updates can proceed. Fedora's own repos and RPM Fusion are
# never touched: a problem there is transient or deliberate, and disabling them
# would silently stop security and driver updates. Changes are logged and
# reversible (set enabled=1 in the repo file).
cat << 'EOF' > /usr/lib/raptor/repo-repair-helper
#!/bin/bash
# Raptor OS, unblock rpm-ostree from third-party repositories that 404.
set -uo pipefail

MAX_REPOS="${RAPTOR_REPAIR_MAX_REPOS:-8}"
PROTECTED_RE='^(fedora|fedora-modular|updates|updates-archive|updates-modular|rpmfusion-.*|bazzite.*)$'

command -v rpm-ostree >/dev/null 2>&1 || {
    echo "repo-repair: rpm-ostree is not installed" >&2
    exit 1
}

disable_repo() {
    python3 - "$1" <<'PY'
import glob
import os
import re
import sys

repo = sys.argv[1]
repo_dir = os.environ.get("RAPTOR_YUM_REPOS_DIR", "/etc/yum.repos.d")
changed = []
for path in glob.glob(os.path.join(repo_dir, "*.repo")):
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            lines = fh.read().splitlines()
    except OSError:
        continue
    out = []
    current = None
    found = False
    wrote_enabled = False
    for line in lines:
        header = re.match(r"^\s*\[([^\]]+)\]\s*$", line)
        if header:
            if current == repo and not wrote_enabled:
                out.append("enabled=0")
            current = header.group(1)
            if current == repo:
                found = True
            wrote_enabled = False
        if current == repo and re.match(r"^\s*enabled\s*=", line):
            line = "enabled=0"
            wrote_enabled = True
        out.append(line)
    if current == repo and not wrote_enabled:
        out.append("enabled=0")
    if not found:
        continue
    try:
        with open(path, "w", encoding="utf-8") as fh:
            fh.write("\n".join(out) + "\n")
    except OSError as exc:
        print("repo-repair: could not write %s: %s" % (path, exc), file=sys.stderr)
        continue
    changed.append(path)
if not changed:
    sys.exit(3)
print("Disabled broken repository '%s' in: %s" % (repo, ", ".join(changed)))
PY
}

for _attempt in $(seq 1 "$MAX_REPOS"); do
    out="$(timeout 120 rpm-ostree upgrade --check 2>&1)"
    rc=$?
    if [ "$rc" -eq 0 ] || [ "$rc" -eq 77 ] || printf '%s' "$out" | grep -q "No upgrade available"; then
        echo "REPOS_OK"
        exit 0
    fi
    if ! printf '%s' "$out" | grep -qiE "Loading sack|Updating rpm-md repo|cannot update repo"; then
        echo "repo-repair: the failure is not a repository problem" >&2
        printf '%s\n' "$out" >&2
        exit 2
    fi
    repo="$(printf '%s\n' "$out" | grep -oE "rpm-md repo '[^']+'" | head -1 | sed "s/.*'\([^']*\)'.*/\1/")"
    if [ -z "$repo" ]; then
        echo "repo-repair: could not identify the failing repository" >&2
        printf '%s\n' "$out" >&2
        exit 2
    fi
    if printf '%s' "$repo" | grep -qE "$PROTECTED_RE"; then
        echo "repo-repair: '$repo' is a protected system repository; not disabling it." >&2
        printf '%s\n' "$out" >&2
        exit 3
    fi
    if ! printf '%s' "$out" | grep -qiE "404|not found"; then
        echo "repo-repair: '$repo' failed for a reason that may be temporary; not disabling it." >&2
        printf '%s\n' "$out" >&2
        exit 4
    fi
    echo "System update is blocked by the repository '$repo'."
    if ! disable_repo "$repo"; then
        echo "repo-repair: failed to disable '$repo'." >&2
        exit 5
    fi
done

echo "repo-repair: no progress after disabling ${MAX_REPOS} repositories." >&2
exit 6
EOF
chmod +x /usr/lib/raptor/repo-repair-helper

# ── Sudoers fallback ──────────────────────────────────────────────────────────
# These NOPASSWD rules are what lets the GUI run the helpers without a polkit
# agent, so run_privileged() picks `sudo -n`. Only members of the wheel group
# get them, any local account must not be able to reboot or roll back the
# machine out from under the user. If this file is malformed, sudo silently
# ignores the WHOLE drop-in, `sudo -n` then refuses with "a password is
# required" and the update manager is dead on a freshly booted system with no
# error shown anywhere. This used to be `|| true`, which installed a broken
# rule set and reported success. Validate it properly instead: a syntax error
# must fail the image build.
mkdir -p /etc/sudoers.d
cat << 'EOF' > /etc/sudoers.d/raptor-update
%wheel ALL=(root) NOPASSWD: /usr/lib/raptor/update-helper
%wheel ALL=(root) NOPASSWD: /usr/lib/raptor/check-helper
%wheel ALL=(root) NOPASSWD: /usr/lib/raptor/flatpak-update-helper
%wheel ALL=(root) NOPASSWD: /usr/lib/raptor/reboot-helper
%wheel ALL=(root) NOPASSWD: /usr/lib/raptor/rollback-helper
%wheel ALL=(root) NOPASSWD: /usr/lib/raptor/desktop-switch-helper
%wheel ALL=(root) NOPASSWD: /usr/lib/raptor/repo-repair-helper
EOF
chmod 440 /etc/sudoers.d/raptor-update
if command -v visudo >/dev/null 2>&1; then
    if ! visudo -cf /etc/sudoers.d/raptor-update; then
        echo "FATAL: /etc/sudoers.d/raptor-update is invalid, refusing to ship a" >&2
        echo "       broken rule set that would silently break the update manager." >&2
        exit 1
    fi
else
    # Cannot validate, but must not pretend the check passed.
    echo "WARNING: visudo unavailable, /etc/sudoers.d/raptor-update NOT validated" >&2
fi

# ── Background update check ───────────────────────────────────────────────────
# rpm-ostree reads /etc/rpm-ostreed.conf directly; it does not load a conf.d
# directory. Enable metadata-only checks and the timer so the GUI's local status
# read has a current result. This policy checks availability but does not stage
# or apply updates.
python3 - <<'RAPTOR_OSTREE_CONFIG'
import os
import re
from pathlib import Path

config = Path(os.environ.get("RAPTOR_RPM_OSTREED_CONFIG", "/etc/rpm-ostreed.conf"))
lines = config.read_text(encoding="utf-8").splitlines() if config.exists() else []
section_start = next(
    (index for index, line in enumerate(lines)
     if line.strip().lower() == "[daemon]"),
    None,
)

if section_start is None:
    if lines and lines[-1].strip():
        lines.append("")
    lines.extend(["[Daemon]", "AutomaticUpdatePolicy=check"])
else:
    section_end = next(
        (index for index in range(section_start + 1, len(lines))
         if re.match(r"^\s*\[", lines[index])),
        len(lines),
    )
    updated = []
    inserted = False
    for line in lines[section_start:section_end]:
        if re.match(r"^\s*#?\s*AutomaticUpdatePolicy\s*=", line, re.IGNORECASE):
            if not inserted:
                updated.append("AutomaticUpdatePolicy=check")
                inserted = True
            continue
        updated.append(line)
    if not inserted:
        updated.insert(1, "AutomaticUpdatePolicy=check")
    lines[section_start:section_end] = updated

config.parent.mkdir(parents=True, exist_ok=True)
config.write_text("\n".join(lines).rstrip() + "\n", encoding="utf-8")
RAPTOR_OSTREE_CONFIG
# The system only updates when the user presses Update in this manager, and
# only reboots when they press the Reboot button that appears afterwards.
# AutomaticUpdatePolicy=check (NOT "disabled", rpm-ostree rejects that value
# and the daemon fails to start) only refreshes metadata without downloading
# or applying anything, and the automatic timer below is disabled so nothing
# runs in the background.
systemctl disable --now rpm-ostreed-automatic.timer 2>/dev/null \
    || true
systemctl stop rpm-ostreed-automatic.timer 2>/dev/null || true

# ── Python GUI ────────────────────────────────────────────────────────────────
cat << 'PYEOF' > /usr/bin/raptor-update
#!/usr/bin/env python3
"""Raptor OS Update Manager"""

import gi
gi.require_version("Gtk", "4.0")
gi.require_version("Adw", "1")
from gi.repository import Gtk, Adw, GLib

import subprocess
import threading
import sys
import re
import json
import signal
from queue import Queue, Empty
from concurrent.futures import ThreadPoolExecutor
import os
import shutil
import time
from pathlib import Path

UPDATE_HELPER         = "/usr/lib/raptor/update-helper"
CHECK_HELPER          = "/usr/lib/raptor/check-helper"
FLATPAK_UPDATE_HELPER = "/usr/lib/raptor/flatpak-update-helper"
REBOOT_HELPER         = "/usr/lib/raptor/reboot-helper"
ROLLBACK_HELPER       = "/usr/lib/raptor/rollback-helper"
DESKTOP_SWITCH_HELPER = "/usr/lib/raptor/desktop-switch-helper"
REPO_REPAIR_HELPER    = "/usr/lib/raptor/repo-repair-helper"
UPDATE_ACTION         = "io.github.cerberus9dev.raptorupdate.update"
CHECK_ACTION          = "io.github.cerberus9dev.raptorupdate.check"
FLATPAK_ACTION        = "io.github.cerberus9dev.raptorupdate.flatpak"
REBOOT_ACTION         = "io.github.cerberus9dev.raptorupdate.reboot"
ROLLBACK_ACTION       = "io.github.cerberus9dev.raptorupdate.rollback"
DESKTOP_SWITCH_ACTION = "io.github.cerberus9dev.raptorupdate.desktop-switch"
REPAIR_ACTION         = "io.github.cerberus9dev.raptorupdate.repair"
# NOPASSWD rules that let the helpers run without a polkit agent.
SUDOERS_FILE          = "/etc/sudoers.d/raptor-update"
# Wall-clock budget for the whole privileged update. A large layer on a slow
# link can legitimately take a long time; the output is streamed live, and
# this bound only exists so a wedged helper cannot hang the GUI forever.
REBOOT_COUNTDOWN_SECS = 30
# Wall-clock budget for the live update check (rpm-ostree upgrade --check).
# Metadata only, a manifest fetch, seconds on a normal connection, so a
# slow or dead remote cannot stall the check forever.
LIVE_CHECK_SECS = 60
# The authoritative fallback resolves the real transaction with --download-only.
# Two 15-minute attempts plus the retry sleep fit inside this bound.
CHECK_TIMEOUT = 1860
# Keep a bounded local record of completed and failed update transactions.
UPDATE_STATE_HOME = os.environ.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state")
UPDATE_HISTORY_DIR = os.path.join(UPDATE_STATE_HOME, "raptor-update")
UPDATE_HISTORY_FILE = os.path.join(UPDATE_HISTORY_DIR, "history.log")
UPDATE_HISTORY_MAX_BYTES = 512 * 1024
UPDATE_HISTORY_MAX_ENTRY_CHARS = 128 * 1024
# The root update helper writes this after staging a deployment. It is the
# definitive record of what an update changed; the GUI shows it once after
# the reboot and keeps it for the "last update" view.
WHATS_NEW_FILE = "/var/lib/raptor/update-whats-new.json"
WHATS_NEW_SEEN_FILE = os.path.join(UPDATE_HISTORY_DIR, "whats-new-seen.json")
WHATS_NEW_MAX_BYTES = 64 * 1024
WHATS_NEW_MAX_PACKAGES = 2000
WHATS_NEW_MAX_PACKAGE_CHARS = 512

# Published release notes. A good fetch is cached under ~/.cache/ so the
# panel still has something to show when the network is down.
CHANGELOG_URL         = "https://raw.githubusercontent.com/Cerberus9-dev/Raptor-OS-Home-Edition/refs/heads/main/changelog.md"
CHANGELOG_CACHE       = os.path.expanduser("~/.cache/raptor-update/changelog.md")
CHANGELOG_MAX_BYTES   = 256 * 1024  # never dump an unbounded file into the changelog view

# Remove ANSI/VT100 escape sequences from command output:
#   CSI  ESC [ <params> <letter>
#   OSC  ESC ]  BEL  or  ESC ] ESC \
#   ESC + single printable char (ESC M, ESC c, )
#   bare carriage returns
ANSI_ESCAPE = re.compile(
    r"\x1b(?:"
    r"\[[0-9;]*[A-Za-z]"
    r"|\][^\x07\x1b]*(?:\x07|\x1b\\)"
    r"|[@-Z\\-_]"
    r")|\r",
    re.UNICODE,
)


# ── Helpers ───────────────────────────────────────────────────────────────────

def append_update_history(outcome, details):
    """Append a bounded, private local record of an update transaction."""
    timestamp = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime())
    details = (details or "").strip()
    if len(details) > UPDATE_HISTORY_MAX_ENTRY_CHARS:
        details = " earlier output truncated \n" + details[-UPDATE_HISTORY_MAX_ENTRY_CHARS:]
    entry_prefix = f"=== {timestamp} · {outcome} ===\n".encode("utf-8")
    entry_suffix = b"\n\n"
    max_detail_bytes = max(0, UPDATE_HISTORY_MAX_BYTES - len(entry_prefix) - len(entry_suffix))
    detail_bytes = (details or "(No command output was captured.)").encode("utf-8")
    if len(detail_bytes) > max_detail_bytes:
        marker = " earlier output truncated \n".encode("utf-8")
        available = max(0, max_detail_bytes - len(marker))
        tail = detail_bytes[-available:] if available else b""
        detail_bytes = marker[:max_detail_bytes] + tail
    entry_bytes = entry_prefix + detail_bytes + entry_suffix
    temporary = UPDATE_HISTORY_FILE + ".tmp"
    try:
        os.makedirs(UPDATE_HISTORY_DIR, mode=0o700, exist_ok=True)
        try:
            with open(UPDATE_HISTORY_FILE, "rb") as current:
                current.seek(max(0, os.path.getsize(UPDATE_HISTORY_FILE) - UPDATE_HISTORY_MAX_BYTES))
                previous_bytes = current.read()
        except FileNotFoundError:
            previous_bytes = b""
        combined_bytes = (previous_bytes + entry_bytes)[-UPDATE_HISTORY_MAX_BYTES:]
        combined = combined_bytes.decode("utf-8", errors="ignore")
        descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(descriptor, "w", encoding="utf-8") as history:
            history.write(combined)
            history.flush()
            os.fsync(history.fileno())
        os.replace(temporary, UPDATE_HISTORY_FILE)
        os.chmod(UPDATE_HISTORY_FILE, 0o600)
        return None
    except OSError as error:
        try:
            if os.path.exists(temporary):
                os.unlink(temporary)
        except OSError:
            pass
        return f"Could not save update history: {error}"


def read_staged_whats_new():
    """Read and bound the package record written by the root update helper."""
    try:
        if not os.path.isfile(WHATS_NEW_FILE):
            return None
        with open(WHATS_NEW_FILE, "rb") as handle:
            raw = handle.read(WHATS_NEW_MAX_BYTES + 1)
        if not raw:
            return None
        payload = json.loads(raw[:WHATS_NEW_MAX_BYTES].decode("utf-8", errors="replace"))
        if not isinstance(payload, dict):
            return None

        packages = []
        raw_packages = payload.get("packages")
        if isinstance(raw_packages, list):
            for item in raw_packages[:WHATS_NEW_MAX_PACKAGES]:
                text = ""
                if isinstance(item, str):
                    text = item
                elif isinstance(item, dict):
                    for key in ("name", "nevra", "package"):
                        candidate = item.get(key)
                        if isinstance(candidate, str) and candidate.strip():
                            text = candidate
                            break
                text = " ".join(text.split())
                if text:
                    packages.append(text[:WHATS_NEW_MAX_PACKAGE_CHARS])

        def bounded_text(key, limit):
            value = payload.get(key)
            return value[:limit] if isinstance(value, str) else ""

        record = {
            "version": bounded_text("version", 128),
            "commit": bounded_text("commit", 128),
            "staged_at": bounded_text("staged_at", 64),
            "summary": bounded_text("summary", WHATS_NEW_MAX_BYTES),
            "packages": packages,
        }
        if not (record["version"] or record["commit"] or record["staged_at"]
                or record["packages"] or record["summary"]):
            return None
        return record
    except (OSError, ValueError, TypeError):
        return None


def whats_new_identity(payload):
    """Stable identity for one staged deployment."""
    if not isinstance(payload, dict):
        return ("", "")
    return (str(payload.get("commit") or ""), str(payload.get("staged_at") or ""))


def read_seen_whats_new():
    try:
        with open(WHATS_NEW_SEEN_FILE, encoding="utf-8") as handle:
            data = json.load(handle)
        if isinstance(data, dict):
            return (str(data.get("commit") or ""), str(data.get("staged_at") or ""))
    except (OSError, ValueError, TypeError):
        pass
    return ("", "")


def write_seen_whats_new(payload):
    """Remember that this staged update's popup was closed, atomically."""
    temporary = ""
    try:
        os.makedirs(UPDATE_HISTORY_DIR, mode=0o700, exist_ok=True)
        commit, staged_at = whats_new_identity(payload)
        temporary = WHATS_NEW_SEEN_FILE + ".tmp"
        descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
            json.dump({
                "commit": commit,
                "staged_at": staged_at,
                "seen_at": time.strftime("%Y-%m-%d %H:%M:%S", time.localtime()),
            }, handle)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary, WHATS_NEW_SEEN_FILE)
        os.chmod(WHATS_NEW_SEEN_FILE, 0o600)
    except OSError:
        try:
            if temporary and os.path.exists(temporary):
                os.unlink(temporary)
        except OSError:
            pass


HISTORY_HEADER_RE = re.compile(r"^=== (.+?) · (.+?) ===$")


def read_update_history():
    """Read the local update log, newest content last.

    Returns (text, error). A missing log is not an error; it is an empty
    history. The read is bounded to the same window the writer keeps.
    """
    try:
        with open(UPDATE_HISTORY_FILE, "rb") as history:
            history.seek(max(0, os.path.getsize(UPDATE_HISTORY_FILE) - UPDATE_HISTORY_MAX_BYTES))
            text = history.read(UPDATE_HISTORY_MAX_BYTES).decode("utf-8", errors="replace")
        return text, None
    except FileNotFoundError:
        return "", None
    except OSError as error:
        return "", str(error)


def parse_update_history_entries(text, limit=3):
    """Return the most recent history entries, newest first.

    The writer's format is a `=== timestamp · outcome ===` header followed by
    free-form output. A size-truncated log can begin in the middle of an old
    entry, so lines before the first header are ignored.
    """
    entries = []
    current = None
    for raw_line in (text or "").splitlines():
        line = raw_line.rstrip()
        match = HISTORY_HEADER_RE.match(line)
        if match:
            if current is not None:
                entries.append(current)
            current = {
                "timestamp": match.group(1).strip(),
                "outcome": match.group(2).strip(),
                "details": [],
            }
        elif current is not None and line.strip():
            current["details"].append(line.strip())
    if current is not None:
        entries.append(current)
    return entries[-max(0, limit):][::-1] if limit else entries[::-1]


def history_entry_summary(entry, max_chars=180):
    """One readable line for the in-window history row."""
    details = [line for line in entry.get("details", []) if line.strip()]
    summary = " · ".join(details[:2]) if details else "No details recorded."
    summary = " ".join(summary.split())
    if len(summary) > max_chars:
        summary = summary[: max_chars - 1].rstrip() + ""
    return summary


SETTINGS_FILE = os.path.join(UPDATE_HISTORY_DIR, "settings.json")


def read_settings():
    """Read the update-manager preferences (defaults if absent/invalid)."""
    try:
        with open(SETTINGS_FILE, encoding="utf-8") as handle:
            data = json.load(handle)
        if isinstance(data, dict):
            return {
                "show_whats_new_on_boot": bool(data.get("show_whats_new_on_boot", True)),
            }
    except (OSError, ValueError, TypeError):
        pass
    return {"show_whats_new_on_boot": True}


def write_settings(prefs):
    """Persist update-manager preferences atomically."""
    temporary = ""
    try:
        os.makedirs(UPDATE_HISTORY_DIR, mode=0o700, exist_ok=True)
        temporary = SETTINGS_FILE + ".tmp"
        descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
            json.dump(prefs, handle)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary, SETTINGS_FILE)
        os.chmod(SETTINGS_FILE, 0o600)
    except OSError:
        try:
            if temporary and os.path.exists(temporary):
                os.unlink(temporary)
        except OSError:
            pass


def format_latest_updates_summary():
    """Short, plain-language summary for the boot popup.

    Deliberately does NOT dump the package list here: the popup should read as a
    quick "your update is ready, reboot to finish" note. The full package detail
    lives in Update History and in the manual What's New view so the popup stays
    a simple summary.
    """
    payload = read_staged_whats_new()
    if isinstance(payload, dict) and any(whats_new_identity(payload)):
        version = payload.get("version") or ""
        head = "Your Raptor OS update is ready."
        if version:
            head += f" (version {version})"
        return (
            f"{head}\n\n"
            "Reboot your computer to finish applying the update."
        )
    pending = gather_whats_new()
    if pending:
        return (
            "Updates are ready to install.\n\n"
            "Press Update to install them, then reboot when prompted."
        )
    return "No updates have been installed yet."


def format_staged_whats_new(payload):
    """Render the one-time post-update popup in everyday language."""
    if not isinstance(payload, dict):
        return ""
    packages = payload.get("packages") or []
    summary = payload.get("summary") or ""
    lines = ["Your Raptor OS update is ready.", ""]
    if summary.strip() and not summary.lstrip().startswith("{"):
        lines.append("What changed:")
        lines.append(summary[:200])
    elif packages:
        lines.append("Updated parts of the system:")
        for name in packages[:8]:
            lines.append(f"  • {name}")
        if len(packages) > 8:
            lines.append(f"  …and {len(packages) - 8} more.")
    else:
        lines.append("No detailed change notes were included with this update.")
    lines.append("")
    lines.append("Reboot your computer to finish applying the update.")
    return "\n".join(lines).strip()


def format_package_summary(payload):
    """Compact package summary for the permanent Update History entry."""
    if not isinstance(payload, dict):
        return ""
    packages = payload.get("packages") or []
    lines = []
    if payload.get("version"):
        lines.append(f"Version: {payload['version']}")
    if payload.get("commit"):
        lines.append(f"Deployment: {payload['commit']}")
    if packages:
        lines.append(f"Packages changed ({len(packages)}):")
        lines.extend(f"  {name}" for name in packages[:500])
        if len(packages) > 500:
            lines.append(f"   {len(packages) - 500} more packages not shown.")
    elif payload.get("summary"):
        lines.append("Package changes:")
        lines.append(payload["summary"][:16000])
    return "\n".join(lines).strip()


def read_cached_changelog():
    """Return the cached changelog and the time it was written, or "" values."""
    try:
        with open(CHANGELOG_CACHE, encoding="utf-8") as cache:
            cached = cache.read(CHANGELOG_MAX_BYTES + 1)
        if cached.strip():
            when = time.strftime(
                "%Y-%m-%d %H:%M",
                time.localtime(os.path.getmtime(CHANGELOG_CACHE)),
            )
            return cached[:CHANGELOG_MAX_BYTES], when
    except OSError:
        pass
    return "", ""


def fetch_changelog():
    """Fetch the remote changelog over verified TLS. No insecure fallback.

    A good fetch is cached under ~/.cache/raptor-update/ (capped in size) so
    an offline launch still shows something, labelled with when it was
    fetched. Nothing here raises, callers always get readable text.
    """
    import ssl
    import urllib.request

    try:
        context = ssl.create_default_context()
        request = urllib.request.Request(
            CHANGELOG_URL,
            headers={"User-Agent": "RaptorOS-UpdateManager/3"},
        )
        with urllib.request.urlopen(request, context=context, timeout=12) as response:
            raw = response.read(CHANGELOG_MAX_BYTES + 1).decode("utf-8", errors="replace")
            if raw.strip():
                text = raw[:CHANGELOG_MAX_BYTES]
                try:
                    os.makedirs(os.path.dirname(CHANGELOG_CACHE), exist_ok=True)
                    with open(CHANGELOG_CACHE, "w", encoding="utf-8") as cache:
                        cache.write(text)
                except OSError:
                    pass  # cache is best-effort; the fresh text still shows
                return text
    except Exception:
        pass
    cached, when = read_cached_changelog()
    if cached:
        return f"(Offline, showing the changelog cached on {when}.)\n\n{cached}"
    return (
        "Could not load changelog.\n\n"
        "Check your internet connection or visit:\n"
        "https://github.com/Cerberus9-dev/Raptor-OS-Home-Edition/blob/main/changelog.md"
    )


def _read_ostree_status():
    """Read rpm-ostree's cached state without refreshing remotes or downloading layers."""
    try:
        result = subprocess.run(
            ["rpm-ostree", "status", "--json"],
            capture_output=True, text=True, timeout=8,
        )
        if result.returncode != 0:
            detail = (result.stderr or result.stdout or "").strip()
            return None, f"Could not read local rpm-ostree state: {detail or result.returncode}"
        import json
        return json.loads(result.stdout), ""
    except subprocess.TimeoutExpired:
        return None, "Reading local rpm-ostree state timed out."
    except FileNotFoundError:
        return None, "rpm-ostree not found, is this an OSTree system?"
    except Exception as exc:
        return None, f"Could not read local rpm-ostree state: {exc}"


def _booted_version(status):
    """The version string of the running deployment, or a short checksum."""
    if not isinstance(status, dict):
        return ""
    deployments = status.get("deployments") or []
    booted = next(
        (item for item in deployments if item.get("booted") is True),
        None,
    )
    if not isinstance(booted, dict):
        return ""
    version = booted.get("version") or booted.get("base-version")
    if isinstance(version, str) and version.strip():
        return version.strip()
    checksum = booted.get("checksum")
    if isinstance(checksum, str) and checksum.strip():
        return checksum.strip()[:16]
    return ""


def _local_update_signal(status=None):
    """Inspect one already-read status document; never perform a network check here."""
    if status is None:
        status, error = _read_ostree_status()
        if status is None:
            return False, error

    deployments = status.get("deployments", [])
    booted = next(
        (item for item in deployments if item.get("booted") is True),
        None,
    )
    # Check a staged deployment before the cached-update flag. When an update
    # has already been downloaded, the only useful action is the reboot; the
    # cached flag may still say "new commit" and hide that distinction.
    if any(item.get("staged") is True
           for item in deployments if item.get("booted") is not True):
        return True, "System update downloaded, reboot to apply it."
    # Some rpm-ostree builds do not set `staged` on the newly deployed entry.
    # A staged update sits above the booted deployment, so the booted one is no
    # longer first. A pinned rollback can also sit first, so do not call that
    # an update. Never assume deployments[0] is booted.
    first = deployments[0] if deployments else None
    if (deployments and booted is not None and booted is not deployments[0]
            and not (isinstance(first, dict) and first.get("pinned") is True)):
        return True, "System update downloaded, reboot to apply it."

    cached_update = status.get("cached-update")
    if isinstance(cached_update, dict) and cached_update.get("ref-has-new-commit"):
        return True, "A system update is available."

    return False, "No update signal in the saved system state."


def _container_image_ref(origin):
    """Split a container-image origin into (registry, repository, tag).

    Returns None for classic OSTree refs, where rpm-ostree's own check is
    reliable, and for digest pins, where the moving tag says nothing about
    what an upgrade would actually do.
    """
    origin = (origin or "").strip()
    for prefix in ("ostree-image-signed:docker://",
                   "ostree-unverified-image:docker://",
                   "ostree-image-signed:registry:",
                   "ostree-unverified-image:registry:",
                   "ostree-unverified-registry:"):
        if origin.startswith(prefix):
            reference = origin[len(prefix):].strip()
            break
    else:
        return None
    if "@sha256:" in reference:
        return None
    registry, separator, repository = reference.partition("/")
    if not separator or not registry or not repository:
        return None
    if ":" in repository.rsplit("/", 1)[-1]:
        repository, tag = repository.rsplit(":", 1)
    else:
        tag = "latest"
    if not repository or not tag:
        return None
    return registry, repository, tag


def _booted_image_digests(deployment):
    """Image digests rpm-ostree recorded for the booted deployment.

    rpm-ostree has shipped builds that leave whitespace around the
    container-image-reference-digest value, so normalise it before comparing
    it with a registry response. A digest-pinned reference is also a valid
    local source of truth; an unpinned tag is handled by the registry call.
    """
    meta = deployment.get("base-commit-meta") or {}
    candidates = [deployment.get("container-image-reference-digest")]
    reference = deployment.get("container-image-reference") or ""
    if isinstance(reference, str) and "@sha256:" in reference:
        candidates.append(reference.rsplit("@", 1)[1])
    if isinstance(meta, dict):
        candidates.append(meta.get("ostree.manifest-digest"))
        candidates.append(meta.get("ostree.manifest.digest"))
    digests = set()
    for value in candidates:
        if not isinstance(value, str):
            continue
        value = value.strip()
        if value.startswith("sha256:") and len(value) == 71:
            digests.add(value)
    return digests


def _registry_tag_digests(registry, repository, tag):
    """Resolve a registry tag with plain HTTPS, no skopeo or jq needed.

    Returns (digests, error). The digest set holds the image index digest and
    the manifest digest for this machine's architecture, so whichever of the
    two rpm-ostree recorded locally still matches when the tag has not moved.
    """
    import hashlib
    import json as jsonlib
    import platform
    import re as regex
    import urllib.error
    import urllib.parse
    import urllib.request

    accept = ", ".join((
        "application/vnd.oci.image.index.v1+json",
        "application/vnd.docker.distribution.manifest.list.v2+json",
        "application/vnd.oci.image.manifest.v1+json",
        "application/vnd.docker.distribution.manifest.v2+json",
    ))
    host = {"docker.io": "registry-1.docker.io"}.get(registry, registry)
    url = f"https://{host}/v2/{repository}/manifests/{tag}"

    def fetch(target, accept_header, token=None):
        headers = {"User-Agent": "raptor-update", "Accept": accept_header}
        if token:
            headers["Authorization"] = f"Bearer {token}"
        return urllib.request.urlopen(
            urllib.request.Request(target, headers=headers), timeout=20)

    try:
        try:
            response = fetch(url, accept)
        except urllib.error.HTTPError as exc:
            if exc.code != 401:
                raise
            # Public registries hand out an anonymous pull token on demand.
            challenge = dict(regex.findall(
                r'(\w+)="([^"]*)"', exc.headers.get("WWW-Authenticate", "")))
            realm = challenge.get("realm")
            if not realm:
                return set(), "the registry did not say how to authenticate"
            query = urllib.parse.urlencode({
                key: challenge[key] for key in ("service", "scope")
                if challenge.get(key)})
            with fetch(realm + "?" + query, "application/json") as token_response:
                token = jsonlib.load(token_response).get("token") or ""
            if not token:
                return set(), "the registry refused an anonymous pull token"
            response = fetch(url, accept, token)
        with response:
            body = response.read()
            header_digest = response.headers.get("Docker-Content-Digest") or ""
        digests = {header_digest or "sha256:" + hashlib.sha256(body).hexdigest()}
        document = jsonlib.loads(body) if body else {}
        if isinstance(document, dict) and isinstance(document.get("manifests"), list):
            machine = platform.machine()
            wanted = {"x86_64": "amd64", "aarch64": "arm64",
                      "armv7hl": "arm"}.get(machine, machine)
            for entry in document["manifests"]:
                info = entry.get("platform") or {}
                media = entry.get("mediaType") or ""
                if (info.get("os") != "linux" or info.get("architecture") != wanted
                        or not media.startswith((
                            "application/vnd.oci.image.manifest",
                            "application/vnd.docker.distribution.manifest.v2"))):
                    continue
                if isinstance(entry.get("digest"), str):
                    digests.add(entry["digest"])
                break
        return digests, ""
    except urllib.error.HTTPError as exc:
        return set(), f"the registry answered HTTP {exc.code}"
    except Exception as exc:
        return set(), f"could not reach the registry: {exc}"


def _registry_has_newer_image(status):
    """True when the published tag points at an image this system does not run.

    rpm-ostree's check-only path can report "no update" on container-native
    images while an ordinary upgrade finds the newer published image
    (coreos/rpm-ostree #1579, #4891). The registry tag is the same ground
    truth an upgrade resolves, so a digest mismatch means a real update.

    Returns (True/False/None, reason). None means the comparison could not be
    made, and the caller keeps rpm-ostree's own answer instead of guessing.
    """
    if not isinstance(status, dict):
        return None, "no local deployment state to compare against"
    deployments = status.get("deployments") or []
    booted = next(
        (item for item in deployments if item.get("booted") is True), None)
    if not booted:
        return None, "no booted deployment to compare against"
    reference = _container_image_ref(booted.get("origin") or "")
    if reference is None:
        return None, ""          # classic ref or digest pin: nothing to compare
    registry, repository, tag = reference
    local = _booted_image_digests(booted)
    if not local:
        return None, "the booted deployment records no container image digest"
    remote, error = _registry_tag_digests(registry, repository, tag)
    if not remote:
        return None, error
    if local & remote:
        return False, ""
    return True, ""


def _privileged_update_check(emit=None):
    """Resolve the real rpm-ostree transaction when the cheap check is blind.

    The unprivileged check and the registry digest comparison are cheap, but
    they can both be inconclusive: rpm-ostree can omit the local image digest,
    the registry can be unreachable, or a build can report "no upgrade" for an
    OCI image that a real upgrade resolves. Running the same transaction with
    --download-only is authoritative and still cannot stage a deployment.
    It downloads only what the subsequent update would need, so a successful
    check is not wasted work.
    """
    if not _have("rpm-ostree"):
        return None, "Could not check for updates: rpm-ostree is not installed."
    if not (_have("sudo") or _have("pkexec")):
        return None, "Could not get administrator rights to resolve the update."
    if emit is not None:
        emit("The cheap check could not confirm the image state; resolving the "
             "real rpm-ostree transaction (download only, no deployment).\n")
    try:
        proc = run_privileged(CHECK_HELPER, action_id=CHECK_ACTION)
    except RuntimeError as exc:
        return None, f"Could not start the authoritative update check: {exc}"

    lines = []

    def _capture(line):
        lines.append(line)
        if emit is not None:
            emit(line)

    try:
        rc = stream_process(proc, _capture, timeout=CHECK_TIMEOUT)
    except Exception as exc:
        return None, f"The authoritative update check failed: {exc}"

    output = ANSI_ESCAPE.sub("", "".join(lines))
    if "AvailableUpdate:" in output:
        # The real transaction prints the pending version when it knows it.
        # Include it instead of making the user open a terminal to see what
        # the update actually is.
        version = re.search(r"^\s*Version:\s*(\S+)", output, re.I | re.M)
        commit = re.search(r"^\s*Commit:\s*([0-9a-fA-F]{6,64})", output, re.I | re.M)
        detail = ""
        if version:
            detail += f" (version {version.group(1)})"
        elif commit:
            detail += f" (commit {commit.group(1)[:12]})"
        return True, ("A system update is available" + detail
                      + ", rpm-ostree resolved a newer image.")
    if re.search(r"No update[s]? available|No upgrade available", output, re.I):
        return False, "No system update is available, checked just now."
    if rc == 0:
        return None, "The authoritative update check finished without a verdict."
    return None, f"The authoritative update check failed (exit {rc})."


def _looks_like_connectivity_failure(message):
    """Whether a failed live check is clearly a network problem.

    The authoritative fallback downloads the real update transaction, which
    is useful when `rpm-ostree --check` is inconclusive but useless when the
    machine is offline. Without this distinction an offline check could wait
    through two long download attempts before telling the user it failed.
    """
    text = (message or "").lower()
    return any(marker in text for marker in (
        "offline",
        "network",
        "no route to host",
        "could not resolve",
        "temporary failure in name resolution",
        "name or service not known",
        "connection refused",
        "connection reset",
        "connection timed out",
        "timed out",
        "timeout",
        "failed to download",
        "could not download",
        "http error",
        "tls",
        "dns",
    ))


def _quiet_update_verdict(status, emit=None):
    """Confirm a quiet check-only answer, falling back to the real transaction."""
    newer, reason = _registry_has_newer_image(status)
    if newer:
        if emit is not None:
            emit("The published image is newer than the booted one; "
                 "rpm-ostree's check-only answer missed it.\n")
        return True, ("A system update is available, the published image is "
                      "newer than this one.")
    if reason:
        # The registry comparison is the cheap way to catch the OCI false
        # negative. If it cannot answer (missing local digest, registry
        # unreachable), do not turn that blind spot into "up to date". The
        # caller can resolve the real transaction before showing a verdict.
        if emit is not None:
            emit(f"Registry cross-check could not confirm the image state: {reason}\n")
        return False, ("Could not verify whether a system update is available: "
                       f"{reason}.")
    return False, "No system update is available, checked just now."


def _live_ostree_check(status=None, emit=None):
    """Ask rpm-ostree directly whether a newer commit exists.

    This is the same check the user would run by hand, and it only fetches
    image metadata, it never downloads layers or stages a deployment, so
    it takes seconds on a normal connection. It runs in the check worker
    thread, never on the GUI thread.

    Returns (True, msg) when an update is available, (False, msg) when the
    system is current, and (None, error) when the check itself could not
    run. rpm-ostree uses exit 77 to mean "no upgrade available"; any other
    non-zero exit is a real failure. Upstream warns --check can be
    unreliable in rare layered-package cases; the real upgrade re-verifies
    before it stages anything, so a false positive here only ever offers
    an update that then turns out to be nothing.

    On container images it is worse than unreliable: it can answer "no
    update" while an ordinary upgrade finds the newer published image, the
    terminal updates and this window says there is nothing to install. A
    quiet answer is therefore cross-checked against the registry tag.
    """
    for attempt in (1, 2):
        try:
            result = subprocess.run(
                ["rpm-ostree", "upgrade", "--check"],
                capture_output=True, text=True, timeout=LIVE_CHECK_SECS,
            )
        except subprocess.TimeoutExpired:
            return None, "The live update check timed out."
        except FileNotFoundError:
            return None, "Could not check for updates: rpm-ostree is not installed."
        except Exception as exc:
            return None, f"Live update check failed: {exc}"

        output = ((result.stdout or "") + "\n" + (result.stderr or "")).strip()
        if "AvailableUpdate:" in output:
            match = re.search(r"AvailableUpdate:\s*Version:\s*(\S+)", output)
            version = f" (version {match.group(1)})" if match else ""
            return True, f"A system update is available{version}."
        if "No updates available." in output or "No upgrade available." in output:
            return _quiet_update_verdict(status, emit)
        if result.returncode == 0:
            # No marker text, but rpm-ostree's own exit code says an
            # update is available.
            return True, "A system update is available."
        if result.returncode == 77:
            return _quiet_update_verdict(status, emit)
        # A check that lands while the daemon is busy (the background
        # timer's own check, for example) fails with a transaction error.
        # That clears in seconds, so try once more before giving up.
        if attempt == 1 and "transaction" in output.lower() and "progress" in output.lower():
            time.sleep(10)
            continue
        # A broken third-party repo kills the whole sack before the check can
        # run ("Loading sack: Updating rpm-md repo 'x'"). Report it as its own
        # signal so check_for_updates can repair the repo and retry instead of
        # showing a raw download error the user cannot act on.
        if "Loading sack" in output or "cannot update repo" in output or "Updating rpm-md repo" in output:
            match = re.search(r"rpm-md repo '([^']+)'", output)
            return "__repo_error__", match.group(1) if match else ""
        detail = output.splitlines()[-1].strip() if output else f"exit {result.returncode}"
        return None, f"Could not check for system updates: {detail}"


def _repair_broken_repositories(emit=None):
    """Disable a third-party repo that 404s so rpm-ostree can load its sack.

    Runs the privileged repair helper (silent for wheel users through the
    NOPASSWD rule, one polkit prompt otherwise). Returns True when the helper
    reports success, so the caller can retry the live check.
    """
    if not (_have("sudo") or _have("pkexec")):
        if emit is not None:
            emit("No way to ask for administrator rights to repair repositories.\n")
        return False
    try:
        proc = run_privileged(REPO_REPAIR_HELPER, action_id=REPAIR_ACTION)
    except RuntimeError as exc:
        if emit is not None:
            emit(f"Could not repair repositories: {exc}\n")
        return False
    try:
        rc = stream_process(proc, emit or (lambda _line: None), timeout=300)
    except Exception as exc:
        if emit is not None:
            emit(f"Repository repair failed: {exc}\n")
        return False
    if rc != 0 and emit is not None:
        emit("Repository repair could not fix the problem automatically; "
             "the repository may need to be fixed or disabled by hand.\n")
    return rc == 0


def _needs_authoritative_check(status):
    """Whether a check-only "no update" can be a false negative here.

    OCI/bootc images and deployments with layered or overridden packages are
    the cases where `rpm-ostree upgrade --check` is known to miss work that an
    ordinary `rpm-ostree update` resolves. A classic, untouched OSTree ref is
    safe to answer with the cheap check. Raptor OS itself is an OCI image, so
    its normal check takes the authoritative path.
    """
    if not isinstance(status, dict):
        return False
    deployments = status.get("deployments") or []
    booted = next(
        (item for item in deployments if item.get("booted") is True),
        None,
    )
    if not isinstance(booted, dict):
        return False
    if _container_image_ref(booted.get("origin") or "") is not None:
        return True
    # These are the keys rpm-ostree uses for client-side package changes. A
    # non-empty list means an upgrade has more to resolve than the base ref.
    for key in (
        "requested-packages", "requested-local-packages",
        "requested-local-fileoverride-packages", "packages",
        "base-removals", "requested-base-removals",
        "base-local-replacements", "requested-base-local-replacements",
    ):
        value = booted.get(key)
        if isinstance(value, list) and value:
            return True
    return False


# rpm-ostree only accepts these AutomaticUpdatePolicy values. Anything else
# (notably "disabled") makes the daemon refuse to start, which breaks every
# update/refresh with a RegisterClient/NameHasNoOwner error.
_RPM_OSTREED_VALID_POLICIES = {"", "none", "mirror", "check", "apply"}


def _ensure_rpm_ostree_daemon(emit=None):
    """Self-heal a broken/unstarted rpm-ostree daemon so checks can run.

    Two common failures are repaired here, once, before a check:
      * /etc/rpm-ostreed.conf has an invalid AutomaticUpdatePolicy (e.g.
        "disabled"), which makes the daemon exit immediately. Rewrite it to
        "check" (metadata-only; downloads/applies nothing) and restart it.
      * the daemon is in a failed/start-limit-hit state. Reset the failure and
        start it (it is also socket-activated on demand).

    Returns True when the daemon is healthy (or was just repaired), False if it
    could not be fixed. Never raises; safe to call from worker threads.
    """
    def log(msg):
        if emit is not None:
            emit(msg + "\n")

    fixed = False
    # 1) Fix an invalid AutomaticUpdatePolicy in the config file.
    try:
        config = Path(os.environ.get("RAPTOR_RPM_OSTREED_CONFIG", "/etc/rpm-ostreed.conf"))
        if config.is_file():
            text = config.read_text(encoding="utf-8", errors="replace")
            m = re.search(r"(?im)^\s*AutomaticUpdatePolicy\s*=\s*(\S*)", text)
            current = m.group(1) if m else None
            has_daemon_group = re.search(r"(?m)^\s*\[Daemon\]", text) is not None
            # A keyfile must start with a [group] line; a bare key with no
            # [Daemon] group makes rpm-ostree fail with "Key file does not
            # start with a group" even when the value itself is valid.
            if current is not None and current not in _RPM_OSTREED_VALID_POLICIES:
                new_text = re.sub(
                    r"(?im)^(\s*AutomaticUpdatePolicy\s*=\s*)\S*",
                    r"\g<1>check",
                    text,
                )
                if new_text == text:  # no match (shouldn't happen); append under [Daemon]
                    new_text = re.sub(r"(?m)^(\[Daemon\])", r"\1\nAutomaticUpdatePolicy=check", text, count=1)
                try:
                    config.write_text(new_text, encoding="utf-8")
                    fixed = True
                    log(f"Corrected AutomaticUpdatePolicy '{current}' -> 'check' in {config}")
                except OSError as exc:
                    log(f"Could not write {config}: {exc}")
            elif current is None:
                # Key missing: add it under [Daemon] if present, else create.
                if has_daemon_group:
                    new_text = re.sub(r"(?m)^(\[Daemon\])", r"\1\nAutomaticUpdatePolicy=check", text, count=1)
                else:
                    new_text = text.rstrip() + "\n\n[Daemon]\nAutomaticUpdatePolicy=check\n"
                try:
                    config.write_text(new_text, encoding="utf-8")
                    fixed = True
                    log(f"Added AutomaticUpdatePolicy=check to {config}")
                except OSError as exc:
                    log(f"Could not write {config}: {exc}")
            elif not has_daemon_group:
                # Valid value but no [Daemon] group header: the keyfile is
                # unparseable. Wrap the existing key in a [Daemon] group.
                stripped = text.strip()
                if re.search(r"(?im)^\s*AutomaticUpdatePolicy\s*=", stripped):
                    new_text = "[Daemon]\n" + stripped + "\n"
                else:
                    new_text = "[Daemon]\nAutomaticUpdatePolicy=check\n"
                try:
                    config.write_text(new_text, encoding="utf-8")
                    fixed = True
                    log(f"Added missing [Daemon] group to {config}")
                except OSError as exc:
                    log(f"Could not write {config}: {exc}")
    except OSError as exc:
        log(f"Could not read {os.environ.get('RAPTOR_RPM_OSTREED_CONFIG', '/etc/rpm-ostreed.conf')}: {exc}")

    # 2) Reset a failed/start-limit-hit daemon and start it — but ONLY when the
    #    daemon is actually not answering. Probing health is read-only and does
    #    not need authentication, so a healthy daemon is left alone: otherwise
    #    every time the window opened we would reset/restart rpm-ostreed and
    #    pop an authentication prompt even though nothing was wrong.
    def _daemon_answers():
        try:
            probe = subprocess.run(
                ["rpm-ostree", "status"],
                capture_output=True, text=True, timeout=20,
            )
            return (probe.returncode == 0
                    or "Loaded:" in (probe.stdout or "")
                    or "Object:" in (probe.stdout or ""))
        except (OSError, subprocess.SubprocessError):
            return False

    def _daemon_active():
        # Fast, read-only unit state. "active" or "activating" means the daemon
        # is up or coming up (socket-activated); do not restart those even if a
        # single status probe timed out, or we would prompt for authentication
        # for no reason.
        try:
            state = subprocess.run(
                ["systemctl", "is-active", "rpm-ostreed.service"],
                capture_output=True, text=True, timeout=10,
            ).stdout.strip()
        except (OSError, subprocess.SubprocessError):
            return False
        return state in ("active", "activating")

    # Healthy if it answers OR the unit is active/activating. Only a daemon
    # that is genuinely failed/inactive and not answering gets reset+restarted
    # (and thus an authentication prompt).
    healthy = _daemon_answers() or _daemon_active()
    if fixed or not healthy:
        for cmd in (
            ["systemctl", "reset-failed", "rpm-ostreed.service"],
            ["systemctl", "restart", "rpm-ostreed.service"],
        ):
            try:
                subprocess.run(cmd, capture_output=True, text=True, timeout=30)
            except (OSError, subprocess.SubprocessError):
                pass
        # Give it a moment, then confirm the daemon answers.
        time.sleep(2)
        if _daemon_answers():
            return True

    # 3) Even if the probe is inconclusive, a successful config write is worth
    #    reporting; the next retry may succeed once the daemon is up.
    return fixed


def check_for_updates(emit=None):
    """Check for a system update: saved state first, live check when it is silent.

    The rpm-ostreed automatic check timer refreshes remote metadata in the
    background. The GUI reads its cached result instead of resolving and
    downloading an entire OCI image every time the user opens Update Manager.

    The saved state answers instantly when it knows an update is waiting
    or one is already staged. But it says nothing when the timer has never
    run, a fresh install, or a machine that has not rebooted since the
    image landed, and it carries no reliable "checked at" time, so a
    "nothing new" answer can be a day old. When the saved state has no
    update to report, ask rpm-ostree directly instead of telling the user
    nothing is available: the live check fetches metadata only, takes
    seconds, and runs in the check worker thread, so the window stays
    responsive. If the live check itself cannot run (offline, daemon
    busy), say so rather than quietly reporting "up to date" on stale data.

    A check-only answer is not the last word on container images: rpm-ostree
    can report no update while an ordinary upgrade finds the newer published
    image. A quiet answer is first confirmed against the registry tag digest;
    for OCI or layered deployments it is then resolved with the real
    download-only transaction, because a matching base digest does not prove
    that every pending image layer or layered package is present.
    """
    # Self-heal a broken/unstarted rpm-ostree daemon (e.g. an invalid
    # AutomaticUpdatePolicy left over from a bad config) so the check below can
    # actually talk to it. One attempt; if it can't fix things we report clearly.
    _ensure_rpm_ostree_daemon(emit)
    status, error = _read_ostree_status()
    if status is None:
        # A cold or busy daemon can fail this short local read while the live
        # check still answers, so fall through to it rather than giving up on
        # the whole check with an error the user cannot act on.
        if emit is not None:
            emit(f"Could not read the saved system state: {error}\n")
    else:
        has_update, message = _local_update_signal(status)
        if has_update:
            if emit is not None:
                emit("Saved system state already shows an update; no live check needed.\n")
            return True, message
    if emit is not None:
        emit("No saved update signal, checking live (metadata only, nothing will be installed).\n")
    live_has, live_msg = _live_ostree_check(status, emit)
    if live_has == "__repo_error__":
        if emit is not None:
            label = f" '{live_msg}'" if live_msg else ""
            emit(f"System updates are blocked by a broken repository{label}, repairing\n")
        if _repair_broken_repositories(emit):
            if emit is not None:
                emit("Repositories repaired, re-checking for system updates.\n")
            live_has, live_msg = _live_ostree_check()
        else:
            live_has, live_msg = None, (
                "A third-party software repository is broken and could not be "
                "repaired automatically. Disable it in /etc/yum.repos.d and "
                "check again."
            )
    if live_has is None:
        if emit is not None:
            emit(f"Live check could not run: {live_msg}\n")
        # The metadata check can also fail while the real transaction would
        # resolve cleanly (a busy daemon, a transient registry error). Do not
        # report that as "up to date"; let the authoritative fallback decide.
        # A clearly offline/failed-network check is different: downloading the
        # full transaction cannot succeed and would only make the user wait.
        if not _looks_like_connectivity_failure(live_msg):
            # Before the privileged (download-only) fallback, try to heal a
            # broken/unstarted daemon once, an invalid AutomaticUpdatePolicy
            # would otherwise make both the live and privileged checks fail.
            _ensure_rpm_ostree_daemon(emit)
            checked, checked_msg = _privileged_update_check(emit)
            if checked is not None:
                return checked, checked_msg
        msg = live_msg.rstrip()
        if not msg.endswith("."):
            msg += "."
        if status is not None:
            return False, msg + " The last saved state showed no update, try checking again."
        return False, msg + " Try checking again."
    if live_has is False and live_msg.startswith("Could not verify"):
        # The cheap registry comparison was inconclusive. Resolve the real
        # transaction before telling the user there is nothing to install.
        checked, checked_msg = _privileged_update_check(emit)
        if checked is not None:
            return checked, checked_msg
        return False, checked_msg
    if live_has is False and (status is None or _needs_authoritative_check(status)):
        # The registry comparison said the base image digest has not moved,
        # but the terminal can still pull new OCI layers or layered RPMs. A
        # check-only answer is not proof; resolve the real transaction with
        # --download-only (no deployment is created). This is the case in the
        # reported screenshot: the GUI said "no update" while rpm-ostree was
        # downloading layers. If the local status could not be read, the
        # deployment type is unknown, so verify rather than guess. On failure,
        # say the check could not verify the state rather than falling back to
        # a false "up to date".
        checked, checked_msg = _privileged_update_check(emit)
        if checked is not None:
            return checked, checked_msg
        return False, checked_msg
    if emit is not None:
        emit(f"Live check finished: {live_msg}\n")
    return live_has, live_msg


def check_flatpak_updates():
    """Check system and per-user Flatpak installations concurrently."""
    if not _have("flatpak"):
        return False, 0, ""

    def check_scope(scope):
        try:
            result = subprocess.run(
                ["flatpak", "remote-ls", "--app", "--updates", scope],
                capture_output=True, text=True, timeout=12,
            )
            if result.returncode != 0:
                detail = (result.stderr or result.stdout or "").strip()
                return 0, f"{scope[2:]}: {detail or 'check failed'}"
            count = sum(1 for line in result.stdout.splitlines() if line.strip())
            return count, ""
        except subprocess.TimeoutExpired:
            return 0, f"{scope[2:]}: check timed out"
        except Exception as exc:
            return 0, f"{scope[2:]}: {exc}"

    with ThreadPoolExecutor(max_workers=2) as pool:
        results = list(pool.map(check_scope, ("--system", "--user")))

    total = sum(count for count, _error in results)
    errors = [error for _count, error in results if error]
    if total:
        # Updates in one scope must not silently bury a failed check in the
        # other, report both, so a broken scope never looks "up to date".
        msg = f"{total} Flatpak app{'s' if total != 1 else ''} can be updated across system and user installs."
        if errors:
            msg += " Could not check every Flatpak installation: " + "; ".join(errors)
        return True, total, msg
    if errors:
        return False, 0, "Could not check every Flatpak installation: " + "; ".join(errors)
    return False, 0, "Flatpak apps are up to date."


def gather_whats_new():
    """Collect the exact changes an available update would install.

    This runs on a worker thread and only reads metadata: `upgrade --check`
    reports the pending version/commit, `db diff` lists the package changes
    for that commit, and Flatpak's remote listing names the apps with newer
    builds. Nothing here stages or downloads an update.
    """
    sections = []
    try:
        check = subprocess.run(
            ["rpm-ostree", "upgrade", "--check"],
            capture_output=True, text=True, timeout=90,
        )
        check_output = ANSI_ESCAPE.sub("", (check.stdout or "") + "\n" + (check.stderr or "")).strip()
    except subprocess.TimeoutExpired:
        check_output = ""
        sections.append("System update\n  The update check timed out; try Check Again.")
    except FileNotFoundError:
        check_output = ""
        sections.append("System update\n  rpm-ostree is not installed on this system.")
    except Exception as exc:
        check_output = ""
        sections.append(f"System update\n  Could not read update details: {exc}")

    if check_output:
        version = re.search(r"AvailableUpdate:\s*\n\s*Version:\s*(\S+)", check_output)
        commit = re.search(r"Commit:\s*([0-9a-fA-F]{6,64})", check_output)
        system_lines = ["System update"]
        if version:
            system_lines.append(f"  Version: {version.group(1)}")
        if commit:
            system_lines.append(f"  Commit: {commit.group(1)}")
        diff_text = ""
        diff_args = ["rpm-ostree", "db", "diff"]
        if commit:
            diff_args.append(commit.group(1))
        try:
            diff = subprocess.run(
                diff_args, capture_output=True, text=True, timeout=120,
            )
            diff_text = ANSI_ESCAPE.sub("", (diff.stdout or "") + "\n" + (diff.stderr or "")).strip()
            if diff.returncode != 0 and not diff_text:
                diff_text = f"(db diff exited {diff.returncode})"
        except subprocess.TimeoutExpired:
            diff_text = "(Package diff timed out.)"
        except Exception as exc:
            diff_text = f"(Could not read package diff: {exc})"
        if not diff_text or diff_text.startswith("(") or diff_text.startswith("error:"):
            # The pending commit is not always in the local object store yet.
            # `upgrade --preview` shows the same diff from the remote summary
            # and never downloads or stages anything.
            try:
                preview = subprocess.run(
                    ["rpm-ostree", "upgrade", "--preview"],
                    capture_output=True, text=True, timeout=120,
                )
                preview_text = ANSI_ESCAPE.sub(
                    "", (preview.stdout or "") + "\n" + (preview.stderr or "")).strip()
                if preview_text:
                    diff_text = preview_text
            except subprocess.TimeoutExpired:
                pass
            except Exception:
                pass
        if diff_text:
            if len(diff_text) > 16000:
                diff_text = diff_text[:16000] + "\n (truncated)"
            system_lines.append("")
            system_lines.append("Changed packages:")
            system_lines.append(diff_text)
        else:
            system_lines.append("")
            system_lines.append("No package-level changes were reported.")
        sections.append("\n".join(system_lines))

    flatpak_lines = []
    if _have("flatpak"):
        for scope in ("--system", "--user"):
            try:
                result = subprocess.run(
                    ["flatpak", "remote-ls", "--updates",
                     "--columns=application,version,origin", scope],
                    capture_output=True, text=True, timeout=30,
                )
                output = ANSI_ESCAPE.sub("", result.stdout or "").strip()
                if output:
                    flatpak_lines.append(f"{scope[2:].title()} Flatpaks:")
                    flatpak_lines.append(output)
                elif result.returncode != 0:
                    detail = (result.stderr or result.stdout or "").strip()
                    flatpak_lines.append(f"{scope[2:].title()} Flatpaks: {detail or 'check failed'}")
            except subprocess.TimeoutExpired:
                flatpak_lines.append(f"{scope[2:].title()} Flatpaks: check timed out")
            except Exception as exc:
                flatpak_lines.append(f"{scope[2:].title()} Flatpaks: {exc}")
    else:
        flatpak_lines.append("Flatpaks are not installed on this system.")
    sections.append("Flatpak updates\n" + ("\n".join(flatpak_lines) if flatpak_lines
                                           else "  No Flatpak updates are waiting."))

    text = "\n\n".join(section for section in sections if section.strip())
    return text or "No update details are available yet. Run Check Again first."


def _have(binary):
    """True if `binary` is on PATH."""
    return shutil.which(binary) is not None


def run_privileged(helper_path, action_id=None):
    """Spawn a privileged helper and return the running process.

    `sudo -n` is always tried first: the NOPASSWD drop-in in /etc/sudoers.d/raptor-update
    makes it silent, and when it is not allowed it refuses within milliseconds, so trying
    it costs nothing. Then pkexec (polkit prompt) with the helper's own action id, so
    the custom policy in io.github.cerberus9dev.raptorupdate.policy is actually selected
    instead of pkexec falling back to the generic org.freedesktop.policykit.exec action.
    The previous version tried to *read* /etc/sudoers.d/raptor-update to decide, but that
    file is mode 0440 root:root inside a 0750 directory, so an ordinary user could never
    read it: it always concluded "no sudoers" and demoted sudo behind a polkit prompt.
    Its refusal check also looked at stderr after merging stderr into stdout, so it could
    never see a refusal.

    `action_id` selects the polkit action for the pkexec fallback.
    """
    import io
    launchers = []
    if _have("sudo"):
        launchers.append(["sudo", "-n"])
    if _have("pkexec"):
        launchers.append(
            ["pkexec"] + (["--action", action_id] if action_id else [])
        )
    refusals = ("a password is required", "no password was provided",
                "may not run sudo", "not in the sudoers", "is not allowed to",
                "no tty present", "a terminal is required")
    last_error = ""
    for launcher in launchers:
        try:
            proc = subprocess.Popen(
                launcher + [helper_path],
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                bufsize=1,
                start_new_session=True,
            )
        except (FileNotFoundError, OSError):
            continue
        try:
            proc.wait(timeout=0.5)
        except subprocess.TimeoutExpired:
            return proc                      # still running after 0.5 s: it was accepted
        # It exited almost immediately. A refusal falls through to the next
        # launcher; anything else is a helper that really ran and finished.
        # Hand it back with its output and exit status, so callers report the
        # real result (the update helper uses 77 for "nothing to stage")
        # instead of an invented permission error.
        out = proc.stdout.read() if proc.stdout else ""
        if any(r in out.lower() for r in refusals):
            last_error = out.strip()
            continue
        proc.stdout = io.StringIO(out)
        return proc
    raise RuntimeError(
        "Could not get administrator permission to run "
        f"{helper_path}. {last_error or 'No way to ask for permission is available on this system.'} "
        "Try again, if it keeps failing, the system setup may need attention."
    )


def _stop_process_group(proc):
    """Stop a helper and its children without leaving rpm-ostree/Flatpak behind."""
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except (ProcessLookupError, PermissionError, OSError):
        try:
            proc.terminate()
        except Exception:
            pass
    try:
        proc.wait(timeout=5)
        return
    except Exception:
        pass
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError, OSError):
        try:
            proc.kill()
        except Exception:
            pass
    try:
        proc.wait(timeout=5)
    except Exception:
        pass


def stream_process(proc, emit, timeout):
    """Stream a process without blocking the GUI forever on a silent pipe.

    A dedicated reader owns TextIOWrapper reads. The caller consumes complete
    lines from a queue, so there is no select()+buffered-read race and the
    timeout remains effective even when the child stops producing output.
    """
    if proc.stdout is None:
        try:
            return proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            _stop_process_group(proc)
            return 124

    lines = Queue()
    finished = object()
    reader_done = threading.Event()

    def _reader():
        try:
            for line in proc.stdout:
                lines.put(line)
        except Exception as exc:
            lines.put(f"\nOutput stream error: {exc}\n")
        finally:
            reader_done.set()
            lines.put(finished)

    threading.Thread(target=_reader, daemon=True).start()
    deadline = time.monotonic() + timeout
    timed_out = False

    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            timed_out = True
            break
        try:
            item = lines.get(timeout=min(0.25, remaining))
        except Empty:
            if proc.poll() is not None and reader_done.is_set():
                break
            continue
        if item is finished:
            break
        if item:
            emit(item)

    if timed_out:
        emit("\nProcess timed out; stopping the helper and its child processes.\n")
        _stop_process_group(proc)
        return 124

    try:
        return proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        _stop_process_group(proc)
        return 124


class RaptorUpdateApp(Adw.Application):
    def __init__(self):
        super().__init__(application_id="io.github.cerberus9dev.RaptorUpdate")
        self.win = None
        self.connect("activate", self.on_activate)

    def on_activate(self, app):
        # Re-activating (dock click, second launch) brings the existing
        # window forward instead of opening a second copy of the app.
        if self.win is not None:
            self.win.present()
            return
        self.win = RaptorUpdateWindow(application=app)
        self.win.present()


class RaptorUpdateWindow(Adw.ApplicationWindow):
    def __init__(self, **kwargs):
        super().__init__(**kwargs)
        self.set_title("Raptor Update Manager")
        self.set_default_size(700, 640)
        self._update_running    = False
        self._rollback_running  = False
        self._desktop_switch_running = False
        self._ostree_has_update = False
        self._flatpak_has_update = False
        self._reboot_cancelled  = False
        # True once a system update is staged and waiting for a reboot.
        # The update button then reboots instead of re-running the update.
        self._reboot_pending    = False
        # Every check carries a generation. A check that was already running
        # when the user staged a rollback must not overwrite the rollback's
        # staged state (and its Reboot button) with an older "Update" result.
        self._check_generation  = 0
        self._update_log_capture = ""
        # Set on close-request. Worker threads keep running to completion,
        # but their idle_add callbacks must not touch widgets after the
        # window is gone, every UI callback below checks this first.
        self._destroyed = False
        self._staged_popup_shown = False
        self.connect("close-request", self._on_close_request)
        self._build_ui()
        self._validate_installation()
        self._check_generation += 1
        threading.Thread(target=self._do_check, args=(self._check_generation,),
                         daemon=True).start()
        threading.Thread(target=self._check_rollback_available, daemon=True).start()
        threading.Thread(target=self._check_desktop_switch_available, daemon=True).start()
        threading.Thread(target=self._load_changelog, daemon=True).start()
        # Let the window present first; the popup itself never blocks startup.
        GLib.timeout_add(1200, self._startup_whats_new)

    def _on_close_request(self, _window):
        self._destroyed = True
        app = self.get_application()
        if app is not None:
            app.win = None
        return False  # let the window close normally

    def _validate_installation(self):
        """Check that all required helpers and sudoers are present.
        A missing helper is shown in a sticky banner row (not the status
        row, which the update check overwrites) and logged to the console."""
        missing = []
        for helper in (UPDATE_HELPER, CHECK_HELPER, FLATPAK_UPDATE_HELPER, REBOOT_HELPER, ROLLBACK_HELPER, DESKTOP_SWITCH_HELPER):
            if not os.path.exists(helper):
                missing.append(f"Missing: {helper}")
        # NOTE: do not os.path.exists(SUDOERS_FILE) here. /etc/sudoers.d is mode 0750
        # root:root, so an ordinary user cannot see into it and the check always reported
        # the file as missing, even when it was installed correctly.
        if not (_have("sudo") or _have("pkexec")):
            missing.append("Neither sudo nor pkexec is available")
        if missing:
            msg = "Installation issues detected:\n" + "\n".join(missing) + \
                  "\n\nThe update manager may not work correctly. Please report this."
            GLib.idle_add(self._show_install_warning, msg)

    def _show_install_warning(self, msg):
        if self._destroyed:
            return
        self.warning_row.set_subtitle(msg.replace("\n", " "))
        self.warning_group.set_visible(True)
        self._append_log(msg + "\n")

    # ── UI ────────────────────────────────────────────────────────────────────

    def _build_ui(self):
        root = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        self.set_content(root)
        root.append(Adw.HeaderBar())

        outer_scroll = Gtk.ScrolledWindow()
        outer_scroll.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        outer_scroll.set_vexpand(True)
        root.append(outer_scroll)

        content = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=16)
        content.set_margin_top(24)
        content.set_margin_bottom(24)
        content.set_margin_start(24)
        content.set_margin_end(24)
        outer_scroll.set_child(content)

        # Banner
        banner = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
        banner.set_halign(Gtk.Align.CENTER)

        self.banner_icon = Gtk.Image.new_from_icon_name(
            "software-update-available-symbolic")
        self.banner_icon.set_pixel_size(64)
        self.banner_icon.add_css_class("accent")
        banner.append(self.banner_icon)

        title = Gtk.Label(label="<b>Raptor Update Manager</b>")
        title.set_use_markup(True)
        title.add_css_class("title-1")
        banner.append(title)

        self.subtitle = Gtk.Label(label="Checking for updates")
        self.subtitle.add_css_class("dim-label")
        banner.append(self.subtitle)
        content.append(banner)

        # Installation warning, hidden unless _validate_installation finds
        # something missing. Kept separate from the status row on purpose:
        # the update check rewrites that row and would clobber the warning.
        self.warning_group = Adw.PreferencesGroup()
        self.warning_group.set_visible(False)
        self.warning_row = Adw.ActionRow(title="Installation issue", subtitle="")
        warning_icon = Gtk.Image.new_from_icon_name("dialog-warning-symbolic")
        warning_icon.add_css_class("warning")
        self.warning_row.add_prefix(warning_icon)
        self.warning_group.add(self.warning_row)
        content.append(self.warning_group)

        # Status card
        status_group = Adw.PreferencesGroup()
        content.append(status_group)

        # System (rpm-ostree) row
        self.status_row = Adw.ActionRow(title="System (rpm-ostree)", subtitle="Checking")
        self.status_icon = Gtk.Image.new_from_icon_name("emblem-synchronizing-symbolic")
        self.status_icon.add_css_class("accent")
        self.status_row.add_prefix(self.status_icon)
        self.check_spinner = Gtk.Spinner()
        self.check_spinner.start()
        self.status_row.add_suffix(self.check_spinner)
        status_group.add(self.status_row)

        # Flatpak row
        self.flatpak_row = Adw.ActionRow(title="Flatpak Apps", subtitle="Checking")
        self.flatpak_icon = Gtk.Image.new_from_icon_name("emblem-synchronizing-symbolic")
        self.flatpak_icon.add_css_class("accent")
        self.flatpak_row.add_prefix(self.flatpak_icon)
        self.flatpak_spinner = Gtk.Spinner()
        self.flatpak_spinner.start()
        self.flatpak_row.add_suffix(self.flatpak_spinner)
        status_group.add(self.flatpak_row)

        # Update History, a local record built from history.log, so recent
        # updates stay readable offline without a network request.
        self.history_group = Adw.PreferencesGroup(title="Update History")
        self.history_group.set_description(
            "Recent system and app updates recorded on this device. "
            "The full output stays available in Update History.")
        content.append(self.history_group)

        self.history_empty_row = Adw.ActionRow(
            title="No updates recorded yet",
            subtitle="Completed and failed update runs will appear here.")
        empty_icon = Gtk.Image.new_from_icon_name("document-open-recent-symbolic")
        empty_icon.add_css_class("dim-label")
        self.history_empty_row.add_prefix(empty_icon)
        self.history_group.add(self.history_empty_row)

        self.history_view_row = Adw.ActionRow(
            title="View full history",
            subtitle="Open the complete local update log")
        self.history_view_row.set_activatable(True)
        self.history_view_row.connect(
            "activated", lambda _row: self.on_update_history_clicked(None))
        self.history_view_row.add_prefix(
            Gtk.Image.new_from_icon_name("document-open-recent-symbolic"))
        self.history_view_row.add_suffix(
            Gtk.Image.new_from_icon_name("go-next-symbolic"))
        self.history_group.add(self.history_view_row)
        self.history_entry_rows = []
        self._refresh_history_view()

        # Changelog, the published release notes, shown directly below the
        # local Update History. The fetch is cached, so an offline launch
        # still shows the last copy it downloaded.
        cl_group = Adw.PreferencesGroup(title="Changelog")
        content.append(cl_group)

        cl_scroll = Gtk.ScrolledWindow()
        cl_scroll.set_policy(Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.AUTOMATIC)
        cl_scroll.set_min_content_height(180)
        cl_scroll.set_vexpand(True)
        cl_scroll.add_css_class("card")

        self.cl_view = Gtk.TextView()
        self.cl_view.set_editable(False)
        self.cl_view.set_cursor_visible(False)
        self.cl_view.set_wrap_mode(Gtk.WrapMode.WORD_CHAR)
        self.cl_view.set_margin_top(8)
        self.cl_view.set_margin_bottom(8)
        self.cl_view.set_margin_start(8)
        self.cl_view.set_margin_end(8)
        self.cl_view.add_css_class("monospace")
        self.cl_buffer = self.cl_view.get_buffer()
        self.cl_buffer.set_text("Loading changelog")
        cl_scroll.set_child(self.cl_view)
        cl_group.add(cl_scroll)

        # Console, visible from the start so the update check shows its
        # live progress instead of looking hung while metadata refreshes.
        self.log_group = Adw.PreferencesGroup(title="Console")
        content.append(self.log_group)

        self._log_scroll = Gtk.ScrolledWindow()
        self._log_scroll.set_policy(Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.AUTOMATIC)
        self._log_scroll.set_min_content_height(160)
        self._log_scroll.set_vexpand(True)
        self._log_scroll.add_css_class("card")

        self.log_view = Gtk.TextView()
        self.log_view.set_editable(False)
        self.log_view.set_cursor_visible(False)
        self.log_view.set_wrap_mode(Gtk.WrapMode.WORD_CHAR)
        self.log_view.set_margin_top(8)
        self.log_view.set_margin_bottom(8)
        self.log_view.set_margin_start(8)
        self.log_view.set_margin_end(8)
        self.log_view.add_css_class("monospace")
        self.log_buffer = self.log_view.get_buffer()
        self._log_scroll.set_child(self.log_view)
        self.log_group.add(self._log_scroll)

        # Buttons
        btn_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=12)
        btn_box.set_halign(Gtk.Align.CENTER)
        content.append(btn_box)

        self.check_btn = Gtk.Button(label="Check Again")
        self.check_btn.add_css_class("pill")
        self.check_btn.set_sensitive(False)
        self.check_btn.connect("clicked", self.on_check_clicked)
        btn_box.append(self.check_btn)

        # Lazily fetches the pending package/app diff only when opened, so
        # the normal check stays fast. These stay clickable even with no saved
        # record. The handlers show a clear empty state instead of leaving a
        # greyed-out button that looks broken; a real record is picked up as
        # soon as one is written.
        self.whats_new_btn = Gtk.Button(label="What's New")
        self.whats_new_btn.add_css_class("pill")
        self.whats_new_btn.set_sensitive(True)
        self.whats_new_btn.set_tooltip_text(
            "See the exact packages this update changes, or what your last update changed")
        self.whats_new_btn.connect("clicked", self.on_whats_new_clicked)
        btn_box.append(self.whats_new_btn)

        self.history_btn = Gtk.Button(label="Update History")
        self.history_btn.add_css_class("pill")
        self.history_btn.set_sensitive(True)
        self.history_btn.set_tooltip_text("View the exact output from completed updates")
        self.history_btn.connect("clicked", self.on_update_history_clicked)
        btn_box.append(self.history_btn)

        # Preference: whether the latest-updates summary appears on boot.
        self.show_boot_btn = Gtk.Button(label="Show on boot")
        self.show_boot_btn.add_css_class("pill")
        self.show_boot_btn.set_tooltip_text(
            "Show the latest-updates summary after an update when the app starts. "
            "Turn off to only see it by opening Update Manager."
        )
        self.show_boot_btn.connect("clicked", self.on_show_boot_toggled)
        btn_box.append(self.show_boot_btn)
        self._sync_show_boot_button()

        self.update_btn = Gtk.Button(label="Update")
        self.update_btn.add_css_class("suggested-action")
        self.update_btn.add_css_class("pill")
        self.update_btn.set_sensitive(False)
        self.update_btn.connect("clicked", self.on_update_clicked)
        btn_box.append(self.update_btn)

        # Separate, manual reboot action. It stays hidden until a system
        # deployment is staged (after an update or rollback), and only reboots
        # when the user presses it, never automatically.
        self.reboot_btn = Gtk.Button(label="Reboot Now")
        self.reboot_btn.add_css_class("suggested-action")
        self.reboot_btn.add_css_class("pill")
        self.reboot_btn.set_sensitive(False)
        self.reboot_btn.set_visible(False)
        self.reboot_btn.connect("clicked", self.on_reboot_clicked)
        btn_box.append(self.reboot_btn)

        self.cancel_reboot_btn = Gtk.Button(label="Cancel Reboot")
        self.cancel_reboot_btn.add_css_class("pill")
        self.cancel_reboot_btn.set_visible(False)
        self.cancel_reboot_btn.connect("clicked", self.on_cancel_reboot)
        btn_box.append(self.cancel_reboot_btn)

        self.rollback_btn = Gtk.Button(label="Roll Back System")
        self.rollback_btn.add_css_class("pill")
        self.rollback_btn.add_css_class("destructive-action")
        self.rollback_btn.set_sensitive(False)
        self.rollback_btn.set_tooltip_text("Boot the previous Raptor OS deployment if an update caused problems")
        self.rollback_btn.connect("clicked", self.on_rollback_clicked)
        btn_box.append(self.rollback_btn)

        self.desktop_switch_btn = Gtk.Button(label="Switch Desktop Edition")
        self.desktop_switch_btn.add_css_class("pill")
        self.desktop_switch_btn.set_sensitive(False)
        self.desktop_switch_btn.set_tooltip_text(
            "Back up your desktop config and prepare to switch to the other "
            "Raptor OS edition (Plasma <-> Xfce). Requires reinstalling the "
            "other image while keeping /home.")
        self.desktop_switch_btn.connect("clicked", self.on_desktop_switch_clicked)
        btn_box.append(self.desktop_switch_btn)

        self.update_spinner = Gtk.Spinner()
        btn_box.append(self.update_spinner)

    # ── Changelog ─────────────────────────────────────────────────────────────

    def _load_changelog(self):
        cached, when = read_cached_changelog()
        if cached:
            GLib.idle_add(
                self._set_changelog,
                f"(Showing the changelog cached on {when}; refreshing)\n\n{cached}")
        text = fetch_changelog()
        GLib.idle_add(self._set_changelog, text)

    def _set_changelog(self, text):
        if self._destroyed:
            return
        self.cl_buffer.set_text(text)
        self.cl_view.scroll_to_iter(self.cl_buffer.get_start_iter(), 0, False, 0, 0)

    # ── Deployment recovery ───────────────────────────────────────────────────

    def _check_rollback_available(self):
        import json
        available = False
        try:
            result = subprocess.run(
                ["rpm-ostree", "status", "--json"],
                capture_output=True, text=True, timeout=20,
            )
            if result.returncode == 0:
                data = json.loads(result.stdout)
                deployments = data.get("deployments", []) if isinstance(data, dict) else []
                available = (
                    len(deployments) >= 2
                    and sum(1 for item in deployments
                            if isinstance(item, dict) and item.get("booted") is True) == 1
                )
        except Exception:
            # Any surprise here (odd JSON, a missing binary) just means no
            # rollback button; it must never kill the startup check.
            available = False
        GLib.idle_add(self._set_rollback_available, available)

    def _set_rollback_available(self, available):
        if self._destroyed:
            return
        self.rollback_btn.set_sensitive(available)

    def on_rollback_clicked(self, _btn):
        if self._update_running:
            return
        heading = "Roll Back Raptor OS?"
        body = (
            "Raptor OS will select the previous system deployment for the next boot. "
            "Your personal files are not intentionally changed. This does not roll back "
            "Flatpak apps or every setting in your home folder. Save open work, then restart "
            "after the rollback is staged. Continue?"
        )
        try:
            dialog = Adw.AlertDialog(heading=heading, body=body)
            dialog.add_response("cancel", "Cancel")
            dialog.add_response("rollback", "Stage Rollback")
            dialog.set_response_appearance("rollback", Adw.ResponseAppearance.DESTRUCTIVE)
            dialog.connect("response", self._on_rollback_confirmed)
            dialog.present(self)
        except AttributeError:
            dialog = Adw.MessageDialog(transient_for=self, heading=heading, body=body)
            dialog.add_response("cancel", "Cancel")
            dialog.add_response("rollback", "Stage Rollback")
            dialog.set_response_appearance("rollback", Adw.ResponseAppearance.DESTRUCTIVE)
            dialog.connect("response", self._on_rollback_confirmed)
            dialog.present()

    def _on_rollback_confirmed(self, _dialog, response):
        if response != "rollback":
            return
        if self._update_running or self._rollback_running:
            return
        self._rollback_running = True
        # Invalidate a check that started before this rollback. Its result
        # must not re-enable Update or replace the rollback's Reboot Now.
        self._check_generation += 1
        # That stale result will be ignored, so stop its spinners here; no
        # callback will stop them for us.
        self.check_spinner.stop()
        self.flatpak_spinner.stop()
        self.rollback_btn.set_sensitive(False)
        self.check_btn.set_sensitive(False)
        self.update_btn.set_sensitive(False)
        self.update_spinner.start()
        self._append_console("── Staging system rollback ──\n")
        threading.Thread(target=self._run_rollback, daemon=True).start()

    def _run_rollback(self):
        try:
            proc = run_privileged(ROLLBACK_HELPER, action_id=ROLLBACK_ACTION)
            rc = stream_process(
                proc,
                lambda line: GLib.idle_add(self._append_console, ANSI_ESCAPE.sub("", line)),
                timeout=120,
            )
        except Exception as exc:
            GLib.idle_add(self._on_rollback_done, -1, str(exc))
            return
        GLib.idle_add(self._on_rollback_done, rc, "")

    def _on_rollback_done(self, rc, error):
        if self._destroyed:
            return
        self._rollback_running = False
        self.update_spinner.stop()
        self.check_spinner.stop()
        self.flatpak_spinner.stop()
        self.check_btn.set_sensitive(True)
        if rc == 0:
            self._append_console("\nRollback staged successfully. Restart when ready to boot the previous deployment.\n")
            self._set_status(
                "Previous system selected. Restart to complete rollback.",
                "emblem-ok-symbolic", "success")
            self.subtitle.set_text("Rollback is ready; restart when you are ready.")
            self.rollback_btn.set_sensitive(False)
            # A successful rollback is a staged deployment just like an
            # update: reveal the manual Reboot button (no auto countdown).
            self._show_reboot_button()
        else:
            self._append_console(f"\nRollback failed: {error or f'exit {rc}'}.\n")
            self._set_status(
                "Rollback could not be staged. The current system was left in place.",
                "dialog-warning-symbolic", "warning")
            self.rollback_btn.set_sensitive(True)
            self.update_btn.set_sensitive(True)

    # ── Desktop Edition switch ───────────────────────────────────────────────

    def _check_desktop_switch_available(self):
        available = False
        try:
            result = subprocess.run(
                ["command", "-v", "raptor-desktop-switch"],
                capture_output=True, text=True, timeout=10,
            )
            available = (result.returncode == 0)
        except Exception:
            available = False
        GLib.idle_add(self._set_desktop_switch_available, available)

    def _set_desktop_switch_available(self, available):
        if self._destroyed:
            return
        self.desktop_switch_btn.set_sensitive(available)

    def on_desktop_switch_clicked(self, _btn):
        if self._update_running or self._rollback_running or self._desktop_switch_running:
            return
        heading = "Switch Desktop Edition?"
        body = (
            "On an atomic image the desktop is part of the read-only system, so "
            "changing desktops means reinstalling Raptor OS with the other "
            "edition (Plasma <-> Xfce) while keeping your /home folder. This "
            "action backs up your desktop configuration so nothing is lost: "
            "Plasma panel/layout settings, Xfce panel/theme settings, Raptor "
            "app data, Steam/Lutris/Wine data, and browser profiles. "
            "Documents, downloads, and game files are never touched. "
            "After reinstalling the other edition, run "
            "raptor-desktop-switch restore to bring your config back. Continue?"
        )
        try:
            dialog = Adw.AlertDialog(heading=heading, body=body)
            dialog.add_response("cancel", "Cancel")
            dialog.add_response("switch", "Back Up and Switch")
            dialog.set_response_appearance("switch", Adw.ResponseAppearance.DESTRUCTIVE)
            dialog.connect("response", self._on_desktop_switch_confirmed)
            dialog.present(self)
        except AttributeError:
            dialog = Adw.MessageDialog(transient_for=self, heading=heading, body=body)
            dialog.add_response("cancel", "Cancel")
            dialog.add_response("switch", "Back Up and Switch")
            dialog.set_response_appearance("switch", Adw.ResponseAppearance.DESTRUCTIVE)
            dialog.connect("response", self._on_desktop_switch_confirmed)
            dialog.present()

    def _on_desktop_switch_confirmed(self, _dialog, response):
        if response != "switch":
            return
        if self._update_running or self._rollback_running or self._desktop_switch_running:
            return
        self._desktop_switch_running = True
        self._check_generation += 1
        self.check_spinner.stop()
        self.flatpak_spinner.stop()
        self.desktop_switch_btn.set_sensitive(False)
        self.rollback_btn.set_sensitive(False)
        self.check_btn.set_sensitive(False)
        self.update_btn.set_sensitive(False)
        self.update_spinner.start()
        self._append_console("── Backing up desktop configuration ──\n")
        threading.Thread(target=self._run_desktop_switch, daemon=True).start()

    def _run_desktop_switch(self):
        try:
            proc = run_privileged(DESKTOP_SWITCH_HELPER, action_id=DESKTOP_SWITCH_ACTION)
            rc = stream_process(
                proc,
                lambda line: GLib.idle_add(self._append_console, ANSI_ESCAPE.sub("", line)),
                timeout=180,
            )
        except Exception as exc:
            GLib.idle_add(self._on_desktop_switch_done, -1, str(exc))
            return
        GLib.idle_add(self._on_desktop_switch_done, rc, "")

    def _on_desktop_switch_done(self, rc, error):
        if self._destroyed:
            return
        self._desktop_switch_running = False
        self.update_spinner.stop()
        self.check_spinner.stop()
        self.flatpak_spinner.stop()
        self.check_btn.set_sensitive(True)
        self.rollback_btn.set_sensitive(True)
        self.update_btn.set_sensitive(True)
        self.desktop_switch_btn.set_sensitive(True)
        if rc == 0:
            self._append_console("\nDesktop configuration backed up.\n")
            self._set_status(
                "Desktop config backed up. Reinstall with the other edition, "
                "keep /home, then run raptor-desktop-switch restore.",
                "emblem-ok-symbolic", "success")
            self.subtitle.set_text("Desktop switch backup complete.")
        else:
            self._append_console(f"\nDesktop switch backup failed: {error or f'exit {rc}'}.\n")
            self._set_status(
                "Desktop switch backup could not be staged. Nothing was changed.",
                "dialog-warning-symbolic", "warning")

    # ── Update History panel ─────────────────────────────────────────────────

    def _refresh_history_view(self):
        """Rebuild the compact history rows from the local log."""
        if self._destroyed:
            return
        for row in self.history_entry_rows:
            self.history_group.remove(row)
        self.history_entry_rows.clear()
        # Re-add the empty and footer rows after the entries so the footer is
        # always last, including on the first call during _build_ui().
        for row in (self.history_empty_row, self.history_view_row):
            try:
                if row.get_parent() is not None:
                    self.history_group.remove(row)
            except AttributeError:
                pass

        text, error = read_update_history()
        entries = parse_update_history_entries(text, limit=3) if not error else []
        if error:
            self.history_empty_row.set_title("Update history is unavailable")
            self.history_empty_row.set_subtitle(f"Could not read the local log: {error}")
        else:
            self.history_empty_row.set_title("No updates recorded yet")
            self.history_empty_row.set_subtitle(
                "Completed and failed update runs will appear here.")

        if not entries:
            self.history_group.add(self.history_empty_row)
        for entry in entries:
            row = Adw.ActionRow(
                title=entry["outcome"] or "Update",
                subtitle=f"{entry['timestamp']} · {history_entry_summary(entry)}")
            failed = any(
                marker in entry["outcome"].lower()
                for marker in ("fail", "error", "cancel", "rollback"))
            icon = Gtk.Image.new_from_icon_name(
                "dialog-warning-symbolic" if failed else "emblem-ok-symbolic")
            icon.add_css_class("warning" if failed else "success")
            row.add_prefix(icon)
            self.history_group.add(row)
            self.history_entry_rows.append(row)
        self.history_group.add(self.history_view_row)

    # ── Update check ──────────────────────────────────────────────────────────

    def on_check_clicked(self, btn):
        if self._update_running or self._rollback_running:
            return
        self._check_generation += 1
        self.check_btn.set_sensitive(False)
        self.update_btn.set_sensitive(False)
        self.check_spinner.start()
        self.flatpak_spinner.start()
        self._set_row_status(self.status_row, self.status_icon,
                             "Checking", "emblem-synchronizing-symbolic", "accent")
        self._set_row_status(self.flatpak_row, self.flatpak_icon,
                             "Checking", "emblem-synchronizing-symbolic", "accent")
        self.subtitle.set_text("Checking for updates")
        GLib.idle_add(self._clear_console)
        threading.Thread(target=self._do_check, args=(self._check_generation,),
                         daemon=True).start()

    def _do_check(self, generation):
        def _emit(line):
            GLib.idle_add(self._append_console, line)
        GLib.idle_add(self._append_console, "── Checking for updates ──\n")
        # Read the local deployment once for the installed-version row. This
        # is a local JSON read, not a network request; doing it before the
        # pool keeps it out of the check workers' critical path.
        status_snapshot, _status_error = _read_ostree_status()
        installed_version = _booted_version(status_snapshot)
        # The system check (saved state, then a live check when the saved
        # state is silent) and Flatpak's independent remote checks run
        # alongside each other rather than serially.
        try:
            with ThreadPoolExecutor(max_workers=2) as pool:
                ostree_future = pool.submit(check_for_updates, _emit)
                flatpak_future = pool.submit(check_flatpak_updates)
                ostree_has, ostree_msg = ostree_future.result()
                fp_has, _fp_n, fp_msg = flatpak_future.result()
        except Exception as exc:
            # A check that dies without reporting leaves the spinners
            # spinning and both buttons dead; surface it instead.
            GLib.idle_add(
                self._on_check_done, False,
                f"Could not complete the update check: {exc}",
                False, "Could not check Flatpak apps.", installed_version,
                generation)
            return
        GLib.idle_add(self._on_check_done, ostree_has, ostree_msg,
                      fp_has, fp_msg, installed_version, generation)

    def _on_check_done(self, ostree_has, ostree_msg, fp_has, fp_msg,
                       installed_version="", generation=None):
        if self._destroyed:
            return
        if generation is not None and generation != self._check_generation:
            return
        if self._rollback_running:
            # The rollback owns the buttons and status until it completes.
            return
        self._refresh_history_view()
        self._ostree_has_update  = ostree_has
        self._flatpak_has_update = fp_has
        # A deployment staged by an earlier run is not something to install
        # again; the only useful action is the reboot. check_for_updates says
        # so explicitly when the saved state already has a staged deployment.
        # Recompute this on every check: a deployment can disappear (rollback,
        # cleanup or a reboot) while the window stays open, and a stale True
        # would make the Update button reboot instead of checking again.
        ostree_failed = (not ostree_has and any(
            marker in (ostree_msg or "").lower()
            for marker in ("could not", "timed out", "error:", "not found", "failed")
        ))
        # Authoritative staged state (exit 0 = staged, 1 = none, 2 = unknown). Do not
        # infer it by grepping the check message for the word "reboot": a staged
        # deployment whose output omits that word would otherwise hide Reboot
        # Now, and a failed check must not erase a real pending reboot.
        staged_rc = 2
        try:
            staged_proc = subprocess.run(
                ["/usr/lib/raptor/has-staged-deployment"],
                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, timeout=30)
            staged_rc = staged_proc.returncode
        except (OSError, subprocess.SubprocessError):
            staged_rc = 2
        if staged_rc == 0:
            self._reboot_pending = True
        elif staged_rc == 1:
            # The check completed and positively reports no staged deployment.
            self._reboot_pending = False
        # staged_rc == 2 (could not determine) or a failed check: keep whatever
        # we had so Reboot Now is never hidden because of an inconclusive check.
        any_update = ostree_has or fp_has

        self.check_spinner.stop()
        self.flatpak_spinner.stop()
        self.check_btn.set_sensitive(True)

        fp_failed = (not fp_has and any(
            marker in (fp_msg or "").lower()
            for marker in ("could not", "timed out", "error:", "failed")
        ))

        # System row: a failed refresh is not the same as "up to date".
        # Include the booted deployment version so the user can see what is
        # installed without opening a terminal; never invent one if the local
        # status did not provide it.
        system_status = ostree_msg
        if installed_version:
            system_status = f"{ostree_msg} · Installed: {installed_version}"
        if ostree_has:
            self._set_row_status(self.status_row, self.status_icon,
                                 system_status, "software-update-available-symbolic", "accent")
        elif ostree_failed:
            self._set_row_status(self.status_row, self.status_icon,
                                 system_status, "dialog-warning-symbolic", "warning")
        else:
            self._set_row_status(self.status_row, self.status_icon,
                                 system_status, "emblem-ok-symbolic", "success")

        # Flatpak row
        if fp_msg:
            fp_icon = ("software-update-available-symbolic" if fp_has else
                       "dialog-warning-symbolic" if fp_failed else "emblem-ok-symbolic")
            fp_css  = "accent" if fp_has else "warning" if fp_failed else "success"
            self._set_row_status(self.flatpak_row, self.flatpak_icon,
                                 fp_msg, fp_icon, fp_css)
        else:
            # Flatpak is not installed (empty message): say so and clear the
            # "syncing" icon the row started with, instead of leaving it
            # spinning on a check that never ran.
            self._set_row_status(self.flatpak_row, self.flatpak_icon,
                                 "Flatpak not available.",
                                 "dialog-information-symbolic", "accent")

        # Header banner
        if self._reboot_pending:
            self.subtitle.set_text("System change staged, reboot to apply it.")
            self.banner_icon.set_from_icon_name("software-update-available-symbolic")
        elif any_update:
            self.subtitle.set_text("Updates are ready to install.")
            self.banner_icon.set_from_icon_name("software-update-available-symbolic")
        elif ostree_failed or fp_failed:
            self.subtitle.set_text("Could not complete the update check.")
            self.banner_icon.set_from_icon_name("dialog-warning-symbolic")
        else:
            self.subtitle.set_text(
                "No update was found. Update still runs rpm-ostree update.")
            self.banner_icon.set_from_icon_name("emblem-ok-symbolic")

        # The check is a convenience, not a gate. On container images the
        # check-only answer can miss a newer published image, so Update always
        # runs the real command the terminal would run. Reset the label to
        # "Update" even when nothing was found.
        self.update_btn.set_sensitive(True)
        self.update_btn.set_label("Update")
        self.whats_new_btn.set_sensitive(True)
        if self._reboot_pending:
            # A deployment is staged and waiting for a reboot: reveal the
            # manual Reboot button and disable Update (nothing new to install).
            self._show_reboot_button()
        else:
            # Nothing staged: hide Reboot and re-enable Update.
            self.reboot_btn.set_visible(False)
            self.reboot_btn.set_sensitive(False)
            self.update_btn.set_label("Update")
            self.update_btn.set_sensitive(True)

    def _set_row_status(self, row, icon, subtitle, icon_name, css):
        if self._destroyed:
            return
        row.set_subtitle(subtitle)
        icon.set_from_icon_name(icon_name)
        for c in ("success", "warning", "error", "accent"):
            icon.remove_css_class(c)
        icon.add_css_class(css)

    # Keep old name as alias for any other callers
    def _set_status(self, subtitle, icon_name, css):
        self._set_row_status(self.status_row, self.status_icon, subtitle, icon_name, css)

    # ── What's new ────────────────────────────────────────────────────────────

    def on_whats_new_clicked(self, btn):
        if self._update_running:
            return
        self.whats_new_btn.set_label("Loading details")
        threading.Thread(target=self._load_whats_new, daemon=True).start()

    def _startup_whats_new(self):
        """Kick off the post-update summary popup on boot (unless disabled).

        When "show on boot" is on, a summary of the latest update appears once
        per update after it is staged/reboot; the user can turn this off in the
        UI to only see it by opening Update Manager.
        """
        threading.Thread(target=self._load_boot_summary, daemon=True).start()
        return False  # one-shot GLib timeout

    def _load_boot_summary(self):
        prefs = read_settings()
        if not prefs.get("show_whats_new_on_boot", True):
            return
        payload = read_staged_whats_new()
        if not isinstance(payload, dict):
            return
        identity = whats_new_identity(payload)
        # Without a commit/timestamp we cannot tell one staged update from
        # another; never risk showing the same popup on every launch.
        if not any(identity) or identity == read_seen_whats_new():
            return
        GLib.idle_add(self._present_boot_summary, payload)

    def _present_boot_summary(self, payload):
        if self._destroyed or self._update_running or self._staged_popup_shown:
            return False
        text = format_latest_updates_summary()
        if not text:
            return False
        self._staged_popup_shown = True

        body = (
            "This is a short summary of what changed in your latest Raptor OS "
            "update. Turn this off in the window if you only want to see it by "
            "opening Update Manager. The full details are also saved in Update "
            "History."
        )
        self._present_text_dialog(
            "Latest updates",
            body,
            text,
            close_label="Got it",
            on_close=lambda: write_seen_whats_new(payload),
        )
        return False

    def _load_whats_new(self):
        try:
            if self._ostree_has_update or self._flatpak_has_update:
                text = gather_whats_new()
                heading = "What's new in this update"
                body = "These are the packages and apps waiting to be installed."
            else:
                payload = read_staged_whats_new()
                if payload:
                    text = format_staged_whats_new(payload)
                    heading = "What changed in your last update"
                    body = "The exact packages recorded when your last system update was staged."
                else:
                    text = ("No completed update record is available yet.\n\n"
                            "Run Check Again first; this view fills in after an update is staged.")
                    heading = "What's new"
                    body = "No update details are available yet."
        except Exception as error:
            text = f"Could not read update details: {error}"
            heading = "What's new"
            body = "The update details could not be read."
        GLib.idle_add(self._show_whats_new, text, heading, body)

    def _show_whats_new(self, text, heading, body):
        if self._destroyed:
            return
        self.whats_new_btn.set_label("What's New")
        self.whats_new_btn.set_sensitive(True)
        self._present_text_dialog(heading, body, text, close_label="Close")

    def _text_view(self, text):
        view = Gtk.TextView()
        view.set_editable(False)
        view.set_cursor_visible(False)
        view.set_wrap_mode(Gtk.WrapMode.WORD_CHAR)
        view.set_margin_top(10)
        view.set_margin_bottom(10)
        view.set_margin_start(10)
        view.set_margin_end(10)
        view.add_css_class("monospace")
        view.get_buffer().set_text(text or "")
        return view

    def _text_scroller(self, text):
        scroller = Gtk.ScrolledWindow()
        scroller.set_policy(Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.AUTOMATIC)
        scroller.set_min_content_height(340)
        scroller.set_min_content_width(560)
        scroller.add_css_class("card")
        scroller.set_child(self._text_view(text))
        return scroller

    def _sync_show_boot_button(self):
        prefs = read_settings()
        on = prefs.get("show_whats_new_on_boot", True)
        self.show_boot_btn.set_label("Show on boot" if on else "Show on boot: off")
        self.show_boot_btn.set_tooltip_text(
            "Show the latest-updates summary after an update when the app starts. "
            + ("Currently ON." if on else "Currently OFF (only shown when you open Update Manager).")
        )

    def on_show_boot_toggled(self, _btn):
        prefs = read_settings()
        prefs["show_whats_new_on_boot"] = not prefs.get("show_whats_new_on_boot", True)
        write_settings(prefs)
        self._sync_show_boot_button()

    def _present_text_dialog(self, heading, body, text, close_label="Close",
                             on_close=None):
        """Present a readable text view with the available libadwaita API.

        Adw.AlertDialog and the deprecated Adw.MessageDialog are tried in
        order. A plain Gtk.Window is the final fallback, so a saved record is
        never unreachable just because the installed libadwaita is older than
        the preferred dialog object.
        """
        if self._destroyed:
            return
        scroller = self._text_scroller(text)

        def finish(dialog, _response=None):
            if on_close is not None:
                try:
                    on_close()
                except Exception:
                    pass
            try:
                dialog.close()
            except Exception:
                pass

        # Preferred path: libadwaita 1.5+.
        try:
            dialog = Adw.AlertDialog(heading=heading, body=body)
            dialog.add_response("close", close_label)
            dialog.set_default_response("close")
            dialog.set_extra_child(scroller)
            dialog.connect("response", finish)
            dialog.present(self)
            return
        except Exception:
            pass

        # Older libadwaita: MessageDialog.
        try:
            dialog = Adw.MessageDialog(
                transient_for=self,
                heading=heading,
                body=body,
            )
            dialog.add_response("close", close_label)
            dialog.set_default_response("close")
            if hasattr(dialog, "set_extra_child"):
                dialog.set_extra_child(scroller)
            else:
                # A very old libadwaita may support MessageDialog without
                # extra children. Keep the content visible in the body rather
                # than opening an empty dialog.
                detail = text if len(text) <= 12000 else text[:12000] + "\n truncated "
                dialog.set_body(f"{body}\n\n{detail}")
            dialog.connect("response", finish)
            dialog.present()
            return
        except Exception:
            pass

        # Last resort: a normal GTK window, guaranteed to exist on GTK4.
        try:
            window = Gtk.Window(transient_for=self, modal=True, title=heading)
            window.set_default_size(620, 440)
            header = Gtk.HeaderBar()
            window.set_titlebar(header)
            box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)
            box.set_margin_top(12)
            box.set_margin_bottom(12)
            box.set_margin_start(12)
            box.set_margin_end(12)
            label = Gtk.Label(label=body, xalign=0, wrap=True)
            label.add_css_class("dim-label")
            box.append(label)
            box.append(scroller)
            close_btn = Gtk.Button(label=close_label)
            close_btn.set_halign(Gtk.Align.END)

            def close_fallback(*_args):
                if on_close is not None:
                    try:
                        on_close()
                    except Exception:
                        pass
                window.close()

            close_btn.connect("clicked", close_fallback)
            box.append(close_btn)
            window.set_child(box)
            window.present()
        except Exception as error:
            self._append_log(f"Could not open {heading}: {error}\n")

    def on_update_history_clicked(self, _btn):
        text, error = read_update_history()
        if error:
            text = f"Could not read update history: {error}"
        elif not text.strip():
            text = ("No completed update history has been saved yet.\n\n"
                    "After an update finishes or fails, its output is recorded here.")
        self.history_btn.set_sensitive(True)
        self._present_text_dialog(
            "Completed update history",
            "A local record of the packages and apps changed by completed updates.",
            text,
            close_label="Close",
        )

    def _record_update_history(self, outcome, extra_text=""):
        details = self._update_log_capture
        if extra_text:
            details = (details + "\n" + extra_text).strip()
        error = append_update_history(outcome, details)
        if error:
            self._append_log(error + "\n")
        else:
            self.history_btn.set_sensitive(True)
            self._refresh_history_view()

    # ── Update + reboot ───────────────────────────────────────────────────────

    def on_update_clicked(self, btn):
        if self._update_running or self._rollback_running:
            return
        if self._reboot_pending:
            # A deployment is already staged; the dedicated Reboot button is
            # the way to apply it. Nothing to install here.
            self.update_btn.set_sensitive(False)
            return
        # A successful system update is staged but does NOT reboot on its own;
        # the user presses the separate Reboot button that appears afterwards.
        if self._ostree_has_update:
            heading = "Install Update?"
            body = (
                "Save your work, this installs the staged system update. "
                "You can reboot whenever you're ready using the Reboot button."
            )
            go_label = "Update"
        else:
            heading = "Update System?"
            body = (
                "This runs rpm-ostree update. "
                "The computer will not restart by itself."
            )
            go_label = "Update"
        try:
            dialog = Adw.AlertDialog(heading=heading, body=body)
            dialog.add_response("cancel", "Cancel")
            dialog.add_response("go", go_label)
            dialog.set_response_appearance("go", Adw.ResponseAppearance.SUGGESTED)
            dialog.connect("response", self._on_confirm_response)
            dialog.present(self)
        except AttributeError:
            dialog = Adw.MessageDialog(transient_for=self, heading=heading, body=body)
            dialog.add_response("cancel", "Cancel")
            dialog.add_response("go", go_label)
            dialog.set_response_appearance("go", Adw.ResponseAppearance.SUGGESTED)
            dialog.connect("response", self._on_confirm_response)
            dialog.present()

    def _on_confirm_response(self, dialog, response):
        if response != "go":
            return
        self._update_log_capture = ""
        self._update_running   = True
        self._reboot_cancelled = False
        self.update_btn.set_sensitive(False)
        self.check_btn.set_sensitive(False)
        self.update_spinner.start()
        self.log_group.set_visible(True)
        self.log_buffer.set_text("")
        self._set_status(
            "Updating, do not close this window",
            "emblem-synchronizing-symbolic", "accent")
        self.subtitle.set_text("Installing update")
        threading.Thread(target=self._run_update, daemon=True).start()

    # Console helpers, always run on the main/GUI thread via idle_add, so
    # they are safe to call from the check/update worker threads directly.
    def _clear_console(self):
        if self._destroyed:
            return
        self.log_buffer.set_text("")

    def _append_console(self, text):
        if self._destroyed:
            return
        clean = ANSI_ESCAPE.sub("", text)
        if not clean:
            return
        end_iter = self.log_buffer.get_end_iter()
        self.log_buffer.insert(end_iter, clean)
        def _scroll():
            adj = self._log_scroll.get_vadjustment()
            adj.set_value(adj.get_upper() - adj.get_page_size())
            return False
        GLib.idle_add(_scroll)

    def _append_log(self, text):
        if self._destroyed:
            return
        if self._update_running:
            self._update_log_capture = (
                self._update_log_capture + str(text)
            )[-UPDATE_HISTORY_MAX_ENTRY_CHARS:]
        end_iter = self.log_buffer.get_end_iter()
        self.log_buffer.insert(end_iter, text)
        def _scroll():
            adj = self._log_scroll.get_vadjustment()
            adj.set_value(adj.get_upper() - adj.get_page_size())
            return False
        GLib.idle_add(_scroll)

    def _run_update(self):
        # Run rpm-ostree update only. Flatpak apps are not touched by this
        # button; they update independently via Flatpak's own daemon.
        # A successful update stages a deployment, then the system reboots
        # automatically to apply it.
        self.update_spinner.start()
        GLib.idle_add(self._append_log, "── Applying system update ──\n")
        try:
            proc = run_privileged(UPDATE_HELPER, action_id=UPDATE_ACTION)
        except RuntimeError as e:
            GLib.idle_add(self._append_log, f"\nERROR: {e}\n")
            GLib.idle_add(self._on_update_error, -1, str(e))
            return
        try:
            rc = stream_process(
                proc,
                lambda line: GLib.idle_add(self._append_log, ANSI_ESCAPE.sub("", line)),
                timeout=3 * 60 * 60,
            )
        except Exception as e:
            GLib.idle_add(self._append_log, f"\nERROR reading output: {e}\n")
            GLib.idle_add(self._on_update_error, -1, str(e))
            return
        if rc == 0:
            GLib.idle_add(self._on_update_success)
        elif rc == 77:
            # rpm-ostree had nothing to stage. Do not leave the user's Flatpak
            # apps outdated just because the system image is current: update
            # Flatpaks too. Flatpak is not installed, fall through to the
            # "nothing to update" outcome.
            if _have("flatpak"):
                GLib.idle_add(
                    self._append_log,
                    "\n── No system update to stage; updating Flatpak apps ──\n",
                )
                try:
                    proc = run_privileged(
                        FLATPAK_UPDATE_HELPER, action_id=FLATPAK_ACTION)
                except RuntimeError as e:
                    GLib.idle_add(self._append_log, f"\nERROR: {e}\n")
                    GLib.idle_add(self._on_flatpak_only_error, -1, str(e))
                    return
                try:
                    rc2 = stream_process(
                        proc,
                        lambda line: GLib.idle_add(
                            self._append_log, ANSI_ESCAPE.sub("", line)),
                        timeout=3 * 60 * 60,
                    )
                except Exception as e:
                    GLib.idle_add(self._append_log, f"\nERROR reading output: {e}\n")
                    GLib.idle_add(self._on_flatpak_only_error, -1, str(e))
                    return
                if rc2 == 0:
                    GLib.idle_add(self._on_flatpak_only_success)
                else:
                    GLib.idle_add(self._on_flatpak_only_error, rc2)
            else:
                GLib.idle_add(self._on_nothing_to_update)
        else:
            GLib.idle_add(self._on_update_error, rc)

    def _on_flatpak_only_success(self):
        if self._destroyed:
            return
        self._update_running = False
        self._ostree_has_update = False
        self._flatpak_has_update = False
        self.update_spinner.stop()
        self.update_btn.set_label("Update")
        self._record_update_history(
            "Flatpak update completed",
            "✓ Flatpak update completed.",
        )
        self._append_log("\n✓ Flatpak update completed.\n")
        self._set_status("Flatpak apps updated. No reboot required.",
                         "emblem-ok-symbolic", "success")
        self.subtitle.set_text("Apps updated successfully.")
        self.banner_icon.set_from_icon_name("emblem-ok-symbolic")
        self.update_btn.set_sensitive(False)
        self.check_btn.set_sensitive(True)

    def _on_flatpak_only_error(self, rc):
        if self._destroyed:
            return
        self._update_running = False
        self._ostree_has_update = False
        self.update_spinner.stop()
        self.update_btn.set_label("Update")
        self._record_update_history(
            f"Flatpak update failed (exit {rc})",
            f"✗ Flatpak update failed (exit {rc}).",
        )
        self._append_log(f"\n✗ Flatpak update failed (exit {rc}).\n")
        self._set_status("Flatpak update failed. Check the console and retry.",
                         "dialog-warning-symbolic", "warning")
        self.subtitle.set_text("Flatpak update did not complete.")
        self.banner_icon.set_from_icon_name("dialog-warning-symbolic")
        self.update_btn.set_sensitive(True)
        self.check_btn.set_sensitive(True)

    def _on_nothing_to_update(self):
        if self._destroyed:
            return
        self._update_running = False
        self._ostree_has_update = False
        self._flatpak_has_update = False
        self.update_spinner.stop()
        self._append_log(
            "\nEverything is up to date, rpm-ostree found nothing to install.\n")
        self._set_status("Everything is up to date. No reboot is needed.",
                         "emblem-ok-symbolic", "success")
        self.subtitle.set_text("No system update was available.")
        self.banner_icon.set_from_icon_name("emblem-ok-symbolic")
        self.update_btn.set_label("Update")
        self.update_btn.set_sensitive(True)
        self.check_btn.set_sensitive(True)

    def _on_update_success(self):
        if self._destroyed:
            return
        self.update_spinner.stop()
        self._update_running = False
        self._append_log("\n✓ System update staged.\n")
        # Persist the exact package list alongside the raw helper output, so
        # Update History answers "what actually changed?" later.
        package_summary = format_package_summary(read_staged_whats_new())
        self._record_update_history("System update staged, reboot required", package_summary)
        self.whats_new_btn.set_sensitive(True)
        # Clear the busy flag so the Reboot Now button and Check button actually
        # respond (on_reboot_clicked/on_check_clicked bail out while this is True,
        # which left Reboot Now doing nothing after a successful update).
        self.check_btn.set_sensitive(True)
        self._set_status(
            "Update installed.",
            "emblem-ok-symbolic", "success")
        self.subtitle.set_text("Update installed, press Reboot when you're ready.")
        # Stage the reboot button; do NOT reboot or start a countdown. The
        # reboot only happens when the user presses the Reboot button.
        self._reboot_pending = True
        self._show_reboot_button()

    def _show_reboot_button(self):
        """Show the manual Reboot button (a deployment is staged).

        There is deliberately no countdown: the system is left staged until
        the user presses Reboot Now.
        """
        self._reboot_pending = True
        self.reboot_btn.set_sensitive(True)
        self.reboot_btn.set_visible(True)
        self.cancel_reboot_btn.set_visible(False)
        self.update_btn.set_label("Update")
        self.update_btn.set_sensitive(False)  # staged; nothing new to install

    def _clear_sycoca_cache(self):
        # Clear the sycoca cache and deployment hash AFTER the reboot has
        # been triggered. The new OSTree deployment activates during the
        # reboot; if the stale cache is still on disk when Plasma starts
        # after the reboot, Kickoff shows blank categories. Wiping it here
        # guarantees the sycoca-rebuild.sh autostart will do a full clean
        # rebuild, but only once the reboot is actually happening, so a
        # failed reboot no longer destroys a cache the user still needs.
        try:
            import glob, os
            cache_dir = os.path.expanduser('~/.cache')
            for f in glob.glob(os.path.join(cache_dir, 'ksycoca6_*')) + \
                     glob.glob(os.path.join(cache_dir, 'ksycoca5_*')):
                try:
                    os.remove(f)
                except OSError:
                    pass
            # Remove the deployment hash so sycoca-rebuild.sh forces a
            # full --noincremental rebuild on next login regardless.
            deploy_hash = os.path.join(cache_dir, 'raptor-deploy-hash')
            if os.path.exists(deploy_hash):
                os.remove(deploy_hash)
            GLib.idle_add(self._append_log,
                '\nSycoca cache cleared, app launcher will rebuild on next login.\n')
        except Exception as e:
            GLib.idle_add(self._append_log, f'\nWarning: could not clear sycoca cache: {e}\n')

    def _do_reboot(self):
        if self._reboot_cancelled:
            GLib.idle_add(self._append_log,
                          "\nReboot cancelled, the system change is staged; reboot whenever you're ready.\n")
            return
        try:
            proc = run_privileged(REBOOT_HELPER, action_id=REBOOT_ACTION)
            try:
                rc = proc.wait(timeout=15)
                if rc not in (0, None):
                    raise RuntimeError(f"The reboot helper exited with status {rc}")
            except subprocess.TimeoutExpired:
                pass  # system is going down, expected
        except Exception as e:
            GLib.idle_add(self._on_reboot_failed, str(e))
            return
        if self._reboot_cancelled:
            # Cancelled while the reboot was being triggered; the reboot
            # itself cannot be recalled, so say so plainly.
            GLib.idle_add(self._append_log,
                          "\nReboot was already triggered before Cancel was clicked.\n")
            return
        self._clear_sycoca_cache()

    def _on_reboot_failed(self, detail):
        if self._destroyed:
            return
        self._update_running = False
        self.update_spinner.stop()
        self.cancel_reboot_btn.set_visible(False)
        self.check_btn.set_sensitive(True)
        # The update is still staged: re-show the manual Reboot button so the
        # user can try again (or restart when ready).
        self.reboot_btn.set_sensitive(True)
        self.reboot_btn.set_visible(True)
        self.update_btn.set_label("Update")
        self.update_btn.set_sensitive(False)
        self._set_status(
            "The system change is staged, but the reboot did not start. Press Reboot Now to try again, or restart when ready.",
            "dialog-warning-symbolic", "warning")
        self.subtitle.set_text("System change staged; the reboot did not start.")
        self._append_log(f"\nReboot error: {detail}\n")

    def on_reboot_clicked(self, btn):
        """Manual reboot: only happens when the user presses this button."""
        if self._destroyed or self._update_running or self._rollback_running:
            return
        if not self._reboot_pending:
            return
        self.reboot_btn.set_sensitive(False)
        self.cancel_reboot_btn.set_visible(False)
        self.update_spinner.start()
        self._set_status(
            "Restarting to apply the staged deployment.",
            "emblem-ok-symbolic", "success")
        self.subtitle.set_text("Restarting to apply the staged deployment.")
        threading.Thread(target=self._do_reboot, daemon=True).start()

    def on_cancel_reboot(self, btn):
        if self._destroyed:
            return
        # No countdown runs any more, so there is nothing to cancel; just keep
        # the staged deployment in place and leave the Reboot button available.
        self._reboot_cancelled = False
        self.cancel_reboot_btn.set_visible(False)
        self.reboot_btn.set_sensitive(True)
        self._set_status(
            "System change is staged. Press Reboot Now when you're ready.",
            "emblem-ok-symbolic", "success")
        self.subtitle.set_text("System change staged; restart when ready.")

    def _on_update_error(self, code, detail=""):
        if self._destroyed:
            return
        self._update_running = False
        self.update_spinner.stop()
        self.update_btn.set_sensitive(True)
        self.check_btn.set_sensitive(True)
        if detail:
            # "exit -1" says nothing; show the actual reason, trimmed to
            # fit the row, the full text is already in the console.
            short = " ".join(str(detail).split())[:200]
            subtitle = f"Update failed: {short}"
        else:
            subtitle = f"Update failed (exit {code}). See the console above and try again."
        self._record_update_history(
            f"System update failed (exit {code})",
            detail or f"System update failed with exit code {code}.",
        )
        self._set_status(subtitle, "dialog-error-symbolic", "error")
        self.subtitle.set_text("Something went wrong.")



if __name__ == "__main__":
    app = RaptorUpdateApp()
    sys.exit(app.run(sys.argv))
PYEOF
chmod +x /usr/bin/raptor-update

# ── Launcher wrapper ──────────────────────────────────────────────────────────
cat << 'EOF' > /usr/bin/raptor-update-launcher
#!/bin/bash
# Do NOT set DBUS_SESSION_BUS_ADDRESS here, the login session already sets it
# correctly. Overriding it with a uid formula breaks portal D-Bus calls.
export ADW_DISABLE_PORTAL=1
exec /usr/bin/raptor-update "$@"
EOF
chmod +x /usr/bin/raptor-update-launcher

# ── Custom icon ───────────────────────────────────────────────────────────────
mkdir -p /usr/share/icons/hicolor/scalable/apps
cat << 'SVGEOF' > /usr/share/icons/hicolor/scalable/apps/raptor-update.svg
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
  <defs>
    <radialGradient id="bg" cx="50%" cy="50%" r="50%">
      <stop offset="0%" stop-color="#1a2a1a"/>
      <stop offset="100%" stop-color="#0d150d"/>
    </radialGradient>
  </defs>
  <circle cx="32" cy="32" r="30" fill="url(#bg)" stroke="#33ff33" stroke-width="1.5"/>
  <line x1="32" y1="13" x2="32" y2="40" stroke="#33ff33" stroke-width="5"
        stroke-linecap="round"/>
  <polyline points="20,30 32,44 44,30" stroke="#33ff33" stroke-width="5"
            stroke-linecap="round" stroke-linejoin="round" fill="none"/>
  <rect x="18" y="49" width="28" height="4" rx="2" fill="#33ff33"/>
  <path d="M 14 22 A 20 20 0 0 1 50 22" fill="none" stroke="#69e886"
        stroke-width="2" stroke-linecap="round" opacity="0.6"/>
</svg>
SVGEOF

gtk-update-icon-cache -f /usr/share/icons/hicolor/ 2>/dev/null || true

# ── .desktop entry ────────────────────────────────────────────────────────────
# The filename matches the application ID so the desktop, the window and the
# app are all the same identity (StartupWMClass included, so the dock groups
# the running window under this launcher instead of a generic icon).
mkdir -p /usr/share/applications
cat << 'EOF' > /usr/share/applications/io.github.cerberus9dev.RaptorUpdate.desktop
[Desktop Entry]
Version=1.1
Type=Application
Name=Raptor Update Manager
GenericName=System Update Manager
Comment=Check and install Raptor OS system updates
Exec=/usr/bin/raptor-update-launcher
TryExec=/usr/bin/raptor-update-launcher
Icon=raptor-update
Terminal=false
Categories=X-RaptorOS;System;
Keywords=update;upgrade;system;raptor;ostree;bazzite;
StartupNotify=true
StartupWMClass=io.github.cerberus9dev.RaptorUpdate
X-KDE-SubstituteUID=false
EOF

# ── Post-update summary autostart ─────────────────────────────────────────────
# After a reboot, open the update manager once so the "What's new" popup is
# actually seen. The wrapper stays silent unless the staged update is still
# unseen, so it never opens a window on an ordinary login.
cat << 'EOF' > /usr/bin/raptor-update-whats-new
#!/bin/bash
set -u
[ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ] || exit 0
[ -x /usr/bin/raptor-update-launcher ] || exit 0
whats_new="/var/lib/raptor/update-whats-new.json"
[ -r "$whats_new" ] || exit 0
command -v jq >/dev/null 2>&1 || exit 0
state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/raptor-update"
seen="$state_dir/whats-new-seen.json"
# Honour the user's "Show on boot" preference: if it is off, never open the
# update manager automatically on login (only manual opening shows it).
if command -v jq >/dev/null 2>&1 && [ -r "$state_dir/settings.json" ]; then
    show_on_boot="$(jq -r '.show_whats_new_on_boot // true' "$state_dir/settings.json" 2>/dev/null || true)"
    [ "$show_on_boot" = "false" ] && exit 0
fi
commit="$(jq -r '.commit // ""' "$whats_new" 2>/dev/null || true)"
staged="$(jq -r '.staged_at // ""' "$whats_new" 2>/dev/null || true)"
# A record without an identity cannot be marked seen reliably; never loop.
[ -n "$commit" ] || [ -n "$staged" ] || exit 0
seen_commit=""
seen_staged=""
if [ -r "$seen" ]; then
    seen_commit="$(jq -r '.commit // ""' "$seen" 2>/dev/null || true)"
    seen_staged="$(jq -r '.staged_at // ""' "$seen" 2>/dev/null || true)"
fi
[ "$commit" = "$seen_commit" ] && [ "$staged" = "$seen_staged" ] && exit 0
# Let the panel, notification daemon and portal settle before showing it.
sleep 8
[ -x /usr/bin/raptor-update-launcher ] || exit 0
exec /usr/bin/raptor-update-launcher
EOF
chmod +x /usr/bin/raptor-update-whats-new

mkdir -p /etc/xdg/autostart
cat << 'EOF' > /etc/xdg/autostart/raptor-update-whats-new.desktop
[Desktop Entry]
Version=1.0
Type=Application
Name=Raptor Update Summary
Comment=Show what changed after a Raptor OS update
Exec=/usr/bin/raptor-update-whats-new
Icon=raptor-update
Terminal=false
NoDisplay=true
X-GNOME-Autostart-enabled=true
X-KDE-autostart-after=panel
OnlyShowIn=XFCE;KDE;GNOME;
EOF

# ── Self-check ────────────────────────────────────────────────────────────────
# The update manager is the one app that fails silently by design: if its
# helper is truncated, every check reports "no updates available" and the user
# simply stops receiving updates, with an empty build log. Verify each artifact
# landed and is non-empty; fail the build if not.
RAPTOR_EXPECTED_PAYLOAD="
/usr/bin/raptor-update
/usr/bin/raptor-update-launcher
/usr/bin/raptor-update-whats-new
/etc/xdg/autostart/raptor-update-whats-new.desktop
/usr/lib/raptor/update-helper
/usr/lib/raptor/check-helper
/usr/lib/raptor/flatpak-update-helper
/usr/lib/raptor/reboot-helper
/usr/lib/raptor/rollback-helper
/usr/lib/raptor/repo-repair-helper
/usr/lib/raptor/desktop-switch-helper
/usr/share/applications/io.github.cerberus9dev.RaptorUpdate.desktop
/usr/share/polkit-1/actions/io.github.cerberus9dev.raptorupdate.policy
"
raptor_missing=""
for raptor_f in $RAPTOR_EXPECTED_PAYLOAD; do
    [ -s "$raptor_f" ] || raptor_missing="$raptor_missing $raptor_f"
done
if [ -n "$raptor_missing" ]; then
    echo "UPDATE_MANAGER_PAYLOAD_MISSING:$raptor_missing" >&2
    exit 1
fi
# Syntax-check every generated helper and the GUI; verify the polkit XML too.
for raptor_shell in \
    /usr/bin/raptor-update-launcher \
    /usr/bin/raptor-update-whats-new \
    /usr/lib/raptor/update-helper \
    /usr/lib/raptor/check-helper \
    /usr/lib/raptor/flatpak-update-helper \
    /usr/lib/raptor/reboot-helper \
    /usr/lib/raptor/rollback-helper \
    /usr/lib/raptor/repo-repair-helper \
    /usr/lib/raptor/desktop-switch-helper; do
    if ! bash -n "$raptor_shell"; then
        echo "UPDATE_MANAGER_SHELL_SYNTAX_ERROR:$raptor_shell" >&2
        exit 1
    fi
done
python3 - <<'PY'
import ast
import xml.etree.ElementTree as ET
with open("/usr/bin/raptor-update", encoding="utf-8") as source:
    ast.parse(source.read(), filename="/usr/bin/raptor-update")
ET.parse("/usr/share/polkit-1/actions/io.github.cerberus9dev.raptorupdate.policy")
PY
echo "UPDATE_MANAGER_READY payload=$(echo $RAPTOR_EXPECTED_PAYLOAD | wc -w | tr -d ' ') files verified"
