#!/bin/bash
set -euo pipefail

# =============================================================================
# Raptor OS — laptop hardware recovery (touchpad, Wi-Fi, Bluetooth, mute LEDs)
#
# Installs the resume hook, Wi-Fi watchdog, and helpers under
# /usr/lib/raptor/. It adds no desktop applications or menu entries.
#
#   /usr/lib/systemd/system-sleep/raptor-resume   runs on every suspend/resume:
#        pre : remember whether Bluetooth and Wi-Fi were in use
#        post: re-bind the touchpad driver, bind mute LEDs, and (detached, so
#              resume is never delayed) recover Wi-Fi and Bluetooth
#   raptor-hardware.timer                         every minute: Wi-Fi watchdog,
#                                                 mute LEDs, adapter name and
#                                                 duplicate Bluetooth records
#   /usr/bin/raptor-bt-fix                        diagnose and connect
#   btusb enable_autosuspend=0                    USB Bluetooth never autosuspends
#
# Recovery never overrides the user (Wi-Fi/Bluetooth turned off on purpose stays
# off) and never uses `nmcli device disconnect`, which blocks autoconnect.
# =============================================================================

mkdir -p /usr/lib/raptor /usr/lib/systemd/system-sleep /usr/lib/modprobe.d

# ── One-time first-login welcome ─────────────────────────────────────────────
cat > /usr/bin/raptor-welcome.sh <<'WELCOME'
#!/usr/bin/env bash
set -euo pipefail

STATE_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/raptor"
STAMP="$STATE_DIR/welcome-done"
[[ -e "$STAMP" ]] && exit 0
mkdir -p "$STATE_DIR"

if ! command -v zenity >/dev/null 2>&1; then
    logger -t raptor-welcome "zenity unavailable; skipping welcome dialog" 2>/dev/null || true
    touch "$STAMP"
    exit 0
fi

RUNTIME_DIR="${XDG_RUNTIME_DIR:-/tmp}"
WELCOME_FILE="$(mktemp "$RUNTIME_DIR/raptor-welcome.XXXXXX")"
trap 'rm -f "$WELCOME_FILE"' EXIT
cat > "$WELCOME_FILE" <<'WELCOME_TEXT'
WELCOME TO RAPTOR OS HOME

A more welcoming, capable desktop — built to make your computer feel like yours again.

THE RAPTOR OS APP SUITE

• Raptor Cortex — understand your hardware, monitor system health, and choose
  power/performance behavior without digging through terminal commands.

• Raptor Update Manager — check for system and application updates in one place.

• Raptor Wallpaper — browse and apply wallpapers from a simple gallery.

• Raptor Music — manage and play your local music library and playlists.

• Shroudly — the upstream network-privacy app, packaged for Raptor OS.
  It can help work around deep-packet-inspection (DPI) blocking. Some features
  change proxy or network settings; review its prompts before enabling them.

• Raptor Wine — run Windows applications with the familiar Wine setup.

• Raptor Proton — optional Proton-powered compatibility for Windows games.
  It uses UMU/Proton outside the Steam client; normal Windows applications
  should continue to use standard Wine. Some games and protected software may not run.

YOUR COMPUTER, YOUR CHOICES

Raptor OS aims to be lightweight, stable, and understandable. Optional apps are
offered during setup instead of forcing a large software collection onto every PC.

Close or continue whenever you are ready. This welcome screen appears only once
for this user. The setup choices that follow can be skipped and revisited later.
WELCOME_TEXT

zenity --text-info --title="Welcome to Raptor OS Home" \
    --filename="$WELCOME_FILE" --width=760 --height=620 \
    --ok-label="Continue" || true
touch "$STAMP"
WELCOME
chmod 0755 /usr/bin/raptor-welcome.sh
bash -n /usr/bin/raptor-welcome.sh


# ── Wi-Fi: escalating reconnect (resume | watch | force) ─────────────────────
cat << 'WIFI' > /usr/lib/raptor/wifi-recover
#!/bin/bash
# usage: wifi-recover pre|resume|watch|force
MODE="${1:-watch}"
STATE_DIR="${RAPTOR_STATE_DIR:-/run/raptor}"
SETTLE="${RAPTOR_WIFI_SETTLE:-3}"          # grace period for NetworkManager after resume
COUNT_FILE="$STATE_DIR/wifi-fail-count"
mkdir -p "$STATE_DIR"
log() { logger -t raptor-wifi "$*" 2>/dev/null || echo "raptor-wifi: $*" >&2; }

# Prevent overlapping timer/resume recovery attempts from fighting each other.
exec 9>"$STATE_DIR/wifi-recover.lock"
flock -n 9 || exit 0

nmcli_status() { timeout 5 nmcli "$@" 2>/dev/null; }
nmcli_status general status >/dev/null || exit 0          # NetworkManager not running
wifi_devs()  { timeout 5 nmcli -t -f DEVICE,TYPE device 2>/dev/null | awk -F: '$2=="wifi"{print $1}'; }
dev_state()  { timeout 5 nmcli -t -g GENERAL.STATE device show "$1" 2>/dev/null | sed -n '1p'; }
connected()  { [[ "$(dev_state "$1")" == 100* ]]; }
busy()       { local s; s="$(dev_state "$1")"; [[ "$s" =~ ^(40|50|60|70|80|90)\  ]]; }
have_profiles() { nmcli_status -t -f TYPE connection show | grep -q '^802-11-wireless$'; }
wait_for()   { local d="$1" t="$2"; while (( t > 0 )); do connected "$d" && return 0; sleep 1; t=$((t-1)); done; return 1; }
known_in_range() {
    local known scan
    known="$(timeout 8 nmcli -t -f NAME,TYPE connection show 2>/dev/null | awk -F: '$2=="802-11-wireless" && count++ < 8 {print $1}' |
             while read -r n; do timeout 2 nmcli -g 802-11-wireless.ssid connection show "$n" 2>/dev/null; done)"
    scan="$(timeout 12 nmcli -t -f SSID device wifi list 2>/dev/null | sed 's/\\:/:/g')"
    [[ -n "$known" && -n "$scan" ]] && grep -Fxqf <(printf '%s\n' "$known") <(printf '%s\n' "$scan")
}
scan_empty() { [[ -z "$(timeout 12 nmcli -t -f SSID device wifi list 2>/dev/null | tr -d '[:space:]')" ]]; }

# Activate a saved profile whose network is actually in range. `device connect`
# asks NetworkManager to pick a network; this asks for a specific known profile,
# which is what a user does by hand when Wi-Fi does not come back on its own.
# Read-only with respect to the profiles: nothing is edited, nothing is turned
# off, and a profile the user disabled is never selected — `nmcli connection up`
# only activates a profile that is allowed to autoconnect or was picked here.
connect_known() {  # connect_known
    local name profile_ssid ssid d
    ssid="$(timeout 12 nmcli -t -f SSID device wifi list 2>/dev/null | sed 's/\\:/:/g' | awk 'NF' | sort -u)"
    [[ -n "$ssid" ]] || return 1
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        # Only a profile allowed to come up on its own. One the user set to
        # manual stays manual, even when its network is in range.
        [[ "$(timeout 3 nmcli -g connection.autoconnect connection show "$name" 2>/dev/null)" == yes ]] || continue
        profile_ssid="$(timeout 3 nmcli -g 802-11-wireless.ssid connection show "$name" 2>/dev/null)"
        [[ -n "$profile_ssid" ]] || continue
        grep -Fxq "$profile_ssid" <<<"$ssid" || continue
        log "L1b: activating the saved profile '$name' (its network is in range)"
        timeout 30 nmcli -w 25 connection up "$name" >/dev/null 2>&1 || true
        for d in $(wifi_devs); do wait_for "$d" 5 && return 0; done
    done < <(timeout 5 nmcli -t -f NAME,TYPE connection show 2>/dev/null |
             awk -F: '$2=="802-11-wireless" && count++ < 8 {print $1}')
    return 1
}

# ── Weak-link handling: back off 802.11 power save only when the link needs it ─
# 802.11 power save parks the radio between beacon intervals. On some adapters
# that shows up as a link that looks connected but behaves weakly (low
# throughput, high latency, frequent drops) even though other devices on the
# same network are fine. It is worth battery life, so it is not disabled for
# everyone: this switches it off only for a link that has stayed weak for three
# consecutive minutes, and puts it back once the link has been strong for five.
link_dbm() {  # dev -> negative dBm, empty when unavailable
    command -v iw >/dev/null 2>&1 || return 1
    timeout 5 iw dev "$1" link 2>/dev/null | awk '/signal:/{print $2; exit}'
}
power_save_on() {
    command -v iw >/dev/null 2>&1 || return 1
    timeout 5 iw dev "$1" get power_save 2>/dev/null | grep -q 'Power save: on'
}
set_power_save() {  # dev on|off
    timeout 5 iw dev "$1" set power_save "$2" >/dev/null 2>&1
}
tune_power_save() {  # dev
    local d="$1" dbm weak_n strong_n
    dbm="$(link_dbm "$d")" || return 0
    [[ "$dbm" =~ ^-[0-9]+$ ]] || return 0
    if power_save_on "$d"; then
        # Count consecutive minutes, not a total: one weak minute between good
        # ones is not a weak link, and a running total would switch power save
        # off for a link that recovered in between.
        if (( dbm <= -72 )); then
            weak_n=$(( $(cat "$STATE_DIR/wifi-weak-$d" 2>/dev/null || echo 0) + 1 ))
        else
            weak_n=0
        fi
        echo "$weak_n" > "$STATE_DIR/wifi-weak-$d"
        echo 0 > "$STATE_DIR/wifi-strong-$d"
        if (( weak_n >= 3 )); then
            if set_power_save "$d" off; then
                touch "$STATE_DIR/wifi-powersave-off-$d"
                log "Wi-Fi power save off on $d: the link has been weak (${dbm} dBm)"
            fi
        fi
        return 0
    fi
    [[ -e "$STATE_DIR/wifi-powersave-off-$d" ]] || return 0
    if (( dbm >= -65 )); then
        strong_n=$(( $(cat "$STATE_DIR/wifi-strong-$d" 2>/dev/null || echo 0) + 1 ))
    else
        strong_n=0
    fi
    echo "$strong_n" > "$STATE_DIR/wifi-strong-$d"
    if (( strong_n >= 5 )); then
        if set_power_save "$d" on; then
            rm -f "$STATE_DIR/wifi-powersave-off-$d"
            log "Wi-Fi power save back on for $d: the link recovered (${dbm} dBm)"
        fi
    fi
    return 0
}

