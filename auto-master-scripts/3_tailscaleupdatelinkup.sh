#!/bin/sh
# RMS download-and-run: pass the optional auth key in TS_AUTH_KEY.
set -eu
umask 077
echo "Stage 3 recovery revision 8"
die() { echo "ERROR: $*" >&2; exit 1; }
job=/etc/rms-rutx-steps
plan=$job/plan
lock=/tmp/rms-tailscale.lock
mkdir "$lock" || die "Another deployment is running or the lock is stale."
outcome=1
repairing=0
finish() {
    trap - EXIT
    if [ "$repairing" = 1 ]; then
        restore_mixed_init || echo "Recovery incomplete. Previous init is saved in $backup." >&2
    fi
    rm -rf "$lock/pkg"
    rm -f "$lock/previous" "$lock/native-init"
    rm -f "$lock/auth-key" "$lock/backup-list" || outcome=1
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
    raw=$(timeout "$1" /sbin/api "$2" "$3" ${4+"$4"}) || exit 1
    body=$(jsonfilter -s "$raw" -e '@.http_body' 2>/dev/null) || body=
    printf '%s\n' "${body:-$raw}"
)
api_call() {
    seconds=$1; shift
    reply=$(local_api "$seconds" "$@") || die "$2 failed or timed out."
    [ "$(jsonfilter -s "$reply" -e '@.success')" = true ] || die "$2 rejected the request: $reply"
}

field() { jsonfilter -s "$reply" -e "@.data.$1"; }
version_number() {
    # RutOS reports either RUTX_R_00.07.x.y or the numeric part.
    number=${1##*_R_}
    printf '%s\n' "${number#00.}" | awk -F. '
        NF < 2 || NF > 5 {exit 1}
        {for(i=1;i<=NF;i++) if ($i !~ /^[0-9]+$/) exit 1;
         for(i=1;i<=5;i++) printf "%s%d", i==1?"":".", $i+0; print ""}'
}

boot=$(cat /proc/sys/kernel/random/boot_id)
[ -n "$boot" ] || die "Cannot read boot ID."
save_plan() {
    printf '%s %s %s %s\n' "$1" "$original_boot" "$before" "$target" > "$plan.new"
    mv "$plan.new" "$plan"
}
[ -s "$plan" ] || die "Stage 1 has not prepared this router."
read -r phase original_boot before target < "$plan"
current=$(cat /etc/version)
installed=$(version_number "$current") || die "Invalid installed firmware: $current"
case "$phase" in
    submitted|rms)
        if [ "$boot" = "$original_boot" ]; then
            echo "WAITING: firmware reboot has not completed."; outcome=3; exit 3
        fi ;;
    skipped|complete) ;;
    *) die "Stage 2 has not completed." ;;
esac
[ "$installed" = "$target" ] || die "Booted $current; expected $target. Check firmware rollback in RMS."
echo "Firmware verified: $current"
init=/etc/init.d/tailscale
old=/etc/config/tailscaled.state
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

# The official bundle supplies its own TLS dependencies. Repair a missing CA
# bundle or kernel TUN driver from the router's firmware-matched feed.
set --
if [ ! -s /etc/ssl/certs/ca-certificates.crt ] && [ ! -s /etc/ssl/cert.pem ]; then
    set -- ca-bundle
fi
if [ ! -c /dev/net/tun ]; then
    modprobe tun 2>/dev/null || :
    [ -c /dev/net/tun ] || set -- "$@" kmod-tun
fi
if [ "$#" -gt 0 ]; then
    timeout 60 opkg update && timeout 90 opkg install "$@" ||
        die "Could not install required RutOS dependencies: $*"
    modprobe tun 2>/dev/null || :
fi
[ -c /dev/net/tun ] || die "The kernel TUN device is unavailable."
[ -s /etc/ssl/certs/ca-certificates.crt ] || [ -s /etc/ssl/cert.pem ] ||
    die "The TLS CA bundle is unavailable."

# RMS can reconnect while RutOS is still restoring packages.
deadline=$(( $(date +%s) + 120 ))
while :; do
    row=
    if reply=$(local_api 20 get /package_manager/all_packages/status); then
        row=$(jsonfilter -s "$reply" -e '@.data[@.tlt_name="Tailscale"]' || :)
    fi
    status=$(jsonfilter -s "$row" -e '@.type_str' 2>/dev/null || :)
    case "$status" in AVAILABLE|INSTALLED) break;; ERRORED|PENDING_ERRORED) die "Package Manager reports $status.";; esac
    [ "$(date +%s)" -lt "$deadline" ] || die "Tailscale package unavailable or still busy after 120 seconds."
    sleep 5
