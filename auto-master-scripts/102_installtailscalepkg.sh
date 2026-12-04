#!/bin/sh
# RMS wrapper passes TS_AUTH_KEY and TS_AUTH_CLIENT_ID.
set +x
set -eu
umask 077
die() { echo "ERROR: $*" >&2; exit 1; }
lock=/tmp/rms-tailscale.lock
mkdir "$lock" || die "Another deployment is running or the lock is stale."
outcome=1
finish() {
    trap - EXIT
    rm -f "$lock/auth-key" "$lock/oauth.json" "$lock/header" "$lock/key.json" || outcome=1
    rmdir "$lock" || outcome=1
    exit "$outcome"
}
trap finish EXIT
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
command -v jsonfilter >/dev/null || die "RutOS jsonfilter is required."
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
route=
routing_issue=
if candidates=$(ip -4 route show dev "$lan_dev"); then
    route=$(printf '%s\n' "$candidates" | awk '
        $1 ~ /^172\.20\.[0-9]+\.0\/24$/ && $0 !~ / via / {seen[$1]=1}
        END {for (r in seen) {n++; candidate=r}; if (n==1) print candidate}')
fi
if [ -z "$route" ]; then
    routing_issue="Expected one directly connected 172.20.x.0/24 on $lan_dev."
elif [ "$(cat /proc/sys/net/ipv4/ip_forward)" != 1 ]; then
    routing_issue="IPv4 forwarding is disabled."
    route=
fi
[ -z "$routing_issue" ] || echo "WARNING: $routing_issue Continuing Tailscale recovery."
init=/etc/init.d/tailscale
if [ -f "$init" ] && grep -Fq 'adyanth/openwrt-tailscale-enabler' "$init"; then
    die "Legacy init detected. Run the separate legacy cleanup first."
fi
native_ready() {
    [ -x "$init" ] && uci -q get tailscale.settings >/dev/null || return 1
    for dir in /usr/sbin /usr/local/usr/sbin; do
        [ -x "$dir/tailscale" ] && [ -x "$dir/tailscaled" ] && return 0
    done
    return 1
}
submitted=0
previous=
deadline=$(( $(date +%s) + 180 ))
while :; do
    if native_ready && opkg status tailscale 2>/dev/null | grep -Eq '^Status: .* installed$'; then
        echo "Native Tailscale package and service found."
        break
    fi
    status=
    if reply=$(local_api 20 get /package_manager/all_packages/status) && [ -n "$reply" ]; then
        case "$(jsonfilter -s "$reply" -e '@.success' 2>/dev/null || :)" in
            false) die "Package catalogue request rejected: $reply" ;;
            true)
                row=$(jsonfilter -s "$reply" -e '@.data[@.tlt_name="Tailscale"]' 2>/dev/null || :)
                status=$(jsonfilter -s "$row" -e '@.type_str' 2>/dev/null || :)
                detail=${status:-"No Tailscale status in package catalogue"} ;;
            *) detail="Unrecognised package catalogue response" ;;
        esac
    else
        detail="Package catalogue read failed or returned no data"
    fi
    if [ "$detail" != "$previous" ]; then echo "Package Manager: $detail"; previous=$detail; fi
    case "$status" in
        INSTALLED) if native_ready; then break; fi ;;
        ERRORED|PENDING_ERRORED) die "Tailscale package state: $status. Inspect RutOS Package Manager." ;;
        AVAILABLE)
            if [ "$submitted" = 0 ]; then
                pkg=$(jsonfilter -s "$row" -e '@.package')
                case "$pkg" in ''|*[!a-zA-Z0-9_.-]*) die "Invalid package ID." ;; esac
                submitted=1
                echo "Submitting one installation request for $pkg."
                response=$(local_api 300 post /package_manager/actions/install_package "{\"data\":{\"package\":\"$pkg\"}}") || response=
                case "$(jsonfilter -s "$response" -e '@.success' 2>/dev/null || :)" in
                    false) die "Package installation rejected: $response" ;;
                    true) echo "Install request accepted. Checking installed service." ;;
                    *) echo "Install acknowledgement unavailable. Checking package state before proceeding." ;;
                esac
                deadline=$(( $(date +%s) + 240 ))
            fi ;;
    esac
    [ "$(date +%s)" -lt "$deadline" ] || die "Tailscale service not ready. Last observation: $detail. Install requests this run: $submitted."
    sleep 5
done
[ -x "$init" ] && uci -q get tailscale.settings >/dev/null || die "Native Tailscale service missing."
# The legacy binaries live in /usr/bin. Use the packaged CLI explicitly.
cli=/usr/sbin/tailscale
[ -x "$cli" ] || cli=/usr/local/usr/sbin/tailscale
[ -x "$cli" ] && [ -x "${cli%/*}/tailscaled" ] || die "Packaged client or daemon missing."

