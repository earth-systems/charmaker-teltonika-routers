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
finish() {
    trap - EXIT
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
# Stage 3 checks subnet routing after firmware verification.

mkdir -p "$job"
if [ -s "$plan" ]; then
    read -r phase original_boot before target < "$plan"
    [ "$phase" != submitted ] || [ "$boot" != "$original_boot" ] || die "Upgrade already submitted. Run stage 3 to check the result."
fi
current=$(cat /etc/version)
before=$(version_number "$current") || die "Invalid installed firmware: $current"
ready_phase=ready
if [ "$current" = RUTX_R_00.07.04.2 ] && grep -q '^RUTX11 ' /tmp/sysinfo/model; then
    stable=RUTX_R_00.07.26.3
    target=$(version_number "$stable")
    ready_phase=rms
else
    api_call 60 get /firmware/device/updates/status
    stable=$(field device.stable_version)
    target=$before
    if [ "$stable" != newest ]; then
        candidate=$(version_number "$stable") || die "Invalid stable firmware: $stable"
        if awk -v a="$before" -v b="$candidate" 'BEGIN {
            split(a,x,/[.]/); split(b,y,/[.]/)
            for(i=1;i<=5;i++) if(x[i]+0!=y[i]+0) exit !(y[i]+0>x[i]+0)
            exit 1
        }'; then target=$candidate; fi
    fi
fi
original_boot=$boot
save_plan checking
identity=$(uci -q get tailscale.settings.state_file || echo /etc/tailscale/tailscaled.state)
case "$identity" in /etc/*) ;; *) die "Unexpected identity path: $identity";; esac
set -- "$plan" "$identity" /etc/config/tailscaled.state /etc/config/tailscale
for f do
    [ ! -s "$f" ] || grep -Fqx "$f" /etc/sysupgrade.conf 2>/dev/null ||
        printf '\n%s\n' "$f" >> /etc/sysupgrade.conf
done
timeout 40 sysupgrade -l > "$lock/backup-list" || die "Cannot list firmware backup."
for f do
    [ ! -s "$f" ] || grep -Fqx "${f#/}" "$lock/backup-list" || grep -Fqx "$f" "$lock/backup-list" ||
        die "Keep settings backup is missing $f"
done
save_plan "$ready_phase"
if [ "$ready_phase" = rms ]; then echo "Use RMS Update firmware with Keep all settings and target $stable, then run stage 3."; fi
echo "READY: installed $current, stable $stable. Backup list verified."
outcome=0
