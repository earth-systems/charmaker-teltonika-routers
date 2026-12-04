#!/bin/sh
# Standalone RutOS Package Manager install. Run as root from RMS.
set -eu
set +x
umask 077
die() { echo "ERROR: $*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "Run as root."
key=${TS_AUTH_KEY:-}
case "$key" in
    tskey-client-*) key="${key}?ephemeral=false" ;;
    tskey-auth-*) echo "Using the ephemeral setting selected when the auth key was created." ;;
    *) die "Set TS_AUTH_KEY to a Tailscale auth key or OAuth client secret." ;;
esac
unset TS_AUTH_KEY
lock=/tmp/rms-tailscale.lock
mkdir "$lock" || die "Another RMS Tailscale task holds the lock."
trap 'rm -f "$lock/auth-key"; rmdir "$lock"' EXIT
trap 'exit 1' HUP INT TERM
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

# Local RutOS CLI versions return either an HTTP envelope or the body.
local_api() (
    rc=0
    raw=$(timeout "$1" /sbin/api "$2" "$3" ${4+"$4"}) || rc=$?
    [ -n "$raw" ] || exit "$rc"
    body=$(jsonfilter -s "$raw" -e '@.http_body' 2>/dev/null) || body=
    printf '%s\n' "${body:-$raw}"
)
# Use the running logical LAN device, falling back to the standard bridge.
lan_dev=$(ubus call network.interface.lan status 2>/dev/null | jsonfilter -e '@.l3_device' 2>/dev/null || :)
lan_dev=${lan_dev:-br-lan}
routes_output=$(ip -4 route show dev "$lan_dev") || die "Cannot read LAN routes."
route=$(printf '%s\n' "$routes_output" | awk '$1 ~ /^172\.20\.[0-9]+\.0\/24$/ && $0 !~ / via / {seen[$1]=1} END {for (r in seen) {n++; subnet=r}; if (n==1) print subnet}')
[ -n "$route" ] || die "Expected one directly connected 172.20.x.0/24 on $lan_dev."
[ "$(cat /proc/sys/net/ipv4/ip_forward)" = 1 ] || die "IPv4 forwarding is disabled."
echo "LAN subnet: $route"
init=/etc/init.d/tailscale
native_ready() {
    [ -x "$init" ] && uci -q get tailscale.settings >/dev/null || return 1
    for dir in /usr/sbin /usr/local/usr/sbin /usr/bin /usr/local/usr/bin; do
        if [ -x "$dir/tailscale" ]; then cli=$dir/tailscale; return 0; fi
    done
    return 1
}
[ -x /sbin/api ] && command -v jsonfilter >/dev/null || die "RutOS Package Manager API unavailable."
# The native service redirects stderr here, including during package installation.
ensure_runtime_dir() {
    mkdir -p /var/run/tailscale || die "Cannot create /var/run/tailscale."
}
ensure_runtime_dir
submitted=0
deadline=$(( $(date +%s) + 240 ))
while :; do
    reply=$(local_api 20 get /package_manager/all_packages/status) || die "Cannot read Package Manager catalogue."
    row=$(jsonfilter -s "$reply" -e '@.data[@.tlt_name="Tailscale"]') || die "Tailscale is unavailable in Package Manager."
    status=$(jsonfilter -s "$row" -e '@.type_str') || die "Missing Tailscale package status."
    case "$status" in
        INSTALLED) if native_ready; then break; fi ;;
        AVAILABLE)
            if [ "$submitted" = 0 ]; then
                pkg=$(jsonfilter -s "$row" -e '@.package')
                case "$pkg" in ''|*[!a-zA-Z0-9_.-]*) die "Invalid package ID." ;; esac
                echo "Installing Tailscale through RutOS Package Manager."
                submitted=1
                reply=$(local_api 90 post /package_manager/actions/install_package "{\"data\":{\"package\":\"$pkg\"}}") || reply=
                if [ "$(jsonfilter -s "$reply" -e '@.success' 2>/dev/null || :)" = false ]; then
                    die "Package Manager rejected the Tailscale installation."
                fi
            fi ;;
        ERRORED|PENDING_ERRORED) die "Package Manager reported $status." ;;
    esac
    [ "$(date +%s)" -lt "$deadline" ] || die "Timed out waiting for Tailscale. Package status: $status"
    sleep 5
done
configured=$(uci -q get tailscale.settings.advert_routes || :)
case " $configured " in
    *" $route "*) ;;
    *) uci add_list "tailscale.settings.advert_routes=$route" ;;
esac
uci set tailscale.settings.enabled=1
uci commit tailscale
ensure_runtime_dir
"$init" enable

backend() {
    [ -S /var/run/tailscale/tailscaled.sock ] || return 1
    status_json=$(timeout 5 "$cli" status --json 2>/dev/null) || :
    [ -n "$status_json" ] || return 1
    jsonfilter -s "$status_json" -e '@.BackendState' 2>/dev/null
}
wait_for_backend() {
    deadline=$(( $(date +%s) + 45 ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        mode=$(backend || :)
        case "$mode" in Running|Stopped|NeedsLogin|NeedsMachineAuth) return 0 ;; esac
        sleep 2
    done
    return 1
}
state=$(uci -q get tailscale.settings.state_file || :)
case "$state" in /etc/tailscale/*) mkdir -p /etc/tailscale ;; esac
timeout 45 "$init" start || echo "Service start returned nonzero; checking daemon."
if ! wait_for_backend; then
    echo "Local API unavailable; restarting the packaged service once."
    ensure_runtime_dir
    timeout 45 "$init" restart || echo "Service restart returned nonzero; checking daemon."
    if ! wait_for_backend; then
        echo "Daemon PID: $(pidof tailscaled || echo absent)"
        echo "Default socket: $(test -S /var/run/tailscale/tailscaled.sock && echo present || echo absent)"
        echo "TUN device: $(test -c /dev/net/tun && echo present || echo absent)"
        echo "State file configured: ${state:-package default}"
        if [ -s /var/run/tailscale/err ]; then
            echo "Package error log (last 8 lines):"
            tail -n 8 /var/run/tailscale/err | sed -E 's/tskey-[^[:space:]]+|https?:[^[:space:]]+/[redacted]/g'
        fi
        die "Packaged service did not reach a usable local API state."
    fi
fi
set --
case "$mode" in
    NeedsLogin) printf '%s' "$key" > "$lock/auth-key"; set -- "--auth-key=file:$lock/auth-key" ;;
    Running|Stopped) ;;
    NeedsMachineAuth) die "Approve this router in Tailscale Machines and rerun." ;;
    *) die "Packaged daemon is unavailable." ;;
esac
unset key
routes=$(uci get tailscale.settings.advert_routes | tr ' ' ',')
echo "Connecting and advertising $routes"
if ! timeout 70 "$cli" up --timeout=60s "$@" --advertise-tags=tag:char-routers \
    --advertise-routes="$routes" --accept-dns=false >/dev/null 2>&1; then
    die "Tailscale up failed. Check credential, tag permissions and device approval."
fi
[ "$(backend)" = Running ] || die "Tailscale has not reached Running."
address=$(timeout 5 "$cli" ip -4)
echo "OK: Tailscale $address, advertising $routes"
