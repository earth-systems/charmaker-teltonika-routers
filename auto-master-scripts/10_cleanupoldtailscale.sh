#!/bin/sh
# Standalone RMS command for legacy RUTX deployments.
set -eu
umask 077
fail() { echo "ERROR: $*" >&2; exit 1; }

lock=/tmp/rms-tailscale.lock
mkdir "$lock" || fail "Another Tailscale task is running or its lock remains."
trap 'rm -rf "$lock/pkg"; rm -f "$lock/native-init" "$lock/files"; rmdir "$lock"' EXIT
trap 'exit 1' HUP INT TERM

init=/etc/init.d/tailscale
marker=adyanth/openwrt-tailscale-enabler
# Some RutOS BusyBox builds omit the timeout applet.
if ! command -v timeout >/dev/null; then
    timeout() (
        limit=$1; shift
        "$@" & job=$!
        (sleep "$limit"; kill -TERM "$job" 2>/dev/null; sleep 2; kill -KILL "$job" 2>/dev/null) </dev/null >/dev/null 2>&1 & timer=$!
        result=0; wait "$job" || result=$?
        kill "$timer" 2>/dev/null || :
        exit "$result"
    )
fi
native_init_ok() {
    [ -s "$1" ] && grep -q 'tailscaled' "$1" &&
        ! grep -q "$marker" "$1" && sh -n "$1"
}
# Recover just the init script, leaving package settings and state files in place.
stage_mixed_init() {
    native_init=/usr/local/etc/init.d/tailscale
    if [ -x "$native_init" ] && native_init_ok "$native_init"; then
        cp -pL "$native_init" "$lock/native-init"
        return
    fi
    installed=$(opkg status tailscale | awk '/^Version: / {print $2; exit}')
    [ -n "$installed" ] || fail "Cannot identify installed tailscale package version."
    mkdir "$lock/pkg"
    (
        cd "$lock/pkg"
        timeout 60 opkg update && timeout 90 opkg download tailscale ||
            fail "Cannot download a matching firmware-feed package."
        set -- tailscale_*.ipk
        [ "$#" -eq 1 ] && [ -s "$1" ] || fail "Expected one Tailscale IPK."
        tar -xzOf "$1" ./control.tar.gz > control.tgz
        tar -xzOf control.tgz ./control > control
        grep -Fxq "Package: tailscale" control && grep -Fxq "Version: $installed" control ||
            fail "Downloaded package differs from the installed version ($installed)."
        tar -xzOf "$1" ./data.tar.gz > data.tgz
        tar -xzOf data.tgz ./etc/init.d/tailscale > "$lock/native-init"
        native_init_ok "$lock/native-init" || fail "Package contains no usable native Tailscale init script."
        chmod 755 "$lock/native-init"
    )
}

wait_for_shutdown() {
    seconds=$1
    while pidof tailscaled >/dev/null; do
        [ "$seconds" -gt 0 ] || return 1
        sleep 1
        seconds=$((seconds - 1))
    done
}

packages=$(opkg list-installed) || fail "Cannot read installed packages."
[ -n "$packages" ] || fail "Empty package inventory."
if printf '%s\n' "$packages" | grep -Eq '^tailscale(d)?[[:space:]]'; then
    if [ -f "$init" ] && grep -Fq "$marker" "$init"; then
        destination=$(readlink -f "$init")
        case "$destination" in /etc/init.d/tailscale|/usr/local/etc/init.d/tailscale) ;; *) fail "Unexpected init target: $destination" ;; esac
        stage_mixed_init
        staged=$(mktemp "${destination}.XXXXXX")
        cp "$lock/native-init" "$staged" && chmod 755 "$staged" || { rm -f "$staged"; fail "Cannot stage native init."; }
        cp -pL "$init" /etc/tailscale-rms-legacy.init || { rm -f "$staged"; fail "Cannot back up legacy init."; }
        echo "Stopping legacy service; allowing up to 15 seconds for daemon exit."
        timeout 20 "$init" stop || echo "Checking processes after service stop."
        if ! wait_for_shutdown 15; then
            for pid in $(pidof tailscaled || :); do
                exe=$(readlink "/proc/$pid/exe" || :)
                echo "Remaining tailscaled PID $pid: ${exe:-unavailable}"
                case "$exe" in
                    /usr/bin/tailscaled|'/usr/bin/tailscaled (deleted)')
                        kill -TERM "$pid" 2>/dev/null || : ;;
                esac
            done
            if ! wait_for_shutdown 10; then
                for pid in $(pidof tailscaled || :); do
                    echo "Still running: PID $pid, executable $(readlink "/proc/$pid/exe" || echo unavailable)"
                done
                rm -f "$staged"; fail "Service shutdown incomplete. Original init retained."
            fi
        fi
        mv -f "$staged" "$destination"
        echo "REPAIRED: native startup script restored. Run the RMS installer to enable and start Tailscale."
    else
        echo "SKIPPED: native package installed, no recognised legacy init."
    fi
    exit 0
fi

if [ -e "$init" ] || [ -L "$init" ]; then
    [ -f "$init" ] && [ ! -L "$init" ] && grep -Fq "$marker" "$init" ||
        fail "Unrecognised Tailscale init script. Left intact."
fi

# Preflight every candidate against both RutOS package databases.
set -- /usr/bin/tailscale /usr/bin/tailscaled "$init" /etc/config/tailscale \
    /etc/config/tailscaled.state /etc/tailscale/tailscaled.state \
    /etc/tailscale-rms-legacy.init /tailscale.tgz /tailscaleinstall.sh \
    /tmp/tailscale.tgz /tmp/tailscaleinstall.sh /tmp/tailscalefirewall.sh
state=$(uci -q get tailscale.settings.state_file || :)
case "$state" in
    ''|/etc/config/tailscaled.state|/etc/tailscale/tailscaled.state) ;;
    *) fail "Custom Tailscale state path needs review: $state" ;;
esac
# Build one ownership list for both RutOS package locations.
for manifest in /usr/lib/opkg/info/*.list /usr/local/usr/lib/opkg/info/*.list; do
    [ ! -f "$manifest" ] || cat "$manifest" >> "$lock/files"
done
for file do
    [ -e "$file" ] || [ -L "$file" ] || continue
    [ -f "$file" ] || fail "Unexpected file type: $file"
    [ -s "$lock/files" ] || fail "Cannot verify package ownership."
    if grep -Fxq "$file" "$lock/files"; then
        fail "Package-owned file: $file"
    else
        [ "$?" -eq 1 ] || fail "Cannot read package inventory."
    fi
done

if [ -f "$init" ]; then
    "$init" stop || echo "Stop returned nonzero. Checking the daemon directly."
    "$init" disable || fail "Cannot disable legacy startup."
fi
for pid in $(pidof tailscaled || :); do
    exe=$(readlink "/proc/$pid/exe" || :)
    case "$exe" in
        /usr/bin/tailscaled|'/usr/bin/tailscaled (deleted)') kill -TERM "$pid" ;;
        *) fail "Unexpected running tailscaled: $exe. Files retained." ;;
    esac
done
for attempt in 1 2 3 4 5; do
    pidof tailscaled >/dev/null || break
    sleep 1
done
if pidof tailscaled >/dev/null; then fail "Daemon still running. Files retained."; fi

rm -f "$@"
echo "OK: legacy cleanup complete. Ready for a separate RMS package installation."
