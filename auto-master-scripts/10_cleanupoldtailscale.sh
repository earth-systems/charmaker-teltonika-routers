#!/bin/sh
# Removes the old Tailscale binaries and IF the new RutOS Tailscale package exists, quits.
# Only removes the old Tailscale binaries from original installs.

set -eu
umask 077
fail() { echo "ERROR: $*" >&2; exit 1; }

lock=/tmp/rms-tailscale.lock
mkdir "$lock" || fail "Another Tailscale task is running or its lock remains."
trap 'rm -f "$lock/files"; rmdir "$lock"' EXIT
trap 'exit 1' HUP INT TERM

packages=$(opkg list-installed) || fail "Cannot read installed packages."
[ -n "$packages" ] || fail "Empty package inventory."
if printf '%s\n' "$packages" | grep -Eq '^tailscale(d)?[[:space:]]'; then
    echo "SKIPPED: native Tailscale package installed. No legacy cleanup performed."
    exit 0
fi

init=/etc/init.d/tailscale
marker=adyanth/openwrt-tailscale-enabler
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