done
pkg=$(jsonfilter -s "$row" -e '@.package')
case "$pkg" in ''|*[!a-zA-Z0-9_.-]*) die "Invalid package ID.";; esac
status=$(jsonfilter -s "$row" -e '@.type_str')
case "$status" in
    AVAILABLE) action=install_package ;;
    INSTALLED) action=
        [ "$(jsonfilter -s "$row" -e '@.upgrade')" != true ] || action=update_package ;;
    *) die "Package Manager reports $status. Check the package task in RMS." ;;
esac

# Move only the init script used by the old RMS deployment. Keep it for recovery.
backup=/etc/tailscale-rms-legacy.init
legacy_marker=adyanth/openwrt-tailscale-enabler
native_init_ok() {
    [ -s "$1" ] && grep -q 'tailscaled' "$1" &&
        ! grep -q "$legacy_marker" "$1" && sh -n "$1"
}
# Recover just the init script, leaving package settings and state files in place.
stage_mixed_init() {
    native_init=/usr/local/etc/init.d/tailscale
    if [ -x "$native_init" ] && native_init_ok "$native_init"; then
        ln -s "$native_init" "$lock/native-init"
        return
    fi
    installed=$(opkg status tailscale | awk '/^Version: / {print $2; exit}')
    [ -n "$installed" ] || die "Cannot identify installed tailscale package version."
    mkdir "$lock/pkg"
    (
        cd "$lock/pkg"
        timeout 60 opkg update && timeout 90 opkg download tailscale ||
            die "Cannot download a matching firmware-feed package."
        set -- tailscale_*.ipk
        [ "$#" -eq 1 ] && [ -s "$1" ] || die "Expected one Tailscale IPK."
        tar -xzOf "$1" ./control.tar.gz > control.tgz
        tar -xzOf control.tgz ./control > control
        grep -Fxq "Package: tailscale" control && grep -Fxq "Version: $installed" control ||
            die "Downloaded package differs from the installed version ($installed)."
        tar -xzOf "$1" ./data.tar.gz > data.tgz
        tar -xzOf data.tgz ./etc/init.d/tailscale > "$lock/native-init"
        native_init_ok "$lock/native-init" || die "Package contains no usable native Tailscale init script."
        chmod 755 "$lock/native-init"
    )
}
restore_mixed_init() {
    echo "Restoring previous Tailscale startup script."
    if [ "$switched" = 1 ]; then
        timeout 20 "$init" stop || :
        cp -p "$lock/previous" "$destination.rms-restore" &&
            mv -f "$destination.rms-restore" "$destination" || return 1
    fi
    if [ "$was_enabled" = 1 ]; then "$init" enable || return 1; else "$init" disable || :; fi
    if [ "$was_running" = 1 ]; then timeout 20 "$init" start || return 1; fi
}
repair_mixed_init() {
    stage_mixed_init
    destination=$init
    if [ -L "$init" ]; then
        destination=$(readlink -f "$init")
        case "$destination" in /usr/local/etc/init.d/tailscale) ;; *) die "Unexpected legacy init symlink: $destination";; esac
    fi
    # Keep a persistent copy too, in case recovery itself fails.
    cp -pL "$init" "$lock/previous"
    cp -p "$lock/previous" "$backup"
    was_enabled=0; was_running=0; switched=0
    "$init" enabled && was_enabled=1
    timeout 5 "$init" status >/dev/null 2>&1 && was_running=1
    repairing=1
    timeout 20 "$init" stop
    "$init" disable
    cp -Pp "$lock/native-init" "$destination.rms-new"
    mv -f "$destination.rms-new" "$destination"
    switched=1
    echo "Recovered the native Tailscale startup script."
}
if [ -f "$init" ] && grep -q "$legacy_marker" "$init"; then
    if [ -z "$action" ]; then
        repair_mixed_init
    else
        timeout 20 "$init" stop
        "$init" disable
        mv "$init" "$backup"
    fi
fi
if [ -n "$action" ]; then
    echo "RutOS $action: $pkg"
    # Restore the old service if installation fails before the native init is in place.
    if ! (api_call 300 post "/package_manager/actions/$action" "{\"data\":{\"package\":\"$pkg\"}}"); then
        if [ -f "$backup" ] && [ ! -e "$init" ]; then
            mv "$backup" "$init"; "$init" enable; timeout 20 "$init" start
        fi
        die "Package operation failed. Check RutOS Package Manager before retrying."
    fi
fi
[ -x "$init" ] && uci -q get tailscale.settings >/dev/null || die "Native Tailscale service missing."
# The legacy binaries live in /usr/bin. Use the packaged CLI explicitly.
cli=/usr/sbin/tailscale
[ -x "$cli" ] || cli=/usr/local/usr/sbin/tailscale
[ -x "$cli" ] && [ -x "${cli%/*}/tailscaled" ] || die "Packaged client or daemon missing."

