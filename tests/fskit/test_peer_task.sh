#!/bin/sh
# SPDX-License-Identifier: CDDL-1.0
set -eu
umask 077
cd "$(dirname "$0")/../.."
fixture=$(mktemp -d "${TMPDIR:-/tmp}/openzfs-peer-task.XXXXXXXX")
cleanup() {
    python3 -B -c 'import shutil, sys; shutil.rmtree(sys.argv[1])' "$fixture"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP

xcrun clang -Wall -Wextra -Werror -target arm64-apple-macos27.0 \
    -c tests/fskit/test_peer_task.c -o "$fixture/test-peer-task.o"
xcrun swiftc -parse-as-library -swift-version 6 -warnings-as-errors \
    -target arm64-apple-macos27.0 -module-cache-path "$fixture/swift-cache" \
    cmd/os/macos/zfsd/FSKitPeerTask.swift "$fixture/test-peer-task.o" -lbsm -o "$fixture/test-peer-task"
"$fixture/test-peer-task" adhoc

# Opt in with an identity already available in the local signing keychain.
if [ -n "${FSKIT_PEER_TASK_SIGN_IDENTITY:-}" ]; then
    cp "$fixture/test-peer-task" "$fixture/test-peer-task-signed"
    if ! /usr/bin/codesign --force --options runtime --timestamp=none \
        --identifier org.example.openzfs.peer-task-test --sign "$FSKIT_PEER_TASK_SIGN_IDENTITY" \
        "$fixture/test-peer-task-signed" >"$fixture/sign.log" 2>&1; then
        echo 'Could not sign the temporary FSKit peer-task fixture.' >&2
        exit 1
    fi
    (cd "$fixture" && "$PWD/test-peer-task-signed" signed)
fi
