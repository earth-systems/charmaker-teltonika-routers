#!/bin/sh
# RMS Command task. Paste directly between the local uninstall and new enrolment.
set +x
set -e
umask 077
fail() { echo "STOP: $*" >&2; exit 1; }
# Exported variables take precedence when using a download wrapper.
client=${TS_DELETE_CLIENT_ID:-'{TAILSCALE_DELETE_CLIENT_ID}'}
secret=${TS_DELETE_CLIENT_SECRET:-'{TAILSCALE_DELETE_CLIENT_SECRET}'}
case "$client" in ''|*[!a-zA-Z0-9_-]*) fail "Set TAILSCALE_DELETE_CLIENT_ID in RMS." ;; esac
case "$secret" in tskey-client-*) ;; *) fail "Set TAILSCALE_DELETE_CLIENT_SECRET in RMS." ;; esac
[ -r /usr/share/libubox/jshn.sh ] || fail "RutOS JSON parser (jshn) is unavailable."
. /usr/share/libubox/jshn.sh
normalize() { printf '%s' "${1%.}" | tr 'A-Z' 'a-z'; }
host=$(normalize "$(uname -n)")
short=${host%%.*}
case "$short" in ''|*[!a-z0-9-]*) fail "Invalid router hostname." ;; esac
# Never run a delayed cleanup against a router that has already re-enrolled.
if pidof tailscaled >/dev/null 2>&1 || command -v tailscale >/dev/null 2>&1; then
    fail "Local Tailscale is present. Run this task after local removal and before enrolment."
fi
work=$(mktemp -d /tmp/rms-tailnet-delete.XXXXXX) || exit 1
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM
base=https://api.tailscale.com/api/v2
request() {
    curl -sS --connect-timeout 10 --max-time 45 -o "$work/body" -w '%{http_code}' "$@"
}
printf '%s' "$secret" > "$work/secret"
unset secret TS_DELETE_CLIENT_SECRET
code=$(request --data-urlencode "client_id=$client" --data-urlencode "client_secret@$work/secret" \
    -d grant_type=client_credentials "$base/oauth/token") || fail "OAuth request failed."
rm -f "$work/secret"
[ "$code" = 200 ] || fail "OAuth returned HTTP $code."
json_load "$(cat "$work/body")" || fail "Invalid OAuth response."
json_get_var token access_token
[ -n "${token:-}" ] || fail "Missing OAuth access token."
printf 'Authorization: Bearer %s\n' "$token" > "$work/header"
unset token
code=$(request -H "@$work/header" "$base/tailnet/-/devices?fields=all") || fail "Device lookup failed."
[ "$code" = 200 ] || fail "Device lookup returned HTTP $code."
json_load "$(cat "$work/body")" || fail "Invalid device list."
json_get_type kind devices
[ "${kind:-}" = array ] || fail "Missing device list."
json_select devices
json_get_keys rows
matches=0
for row in $rows; do
    json_select "$row"
    json_get_var dns name
    json_get_var osname hostname
    dns=$(normalize "${dns:-}")
    osname=$(normalize "${osname:-}")
    if [ "$osname" = "$host" ] || [ "$osname" = "$short" ] || [ "${dns%%.*}" = "$short" ]; then
        matches=$((matches + 1))
        json_get_var target id
        tags=
        json_get_values tags tags || :
    fi
    json_select ..
done
case "$matches" in
    0) echo "OK: no visible machine matches $host. Continuing to enrolment."; exit 0 ;;
    1) ;;
    *) fail "$matches machines match $host. Resolve the duplicate names before enrolment." ;;
esac
case " $tags " in *' tag:char-routers '*) ;; *) fail "Matching machine lacks tag:char-routers." ;; esac
case "${target:-}" in ''|*[!a-zA-Z0-9_-]*) fail "Invalid device ID for $host." ;; esac
echo "Removing old Tailscale machine for $host (device ID $target)."
code=$(request -H "@$work/header" -X DELETE "$base/device/$target") || fail "Delete request failed."
case "$code" in
    200|204) echo "OK: removed old machine for $host." ;;
    404) echo "OK: matched machine is already absent." ;;
    *) fail "Device deletion returned HTTP $code." ;;
esac