state=$(uci -q get tailscale.settings.state_file || echo /etc/tailscale/tailscaled.state)
case "$state" in /etc/*) ;; *) die "Unexpected Tailscale state location: $state";; esac
echo "Enabling Tailscale"
# Avoid restarting a healthy router on every RMS run. Preserve other native routes.
configured=$(uci -q get tailscale.settings.advert_routes || :)
changed=0
if [ -n "$route" ]; then
    case " $configured " in
        *" $route "*) ;;
        *) uci add_list "tailscale.settings.advert_routes=$route"; changed=1 ;;
    esac
fi
if [ "$(uci -q get tailscale.settings.enabled || :)" != 1 ]; then
    uci set tailscale.settings.enabled=1
    changed=1
fi
"$init" enable
if [ "$changed" = 1 ]; then
    uci commit tailscale
    timeout 30 "$init" restart
elif ! timeout 5 "$init" status >/dev/null; then
    timeout 30 "$init" start
fi
"$init" enabled && [ "$(uci -q get tailscale.settings.enabled)" = 1 ] ||
    die "Tailscale is not enabled at boot."
backend() { timeout 3 "$cli" status --json 2>/dev/null | jsonfilter -e '@.BackendState'; }
for attempt in 1 2 3 4 5 6 7 8 9 10; do
    mode=$(backend || true)
    case "$mode" in Running|Stopped|NeedsLogin|NeedsMachineAuth) break;; esac
    sleep 2
done
case "$mode" in
    Running|Stopped|NeedsLogin|NeedsMachineAuth) ;;
    *)
        echo "Tailscale daemon unresponsive. Restarting once."
        timeout 30 "$init" restart
        for attempt in 1 2 3 4 5 6 7 8 9 10; do
            mode=$(backend || :)
            case "$mode" in Running|Stopped|NeedsLogin|NeedsMachineAuth) break ;; esac
            sleep 2
        done
        case "$mode" in Running|Stopped|NeedsLogin|NeedsMachineAuth) ;; *) die "Daemon unavailable: ${mode:-unknown}" ;; esac ;;
esac
mint_enrolment_key() (
    client_id=${TS_AUTH_CLIENT_ID:-}
    [ -n "$client_id" ] || die "Set TAILSCALE_AUTH_KEY_CLIENTID in RMS and pass it as TS_AUTH_CLIENT_ID."
    case "$client_id" in *[!a-zA-Z0-9_-]*) die "Invalid OAuth client ID." ;; esac
    command -v curl >/dev/null || die "curl is required for OAuth enrolment."
    base=https://api.tailscale.com/api/v2
    # Supply secrets via stdin or private files, keeping them out of curl arguments.
    code=$(printf '%s' "$auth_key" | curl -sS --connect-timeout 10 --max-time 30 \
        -o "$lock/oauth.json" -w '%{http_code}' --data-urlencode "client_id=$client_id" \
        --data-urlencode 'client_secret@-' -d grant_type=client_credentials "$base/oauth/token") ||
        die "Could not reach Tailscale's OAuth endpoint."
    [ "$code" = 200 ] || die "OAuth token exchange returned HTTP $code. Check the client ID and secret."
    token=$(jsonfilter -i "$lock/oauth.json" -e '@.access_token') || die "Missing OAuth access token."
    [ -n "$token" ] || die "Empty OAuth access token."
    printf 'Authorization: Bearer %s\n' "$token" > "$lock/header"
    unset token
    rm -f "$lock/oauth.json"
    code=$(curl -sS --connect-timeout 10 --max-time 30 -o "$lock/key.json" -w '%{http_code}' \
        -H "@$lock/header" -H 'Content-Type: application/json' \
        -d '{"expirySeconds":600,"capabilities":{"devices":{"create":{"reusable":false,"ephemeral":false,"preauthorized":false,"tags":["tag:char-routers"]}}}}' \
        "$base/tailnet/-/keys") || die "Could not reach Tailscale's auth-key endpoint."
    case "$code" in 200|201) ;; *) die "Auth-key creation returned HTTP $code. Check Auth Keys Write and tag:char-routers." ;; esac
    minted=$(jsonfilter -i "$lock/key.json" -e '@.key') || die "Missing enrolment key in API response."
    case "$minted" in tskey-auth-?*) ;; *) die "Unexpected enrolment key in API response." ;; esac
    printf '%s' "$minted" > "$lock/auth-key"
    rm -f "$lock/header" "$lock/key.json"
)
set --
wait_seconds=60
case "$mode" in
    NeedsMachineAuth) die "Approve this router in Tailscale, then rerun." ;;
    NeedsLogin)
        # Both enrolment methods feed the existing file-based CLI login.
        auth_key='__TAILSCALE_AUTH_KEY__'
        auth_key=${TS_AUTH_KEY-"$auth_key"}
        case "$auth_key" in
            ''|'__TAILSCALE_'AUTH_KEY__|'{TAILSCALE_'AUTH_KEY'}') die "Set TAILSCALE_AUTH_KEY in RMS for enrolment." ;;
            tskey-client-?*)
                echo "Requesting a single-use enrolment key for tag:char-routers."
                unset TS_AUTH_KEY
                mint_enrolment_key
                set -- "--auth-key=file:$lock/auth-key" ;;
            tskey-auth-?*)
                printf '%s' "$auth_key" > "$lock/auth-key"
                set -- "--auth-key=file:$lock/auth-key" ;;
            *) die "Expected a Tailscale OAuth client secret or an auth key." ;;
        esac
        unset auth_key ;;
    Running|Stopped) ;;
esac
routes=$(uci -q get tailscale.settings.advert_routes | tr ' ' ',')
if [ -n "$route" ]; then
    case ",$routes," in *",$route,"*) ;; *) die "The LAN route was not saved." ;; esac
fi
run_up() {
    result=0
    output=$(timeout "$((wait_seconds + 5))" "$cli" up --timeout="${wait_seconds}s" "$@" \
    --advertise-routes="$routes" --accept-dns=false --advertise-tags=tag:char-routers 2>&1) || result=$?
}
using_key=$#
run_up "$@"
case "$result:$output" in
    0:*) ;;
    *non-default*|*nondefault*)
        # Keep simple existing options suggested by this modem's CLI.
        # Never evaluate generated shell text or replay authentication options.
        suggested=$(printf '%s\n' "$output" | awk '$1=="tailscale" && $2=="up" {sub(/^[[:space:]]*tailscale[[:space:]]+up[[:space:]]*/, ""); print; exit}')
        set -f
        extra=0
        for opt in $suggested; do
            case "$opt" in
                --auth-key=*|--authkey=*|--advertise-routes=*|--accept-dns*|--advertise-tags=*|--timeout=*) continue ;;
                *[!a-zA-Z0-9_=.,:/+-]*) break ;;
                --accept-routes|--accept-routes=*|--hostname=*|--netfilter-mode=*|--snat-subnet-routes=*|--stateful-filtering=*|--ssh|--ssh=*|--advertise-exit-node|--advertise-exit-node=*|--exit-node=*|--exit-node-allow-lan-access|--exit-node-allow-lan-access=*|--shields-up|--shields-up=*|--login-server=*|--operator=*) ;;
                *) break ;;
            esac
            set -- "$@" "$opt"
            extra=1
        done
        set +f
        if [ "$extra" = 1 ]; then
            echo "Retrying with existing Tailscale preferences."
            run_up "$@"
        fi ;;
