#!/bin/sh
# SPDX-License-Identifier: CDDL-1.0
# Local tests only. No signing account, physical devices or admin rights.
set -eu
cd "$(dirname "$0")/../.."
work=cmd/os/macos/ZFSFSKit/installer
tests/fskit/test_installer_engine.sh
tests/fskit/test_installer_cli.sh
tests/fskit/test_menu.sh
xcrun swiftc -parse-as-library -swift-version 6 -warnings-as-errors \
    -target arm64-apple-macos27.0 -typecheck "$work"/menu/*.swift "$work/EngineStrings.swift" "$work/Foreground.swift" "$work/Compression.swift"
xcrun swiftc -parse-as-library -swift-version 6 -warnings-as-errors \
    -target arm64-apple-macos27.0 -typecheck "$work"/*.swift
python3 -B scripts/fskit-installer.py --help >/dev/null
python3 -B - <<'PY'
from pathlib import Path
import runpy
import tempfile

builder = runpy.run_path("scripts/fskit-installer.py")
for channel in ("development", "developer-id"):
    with tempfile.TemporaryDirectory() as tmp:
        destination = Path(tmp)
        builder["copy_guides"](destination, channel)
        guides = list(destination.glob("*.txt"))
        assert len(guides) == 4
        for guide in guides:
            text = guide.read_text(encoding="utf-8")
            assert ("(Development)" in text) == (channel == "development")
            assert "register-config" in text and "mount-instructions" in text
            assert "Contents/Resources/Licenses" in text
PY
# Require explicit distribution choices before doing any work.
if python3 -B scripts/fskit-installer.py --channel development --output-dir .local-build \
    --notary-profile invalid >/dev/null 2>&1; then
    echo "Development builds must reject notarization" >&2
    exit 1
fi
if python3 -B scripts/fskit-installer.py --channel developer-id --output-dir .local-build \
    --xcode-archive >/dev/null 2>&1; then
    echo "Xcode automatic export should start from a development archive" >&2
    exit 1
fi
echo 'Installer tests passed.'
