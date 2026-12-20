#!/bin/sh
# SPDX-License-Identifier: CDDL-1.0
# Run from the build directory, without sudo. Only create fresh fixtures.
# Pass handles to run the large-copy RPC regression on its own.
set -eu
umask 077
export PYTHONDONTWRITEBYTECODE=1
mode=${1:-}
suite=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
mkdir -p .local-build
work=$(mktemp -d "$PWD/.local-build/z.XXXXXX")
pid=
stop_service() {
    if [ -n "$pid" ]; then
        kill -TERM "$pid" 2>/dev/null || :
        wait "$pid" || return 1
        pid=
    fi
}
cleanup() {
    stop_service || :
    if [ -f "$work/server.log" ]; then
        cat "$work/server.log"
    fi
    # Only remove files produced by this run, inside the mktemp directory.
    for file in "$work"/[1-6] "$work"/lost.img "$work"/link "$work"/status "$work"/*.log \
        "$work"/pool/vdev?.img "$work"/fs/vdev-?.img "$work"/disks/vdev-?.img \
        "$work"/pool/*/vdev?.img; do
        if [ -f "$file" ] || [ -L "$file" ]; then
            rm "$file"
        fi
    done
    for subdir in "$work"/pool/* "$work"/pool "$work"/fs "$work"/disks "$work"; do
        if [ -d "$subdir" ]; then
            rmdir "$subdir" || :
        fi
    done
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP

if [ "$mode" != handles ]; then
    mkdir "$work/pool" "$work/fs" "$work/disks"
    ./fskit-frontend-test
    ./fskit-activator-test "$work"
    python3 "$suite/test_ssds.py"
    python3 "$suite/test_disks.py"
    python3 "$suite/test_local.py"
    python3 "$suite/test_sized.py"
    "$suite/test_package.sh" "$PWD"
    ./fskit-pool-test "$work/pool"
    ./fskit-disk-pool-test "$work/disks"
    ./fskit-mutations-test "$work/fs"
fi

export ZFS_FSKIT_SOCKET="$work/s"
start_service() {
    ./zfs-fskit-pool serve fskit_lab "$@" >>"$work/server.log" 2>&1 &
    pid=$!
    attempts=0
    until [ -S "$ZFS_FSKIT_SOCKET" ]; do
        kill -0 "$pid"
        attempts=$((attempts + 1))
        if [ "$attempts" -gt 300 ]; then
            echo "Timed out waiting for the pool service" >&2
            exit 1
        fi
        sleep 0.1
    done
}

set -- "$work/1" "$work/2" "$work/3" "$work/4"
./zfs-fskit-pool create fskit_lab "$@"
if [ "$mode" = handles ]; then
    start_service "$@"
    ./fskit-remote-test handles
    stop_service
    exit 0
fi
if ./zfs-fskit-pool create fskit_lab "$@" 2>"$work/overwrite.log"; then
    echo "Unexpected overwrite of existing pool" >&2
    exit 1
fi
ln -s "$work/1" "$work/link"
if ./zfs-fskit-pool status fskit_lab "$work/link" "$2" "$3" "$4" \
    2>"$work/symlink.log"; then
    echo "Unexpected symlink import" >&2
    exit 1
fi
start_service "$@"
if ./zfs-fskit-pool status fskit_lab "$@" 2>"$work/lock.log"; then
    echo "Unexpected second import of locked pool" >&2
    exit 1
fi
./fskit-remote-test write
./fskit-volume-test
stop_service
./zfs-fskit-pool snapshot fskit_lab "$@" after-write
./zfs-fskit-pool scrub fskit_lab "$@"
./zfs-fskit-pool replace fskit_lab "$@" 2 "$work/5"
set -- "$1" "$work/5" "$3" "$4"
./zfs-fskit-pool status fskit_lab "$@" >"$work/status"
cat "$work/status"
test "$(grep -c 'file .* ONLINE read=0 write=0 checksum=0' "$work/status")" -eq 4
start_service "$@"
./fskit-remote-test verify
stop_service
# Leave the old image out of the import entirely, then verify the payload
# with the new set. Recovery requires exactly three surviving members.
mv "$3" "$work/lost.img"
./zfs-fskit-pool recover fskit_lab "$1" "$2" - "$4" "$work/6"
set -- "$1" "$2" "$work/6" "$4"
./zfs-fskit-pool scrub fskit_lab "$@"
start_service "$@"
./fskit-remote-test verify
stop_service
echo "FSKit four-file RAIDZ1 tests passed."
