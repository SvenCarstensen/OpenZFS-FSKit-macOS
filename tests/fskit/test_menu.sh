#!/bin/sh
# SPDX-License-Identifier: CDDL-1.0
set -eu
umask 077
cd "$(dirname "$0")/../.."
mkdir -p .local-build
fixture=$(mktemp -d .local-build/menu-tests.XXXXXXXX)
cleanup() {
    rm -f "$fixture/test-menu" "$fixture/test-boot-broker" "$fixture/test-disk-transport"
    rmdir "$fixture"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP

xcrun clang -Wall -Wextra -Werror -fblocks -std=gnu99 \
    -framework Security -framework CoreFoundation -framework DiskArbitration -framework IOKit \
    tests/fskit/test_boot_broker.c cmd/os/macos/zfsd/fskit_disks.c -o "$fixture/test-boot-broker"
(cd "$fixture" && ./test-boot-broker)

xcrun clang -Wall -Wextra -Werror -fblocks -std=gnu99 \
    -framework CoreFoundation -framework DiskArbitration -framework IOKit \
    tests/fskit/test_disk_transport.c -o "$fixture/test-disk-transport"
"$fixture/test-disk-transport"

installer=cmd/os/macos/ZFSFSKit/installer
xcrun swiftc -parse-as-library -swift-version 6 -warnings-as-errors \
    -target arm64-apple-macos27.0 "$installer/EngineStrings.swift" "$installer/Foreground.swift" \
    "$installer/menu/PoolState.swift" "$installer/menu/Sessions.swift" \
    "$installer/menu/Actions.swift" "$installer/menu/CreatePool.swift" \
    "$installer/menu/Boot.swift" "$installer/menu/BootInstall.swift" \
    tests/fskit/test_menu.swift -o "$fixture/test-menu"
"$fixture/test-menu"
python3 -B - "$fixture/test-menu" <<'PY'
import errno
import os
import pty
import select
import signal
import sys
import time

executable = os.path.abspath(sys.argv[1])
pid, terminal = pty.fork()
if pid == 0:
    os.execv(executable, (executable, "--test-foreground"))

deadline = time.monotonic() + 15
transcript = bytearray()
sent_input = False
closed = False
reaped = False
try:
    while True:
        finished, status = os.waitpid(pid, os.WNOHANG)
        if finished:
            reaped = True
            if status != 0 or not sent_input:
                raise RuntimeError(f"Foreground test failed ({status}): {transcript.decode(errors='replace')}")
            break
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError(f"Foreground test timed out: {transcript.decode(errors='replace')}")
        ready, _, _ = select.select([] if closed else [terminal], [], [], min(0.1, remaining))
        if ready:
            try:
                output = os.read(terminal, 4096)
            except OSError as error:
                if error.errno != errno.EIO:
                    raise
                output = b""
            closed = not output
            transcript.extend(output)
            if not sent_input and b"foreground child ready" in transcript:
                os.write(terminal, b"synthetic foreground input\n")
                sent_input = True
finally:
    os.close(terminal)
    if not reaped:
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        os.waitpid(pid, 0)
print("FSKit menu foreground terminal test passed.")
PY
