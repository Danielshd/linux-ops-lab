#!/usr/bin/env bash
#
# healthcheck.sh - quick "is this server OK?" check for humans and timers.
#
# Checks that systemd services are active, that the listed filesystems are not too full and
# that the app answers over HTTP. Prints one line per check and exits non-zero
# if anything failed, so it works from a terminal, cron or a systemd timer.
#
# Settings (environment or -c config file):
#   HC_SERVICES="nginx ops-status node_exporter"
#   HC_MOUNTS="/ /var"                    # filesystems to check
#   HC_DISK_MAX_PCT=90
#   HC_URL=http://127.0.0.1/health        # empty to skip
#   HC_TEXTFILE_DIR=/var/lib/node_exporter/textfile   # optional
#
# Exit codes: 0 all checks passed, 1 at least one check failed, 2 usage error.

set -uo pipefail

readonly PROG="${0##*/}"

usage() {
    cat <<EOF
Usage: $PROG [-c config] [-q] [-h]

  -c FILE   read settings from FILE
  -q        quiet: print only failed checks
  -h        show this help
EOF
}

config=""
quiet=0
while getopts ":c:qh" opt; do
    case "$opt" in
        c) config="$OPTARG" ;;
        q) quiet=1 ;;
        h) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done

if [[ -n "$config" ]]; then
    if [[ ! -r "$config" ]]; then
        echo "$PROG: cannot read config file $config" >&2
        exit 2
    fi
    # shellcheck source=/dev/null
    source "$config"
fi

HC_SERVICES="${HC_SERVICES-nginx ops-status node_exporter}"
HC_MOUNTS="${HC_MOUNTS:-/}"
HC_DISK_MAX_PCT="${HC_DISK_MAX_PCT:-90}"
HC_URL="${HC_URL-http://127.0.0.1/health}"
HC_TEXTFILE_DIR="${HC_TEXTFILE_DIR:-}"

if ! [[ "$HC_DISK_MAX_PCT" =~ ^[0-9]+$ ]] || ((HC_DISK_MAX_PCT < 1 || HC_DISK_MAX_PCT > 100)); then
    echo "$PROG: HC_DISK_MAX_PCT must be 1-100" >&2
    exit 2
fi

failures=0
checks=0

ok()   { checks=$((checks + 1)); [[ $quiet -eq 1 ]] || printf 'OK    %s\n' "$*"; }
fail() { checks=$((checks + 1)); failures=$((failures + 1)); printf 'FAIL  %s\n' "$*"; }

check_services() {
    local svc state
    for svc in $HC_SERVICES; do
        state="$(systemctl is-active "$svc" 2>/dev/null)"
        if [[ "$state" == "active" ]]; then
            ok "service $svc is active"
        else
            fail "service $svc is ${state:-unknown}"
        fi
    done
}

check_disks() {
    local mount use
    # Only the listed mounts: small pseudo filesystems (/run, /boot/efi, snaps) are
    # often near 100% by design and would make the check useless
    for mount in $HC_MOUNTS; do
        use="$(df -P "$mount" 2>/dev/null | awk 'NR == 2 {gsub("%", "", $5); print $5}')"
        if ! [[ "$use" =~ ^[0-9]+$ ]]; then
            fail "disk $mount not found"
        elif ((use >= HC_DISK_MAX_PCT)); then
            fail "disk $mount is ${use}% full (limit ${HC_DISK_MAX_PCT}%)"
        else
            ok "disk $mount is ${use}% full"
        fi
    done
}

check_http() {
    [[ -n "$HC_URL" ]] || return 0
    if curl -fsS --max-time 5 -o /dev/null "$HC_URL" 2>/dev/null; then
        ok "http $HC_URL answers"
    else
        fail "http $HC_URL does not answer"
    fi
}

write_metrics() {
    local tmp
    [[ -n "$HC_TEXTFILE_DIR" && -d "$HC_TEXTFILE_DIR" ]] || return 0
    tmp="$(mktemp "$HC_TEXTFILE_DIR/.healthcheck.prom.XXXXXX")" || return 0
    {
        echo "# HELP healthcheck_failed_checks Number of failed checks in the last healthcheck run."
        echo "# TYPE healthcheck_failed_checks gauge"
        echo "healthcheck_failed_checks $failures"
        echo "# HELP healthcheck_last_run_timestamp_seconds Unix time of the last healthcheck run."
        echo "# TYPE healthcheck_last_run_timestamp_seconds gauge"
        echo "healthcheck_last_run_timestamp_seconds $(date +%s)"
    } >"$tmp"
    chmod 0644 "$tmp"
    mv -f "$tmp" "$HC_TEXTFILE_DIR/healthcheck.prom"
}

check_services
check_disks
check_http
write_metrics

if ((failures > 0)); then
    echo "$failures of $checks checks failed" >&2
    exit 1
fi
[[ $quiet -eq 1 ]] || echo "all $checks checks passed"
exit 0
