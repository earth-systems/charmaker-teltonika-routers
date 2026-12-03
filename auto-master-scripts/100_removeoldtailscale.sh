#!/bin/sh
# Run as root through RMS or local access. Removes this router's node identity.
set -eu
umask 077
fail() { echo "ERROR: $*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || fail "Run as root."
for cmd in opkg uci pidof awk ip; do command -v "$cmd" >/dev/null || fail "Missing $cmd"; done
[ -s /etc/openwrt_release ] || [ -s /etc/openwrt_version ] || fail "Expected RutOS/OpenWrt."
lock=/tmp/rms-tailscale.lock
mkdir "$lock" || fail "Another RMS Tailscale task is active or its lock remains."
trap 'rm -f "$lock/inventory" "$lock/pkgs" "$lock/keep"; rmdir "$lock"' EXIT
trap 'exit 1' HUP INT TERM

inventory() {
    opkg list-installed > "$lock/inventory" || fail "Cannot read package inventory."
    [ -s "$lock/inventory" ] || fail "Empty package inventory."
    awk '$1 ~ /(^|-)tailscaled?(-|$)/ {print $1}' "$lock/inventory" > "$lock/pkgs"
}
inventory
state=$(uci -q get tailscale.settings.state_file || :)
case "$state" in
    ''|/etc/config/tailscaled.state|/etc/tailscale/tailscaled.state|/var/lib/tailscale/tailscaled.state) ;;
    *) fail "Custom state_file configured at $state. Review this path before purging." ;;
esac

echo "Stopping Tailscale and disabling boot startup."
for init in /etc/init.d/tailscale /etc/init.d/tailscaled /usr/local/etc/init.d/tailscale /usr/local/etc/init.d/tailscaled; do
    [ -x "$init" ] || continue
    "$init" disable || echo "Checking residual boot links below."
    "$init" stop || echo "Checking residual processes below."
done
for name in tailscaled tailscale; do
    for signal in TERM KILL; do
        pids=$(pidof "$name" || :)
        [ -n "$pids" ] || break
        for pid in $pids; do kill -"$signal" "$pid" 2>/dev/null || :; done
        sleep 2
    done
    if pidof "$name" >/dev/null; then fail "$name is still running."; fi
done
if [ -s "$lock/pkgs" ]; then
    echo "Removing installed packages:"
    cat "$lock/pkgs"
    # Remove UI/API dependants first. Never force removal of dependencies.
    for group in addons core; do
        while read -r pkg; do
            case "$group/$pkg" in addons/tailscale|addons/tailscaled) continue ;; core/tailscale|core/tailscaled|addons/*) ;; *) continue ;; esac
            opkg remove "$pkg"
        done < "$lock/pkgs"
    done
fi
inventory
[ ! -s "$lock/pkgs" ] || fail "Tailscale packages remain installed."

echo "Removing package leftovers, legacy binaries, configuration and identity."
for root in '' /usr/local; do
    for dir in /bin /sbin /usr/bin /usr/sbin /usr/local/bin /usr/local/sbin /etc/init.d; do
        rm -f "$root$dir/tailscale" "$root$dir/tailscaled"
    done
    for f in "$root"/etc/rc.d/[SK][0-9][0-9]tailscale*; do
        case "${f##*/}" in [SK][0-9][0-9]tailscale|[SK][0-9][0-9]tailscaled) rm -f "$f";; esac
    done
    rm -f "$root"/etc/config/tailscale "$root"/etc/config/tailscale-opkg* \
        "$root"/etc/config/tailscaled.state* "$root"/etc/tailscale-rms-legacy.init
    rm -rf "$root/etc/tailscale" "$root/var/lib/tailscale" "$root/var/run/tailscale"
done
rm -rf /run/tailscale /tmp/lib/tailscale /tmp/tailscale
rm -f /tailscale.tgz /tailscaleinstall.sh /tailscalefirewall.sh /tmp/tailscale.tgz \
    /tmp/tailscaleinstall.sh /tmp/tailscalefirewall.sh /tmp/.uci/tailscale
if [ -f /etc/sysupgrade.conf ]; then
    awk '$0 !~ /^\/(etc\/config\/(tailscale|tailscaled\.state)|etc\/tailscale\/tailscaled\.state|var\/lib\/tailscale\/tailscaled\.state)$/' \
        /etc/sysupgrade.conf > "$lock/keep"
    if ! cmp -s "$lock/keep" /etc/sysupgrade.conf; then
        staged=$(mktemp /etc/sysupgrade.conf.XXXXXX)
        cp -p /etc/sysupgrade.conf "$staged" && cat "$lock/keep" > "$staged" && mv "$staged" /etc/sysupgrade.conf || fail "Updating sysupgrade.conf failed."
    fi
fi
pending=0
for f in /etc/config/* /etc/rc.local /etc/crontabs/* /etc/firewall.user /etc/hotplug.d/*/* /etc/sysupgrade.conf; do
    [ -f "$f" ] || continue
    if grep -iq tailscale "$f"; then echo "Review remaining Tailscale reference in $f"; pending=1; fi
done
for bin in tailscale tailscaled; do
    if command -v "$bin" >/dev/null || pidof "$bin" >/dev/null; then fail "$bin still present or running."; fi
done
if ip link show dev tailscale0 >/dev/null 2>&1; then fail "Interface tailscale0 remains."; fi
[ "$pending" = 0 ] || exit 2
echo "OK: Tailscale packages, known manual install, configuration and local identity removed."