state=$(uci -q get tailscale.settings.state_file || echo /etc/tailscale/tailscaled.state)
case "$state" in /etc/*) ;; *) die "Unexpected Tailscale state location: $state";; esac
if [ -s "$old" ] && [ ! -s "$state" ]; then
    if [ ! -d "${state%/*}" ]; then
        mkdir -p "${state%/*}"
        if id tailscale >/dev/null 2>&1; then chown tailscale "${state%/*}"; fi
    fi
    cp "$old" "$state.rms-new"
    chmod 600 "$state.rms-new"
    if id tailscale >/dev/null 2>&1; then chown tailscale "$state.rms-new"; fi
    mv "$state.rms-new" "$state"
fi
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
repairing=0  # Native service is enabled and its daemon responds.
# Reuse a zone that already covers tailscale0, including through a logical interface.
ensure_zone() {
    named=
    zones=$(uci show firewall | sed -n 's/^\(firewall\.[^.]*\)=zone$/\1/p')
    [ -n "$zones" ] || die "Cannot read any firewall zones."
    for z in $zones; do
        enabled=$(uci -q get "$z.enabled" || echo 1)
        if [ "$(uci -q get "$z.name" || :)" = tailscale ]; then
            case "$enabled" in 0|off|false) die "The existing Tailscale firewall zone is disabled." ;; esac
            named=$z
        fi
        case "$enabled" in 0|off|false) continue ;; esac
        for dev in $(uci -q get "$z.device" || :); do
            case "$dev" in tailscale0|tailscale+) return 0 ;; esac
        done
        for net in $(uci -q get "$z.network" || :); do
            dev=$(uci -q get "network.$net.device" || uci -q get "network.$net.ifname" || :)
            [ "$dev" != tailscale0 ] || return 0
        done
    done
    [ -z "$(uci changes firewall)" ] || die "Apply pending firewall changes before adding the Tailscale interface."
    if [ -z "$named" ]; then
        named=firewall.$(uci add firewall zone)
        uci set "$named.name=tailscale"
        uci set "$named.input=ACCEPT"
        uci set "$named.output=REJECT"
        uci set "$named.forward=REJECT"
    fi
    uci add_list "$named.device=tailscale0"
    uci commit firewall
    timeout 30 /etc/init.d/firewall reload || die "Firewall reload failed."
}
ensure_zone

# Remove installer remnants from the supplied RMS and manual deployment scripts.
rm -f /tailscale.tgz /tailscaleinstall.sh /char-setup.sh /tmp/tailscale.tgz \
    /tmp/tailscaleinstall.sh /tmp/char-setup.sh /tmp/tailscalefirewall.sh /tmp/ts_temp_file
for step in 0_upload 1_cleanup 2_installtailscale 3_initscript 4_updatepackages \
            5_firewall 6_services 7_tailscaleup 7_tailscaleup_noauth 8_finalcleanup; do
    rm -f "/tmp/$step.sh"
done
for dir in /tmp/tailscale_[0-9]*_arm /tmp/tailscale_[0-9]*_arm64; do
    if [ ! -L "$dir" ] && [ -f "$dir/tailscale" ] && [ -f "$dir/tailscaled" ]; then
        rm -rf "$dir"
    fi
done
set --
wait_seconds=60
case "$mode" in
    NeedsMachineAuth) die "Approve this router in Tailscale, then rerun." ;;
    NeedsLogin)
        # A blank or unsubstituted RMS variable requests browser sign-in.
        auth_key='__TAILSCALE_AUTH_KEY__'
        auth_key=${TS_AUTH_KEY-"$auth_key"}
        case "$auth_key" in
            ''|'__TAILSCALE_'AUTH_KEY__|'{TAILSCALE_'AUTH_KEY'}') wait_seconds=15 ;;
            tskey-auth-?*)
                printf '%s' "$auth_key" > "$lock/auth-key"
                set -- "--auth-key=file:$lock/auth-key" ;;
            *) die "Invalid Tailscale auth key. Leave it blank for browser sign-in." ;;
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
# Retry a rejected credential once, using the same deployment flags and routes.
credential_rejected() {
    case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
        *"x509:"*|*"certificate"*) return 1 ;;
        *"invalid key"*|*"invalid auth"*|*"already used"*|*"key has expired"*|*"key is expired"*|*"key expired"*|*"expired key"*|*"expired credential"*|*"authkey expired"*|*key*expired*|*expired*key*|*credential*expired*|*token*expired*|*key*revoked*) return 0 ;;
        *) return 1 ;;
    esac
}
if [ "$result" -ne 0 ] && [ "$using_key" -gt 0 ] && credential_rejected "$output"; then
    retry_state=$(backend || :)
    case "$retry_state" in
        NeedsLogin|Stopped)
            echo "Credential rejected. Clearing the Tailscale login and retrying enrolment once."
            if ! timeout 15 "$cli" logout >/dev/null 2>&1; then
                [ "$(backend || :)" = NeedsLogin ] || die "Cannot confirm Tailscale is logged out."
            fi
            run_up --reset --force-reauth "$@"
            if [ "$result" -ne 0 ] && credential_rejected "$output"; then
                die "Fresh enrolment rejected. Replace TAILSCALE_AUTH_KEY in RMS with a valid key for tag:char-routers and rerun stage 3."
            fi ;;
        NeedsMachineAuth) die "Approve the modem in Tailscale and rerun stage 3." ;;
        *) die "Credential rejected. Recovery skipped because backend state is ${retry_state:-unknown}. No logout attempted." ;;
    esac
fi
if [ "$result" -ne 0 ]; then
    if [ "$wait_seconds" -eq 15 ] && [ "$(backend)" = NeedsLogin ]; then
        url=$(timeout 3 "$cli" status --json | jsonfilter -e '@.AuthURL') || url=
        [ -n "$url" ] || url=$(printf '%s\n' "$output" | awk '$1 ~ /^https:\/\/login[.]tailscale[.]com\/a\// {print $1; exit}')
        case "$url" in
            https://login.tailscale.com/a/?*)
                printf 'SIGN-IN REQUIRED: %s\nOpen this link, sign in, then rerun this RMS task to verify.\n' "$url"
                outcome=2; exit 2 ;;
        esac
    fi
    if [ "$using_key" -gt 0 ]; then
        # Classify the CLI response without logging credentials or login URLs.
        case "$output" in
            *"non-default"*|*"nondefault"*) reason="Remaining preference flags: $(printf '%s\n' "$output" | awk '$1=="tailscale" && $2=="up" {for(i=3;i<=NF;i++){split($i,a,"="); if(a[1] ~ /^--[a-z-]+$/) printf "%s ",a[1]}}')." ;;
            *"tag"*denied*|*"not permitted"*tag*|*"not allowed"*tag*|*"invalid or not permitted"*) reason="Tailscale rejected the requested tag. Check tag:char-routers." ;;
            *"certificate"*|*"x509:"*) reason="TLS certificate validation failed. Check router time and CA certificates." ;;
            *"no such host"*|*"network is unreachable"*|*"connection refused"*|*"i/o timeout"*) reason="The client reported a DNS or connectivity failure." ;;
            *"unknown flag"*|*"flag provided but not defined"*) reason="The installed CLI rejected a command-line option." ;;
            *) reason="Unrecognised CLI error. Check tailscaled logs locally for the cause." ;;
        esac
        die "Tailscale up exited $result. $reason"
    fi
    die "Tailscale up failed ($result): $output"
fi
[ "$(backend)" = Running ] || die "Tailscale is not running."
address=$(timeout 5 "$cli" ip -4)
printf '%s\n' "$address" | awk -F. '
    NF == 4 && $1 == 100 && $2 ~ /^[0-9]+$/ && $2 >= 64 && $2 <= 127 &&
    $3 ~ /^[0-9]+$/ && $3 <= 255 && $4 ~ /^[0-9]+$/ && $4 <= 255 { valid=1 }
    END { exit !valid }' || die "Expected a Charmaker Tailscale IPv4 address (100.64.0.0/10)."
ip link show dev tailscale0 >/dev/null || die "The tailscale0 interface is missing."
[ -s "$state" ] || die "The native daemon has not saved its identity at $state."
# Include the identity in future RutOS upgrades performed with Keep settings.
keep=/etc/sysupgrade.conf
if ! grep -Fqx "$state" "$keep" 2>/dev/null; then
    printf '\n%s\n' "$state" >> "$keep"
fi
# Remove old standalone binaries only after verifying the packaged service is online.
for name in tailscale tailscaled; do
    legacy=/usr/bin/$name
    [ -f "$legacy" ] && [ ! -L "$legacy" ] || continue
    native=${cli%/*}/$name
    [ -x "$native" ] && [ ! "$legacy" -ef "$native" ] || continue
    manifests=0; owned=0
    for list in /usr/lib/opkg/info/*.list /usr/local/usr/lib/opkg/info/*.list; do
        [ -f "$list" ] || continue
        manifests=1
        if grep -Fqx "$legacy" "$list"; then owned=1; break; else
            [ "$?" -eq 1 ] || die "Cannot check package ownership of $legacy."
        fi
    done
    if [ "$manifests:$owned" = 1:0 ]; then rm -f "$legacy"; fi
done
rm -f "$backup"
if [ -n "$routing_issue" ]; then
    echo "PARTIAL: Tailscale running at $address. $routing_issue Existing configured advertisements: ${routes:-none}. Check LAN routing and rerun stage 3."
    outcome=2; exit 2
fi
echo "OK: Tailscale $address, advertising $routes, tag:char-routers, tailnet DNS off."
save_plan complete
outcome=0
