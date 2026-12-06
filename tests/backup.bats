#!/usr/bin/env bats
# Tests for scripts/backup.sh. Run with: bats tests/

setup() {
    SCRIPT="$BATS_TEST_DIRNAME/../scripts/backup.sh"
    WORK="$(mktemp -d)"
    mkdir -p "$WORK/src/etc" "$WORK/src/home/ops" "$WORK/dest" "$WORK/textfile"
    echo "config" >"$WORK/src/etc/app.conf"
    echo "notes" >"$WORK/src/home/ops/notes.txt"
    export BACKUP_SOURCES="$WORK/src/etc $WORK/src/home"
    export BACKUP_DEST="$WORK/dest"
    export BACKUP_KEEP=3
    export BACKUP_PREFIX=testhost
    export BACKUP_TEXTFILE_DIR="$WORK/textfile"
    unset BACKUP_S3_URI
}

teardown() {
    rm -rf "$WORK"
}

archives() {
    find "$WORK/dest" -maxdepth 1 -name 'testhost-*.tar.gz' | sort
}

@test "creates an archive with a valid checksum" {
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(archives | wc -l)" -eq 1 ]
    archive="$(archives)"
    (cd "$WORK/dest" && sha256sum -c "${archive##*/}.sha256")
}

@test "archive contains the source files" {
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    run tar -tzf "$(archives)"
    [[ "$output" == *"src/etc/app.conf"* ]]
    [[ "$output" == *"src/home/ops/notes.txt"* ]]
}

@test "keeps only the newest BACKUP_KEEP archives" {
    for stamp in 20260101T000000Z 20260102T000000Z 20260103T000000Z 20260104T000000Z; do
        touch "$WORK/dest/testhost-$stamp.tar.gz" "$WORK/dest/testhost-$stamp.tar.gz.sha256"
    done
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(archives | wc -l)" -eq 3 ]
    [ ! -e "$WORK/dest/testhost-20260101T000000Z.tar.gz" ]
    [ ! -e "$WORK/dest/testhost-20260101T000000Z.tar.gz.sha256" ]
    [ ! -e "$WORK/dest/testhost-20260102T000000Z.tar.gz" ]
    [ -e "$WORK/dest/testhost-20260104T000000Z.tar.gz" ]
}

@test "does not touch archives with a different prefix" {
    touch "$WORK/dest/otherhost-20200101T000000Z.tar.gz"
    BACKUP_KEEP=1 run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -e "$WORK/dest/otherhost-20200101T000000Z.tar.gz" ]
}

@test "dry run changes nothing" {
    touch "$WORK/dest/testhost-20200101T000000Z.tar.gz"
    BACKUP_KEEP=1 run "$SCRIPT" -n
    [ "$status" -eq 0 ]
    [[ "$output" == *"would write"* ]]
    [ "$(archives | wc -l)" -eq 1 ]
    [ ! -e "$WORK/textfile/backup.prom" ]
}

@test "writes success metrics for node_exporter" {
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q '^backup_last_run_success 1$' "$WORK/textfile/backup.prom"
    grep -q '^backup_last_success_timestamp_seconds [0-9]\+$' "$WORK/textfile/backup.prom"
    grep -q '^backup_last_size_bytes [1-9][0-9]*$' "$WORK/textfile/backup.prom"
}

@test "skips a missing source but still backs up the rest" {
    BACKUP_SOURCES="$WORK/src/etc $WORK/does-not-exist" run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"does not exist, skipping"* ]]
    [ "$(archives | wc -l)" -eq 1 ]
}

@test "fails when no source exists" {
    BACKUP_SOURCES="$WORK/nope1 $WORK/nope2" run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"none of the sources exist"* ]]
}

@test "rejects relative source paths" {
    BACKUP_SOURCES="etc" run "$SCRIPT"
    [ "$status" -eq 2 ]
}

@test "rejects an invalid BACKUP_KEEP" {
    BACKUP_KEEP=0 run "$SCRIPT"
    [ "$status" -eq 2 ]
}

@test "a failed run records failure and keeps the last success time" {
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    last_ok="$(grep '^backup_last_success_timestamp_seconds ' "$WORK/textfile/backup.prom")"
    # an unreadable source file makes tar fail (run the tests as a normal user, root reads everything)
    chmod 0000 "$WORK/src/etc/app.conf"
    run "$SCRIPT"
    chmod 0644 "$WORK/src/etc/app.conf"
    [ "$status" -eq 1 ]
    grep -q '^backup_last_run_success 0$' "$WORK/textfile/backup.prom"
    grep -qx "$last_ok" "$WORK/textfile/backup.prom"
}

@test "reads settings from a config file" {
    cat >"$WORK/backup.conf" <<EOF
BACKUP_SOURCES="$WORK/src/etc"
BACKUP_PREFIX=fromconfig
EOF
    run "$SCRIPT" -c "$WORK/backup.conf"
    [ "$status" -eq 0 ]
    [ "$(find "$WORK/dest" -name 'fromconfig-*.tar.gz' | wc -l)" -eq 1 ]
}
