#!/bin/sh
# Paste this entire file into its own RMS Command task.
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
api_call() {
    seconds=$1; shift
    reply=$(timeout "$seconds" /sbin/api "$@") || die "$2 failed or timed out."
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
api_call 20 GET /firmware/device/status
current=$(field version)
installed=$(version_number "$current") || die "Invalid installed firmware: $current"
case "$phase" in
    submitted)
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
# Only advertise a directly connected Charmaker LAN. Fail before changing services.
route=$(ip -4 route show dev br-lan | awk '
    $1 ~ /^172\.20\.[0-9]+\.0\/24$/ && $0 !~ / via / { print $1 }')
[ -n "$route" ] && [ "$(echo "$route" | wc -l)" -eq 1 ] ||
    die "Expected one directly connected 172.20.x.0/24 on br-lan."

[ "$(cat /proc/sys/net/ipv4/ip_forward)" = 1 ] ||
    die "IPv4 forwarding is disabled. Enable it on this subnet router before deployment."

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
