#!/usr/bin/env bash
#
# backup.sh - compressed, timestamped backups of a list of paths, with rotation.
#
# Writes <dest>/<host>-<UTC timestamp>.tar.gz plus a .sha256 file, verifies the
# archive, optionally copies it to S3, deletes the oldest archives beyond
# BACKUP_KEEP and reports the result to node_exporter's textfile collector so
# Prometheus can alert when backups stop.
#
# Settings come from the environment or from a config file (-c), for example
# /etc/backup.conf:
#
#   BACKUP_SOURCES="/etc /home /opt/ops-status"
#   BACKUP_DEST=/var/backups/lab
#   BACKUP_KEEP=7
#   BACKUP_S3_URI=s3://my-bucket/lab        # optional
#   BACKUP_TEXTFILE_DIR=/var/lib/node_exporter/textfile   # optional
#
# Exit codes: 0 success, 1 backup failed, 2 usage or config error.

set -Eeuo pipefail

readonly PROG="${0##*/}"

log() { printf '%s %s: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$PROG" "$*" >&2; }
die() { log "ERROR: $*"; exit "${2:-1}"; }

usage() {
    cat <<EOF
Usage: $PROG [-c config] [-n] [-h]

  -c FILE   read settings from FILE (shell KEY=value lines)
  -n        dry run: show what would be backed up and deleted, change nothing
  -h        show this help
EOF
}

config=""
dry_run=0
while getopts ":c:nh" opt; do
    case "$opt" in
        c) config="$OPTARG" ;;
        n) dry_run=1 ;;
        h) usage; exit 0 ;;
        :) usage >&2; die "option -$OPTARG needs a value" 2 ;;
        *) usage >&2; die "unknown option -$OPTARG" 2 ;;
    esac
done

if [[ -n "$config" ]]; then
    [[ -r "$config" ]] || die "cannot read config file $config" 2
    # shellcheck source=/dev/null
    source "$config"
fi

BACKUP_SOURCES="${BACKUP_SOURCES:-}"
BACKUP_DEST="${BACKUP_DEST:-/var/backups/lab}"
BACKUP_KEEP="${BACKUP_KEEP:-7}"
BACKUP_S3_URI="${BACKUP_S3_URI:-}"
BACKUP_TEXTFILE_DIR="${BACKUP_TEXTFILE_DIR:-}"
BACKUP_PREFIX="${BACKUP_PREFIX:-$(hostname -s 2>/dev/null || hostname)}"

[[ -n "$BACKUP_SOURCES" ]] || die "BACKUP_SOURCES is empty" 2
[[ "$BACKUP_KEEP" =~ ^[1-9][0-9]*$ ]] || die "BACKUP_KEEP must be a positive integer" 2
[[ "$BACKUP_PREFIX" =~ ^[A-Za-z0-9._-]+$ ]] || die "BACKUP_PREFIX has unsafe characters" 2

# Write a Prometheus metric file atomically: node_exporter must never read a half-written file
write_metrics() {
    local success="$1" size="${2:-0}" file tmp
    [[ -n "$BACKUP_TEXTFILE_DIR" && "$dry_run" -eq 0 ]] || return 0
    file="$BACKUP_TEXTFILE_DIR/backup.prom"
    tmp="$(mktemp "$BACKUP_TEXTFILE_DIR/.backup.prom.XXXXXX")"
    {
        echo "# HELP backup_last_run_success 1 if the last backup run succeeded, 0 if it failed."
        echo "# TYPE backup_last_run_success gauge"
        echo "backup_last_run_success $success"
        echo "# HELP backup_last_run_timestamp_seconds Unix time of the last backup run."
        echo "# TYPE backup_last_run_timestamp_seconds gauge"
        echo "backup_last_run_timestamp_seconds $(date +%s)"
        if [[ "$success" -eq 1 ]]; then
            echo "# HELP backup_last_success_timestamp_seconds Unix time of the last successful backup."
            echo "# TYPE backup_last_success_timestamp_seconds gauge"
            echo "backup_last_success_timestamp_seconds $(date +%s)"
            echo "# HELP backup_last_size_bytes Size of the last successful backup archive."
            echo "# TYPE backup_last_size_bytes gauge"
            echo "backup_last_size_bytes $size"
        elif [[ -r "$file" ]]; then
            # keep the previous success time so the "backup is stale" alert keeps counting
            grep -E '^backup_last_(success_timestamp_seconds|size_bytes) ' "$file" || true
        fi
    } >"$tmp"
    chmod 0644 "$tmp"
    mv -f "$tmp" "$file"
}

partial=""
on_error() {
    local rc=$?
    [[ -n "$partial" ]] && rm -f "$partial"
    log "backup FAILED (exit $rc, line ${BASH_LINENO[0]})"
    write_metrics 0 || true
    exit 1
}
trap on_error ERR

# Collect the sources that exist, as paths relative to / for tar -C /
read -r -a requested <<<"$BACKUP_SOURCES"
sources=()
for src in "${requested[@]}"; do
    [[ "$src" == /* ]] || die "source must be an absolute path: $src" 2
    if [[ -e "$src" ]]; then
        sources+=("${src#/}")
    else
        log "WARNING: source does not exist, skipping: $src"
    fi
done
[[ ${#sources[@]} -gt 0 ]] || die "none of the sources exist"

stamp="$(date -u +%Y%m%dT%H%M%SZ)"
archive="$BACKUP_DEST/$BACKUP_PREFIX-$stamp.tar.gz"

# Archives to delete after this run: names sort by timestamp, so newest first is a reverse sort
old_archives() {
    find "$BACKUP_DEST" -maxdepth 1 -type f -name "$BACKUP_PREFIX-*.tar.gz" 2>/dev/null \
        | sort -r | tail -n +"$((BACKUP_KEEP + 1))"
}

if [[ "$dry_run" -eq 1 ]]; then
    log "dry run: would write $archive"
    log "dry run: sources: /${sources[*]}"
    while IFS= read -r old; do
        [[ -n "$old" ]] && log "dry run: would delete $old"
    done < <(old_archives)
    exit 0
fi

# Only one backup at a time
mkdir -p "$BACKUP_DEST"
chmod 0700 "$BACKUP_DEST"
exec 9>"$BACKUP_DEST/.lock"
if command -v flock >/dev/null 2>&1; then
    flock -n 9 || die "another backup is already running"
fi

log "backing up /${sources[*]} to $archive"
partial="$archive.partial"
umask 077
tar -C / -czf "$partial" "${sources[@]}"
tar -tzf "$partial" >/dev/null           # verify the archive can be read back
mv -f "$partial" "$archive"
partial=""
(cd "$BACKUP_DEST" && sha256sum "${archive##*/}" >"${archive##*/}.sha256")
size="$(wc -c <"$archive" | tr -d ' ')"
log "wrote $archive ($size bytes)"

if [[ -n "$BACKUP_S3_URI" ]]; then
    command -v aws >/dev/null 2>&1 || die "BACKUP_S3_URI is set but the aws CLI is not installed"
    aws s3 cp --only-show-errors "$archive" "$BACKUP_S3_URI/"
    aws s3 cp --only-show-errors "$archive.sha256" "$BACKUP_S3_URI/"
    log "copied to $BACKUP_S3_URI"
fi

while IFS= read -r old; do
    [[ -n "$old" ]] || continue
    rm -f -- "$old" "$old.sha256"
    log "deleted old backup $old"
done < <(old_archives)

write_metrics 1 "$size"
log "backup OK"