level1() {  # make sure autoconnect is allowed, then ask NM to connect
    local d="$1"; log "L1: re-enable autoconnect and connect $d"
    nmcli_status device set "$d" autoconnect yes || true
    timeout 25 nmcli -w 20 device connect "$d" >/dev/null 2>&1 || true
    wait_for "$d" 5
}
level2() {  # power-cycle the radio
    local d="$1"; log "L2: power-cycling the Wi-Fi radio ($d)"
    timeout 8 nmcli radio wifi off 2>/dev/null || true; sleep 2; nmcli_status radio wifi on || true; sleep 3
    nmcli_status device set "$d" autoconnect yes || true
    wait_for "$d" 25
}
level3() {  # reload the driver
    local d="$1" drv
    drv="$(basename "$(readlink -f "${RAPTOR_SYSFS:-/sys}/class/net/$d/device/driver" 2>/dev/null)" 2>/dev/null)"
    [[ -n "$drv" && "$drv" != "." && "$drv" != "/" ]] || { log "L3: cannot determine driver for $d"; return 1; }
    log "L3: reloading Wi-Fi driver $drv"
    case "$drv" in
        iwlwifi) timeout 10 modprobe -r iwlmvm iwlmld iwlwifi 2>/dev/null; sleep 2; timeout 10 modprobe iwlwifi 2>/dev/null ;;
        *)       timeout 10 modprobe -r "$drv" 2>/dev/null; sleep 2; timeout 10 modprobe "$drv" 2>/dev/null ;;
    esac
    local i=0; until [[ -n "$(wifi_devs)" ]] || (( i++ >= 15 )); do sleep 1; done
    sleep 3
    for nd in $(wifi_devs); do nmcli_status device set "$nd" autoconnect yes || true; done
    d="$(wifi_devs | sed -n '1p')"; [[ -n "$d" ]] && wait_for "$d" 30
}

# Escalate only when there is evidence Wi-Fi SHOULD be working: a known network is
# in range, or the scan list is completely empty (a wedged driver sees nothing).
# If other networks are visible but none of ours, we are simply somewhere else and
# Wi-Fi is working fine -- leave it alone. force mode (manual) skips this check.
worth_escalating() { known_in_range || scan_empty; }

recover() {  # recover <mode> <dev> [stalled]
    local mode="$1" d="$2" stalled="${3:-no}"
    if [[ "$stalled" != yes ]]; then
        level1 "$d" && return 0
        connect_known && return 0
    else
        log "$mode: activation remained stuck; skipping another concurrent connect request"
    fi
    if [[ "$mode" != force ]]; then
        timeout 12 nmcli device wifi rescan >/dev/null 2>&1 || true; sleep 2
        worth_escalating || { log "$mode: no known network in range, leaving $d alone"; return 1; }
    fi
    level2 "$d" && return 0
    if [[ "$mode" != force ]]; then
        worth_escalating || { log "$mode: no known network in range after radio cycle, not reloading the driver"; return 1; }
    fi
    if [[ "$mode" == force ]]; then
        level3 "$d"
    else
        log "$mode: radio reset did not recover Wi-Fi; automatic driver reload skipped for safety"
        return 1
    fi
}

# pre: remember whether Wi-Fi was in use before suspend. Recovery after resume
# only ever happens for a link that existed; if the user was on Ethernet or Wi-Fi
# was off, resume must not touch the radio or the driver.
#
# systemd-sleep runs this hook after logind has already told NetworkManager to
# go to sleep, and NetworkManager drops the link at that point, so "connected
# right now" is often false on the way in even though the user was browsing a
# moment ago. A timestamp the watchdog keeps while the link is up closes that
# race: a link that was connected within the last fifteen minutes still counts
# as expected afterwards.
if [[ "$MODE" == pre ]]; then
    st=no
    for d in $(wifi_devs); do
        if connected "$d"; then
            st=yes
            date +%s > "$STATE_DIR/wifi-last-connected"
        fi
    done
    if [[ "$st" != yes ]]; then
        last="$(cat "$STATE_DIR/wifi-last-connected" 2>/dev/null || true)"
        if [[ "$last" =~ ^[0-9]+$ ]] && (( $(date +%s) - last <= 900 )); then
            st=yes
        fi
    fi
    echo "$st" > "$STATE_DIR/wifi-was-connected"
    exit 0
fi

for dev in $(wifi_devs); do
    case "$MODE" in
        force)
            nmcli_status radio wifi on || true
            connected "$dev" && { log "force: $dev already connected"; continue; }
            recover force "$dev" && log "force: $dev reconnected" || log "force: $dev still not connected"
            ;;
        resume)
            have_profiles || continue
            [[ "$(nmcli_status radio wifi)" == enabled ]] || continue   # user turned Wi-Fi off
            was="$(cat "$STATE_DIR/wifi-was-connected" 2>/dev/null || true)"
            if [[ "$was" != yes ]]; then
                if [[ -n "$was" ]]; then
                    log "resume: Wi-Fi was not connected before suspend, not touching it"; continue
                fi
                # No record at all: the pre hook did not run (or /run was cleared).
                # Nothing is guessed from that — only a saved network that is in
                # range is activated, and a user with the radio off was caught above.
                sleep "$SETTLE"
                connected "$dev" && continue
                log "resume: no pre-suspend record; trying a saved network in range"
                if connect_known; then
                    log "resume: $dev reconnected"
                else
                    log "resume: no saved network in range"
                fi
                continue
            fi
            sleep "$SETTLE"                          # give NetworkManager its normal chance
            n=0; while busy "$dev" && (( n++ < 20 )); do sleep 1; done
            connected "$dev" && continue
            log "resume: $dev not connected after resume"
            if busy "$dev"; then
                recover resume "$dev" yes && log "resume: $dev reconnected" || log "resume: $dev still not connected"
            else
                recover resume "$dev" && log "resume: $dev reconnected" || log "resume: $dev still not connected"
            fi
            ;;
        watch)
            have_profiles || { echo 0 > "$COUNT_FILE"; continue; }
            [[ "$(nmcli_status radio wifi)" == enabled ]] || { echo 0 > "$COUNT_FILE"; continue; }
            if connected "$dev"; then
                touch "$STATE_DIR/wifi-ever-connected"
                date +%s > "$STATE_DIR/wifi-last-connected"
                echo 0 > "$COUNT_FILE"
                echo 0 > "$STATE_DIR/wifi-busy-count-$dev"
                tune_power_save "$dev"
                continue
            fi
            # A connecting/configuring state is not proof of health. Give
            # NetworkManager three timer intervals (about three minutes) to
            # finish, then treat a persistent activation as a stalled attempt.
            stalled=no
            if busy "$dev"; then
                busy_n=$(( $(cat "$STATE_DIR/wifi-busy-count-$dev" 2>/dev/null || echo 0) + 1 ))
                echo "$busy_n" > "$STATE_DIR/wifi-busy-count-$dev"
                if (( busy_n < 3 )); then
                    echo 0 > "$COUNT_FILE"
                    continue
                fi
                log "watch: $dev has remained in an activation state for about three minutes"
                stalled=yes
                echo 0 > "$STATE_DIR/wifi-busy-count-$dev"
            else
                echo 0 > "$STATE_DIR/wifi-busy-count-$dev"
            fi
            # Wi-Fi that never connected this boot (Ethernet-only use, nothing in range)
            # is not "dropped": never escalate on it.
            [[ -e "$STATE_DIR/wifi-ever-connected" ]] || { echo 0 > "$COUNT_FILE"; continue; }
            if [[ "$stalled" == yes ]]; then
                echo 0 > "$COUNT_FILE"
                recover watch "$dev" yes && log "watch: $dev recovered from stalled activation" || log "watch: $dev remains disconnected after bounded recovery"
                continue
            fi
            n=$(( $(cat "$COUNT_FILE" 2>/dev/null || echo 0) + 1 ))
            echo "$n" > "$COUNT_FILE"
            if   (( n == 1 )); then timeout 12 nmcli device wifi rescan >/dev/null 2>&1 || true; level1 "$dev" || connect_known
            elif (( n == 3 )) && { known_in_range || scan_empty; }; then level2 "$dev"
            elif (( n >= 8 )); then
                echo 0 > "$COUNT_FILE"
                log "watch: repeated Wi-Fi failures; automatic driver reload is disabled (use explicit recovery if needed)"
            fi
            ;;
        live)
            # Event-driven (NetworkManager dispatcher): react promptly when a
            # known network appears or the link changes. Fast path only — no
            # long escalation, no driver reload; the periodic watchdog still
            # handles stubborn cases. Never touches a manual/off profile.
            have_profiles || continue
            [[ "$(nmcli_status radio wifi)" == enabled ]] || continue
            if connected "$dev"; then
                touch "$STATE_DIR/wifi-last-connected" 2>/dev/null || true
                continue
            fi
            # Refresh the scan list instead of trusting a possibly stale
            # cached one: a network that just appeared must show up before we
            # try to activate a profile for it.
            timeout 12 nmcli device wifi rescan >/dev/null 2>&1 || true
            sleep 2
            if connect_known; then
                log "live: $dev reconnected to a known network"
            else
                log "live: no known network in range on $dev"
            fi
            ;;
    esac
