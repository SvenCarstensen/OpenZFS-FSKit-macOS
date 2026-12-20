#!/bin/sh
# SPDX-License-Identifier: CDDL-1.0
# Run as an ordinary user against an already built FSKit file-pool service.
set -eu
umask 077
export LC_ALL=C

if [ "$#" -gt 1 ]; then
    echo "Usage: $0 [source-and-build-root]" >&2
    exit 2
fi
if [ "$(id -u)" -eq 0 ] || [ "$(id -u)" -ne "$(id -ru)" ]; then
    echo "Run the copy benchmark as an ordinary user." >&2
    exit 2
fi

suite=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
repo=$(CDPATH= cd -- "$suite/../.." && pwd -P)
root=$(CDPATH= cd -- "${1:-$repo}" && pwd -P)
src="$root/cmd/os/macos/ZFSFSKit"
service="$root/zfs-fskit-pool"
if [ ! -x "$service" ] || [ ! -f "$src/fskit_client.c" ] ||
    [ ! -f "$src/fskit_rpc.m" ]; then
    echo "Expected FSKit client sources and a built zfs-fskit-pool in $root" >&2
    exit 2
fi

local_build="$repo/.local-build"
if [ -L "$local_build" ]; then
    echo "Expected a local .local-build directory at $local_build" >&2
    exit 2
fi
mkdir -p "$local_build"
work=$(mktemp -d "$local_build/cp.XXXXXX")
pid=
pool="fskit_copy_${work##*.}"

service_running() {
    kill -0 "$pid" 2>/dev/null || return 1
    jobs -p >"$work/jobs"
    grep -Fxq "$pid" "$work/jobs"
}

stop_service() {
    if [ -z "$pid" ]; then
        return 0
    fi
    if service_running; then
        # The service is the shell's only background job.
        kill -TERM %+ 2>/dev/null || :
    fi
    attempts=0
    while service_running; do
        attempts=$((attempts + 1))
        if [ "$attempts" -ge 300 ]; then
            echo "Timed out waiting for benchmark service PID $pid to export" >&2
            return 1
        fi
        sleep 0.1
    done
    status=0
    wait "$pid" || status=$?
    pid=
    return "$status"
}

cleanup() {
    result=$?
    trap - EXIT
    trap '' HUP INT TERM
    if ! stop_service; then
        result=1
    fi
    if [ "$result" -ne 0 ]; then
        for log in "$work/create.log" "$work/service.log"; do
            if [ -f "$log" ]; then
                cat "$log" >&2
            fi
        done
    fi
    if [ -n "$pid" ]; then
        echo "Retained benchmark files in $work while service PID $pid is live" >&2
    else
        rm -f -- "$work/1" "$work/2" "$work/3" "$work/4" "$work/s" \
            "$work/jobs" "$work/client" "$work/create.log" "$work/service.log" ||
            result=1
        rmdir -- "$work" || result=1
    fi
    exit "$result"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

export ZFS_FSKIT_SOCKET="$work/s"
if [ "${#ZFS_FSKIT_SOCKET}" -ge 104 ]; then
    echo "Benchmark socket path exceeds macOS sun_path capacity: $ZFS_FSKIT_SOCKET" >&2
    exit 2
fi

start_service() {
    (cd -- "$work" && exec "$service" "$1" "$pool" \
        "$work/1" "$work/2" "$work/3" "$work/4") >"$work/service.log" 2>&1 &
    pid=$!
    attempts=0
    until [ -S "$ZFS_FSKIT_SOCKET" ] &&
        grep -Fxq "Serving zfs://localhost/$pool" "$work/service.log"; do
        if ! service_running; then
            echo "Benchmark service exited before listening" >&2
            return 1
        fi
        attempts=$((attempts + 1))
        if [ "$attempts" -ge 300 ]; then
            echo "Timed out waiting for the benchmark service" >&2
            return 1
        fi
        sleep 0.1
    done
}

xcrun clang -O2 -Wall -Wextra -std=gnu11 -fobjc-arc -I"$src" \
    "$suite/test_copy_perf.c" "$src/fskit_client.c" "$src/fskit_rpc.m" \
    -framework Foundation -o "$work/client"

printf 'FSKit copy benchmark using %s\n' "$root"
# The create command exclusively opens four new files in the private directory.
(cd -- "$work" && exec "$service" create "$pool" \
    "$work/1" "$work/2" "$work/3" "$work/4") >"$work/create.log" 2>&1
start_service serve
"$work/client" write "$pool"
stop_service
start_service serve-ro
"$work/client" verify "$pool"
stop_service
echo "FSKit copy benchmark and reimport verified."
