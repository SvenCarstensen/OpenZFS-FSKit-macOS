#!/bin/sh
# SPDX-License-Identifier: CDDL-1.0

set -eu
cd "$(dirname "$0")/../.."
work=.local-build/engine-dev
mkdir -p "$work"
run="$(mktemp -d "$work/run.XXXXXXXX")"
trap 'rm -rf "$run"' EXIT HUP INT TERM
xcrun swiftc -parse-as-library -target arm64-apple-macos27.0 -DTESTING \
    -o "$run/installer-engine-test" \
    cmd/os/macos/ZFSFSKit/installer/EngineStrings.swift \
    cmd/os/macos/ZFSFSKit/installer/InstallEngine.swift \
    cmd/os/macos/ZFSFSKit/installer/ExtensionRuntime.swift \
    tests/fskit/test_installer_engine.swift
xcrun clang -Wall -Wextra -Werror tests/fskit/test_installer_process.c -o "$run/fixture-old"
xcrun clang -Wall -Wextra -Werror -DFIXTURE_BUILD=2 tests/fskit/test_installer_process.c -o "$run/fixture-new"
"$run/installer-engine-test" "$run"