done
exit 0
WIFI
chmod +x /usr/lib/raptor/wifi-recover

# Live Wi-Fi refresh: react to NetworkManager events (link up, connectivity
# change, DHCP change, scan results) and promptly re-activate the best known
# profile — without toggling Wi-Fi off/on. The periodic watchdog still exists
# as a backstop; this makes the refresh immediate when a network appears.
cat << 'LIVEDISP' > /etc/NetworkManager/dispatcher.d/99-raptor-wifi-live
#!/bin/bash
# Raptor OS: live Wi-Fi refresh. Fires on NetworkManager dispatcher events.
# Re-activates a known profile whose network is in range when the link comes
# up or connectivity changes, so we reconnect promptly without a manual
# off/on cycle. Never disables autoconnect or touches user-disabled profiles.
ACTION="$1"
INTERFACE="$2"
case "$ACTION" in
    up|connectivity|dhcp4-change|dhcp6-change|wifi-scan|ready)
        # Only act on Wi-Fi devices; leave ethernet/vpn alone.
        case "${INTERFACE}" in
            wlp*|wlan*|wlx*) ;;
            *) exit 0 ;;
        esac
        ;;
    *)
        exit 0
        ;;
esac

LIB="/usr/lib/raptor"
[ -x "$LIB/wifi-recover" ] || exit 0

# Light debounce: rapid scan/connectivity events should not spawn many passes.
LOCK="/run/raptor/wifi-live.lock"
exec 9>"$LOCK" 2>/dev/null || exit 0
flock -n 9 || exit 0

# If already connected and healthy, do nothing (avoid needless reactivation).
if timeout 5 nmcli -t -f GENERAL.STATE device show "$INTERFACE" 2>/dev/null | grep -q '^100'; then
    exit 0
fi

# Ask wifi-recover to reactivate a known in-range profile (fast path).
timeout 40 "$LIB/wifi-recover" live "$INTERFACE" >/dev/null 2>&1 || true
exit 0
LIVEDISP
# Ensure the dispatcher dir exists (NetworkManager runs scripts there).
mkdir -p /etc/NetworkManager/dispatcher.d 2>/dev/null || true
chmod 0755 /etc/NetworkManager/dispatcher.d 2>/dev/null || true
chmod 0755 /etc/NetworkManager/dispatcher.d/99-raptor-wifi-live 2>/dev/null || true

# ── Bluetooth: escalating recovery (pre | resume | force) ────────────────────
cat << 'BT' > /usr/lib/raptor/bt-recover
#!/bin/bash
# usage: bt-recover pre|resume|force
MODE="${1:-resume}"
SYSFS="${RAPTOR_SYSFS:-/sys}"
STATE_DIR="${RAPTOR_STATE_DIR:-/run/raptor}"
STATE="$STATE_DIR/bt-was-powered"
mkdir -p "$STATE_DIR"
log() { logger -t raptor-bt "$*" 2>/dev/null || echo "raptor-bt: $*" >&2; }
command -v bluetoothctl >/dev/null 2>&1 || exit 0

# Tests set this to 0 so the recovery steps run without real waits.
NAP="${RAPTOR_BT_SLEEP:-1}"
nap() { if (( NAP > 0 )); then sleep "$NAP"; fi; return 0; }

powered() { timeout 5 bluetoothctl show 2>/dev/null | awk '/Powered:/{print $2; exit}'; }
# Querying controller state is passive; never start a discovery scan from a watchdog.
healthy() {
    local info
    info="$(timeout 5 bluetoothctl show 2>/dev/null)" || return 1
    grep -Eq '^Controller [[:xdigit:]:]{17} ' <<<"$info" || return 1
    # bluetoothctl indents this line with a tab; anchoring it at the start of
    # the line made every controller look dead, so every resume ran all three
    # recovery steps and reloaded btusb even though Bluetooth was fine.
    grep -Eq '^[[:space:]]*Powered: yes$' <<<"$info"
}
power_on() { rfkill unblock bluetooth 2>/dev/null; timeout 8 bluetoothctl power on >/dev/null 2>&1; nap 2; }
# A controller whose firmware is being reloaded does not answer within three
# seconds, and asking too early makes a healthy controller look dead: every step
# gets a bounded wait before the next, heavier one runs. Failing that fast is what
# used to force a btusb reload on nearly every resume, and the fresh adapter
# instance that came back then lost the alias and showed up as hci0 again.
wait_healthy() {  # wait_healthy <seconds>
    local t="${1:-10}"
    while (( t > 0 )); do
        healthy && return 0
        nap 2; t=$((t-2))
    done
    healthy
}
# Re-apply the friendly adapter alias ("Raptor OS Bluetooth") whenever the
# adapter is confirmed working. bt-name only runs at boot otherwise, so after
# a resume the adapter comes back showing its kernel name (hci0) until the
# next reboot. Safe to run repeatedly; it only sets the alias.
set_name() { [[ -x /usr/lib/raptor/bt-name ]] && /usr/lib/raptor/bt-name >/dev/null 2>&1 || true; }

