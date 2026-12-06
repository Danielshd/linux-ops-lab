#!/usr/bin/env bats
# Tests for scripts/healthcheck.sh. systemctl, df and curl are replaced by
# small stubs on PATH so the tests run anywhere, without systemd.

setup() {
    SCRIPT="$BATS_TEST_DIRNAME/../scripts/healthcheck.sh"
    WORK="$(mktemp -d)"
    STUBS="$WORK/bin"
    mkdir -p "$STUBS" "$WORK/textfile"

    # systemctl is-active <svc>: services listed in $DOWN_SERVICES are "failed"
    cat >"$STUBS/systemctl" <<'EOF'
#!/usr/bin/env bash
for down in $DOWN_SERVICES; do
    if [[ "$2" == "$down" ]]; then echo failed; exit 3; fi
done
echo active
EOF
    # df -P <mount>: / at $ROOT_USE percent, /data at 1%, anything else does not exist
    cat >"$STUBS/df" <<'EOF'
#!/usr/bin/env bash
mount="${!#}"
case "$mount" in
    /) line="/dev/root 1000 ${ROOT_USE:-40} 600 ${ROOT_USE:-40}% /" ;;
    /data) line="/dev/sdb1 1000 10 990 1% /data" ;;
    *) echo "df: $mount: No such file or directory" >&2; exit 1 ;;
esac
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
echo "$line"
EOF
    # curl: fails when $HTTP_DOWN is set
    cat >"$STUBS/curl" <<'EOF'
#!/usr/bin/env bash
[[ -z "${HTTP_DOWN:-}" ]]
EOF
    chmod +x "$STUBS"/*
    export PATH="$STUBS:$PATH"
    export HC_SERVICES="nginx ops-status"
    export HC_URL="http://127.0.0.1/health"
    export HC_DISK_MAX_PCT=90
    export HC_MOUNTS="/ /data"
    export DOWN_SERVICES="" ROOT_USE=40 HTTP_DOWN=""
}

teardown() {
    rm -rf "$WORK"
}

@test "passes when everything is healthy" {
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK    service nginx is active"* ]]
    [[ "$output" == *"OK    disk / is 40% full"* ]]
    [[ "$output" == *"all 5 checks passed"* ]]
}

@test "fails when a service is down" {
    DOWN_SERVICES="ops-status" run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"FAIL  service ops-status is failed"* ]]
}

@test "fails when a disk is over the limit" {
    ROOT_USE=95 run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"FAIL  disk / is 95% full (limit 90%)"* ]]
}

@test "fails when a listed mount does not exist" {
    HC_MOUNTS="/ /missing" run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"FAIL  disk /missing not found"* ]]
}

@test "fails when the app does not answer" {
    HTTP_DOWN=1 run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"FAIL  http http://127.0.0.1/health does not answer"* ]]
}

@test "quiet mode prints only failures" {
    DOWN_SERVICES="nginx" run "$SCRIPT" -q
    [ "$status" -eq 1 ]
    [[ "$output" != *"OK "* ]]
    [[ "$output" == *"FAIL  service nginx is failed"* ]]
}

@test "empty HC_URL skips the http check" {
    HC_URL="" run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" != *"http"* ]]
}

@test "rejects an invalid disk limit" {
    HC_DISK_MAX_PCT=150 run "$SCRIPT"
    [ "$status" -eq 2 ]
}

@test "writes the number of failed checks for node_exporter" {
    DOWN_SERVICES="nginx" HC_TEXTFILE_DIR="$WORK/textfile" run "$SCRIPT"
    [ "$status" -eq 1 ]
    grep -q '^healthcheck_failed_checks 1$' "$WORK/textfile/healthcheck.prom"
}