esac
if [ "$result" -ne 0 ]; then
    die "Tailscale up failed ($result). Check the enrolment key, tag permissions and device approval."
fi
[ "$(backend)" = Running ] || die "Tailscale is not running."
address=$(timeout 5 "$cli" ip -4)
printf '%s\n' "$address" | awk -F. '
    NF == 4 && $1 == 100 && $2 ~ /^[0-9]+$/ && $2 >= 64 && $2 <= 127 &&
    $3 ~ /^[0-9]+$/ && $3 <= 255 && $4 ~ /^[0-9]+$/ && $4 <= 255 { valid=1 }
    END { exit !valid }' || die "Expected a Charmaker Tailscale IPv4 address (100.64.0.0/10)."
ip link show dev tailscale0 >/dev/null || die "The tailscale0 interface is missing."
[ -s "$state" ] || die "The native daemon has not saved its identity at $state."
status_json=$(timeout 5 "$cli" status --json) || die "Cannot check device status."
tags=$(jsonfilter -s "$status_json" -e '@.Self.Tags[*]' || :)
printf '%s\n' "$tags" | grep -Fxq 'tag:char-routers' || die "Device has not confirmed tag:char-routers."
expiry=$(jsonfilter -s "$status_json" -e '@.Self.KeyExpiry' || :)
case "$expiry" in
    ''|0001-01-01T00:00:00Z) echo "Tagged device: no node-key expiry date reported." ;;
    *) echo "PARTIAL: node key expires $expiry. Select Disable key expiry for this device in Tailscale Machines."; outcome=2; exit 2 ;;
esac
if [ -n "$routing_issue" ]; then
    echo "PARTIAL: Tailscale running at $address. $routing_issue Existing configured advertisements: ${routes:-none}. Check LAN routing and rerun this task."
    outcome=2; exit 2
fi
echo "OK: Tailscale $address, advertising $routes, tag:char-routers, tailnet DNS off."
outcome=0
