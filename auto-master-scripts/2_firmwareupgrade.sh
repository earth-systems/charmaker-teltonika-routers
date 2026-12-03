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
    if [ "${retain_image:-0}" = 1 ]; then exit "$outcome"; fi
    rm -f "$lock/firmware.bin" "$lock/auth-key" "$lock/backup-list" || outcome=1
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
    rms) ;;
    submitted) die "Upgrade already submitted. Run stage 3 after reconnect before retrying." ;;
    skipped|complete) [ "$installed" = "$target" ] || die "Firmware changed. Run stage 1."
        echo "Firmware stage already completed."; outcome=0; exit 0 ;;
    ready) ;;
    *) die "Pre-firmware checks incomplete. Run stage 1." ;;
esac
[ "$boot" = "$original_boot" ] && [ "$installed" = "$before" ] || die "Router changed since stage 1. Rerun stage 1."
if [ "$phase" = rms ]; then
    [ "$current" = RUTX_R_00.07.04.2 ] && grep -q '^RUTX11 ' /tmp/sysinfo/model &&
        [ "$target" = "$(version_number RUTX_R_00.07.26.3)" ] ||
        die "Firmware plan does not match the supported RUTX11 upgrade."
    image=$lock/firmware.bin
    url=https://firmware.teltonika-networks.com/7.26.3/RUTX/RUTX_R_00.07.26.3_WEBUI.bin
    echo "Downloading RUTX11 stable firmware 7.26.3."
    curl --fail --location --proto '=https' --proto-redir '=https' --max-time 600 -o "$image" "$url" ||
        die "Firmware download failed."
    digest=$(md5sum "$image") || die "Cannot checksum image."
    [ "${digest%% *}" = a05538c11cb72f1642ca1f9b38d1a45d ] || die "Firmware checksum mismatch."
    sysupgrade -T "$image" || die "RutOS image validation failed."
    save_plan submitted
    sync
    echo "Starting sysupgrade with settings retained. Expect RMS to disconnect."
    retain_image=1
    sysupgrade "$image" || { retain_image=0; die "Upgrade returned an error. Inspect RMS before retrying."; }
    outcome=0
    exit 0
fi
if [ "$target" = "$before" ]; then
    save_plan skipped
    echo "CURRENT: no flash or reboot required. Run stage 3 now."
    outcome=0; exit 0
fi
echo "Downloading stable firmware $target for this router."
api_call 60 post /firmware/actions/fota_download '{"data":{"type":"stable"}}'
# Confirm the image independently of the download progress counter.
# Only a verified image matching the FOTA target can pass this loop.
deadline=$(( $(date +%s) + 600 ))
verified=0
while [ "$(date +%s)" -lt "$deadline" ]; do
    pct=
    if reply=$(local_api 15 get /firmware/device/progress/status); then
        pct=$(field percents || :)
    fi
    case "$pct" in 100|100%|0|''|0%) ;; *) sleep 5; continue;; esac
    if reply=$(local_api 30 post /firmware/actions/verify) &&
       [ "$(jsonfilter -s "$reply" -e '@.success')" = true ] &&
       [ "$(version_number "$(field fw_version)")" = "$target" ]; then
        for flag in valid hw_support authorized newer allow_backup; do
            case "$(field "$flag")" in 1|true) ;; *) die "Firmware verification failed: $flag";; esac
        done
        verified=1; break
    fi
    sleep 5
done
[ "$verified" = 1 ] || die "The expected firmware image was not verified within 10 minutes."

save_plan submitted
sync
echo "Submitting verified stable firmware with Keep settings. Run stage 3 after RMS reconnects."
if ! reply=$(local_api 45 post /firmware/actions/upgrade '{"data":{"keep_settings":"1"}}'); then
    die "Submission outcome unknown. Check RMS firmware and reboot status before retrying."
fi
case "$(jsonfilter -s "$reply" -e '@.success' || :)" in
    true) echo "SUBMITTED: stage 3 verifies the reboot and firmware."; outcome=0 ;;
    false) save_plan ready; die "RutOS rejected the upgrade: $reply" ;;
    *) die "Unknown upgrade response. Check router status before retrying." ;;
esac
