#!/bin/sh
# RMS download-and-run: pass the optional auth key in TS_AUTH_KEY.
set -eu
umask 077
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