# Last resort: re-enumerate the USB device the controller sits on. A driver
# reload cannot revive a controller whose USB endpoint stayed wedged across a
# suspend; unbinding and rebinding the device makes the kernel probe it from
# scratch, the same as unplugging and replugging a dongle. Only the exact device
# that owns a btusb interface is touched, never the hub above it.
usb_rebind() {
    local base iface dev found=no failed=no pending
    local -A seen=()
    base="$SYSFS/bus/usb/drivers"
    pending="$STATE_DIR/bt-usb-rebind"
    [ -w "$base/usb/unbind" ] && [ -w "$base/usb/bind" ] || return 1
    # A device that was unbound but never bound back is detached, so there is no
    # btusb interface left to find it by. Finish that bind first: otherwise the
    # next run reports that there is nothing to re-enumerate and Bluetooth stays
    # dead until a reboot.
    if [[ -s "$pending" ]]; then
        dev="$(cat "$pending" 2>/dev/null || true)"
        if [[ "$dev" =~ ^[0-9]+- ]] && [ -e "$SYSFS/bus/usb/devices/$dev" ] \
           && echo "$dev" > "$base/usb/bind" 2>/dev/null; then
            rm -f "$pending"
            log "$MODE: L4 finished re-binding the Bluetooth USB device $dev"
            return 0
        fi
        if [[ -n "$dev" ]] && [ ! -e "$SYSFS/bus/usb/devices/$dev" ]; then
            # The device is gone (unplugged, or the machine has a different
            # controller now), so the record can never be finished.
            rm -f "$pending"
            log "$MODE: L4 dropping the record for the missing USB device $dev"
        else
            [[ -n "$dev" ]] && failed=yes
        fi
    fi
    for iface in "$base"/btusb/*:*; do
        [ -e "$iface" ] || continue
        dev="$(basename "$(dirname "$(readlink -f "$iface")")")"
        [[ "$dev" =~ ^[0-9]+- ]] || continue      # a root hub has nothing above it
        [ -n "${seen[$dev]:-}" ] && continue
        seen[$dev]=1
        found=yes
        log "$MODE: L4 re-enumerating the Bluetooth USB device $dev"
        # Never detach a device without a way to find it again.
        if ! printf '%s\n' "$dev" > "$pending" 2>/dev/null; then
            log "$MODE: L4 cannot record the Bluetooth USB device; leaving it alone"
            failed=yes
            continue
        fi
        if ! echo "$dev" > "$base/usb/unbind" 2>/dev/null; then
            rm -f "$pending"
            failed=yes
            continue
        fi
        nap 3
        if ! echo "$dev" > "$base/usb/bind" 2>/dev/null; then
            nap 3
            echo "$dev" > "$base/usb/bind" 2>/dev/null || { failed=yes; continue; }
        fi
        rm -f "$pending"
    done
    [[ "$found" == yes ]] && { [[ "$failed" == no ]] && return 0; return 2; }
    [[ "$failed" == yes ]] && return 2
    return 1
}

case "$MODE" in
    pre)
        p="$(powered)"; echo "${p:-no}" > "$STATE"; exit 0 ;;
    resume)
        [[ "$(cat "$STATE" 2>/dev/null)" == yes ]] || exit 0     # was off on purpose
        nap 2 ;;
    force) ;;
    *) exit 2 ;;
esac

healthy && { set_name; log "$MODE: Bluetooth healthy"; exit 0; }

log "$MODE: L1 unblock + power on"
power_on; wait_healthy 10 && { set_name; log "$MODE: recovered at L1"; exit 0; }

log "$MODE: L2 restart bluetooth.service"
systemctl restart bluetooth.service 2>/dev/null; nap 2; power_on
wait_healthy 15 && { set_name; log "$MODE: recovered at L2"; exit 0; }

log "$MODE: L3 reload btusb driver"
systemctl stop bluetooth.service 2>/dev/null
modprobe -r btusb 2>/dev/null; nap 2; modprobe btusb 2>/dev/null
systemctl start bluetooth.service 2>/dev/null; nap 2; power_on
wait_healthy 20 && { set_name; log "$MODE: recovered at L3"; exit 0; }

rebind=0
usb_rebind || rebind=$?
if (( rebind == 0 )); then
    systemctl restart bluetooth.service 2>/dev/null; nap 3; power_on
    wait_healthy 20 && { set_name; log "$MODE: recovered at L4"; exit 0; }
    log "$MODE: L4 re-enumerated the controller but it still did not answer"
elif (( rebind == 2 )); then
    log "$MODE: L4 could not re-bind the Bluetooth USB device"
else
    log "$MODE: L4 found no Bluetooth USB device to re-enumerate"
fi

log "$MODE: Bluetooth still not working after all recovery steps"
exit 1
BT
chmod +x /usr/lib/raptor/bt-recover

# ── Bluetooth adapter identity ────────────────────────────────────────────────
# Give BlueZ controllers a stable friendly alias so desktops show a
# friendly name instead of the kernel interface label (for example, hci0)
# as the adapter's display name.
# This does not delete or rewrite paired-device records: duplicate device rows
# can represent separate BLE/classic identities and must not be pruned blindly.
cat << 'BTNAME' > /usr/lib/raptor/bt-name
#!/bin/bash
set -u
command -v bluetoothctl >/dev/null 2>&1 || exit 0
controllers=()
# Query BlueZ for every controller; do not assume a controller index or order.
for attempt in {1..10}; do
    mapfile -t controllers < <(timeout 3 bluetoothctl list 2>/dev/null | awk '/^Controller / {print $2}')
    (("${#controllers[@]}" > 0)) && break
    sleep 2
done
(("${#controllers[@]}" > 0)) || { echo "No BlueZ controllers appeared; systemd will retry later." >&2; exit 1; }

for mac in "${controllers[@]}"; do
    [[ "$mac" =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ ]] || continue
    alias="Raptor OS Bluetooth"
    # Keep multiple adapters distinguishable without exposing kernel names
    # such as hci0 or assuming which controller is the primary one.
    if (("${#controllers[@]}" > 1)); then
        alias+=" (${mac})"
    fi
    printf 'select %s\nsystem-alias %s\n' "$mac" "$alias" |
        timeout 8 bluetoothctl >/dev/null 2>&1 || true
done
BTNAME
chmod 0755 /usr/lib/raptor/bt-name

# ── Bluetooth: remove duplicate device records ──────────────────────────────
# A cancelled or retried pairing can leave a second record for one device: the
# real one with key material, plus an empty one that still carries the name, so
# the desktop lists the headset twice. Deleting the wrong record would unpair a
# working device, so this only ever removes a record that
#   * holds no key material of any kind (it cannot connect by itself),
#   * shares its name with another record on the same adapter that does hold
#     keys (that is what makes it the duplicate), and
#   * has not been written for ten minutes (no pairing is in progress).
# The connected device is never touched, and nothing else is deleted.
cat << 'BTPRUNE' > /usr/lib/raptor/bt-prune
#!/bin/bash
set -u
STORE="${RAPTOR_BT_STORE:-/var/lib/bluetooth}"
log() { logger -t raptor-bt "$*" 2>/dev/null || echo "raptor-bt: $*" >&2; }
[ -d "$STORE" ] || exit 0

has_keys() { grep -qE '^\[(LinkKey|LongTermKey|PeripheralLongTermKey|SlaveLongTermKey|IdentityResolvingKey)\]' "$1" 2>/dev/null; }
name_of()  { awk -F= '/^(Name|Alias)=/{print $2; exit}' "$1" 2>/dev/null | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'; }
connected_macs() {
    command -v bluetoothctl >/dev/null 2>&1 || return 0
    timeout 5 bluetoothctl devices Connected 2>/dev/null | awk '/^Device /{print $2}'
}

removed=0
connected="$(connected_macs)"
# A device that is not connected right now may simply be sleeping/out of range
# and trying to come back; removing its record every minute would force a
# re-pair/reconnect and look like "Bluetooth randomly disconnects". So a
# keyed-less record is only pruned when it is an unambiguous duplicate: a
# keyed device with the SAME name is currently connected, the candidate is
# not connected, and the candidate is genuinely stale (hours old, not minutes).
stale_minutes="${RAPTOR_BT_PRUNE_STALE_MIN:-120}"
for adapter_dir in "$STORE"/*/; do
    [ -d "$adapter_dir" ] || continue
    adapter="$(basename "$adapter_dir")"
    [[ "$adapter" =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ ]] || continue
    declare -A paired=()        # name -> 1 if a keyed device exists
    declare -A connected_paired=()  # name -> 1 if a keyed device is connected
    for dev_dir in "$adapter_dir"*/; do
        [ -f "$dev_dir/info" ] || continue
        has_keys "$dev_dir/info" || continue
        name="$(name_of "$dev_dir/info")"
        [ -n "$name" ] && paired["$name"]=1
        mac="$(basename "$dev_dir")"
        if grep -Fqx "$mac" <<<"$connected"; then
            [ -n "$name" ] && connected_paired["$name"]=1
        fi
    done
    (( ${#paired[@]} )) || { unset paired connected_paired; continue; }
    for dev_dir in "$adapter_dir"*/; do
        info="$dev_dir/info"
        [ -f "$info" ] || continue
        mac="$(basename "$dev_dir")"
        [[ "$mac" =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ ]] || continue
        has_keys "$info" && continue
        name="$(name_of "$info")"
        [ -n "$name" ] && [ -n "${paired[$name]:-}" ] || continue
        # Only prune when a keyed device with this name is actually connected
        # (so this is a duplicate of a live device, not the device the user is
        # trying to reconnect) and the candidate is genuinely stale.
        [ -n "${connected_paired[$name]:-}" ] || continue
        grep -Fqx "$mac" <<<"$connected" && continue
        find "$info" -mmin -"$stale_minutes" 2>/dev/null | grep -q . && continue
        if command -v bluetoothctl >/dev/null 2>&1; then
            printf 'select %s\nremove %s\n' "$adapter" "$mac" | timeout 10 bluetoothctl >/dev/null 2>&1 || true
        fi
        [ -d "$dev_dir" ] && rm -rf "$dev_dir"
        log "removed the stale duplicate record $name ($mac) on $adapter"
        removed=$((removed + 1))
    done
    unset paired connected_paired
done
(( removed )) && log "removed $removed duplicate Bluetooth record(s)"
exit 0
BTPRUNE
chmod 0755 /usr/lib/raptor/bt-prune

cat << 'BTUNIT' > /usr/lib/systemd/system/raptor-bt-name.service
[Unit]
Description=Set a friendly Raptor OS Bluetooth adapter name
After=bluetooth.service
Wants=bluetooth.service
StartLimitIntervalSec=0

[Service]
Type=oneshot
ExecStart=/usr/lib/raptor/bt-name
Restart=on-failure
RestartSec=15

[Install]
WantedBy=multi-user.target
BTUNIT
systemctl enable raptor-bt-name.service 2>/dev/null || true

# ── Mute / mic-mute LEDs: bind the kernel's LEDs to the audio mute state ─────
cat << 'LEDS' > /usr/lib/raptor/leds-sync
#!/bin/bash
# Bind the laptop's mute / mic-mute LEDs to the audio mute state, if the kernel
# exposes them but left them unbound. Safe to run repeatedly.
SYSFS="${RAPTOR_SYSFS:-/sys}"
bind_led() {  # led-dir trigger
    local led="$1" trig="$2" f="$1/trigger"
    [ -w "$f" ] || return 0
    grep -qw "$trig" "$f" || return 0
    if grep -q "\[$trig\]" "$f"; then
        # Already bound, but the LED can be stuck lit after resume while
        # nothing is muted. Rebinding forces the kernel to re-read the
        # current mute state instead of trusting the stale brightness.
        echo none > "$f" 2>/dev/null || return 0
    fi
    echo "$trig" > "$f" 2>/dev/null && logger -t raptor-leds "bound $(basename "$led") -> $trig" 2>/dev/null
}
for led in "$SYSFS"/class/leds/*::mute;    do [ -d "$led" ] && bind_led "$led" audio-mute;    done
for led in "$SYSFS"/class/leds/*::micmute; do [ -d "$led" ] && bind_led "$led" audio-micmute; done
# Keyboard backlight: leave it unbound so the Fn toggle key and the desktop
# own the brightness. A trigger left bound by another tool makes the toggle
# look dead.
for led in "$SYSFS"/class/leds/*::kbd_backlight; do
    [ -d "$led" ] || continue
    f="$led/trigger"
    [ -w "$f" ] || continue
    grep -q '\[none\]' "$f" && continue
    echo none > "$f" 2>/dev/null && logger -t raptor-leds "freed $(basename "$led") for the backlight toggle key" 2>/dev/null
done
exit 0
LEDS
chmod +x /usr/lib/raptor/leds-sync

# ── Bluetooth audio: keep a headset on A2DP while media plays ───────────────
# WirePlumber switches a headset to HSP/HFP while an app records and restores
# A2DP when it stops. That restore is the half that can stick and leave music
# sounding like a phone call. While media plays and nothing holds the mic, this
# moves a card that is still on the phone profile back to A2DP, and repairs a
# dead A2DP transport the same way. A card left on the headset profile is left
# alone while nothing plays or records; the return path only runs under media.
# The switch itself is WirePlumber's (11-bluetooth-policy.conf).
cat << 'BTAUDIO' > /usr/lib/raptor/bt-audio-profile
#!/usr/bin/env python3
"""Return a Bluetooth card to A2DP while media plays, and repair a dead transport."""

import json
import os
import re
import shutil
import subprocess
import sys
import time

PW_DUMP = os.environ.get("RAPTOR_PW_DUMP", "pw-dump")
WPCTL = os.environ.get("RAPTOR_WPCTL", "wpctl")
BLUETOOTHCTL = os.environ.get("RAPTOR_BLUETOOTHCTL", "bluetoothctl")
STATE_DIR = os.environ.get("RAPTOR_STATE_DIR") or os.path.join(
    os.environ.get("XDG_RUNTIME_DIR") or "/tmp", "raptor")
RECONNECT_COOLDOWN = 600          # seconds between two automatic reconnects
MAC_RE = re.compile(r"^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$")


def dump_objects():
    try:
        result = subprocess.run([PW_DUMP], check=False,
                                capture_output=True, text=True, timeout=20)
    except (OSError, subprocess.SubprocessError):
        return []
    if result.returncode != 0:
        return []
    try:
        document = json.loads(result.stdout or "[]")
    except ValueError:
        return []
    return document if isinstance(document, list) else []


def props(obj):
    info = obj.get("info") or {}
    values = info.get("props") or {}
    return values if isinstance(values, dict) else {}


def is_stream(obj, media_class, states):
    if obj.get("type") != "PipeWire:Interface:Node":
        return False
    info = obj.get("info") or {}
    return (props(obj).get("media.class") == media_class
            and info.get("state") in states)


def is_capture(obj):
    """Any input stream that is not broken: a paused or muted one still owns the mic.

    Only a running stream counted before, so a muted Discord or a push-to-talk
    key that was not held let the card move to A2DP, and the next thing that
    tried to record had a dead microphone. Leaving a card on the headset profile
    is the lesser problem.
    """
    return (obj.get("type") == "PipeWire:Interface:Node"
            and props(obj).get("media.class") == "Stream/Input/Audio"
            and (obj.get("info") or {}).get("state") != "error")


def errored_bluez_sink(obj):
    """A sink node whose A2DP transport failed: PipeWire keeps it in error state."""
    if obj.get("type") != "PipeWire:Interface:Node":
        return False
    values = props(obj)
    return (values.get("media.class") == "Audio/Sink"
            and str(values.get("node.name") or "").startswith("bluez_output.")
            and (obj.get("info") or {}).get("state") == "error")


def a2dp_index(obj):
    params = (obj.get("info") or {}).get("params") or {}
    profiles = params.get("EnumProfile") or params.get("Profile") or []
    fallback = None
    duplex = None
    for profile in profiles:
        if not isinstance(profile, dict):
            continue
        name = str(profile.get("name") or "")
        if name == "a2dp-sink":
            return profile.get("index")
        if name.startswith("a2dp-sink") and fallback is None:
            fallback = profile.get("index")
        if name.startswith("a2dp-duplex") and duplex is None:
            duplex = profile.get("index")
    return fallback if fallback is not None else duplex


def mac_of(value):
    """bluez_card.09_3B_... or bluez_output.09_3B_....1 -> 09:3B:..."""
    text = str(value or "")
    if text.startswith(("bluez_card.", "bluez_output.")):
        text = text.split(".", 1)[1]
    mac = text.split(".")[0].replace("_", ":")
    return mac if MAC_RE.match(mac) else None


def state_path(name):
    try:
        os.makedirs(STATE_DIR, exist_ok=True)
    except OSError:
        return None
    return os.path.join(STATE_DIR, name)


def read_int(path):
    if not path:
        return 0
    try:
        with open(path, encoding="utf-8") as handle:
            return int(handle.read().strip() or 0)
    except (OSError, ValueError):
        return 0


def write_int(path, value):
    if not path:
        return
    try:
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(str(value))
    except OSError:
        pass


def connected_now(mac):
    try:
        result = subprocess.run([BLUETOOTHCTL, "info", mac], check=False,
                                capture_output=True, text=True, timeout=15)
    except (OSError, subprocess.SubprocessError):
        return False
    return bool(re.search(r"^\s*Connected: yes$", result.stdout or "",
                          re.MULTILINE))


def reconnect(mac, reason):
    """Do once by hand what makes the headset work again, at most every ten minutes."""
    if not shutil.which(BLUETOOTHCTL):
        return False
    stamp = state_path("bt-audio-reconnect-" + mac)
    now = int(time.time())
    if now - read_int(stamp) < RECONNECT_COOLDOWN:
        return False
    try:
        subprocess.run([BLUETOOTHCTL, "disconnect", mac], check=False,
                       capture_output=True, text=True, timeout=20)
        time.sleep(1)
        result = subprocess.run([BLUETOOTHCTL, "connect", mac], check=False,
                                capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.SubprocessError):
        result = None
    # A zero exit status is not proof: bluetoothctl has versions that print a
    # failure and still exit 0. Ask BlueZ whether the device is connected before
    # calling it repaired, and back off either way so an out-of-range headset is
    # not disconnected on every timer tick.
    repaired = False
    if result is not None and result.returncode == 0:
        for attempt in range(3):
            if connected_now(mac):
                repaired = True
                break
            if attempt < 2:
                time.sleep(1)
    write_int(stamp, now)
    if not repaired:
        print(f"Bluetooth device {mac}: could not be reconnected", flush=True)
        return False
    print(f"Bluetooth device {mac}: reconnected after {reason}", flush=True)
    return True


def audio_device_macs(objects):
    """MACs of every Bluetooth audio card PipeWire knows about."""
    macs = set()
    for obj in objects:
        if obj.get("type") != "PipeWire:Interface:Device":
            continue
        values = props(obj)
        if values.get("media.class") != "Audio/Device":
            continue
        if (values.get("device.api") != "bluez5"
                and not str(values.get("device.name") or "").startswith("bluez_card.")):
            continue
        mac = mac_of(values.get("api.bluez5.address")) or mac_of(values.get("device.name"))
        if mac:
            macs.add(mac)
    return macs


def bluez_profiles_by_mac(objects):
    """Profiles advertised by the card's live audio nodes.

    The card device node can carry bluez5.profile="off" while a healthy sink is
    already on A2DP, so reading only that property makes the timer "repair" a
    working headset and reconnect it. The sink/source nodes carry the profile
    PipeWire is actually using; error-state nodes are left to the transport
    repair below.
    """
    profiles = {}
    for obj in objects:
        if obj.get("type") != "PipeWire:Interface:Node":
            continue
        if obj.get("info", {}).get("state") == "error":
            continue
        values = props(obj)
        mac = mac_of(values.get("api.bluez5.address") or values.get("node.name"))
        profile = values.get("api.bluez5.profile")
        if mac and profile:
            profiles.setdefault(mac, set()).add(str(profile))
    return profiles


def main():
    if not shutil.which(PW_DUMP) or not shutil.which(WPCTL):
        return 0
    objects = dump_objects()
    if not objects:
        return 0
    if any(is_capture(obj) for obj in objects):
        return 0                      # something owns the microphone
    profiles_by_mac = bluez_profiles_by_mac(objects)
    playing = any(is_stream(obj, "Stream/Output/Audio", ("running", "error"))
                  for obj in objects)
    # No early return when nothing plays: earbuds that connect on the phone
    # profile, or with no profile at all, are exactly the "connected but no
    # audio / call quality" case, and waiting for media means the first
    # thing played is silent or sounds like a phone call.
    problems = {}                     # mac -> what is wrong with it
    healthy = set()
    for obj in objects:
        if obj.get("type") != "PipeWire:Interface:Device":
            continue
        values = props(obj)
        if values.get("media.class") != "Audio/Device":
            continue
        if (values.get("device.api") != "bluez5"
                and not str(values.get("device.name") or "").startswith("bluez_card.")):
            continue
        card = values.get("device.name") or obj.get("id")
        mac = (mac_of(values.get("api.bluez5.address"))
               or mac_of(values.get("device.name")))
        active = str(values.get("device.profile.name") or "")
        node_profiles = profiles_by_mac.get(mac)
        if node_profiles:
            active = ("a2dp-sink"
                      if any(p.startswith("a2dp") and p != "off"
                             for p in node_profiles)
                      else next(iter(node_profiles), active))
        else:
            active = str(values.get("device.profile.name")
                         or values.get("bluez5.profile") or "")
        if not (active.startswith("headset-head-unit") or active in ("off", "")):
            if mac:
                healthy.add(mac)
            continue
        index = a2dp_index(obj)
        if index is None:
            continue
        try:
            switched = subprocess.run(
                [WPCTL, "set-profile", str(obj.get("id")), str(index)],
                check=False, capture_output=True, text=True, timeout=10)
        except (OSError, subprocess.SubprocessError):
            switched = None
        if switched is not None and switched.returncode == 0:
            print(f"Bluetooth card {card}: {active or 'off'} -> a2dp-sink",
                  flush=True)
            reason = "the card was off or on the headset profile"
        else:
            print(f"Bluetooth card {card}: could not switch {active} to "
                  "a2dp-sink", flush=True)
            reason = "the profile switch failed"
        if mac:
            problems[mac] = reason
    for obj in objects:
        if not errored_bluez_sink(obj):
            continue
        mac = (mac_of(props(obj).get("api.bluez5.address"))
               or mac_of(props(obj).get("node.name")))
        if mac:
            problems[mac] = "the A2DP transport failed"
    for mac in healthy:
        if mac not in problems:
            write_int(state_path("bt-audio-tries-" + mac), 0)
    for mac, reason in problems.items():
        tries = read_int(state_path("bt-audio-tries-" + mac)) + 1
        write_int(state_path("bt-audio-tries-" + mac), tries)
        if tries >= 2:
            if len(audio_device_macs(objects)) > 1:
                skip_stamp = state_path("bt-audio-skip-" + mac)
                last_skip = read_int(skip_stamp)
                if int(time.time()) - last_skip > 600:
                    print(f"Bluetooth device {mac}: skipping reconnect; "
                          "another audio device is connected", flush=True)
                    write_int(skip_stamp, int(time.time()))
                continue
            write_int(state_path("bt-audio-tries-" + mac), 0)
            reconnect(mac, reason)
    return 0


if __name__ == "__main__":
    sys.exit(main())
BTAUDIO
chmod 0755 /usr/lib/raptor/bt-audio-profile

cat << 'BTAUDIOUNIT' > /usr/lib/systemd/user/raptor-bt-audio-profile.service
[Unit]
Description=Raptor OS -- keep Bluetooth audio on A2DP while media plays

[Service]
Type=oneshot
ExecStart=/usr/lib/raptor/bt-audio-profile
BTAUDIOUNIT
cat << 'BTAUDIOTIMER' > /usr/lib/systemd/user/raptor-bt-audio-profile.timer
[Unit]
Description=Raptor OS -- check the Bluetooth audio profile every 15 seconds

[Timer]
OnStartupSec=20s
OnUnitActiveSec=15s
AccuracySec=5s

[Install]
WantedBy=timers.target
BTAUDIOTIMER
systemctl --global enable raptor-bt-audio-profile.timer 2>/dev/null || true

# ── Bluetooth audio: diagnose and connect ───────────────────────────────────
# The automatic profile switch is WirePlumber's (11-bluetooth-policy.conf);
# this helper covers what the desktop does not explain: a headset that offers
# no microphone profile, or a device that will not connect. It reports what
# BlueZ and PipeWire actually say instead of guessing, and it only connects a
# device it was asked to.
cat << 'BTFIX' > /usr/bin/raptor-bt-fix
#!/usr/bin/env python3
"""Raptor OS Bluetooth audio check.

  raptor-bt-fix                   adapter, devices, audio card and microphone
  raptor-bt-fix connect <device>  connect a known headset, with the real reason
                                  when BlueZ cannot

The microphone switch itself is WirePlumber's (11-bluetooth-policy.conf); this
only reports what BlueZ and PipeWire say and connects a device that is already
paired or can be paired.
"""

import json
import os
import re
import shutil
import subprocess
import sys
import time

BLUETOOTHCTL = os.environ.get("RAPTOR_BLUETOOTHCTL", "bluetoothctl")
PW_DUMP = os.environ.get("RAPTOR_PW_DUMP", "pw-dump")
LSUSB = os.environ.get("RAPTOR_LSUSB", "lsusb")
MAC_RE = re.compile(r"^(?:[0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$")
DEVICE_RE = re.compile(
    r"^Device\s+((?:[0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2})\s+(.*)$", re.MULTILINE)


class AmbiguousDevice(Exception):
    """More than one known device matches the name that was given."""

    def __init__(self, matches):
        super().__init__("more than one device matches")
        self.matches = matches


def run(argv, timeout=15):
    try:
        return subprocess.run(argv, check=False, capture_output=True,
                              text=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired):
        return None


def output(result):
    if result is None:
        return ""
    return (result.stdout or "") + (result.stderr or "")


def normalize_mac(text):
    value = (text or "").strip()
    if MAC_RE.match(value):
        return value.upper()
    if re.fullmatch(r"[0-9A-Fa-f]{12}", value):
        return ":".join(value[i:i + 2] for i in range(0, 12, 2)).upper()
    return None


def list_devices():
    result = run([BLUETOOTHCTL, "devices"], timeout=8)
    devices = []
    for mac, name in DEVICE_RE.findall(output(result)):
        devices.append({"mac": mac.upper(), "name": name.strip() or mac.upper()})
    return devices


def device_info(mac):
    result = run([BLUETOOTHCTL, "info", mac], timeout=12)
    values = {}
    for line in output(result).splitlines():
        match = re.match(r"\s*([A-Za-z][A-Za-z ]*?):\s*(.*)$", line)
        if match:
            values[match.group(1).strip().lower()] = match.group(2).strip()
    return values


def adapter():
    result = run([BLUETOOTHCTL, "show"], timeout=8)
    text = output(result)
    if "Controller " not in text:
        return None
    match = re.search(r"^Controller\s+\S+\s+(.+)$", text, re.MULTILINE)
    name = match.group(1).strip() if match else ""
    name = re.sub(r"\s*\[[^\]]*\]\s*$", "", name).strip() or "Bluetooth adapter"
    return {
        "text": text,
        "name": name,
        "powered": bool(re.search(r"^\s*Powered:\s*yes$", text, re.MULTILINE)),
    }


def find_device(query):
    known = list_devices()
    mac = normalize_mac(query)
    if mac:
        for device in known:
            if device["mac"] == mac:
                return device
        return {"mac": mac, "name": mac}
    folded = query.casefold()
    exact = [device for device in known
             if device["name"].casefold() == folded]
    partial = [device for device in known
               if folded in device["name"].casefold()]
    matches = exact or partial
    if not matches:
        return None
    if len(matches) > 1:
        raise AmbiguousDevice(matches)
    return matches[0]


def mac_of(values, name):
    for candidate in (values.get("api.bluez5.address"), name):
        text = str(candidate or "")
        if text.startswith("bluez_card."):
            text = text.split(".", 1)[1]
        mac = normalize_mac(text.split(".")[0].replace("_", ":"))
        if mac:
            return mac
    return None


def bluez_profiles_by_mac(document):
    """Profiles advertised by the card's live audio nodes.

    The device node can report bluez5.profile="off" while a healthy sink is
    already on A2DP; the sink/source nodes carry the profile PipeWire uses.
    """
    profiles = {}
    for obj in document:
        if obj.get("type") != "PipeWire:Interface:Node":
            continue
        if obj.get("info", {}).get("state") == "error":
            continue
        values = obj.get("info", {}).get("props") or {}
        mac = mac_of({"api.bluez5.address": values.get("api.bluez5.address")},
                     values.get("node.name") or "")
        profile = values.get("api.bluez5.profile")
        if mac and profile:
            profiles.setdefault(mac, set()).add(str(profile))
    return profiles


def bluez_cards():
    """Bluetooth audio cards, or None when the PipeWire session is unreadable."""
    result = run([PW_DUMP], timeout=20)
    if result is None or result.returncode != 0:
        return None
    try:
        document = json.loads(result.stdout or "[]")
    except ValueError:
        return None
    if not isinstance(document, list):
        return None
    profiles_by_mac = bluez_profiles_by_mac(document)
    cards = []
    for obj in document:
        if obj.get("type") != "PipeWire:Interface:Device":
            continue
        info = obj.get("info") or {}
        values = info.get("props") or {}
        if values.get("media.class") != "Audio/Device":
            continue
        name = str(values.get("device.name") or "")
        if values.get("device.api") != "bluez5" and not name.startswith("bluez_card."):
            continue
        profiles = []
        params = info.get("params") or {}
        for profile in params.get("EnumProfile") or params.get("Profile") or []:
            if not isinstance(profile, dict):
                continue
            profiles.append({
                "index": profile.get("index"),
                "name": str(profile.get("name") or ""),
                "description": str(profile.get("description") or ""),
                "available": profile.get("available", True)
                not in (False, "no", 0),
            })
        mac = mac_of(values, name)
        active = str(values.get("device.profile.name") or "")
        node_profiles = profiles_by_mac.get(mac)
        if node_profiles:
            active = ("a2dp-sink"
                      if any(p.startswith("a2dp") and p != "off"
                             for p in node_profiles)
                      else next(iter(node_profiles), active))
        else:
            active = str(values.get("device.profile.name")
                         or values.get("bluez5.profile") or "")
        cards.append({
            "id": obj.get("id"),
            "name": name,
            "mac": mac,
            "description": str(values.get("device.description")
                               or values.get("api.bluez5.alias")
                               or name),
            "active": active,
            "profiles": profiles,
        })
    return cards


def available_profiles(card):
    return [profile for profile in card["profiles"]
            if profile["name"] and profile["available"]]


def is_duplex(name):
    """A2DP and LE Audio duplex profiles carry a microphone, not just playback."""
    return "duplex" in name and name.startswith(("a2dp", "bap"))


def pick_mic(card):
    profiles = available_profiles(card)
    for profile in profiles:
        if profile["name"] == card["active"] and is_duplex(profile["name"]):
            return profile            # already has a microphone; leave it alone
    for profile in profiles:
        if profile["name"] == "a2dp-duplex":
            return profile
    for profile in profiles:
        if is_duplex(profile["name"]):
            return profile
    for wanted in ("headset-head-unit-msbc", "headset-head-unit"):
        for profile in profiles:
            if profile["name"] == wanted:
                return profile
    for profile in profiles:
        if profile["name"].startswith("headset-head-unit"):
            return profile
    return None


def turtle_usb():
    result = run([LSUSB], timeout=8)
    return [line.strip() for line in output(result).splitlines()
            if "24f0" in line.casefold()]


def turtle_note():
    lines = turtle_usb()
    if not lines:
        return False
    print("A Turtle Beach USB device is present:")
    for line in lines:
        print(f"  {line}")
    print("  Most Turtle Beach Stealth headsets connect to a PC through their "
          "2.4 GHz transmitter, not Bluetooth. Use the transmitter for PC "
          "audio; the headset's Bluetooth mode is for a phone.")
    return True


def explain_failure(reason):
    text = reason.casefold()
    if "br-connection-profile-unavailable" in text:
        print("  BlueZ reached the headset but no audio profile was available. "
              "Restart the audio session and try again:")
        print("    systemctl --user restart wireplumber pipewire pipewire-pulse")
    elif ("page timeout" in text or "host timeout" in text
          or "connection timeout" in text):
        print("  The headset did not answer. It is usually off, out of range, "
              "still connected to another device (a phone is the common one), "
              "or switched to its 2.4 GHz transmitter.")
    elif ("authentication" in text or "key-missing" in text
          or "key missing" in text):
        print("  The saved pairing keys no longer match. Remove the device in "
              "the Bluetooth applet, put the headset in pairing mode, and pair "
              "it again.")
    elif "no default controller" in text or "not available" in text:
        print("  The Bluetooth adapter is not available. Turn Bluetooth off "
              "and on again, or reboot if it stays missing.")
    elif "in progress" in text or "busy" in text:
        print("  Another connection attempt is still running. Wait a few "
              "seconds and try again.")
    else:
        print("  Put the headset in pairing mode and try again. If it is "
              "already paired, remove it in the Bluetooth applet and pair it "
              "fresh.")


def audio_ready(mac):
    """Say what PipeWire actually created; a BlueZ connection is not audio."""
    cards = None
    for _ in range(10):
        cards = bluez_cards()
        if cards is None or any(card["mac"] == mac for card in cards):
            break
        time.sleep(0.5)
    if cards is None:
        print("Bluetooth connected. The audio session could not be read; run "
              "`raptor-bt-fix diagnose`.")
        return 0
    card = next((card for card in cards if card["mac"] == mac), None)
    if card is None:
        print("Bluetooth connected, but PipeWire has no audio card for it yet.")
        print("  Run `raptor-bt-fix diagnose`; if the card stays missing, "
              "restart the audio session:")
        print("    systemctl --user restart wireplumber pipewire pipewire-pulse")
        return 1
    print(f"Audio card: {card['description']} on "
          f"{card['active'] or 'an unknown profile'}.")
    print("The microphone is used when an app records.")
    return 0


def connect(query):
    try:
        found = find_device(query)
    except AmbiguousDevice as ambiguous:
        print(f"More than one Bluetooth device matches {query!r}:")
        for device in ambiguous.matches:
            print(f"  {device['name']} ({device['mac']})")
        print("Use the MAC address to choose one.")
        return 2
    if found is None:
        print(f"{query!r} is not known to Bluetooth.")
        if turtle_note():
            print("If this model does support Bluetooth, put it in pairing "
                  "mode and pair it from the applet; otherwise use its "
                  "transmitter for PC audio.")
        else:
            print("Put the headset in pairing mode and pair it from the "
                  "Bluetooth applet first, then run this command again.")
        return 1
    mac, name = found["mac"], found["name"]
    info = device_info(mac)
    if info.get("connected") == "yes":
        print(f"{name} ({mac}) is already connected.")
        return audio_ready(mac)
    state = adapter()
    if state is None:
        print("Bluetooth is off or no adapter is present. Turn Bluetooth on "
              "and try again.")
        return 1
    if not state["powered"]:
        run([BLUETOOTHCTL, "power", "on"], timeout=10)
        time.sleep(1)
    if info.get("paired") != "yes":
        print(f"{name} is not paired yet; trying to pair it now.")
        result = run([BLUETOOTHCTL, "pair", mac], timeout=30)
        if result is not None and result.returncode != 0:
            line = output(result).strip()
            if line:
                print(f"  BlueZ said: {line.splitlines()[-1]}")
        info = device_info(mac)
        if info.get("paired") != "yes":
            print("Pairing did not finish. Put the headset in pairing mode "
                  "(usually hold its Bluetooth button until it says pairing) "
                  "and pair it from the Bluetooth applet.")
            return 1
    run([BLUETOOTHCTL, "trust", mac], timeout=10)
    reason = ""
    for attempt in range(2):
        result = run([BLUETOOTHCTL, "connect", mac], timeout=30)
        reason = output(result).strip()
        for _ in range(12):
            if device_info(mac).get("connected") == "yes":
                print(f"{name} ({mac}) is connected.")
                return audio_ready(mac)
            time.sleep(0.5)
        if attempt == 0:
            run([BLUETOOTHCTL, "disconnect", mac], timeout=10)
            time.sleep(1)
    print(f"{name} ({mac}) did not connect.")
    if reason:
        print(f"  BlueZ said: {reason.splitlines()[-1]}")
    explain_failure(reason)
    print("  Run `raptor-bt-fix diagnose` and include that output if it still "
          "fails.")
    return 1


def diagnose():
    print("Raptor OS Bluetooth check")
    state = adapter()
    if state is None:
        print("Adapter: no Bluetooth controller is available.")
    else:
        print(f"Adapter: {state['name']} "
              f"({'powered on' if state['powered'] else 'powered off'})")
        if re.search(r"^\s*Discovering:\s*yes", state["text"], re.MULTILINE):
            print("  A scan is running.")
    rfkill_path = shutil.which("rfkill")
    if rfkill_path:
        result = run([rfkill_path, "list", "bluetooth"], timeout=8)
        for line in output(result).splitlines():
            if "blocked" in line.casefold():
                print(f"  rfkill: {line.strip()}")
    devices = list_devices()
    print(f"Known devices: {len(devices)}")
    for device in devices[:12]:
        values = device_info(device["mac"])
        flags = [key for key in ("paired", "trusted", "connected")
                 if values.get(key) == "yes"]
        print(f"  {device['name']} ({device['mac']}): "
              f"{', '.join(flags) or 'not connected'}")
    cards = bluez_cards()
    if cards is None:
        print("Audio: the PipeWire session could not be read "
              "(is the desktop running?).")
    elif not cards:
        print("Audio: no Bluetooth audio card is connected.")
    for card in cards or []:
        print(f"Audio: {card['description']} ({card['name']})")
        print(f"  Active profile: {card['active'] or 'unknown'}")
        mic = pick_mic(card)
        if mic:
            print(f"  Microphone profile: {mic['name']}")
        else:
            print("  Microphone profile: none offered by this headset")
        for profile in available_profiles(card):
            print(f"    {profile['name']}: {profile['description']}")
    turtle_note()
    print()
    if cards:
        microphones = [(card, pick_mic(card)) for card in cards]
        microphones = [(card, profile) for card, profile in microphones
                       if profile is not None]
        if not microphones:
            print("Microphone: the connected headset offers no microphone "
                  "profile over Bluetooth.")
        elif any(profile["name"] == card["active"]
                 for card, profile in microphones):
            print("Microphone: active on the current profile.")
        else:
            print("Microphone: available. Raptor switches to it while an app "
                  "records.")
    return 0


def main(argv):
    command = argv[1] if len(argv) > 1 else "diagnose"
    args = argv[2:]
    if command == "diagnose":
        return diagnose()
    if command == "connect":
        if not args:
            print("Usage: raptor-bt-fix connect <name or MAC>")
            print("Known devices:")
            for device in list_devices():
                print(f"  {device['name']} ({device['mac']})")
            return 2
        return connect(" ".join(args))
    if command in ("help", "-h", "--help"):
        print(__doc__.strip())
        return 0
    print(f"Unknown command: {command}")
    print(__doc__.strip())
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
BTFIX
chmod 0755 /usr/bin/raptor-bt-fix

# ── Single suspend/resume hook ───────────────────────────────────────────────
# Touchpad: many laptops (HP EliteBook 8xx among them) have an I2C-HID touchpad
# that comes back from suspend half-initialised, so the pointer is dead or barely
# moves. Re-binding its driver re-runs init. General, not model-specific: it finds
# whatever libinput classes as a touchpad and re-binds just that I2C/serio device;
# USB and Bluetooth touchpads are left alone.
# Keyboard/mouse: the same half-initialised resume failure hits built-in PS/2
# keyboards (atkbd) and USB HID keyboards/mice — the screen wakes fine but input
# is dead and Caps Lock can stick flashing. Same fix, same shape: find whatever
# libinput classes as a keyboard or mouse (touchpads excluded) and re-bind just
# that serio/i2c/hid/usb device; Bluetooth input is left to bt-recover.
cat << 'EOF' > /usr/lib/systemd/system-sleep/raptor-resume
#!/bin/bash
# Raptor OS: runs with "pre|post <what>" from systemd-sleep.
SYSFS="${RAPTOR_SYSFS:-/sys}"
LIB="${RAPTOR_LIB:-/usr/lib/raptor}"
log() { logger -t raptor-resume "$*" 2>/dev/null || echo "raptor-resume: $*" >&2; }

is_touchpad() {
    local ev="$1" name
    if command -v udevadm >/dev/null 2>&1 &&
       udevadm info -q property -p "$ev" 2>/dev/null | grep -q '^ID_INPUT_TOUCHPAD=1'; then
        return 0
    fi
    name="$(cat "$(readlink -f "$ev")/../name" 2>/dev/null || true)"
    [[ "$name" =~ [Tt]ouch[Pp]ad|[Tt]rack[Pp]ad ]]
}

rebind() {  # bus driver device
    local bus="$1" drv="$2" dev="$3" base="$SYSFS/bus/$1/drivers/$2"
    [ -w "$base/unbind" ] && [ -w "$base/bind" ] || return 1
    echo "$dev" > "$base/unbind" 2>/dev/null || true
    sleep 0.3
    echo "$dev" > "$base/bind" 2>/dev/null || return 1
}


rebind_touchpads() {
    sleep 0.5   # let the hardware settle after resume
    declare -A DONE=()
    for ev in "$SYSFS"/class/input/event*; do
        [ -e "$ev" ] || continue
        is_touchpad "$ev" || continue
        dir="$(readlink -f "$ev")"
        while [ -n "$dir" ] && [ "$dir" != "/" ] && [ "$dir" != "$SYSFS/devices" ]; do
            if [ -L "$dir/driver" ] && [ -L "$dir/subsystem" ]; then
                sub="$(basename "$(readlink -f "$dir/subsystem")")"
                drv="$(basename "$(readlink -f "$dir/driver")")"
                dev="$(basename "$dir")"
                case "$sub" in
                    i2c)
                        if [ -z "${DONE[$dir]:-}" ]; then
                            DONE[$dir]=1
                            if rebind i2c "$drv" "$dev"; then
                                log "re-bound I2C touchpad $dev ($drv) after resume"
                            else
                                log "could not re-bind I2C touchpad $dev ($drv)"
                            fi
                        fi
                        break ;;
                    serio)
                        if [ -z "${DONE[$dir]:-}" ]; then
                            DONE[$dir]=1
                            if echo reconnect > "$dir/drvctl" 2>/dev/null; then
                                log "reconnected serio touchpad $dev after resume"
                            else
                                log "could not reconnect serio touchpad $dev"
                            fi
                        fi
                        break ;;
                    usb|bluetooth) break ;;
                esac
            fi
            dir="$(dirname "$dir")"
        done
    done
}

is_keyboard_or_mouse() {
    local ev="$1" name props
    if command -v udevadm >/dev/null 2>&1; then
        props="$(udevadm info -q property -p "$ev" 2>/dev/null || true)"
        echo "$props" | grep -q '^ID_INPUT_TOUCHPAD=1' && return 1
        echo "$props" | grep -qE '^ID_INPUT_(KEYBOARD|MOUSE)=1' && return 0
    fi
    name="$(cat "$(readlink -f "$ev")/../name" 2>/dev/null || true)"
    [[ "$name" =~ [Kk]eyboard|[Mm]ouse ]]
}

rebind_keyboards_mice() {
    sleep 0.5   # let the hardware settle after resume
    declare -A DONE=()
    for ev in "$SYSFS"/class/input/event*; do
        [ -e "$ev" ] || continue
        is_keyboard_or_mouse "$ev" || continue
        dir="$(readlink -f "$ev")"
        while [ -n "$dir" ] && [ "$dir" != "/" ] && [ "$dir" != "$SYSFS/devices" ]; do
            if [ -L "$dir/driver" ] && [ -L "$dir/subsystem" ]; then
                sub="$(basename "$(readlink -f "$dir/subsystem")")"
                drv="$(basename "$(readlink -f "$dir/driver")")"
                dev="$(basename "$dir")"
                case "$sub" in
                    serio)
                        if [ -z "${DONE[$dir]:-}" ]; then
                            DONE[$dir]=1
                            if echo reconnect > "$dir/drvctl" 2>/dev/null; then
                                log "reconnected serio keyboard/mouse $dev after resume"
                            else
                                log "could not reconnect serio keyboard/mouse $dev"
                            fi
                        fi
                        break ;;
                    i2c|hid|usb)
                        if [ -z "${DONE[$dir]:-}" ]; then
                            DONE[$dir]=1
                            if rebind "$sub" "$drv" "$dev"; then
                                log "re-bound $sub keyboard/mouse $dev ($drv) after resume"
                            else
                                log "could not re-bind $sub keyboard/mouse $dev ($drv)"
                            fi
                        fi
                        break ;;
                    bluetooth) break ;;
                esac
            fi
            dir="$(dirname "$dir")"
        done
    done
}

case "${1:-}" in
    pre)  "$LIB/bt-recover" pre
          "$LIB/wifi-recover" pre ;;
    post) rebind_touchpads
          rebind_keyboards_mice
          "$LIB/leds-sync"
          systemd-run --no-block --quiet --property=TimeoutStartSec=180 --unit="raptor-wifi-resume-$$" "$LIB/wifi-recover" resume
          systemd-run --no-block --quiet --property=TimeoutStartSec=180 --unit="raptor-bt-resume-$$"   "$LIB/bt-recover" resume ;;
esac
exit 0
EOF
chmod +x /usr/lib/systemd/system-sleep/raptor-resume

# ── Timer: Wi-Fi/Bluetooth watchdog + LED binding after boot ────────────────
# Recover a powered-but-unresponsive Bluetooth controller. The hardware timer
# runs this every minute; it skips an intentional disable and backs off for
# five minutes after a failed attempt so a wedged adapter is not reset often.
cat << 'BTWATCH' > /usr/lib/raptor/bt-watchdog
#!/bin/bash
set -u
command -v bluetoothctl >/dev/null 2>&1 || exit 0

mkdir -p /run/raptor
STAMP="${RAPTOR_BT_WATCHDOG_STAMP:-/run/raptor/bt-watchdog-last}"
now=$(date +%s)
last=$(cat "$STAMP" 2>/dev/null || echo 0)
info="$(timeout 5 bluetoothctl show 2>/dev/null)" || exit 0

grep -Eq '^[[:space:]]*Powered: no[[:space:]]*$' <<<"$info" && exit 0
if grep -Eq '^[[:space:]]*Powered: yes[[:space:]]*$' <<<"$info" \
   && grep -Eq '^Controller [[:xdigit:]:]{17}([[:space:]]|$)' <<<"$info"; then
    exit 0
fi
(( now - last < 300 )) && exit 0
date +%s > "$STAMP" 2>/dev/null || true
logger -t raptor-bt "watchdog: controller unhealthy, running recovery"
exec /usr/lib/raptor/bt-recover force
BTWATCH
chmod +x /usr/lib/raptor/bt-watchdog

cat << 'EOF' > /usr/lib/systemd/system/raptor-hardware.service
[Unit]
Description=Raptor OS -- Wi-Fi/Bluetooth watchdog and mute-LED binding
After=NetworkManager.service sound.target

[Service]
Type=oneshot
ExecStart=-/usr/lib/raptor/leds-sync
ExecStart=-/usr/lib/raptor/wifi-recover watch
# Re-apply the friendly adapter alias every minute (safe: it only sets the
# alias). Prune duplicate/stale Bluetooth records on a separate hourly timer,
# not every minute, so a device that is reconnecting is never churned.
ExecStart=-/usr/lib/raptor/bt-name
ExecStart=-/usr/lib/raptor/bt-watchdog
EOF
cat << 'EOF' > /usr/lib/systemd/system/raptor-hardware.timer
[Unit]
Description=Raptor OS -- hardware watchdog (every minute)

[Timer]
OnBootSec=45s
OnUnitActiveSec=1min
AccuracySec=10s

[Install]
WantedBy=timers.target
EOF

# Prune stale/duplicate Bluetooth records hourly (see bt-prune): the guard
# requires a connected same-name device and a >2h-old candidate, so a device
# that is merely reconnecting is never removed.
cat << 'EOF' > /usr/lib/systemd/system/raptor-bt-prune.service
[Unit]
Description=Raptor OS -- prune stale/duplicate Bluetooth records

[Service]
Type=oneshot
ExecStart=-/usr/lib/raptor/bt-prune
EOF
cat << 'EOF' > /usr/lib/systemd/system/raptor-bt-prune.timer
[Unit]
Description=Raptor OS -- hourly Bluetooth record pruning

[Timer]
OnBootSec=10min
OnUnitActiveSec=1h
AccuracySec=1min

[Install]
WantedBy=timers.target
EOF
systemctl enable raptor-bt-prune.timer 2>/dev/null || true
systemctl enable raptor-hardware.timer 2>/dev/null || true

# USB Bluetooth adapters must never autosuspend: a suspended adapter that fails
# to wake is the usual reason Bluetooth "stays off" or is dead after resume.
cat << 'EOF' > /usr/lib/modprobe.d/raptor-btusb.conf
options btusb enable_autosuspend=0
EOF

# Bluetooth compatibility: dual-mode controller, fast connect for paired
# devices, repair Just-Works pairings instead of failing them, and let one
# device hold several profiles at once (earbuds with a mic need that).
mkdir -p /etc/bluetooth/main.conf.d
cat << 'EOF' > /etc/bluetooth/main.conf.d/10-raptor.conf
[General]
ControllerMode = dual
FastConnectable = true
JustWorksRepairing = always
MultiProfile = multiple

[Policy]
AutoEnable = true
EOF
