#!/bin/sh
# SPDX-License-Identifier: CDDL-1.0
set -eu
umask 077
cd "$(dirname "$0")/../.."
# Keep the /tmp spelling used by Foundation when resolving synthetic home paths.
fixture=$(mktemp -d /tmp/openzfs-menu-tests.XXXXXXXX)
cleanup() {
    python3 -B -c 'import shutil, sys; shutil.rmtree(sys.argv[1])' "$fixture"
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
    -module-cache-path "$fixture/swift-cache" \
    -target arm64-apple-macos27.0 "$installer/EngineStrings.swift" "$installer/Foreground.swift" "$installer/Compression.swift" "$installer/PoolServiceBuild.swift" "$installer/ExtensionRuntime.swift" \
    "$installer/menu/PoolState.swift" "$installer/menu/Sessions.swift" \
	    "$installer/menu/Actions.swift" "$installer/menu/CreatePool.swift" \
    "$installer/menu/ArchiveAction.swift" \
    "$installer/menu/Boot.swift" "$installer/menu/BootInstall.swift" \
    tests/fskit/test_menu.swift -o "$fixture/test-menu"
"$fixture/test-menu"

# Foundation spells a home under /private/tmp as /tmp. Use a private path
# without that symlink so the production O_NOFOLLOW_ANY lock accepts it.
python3 -B - "$fixture/test-menu" <<'PY'
import os
from pathlib import Path
import select
import signal
import stat
import subprocess
import sys
import tempfile

executable = Path(sys.argv[1]).absolute()
build = Path.cwd() / ".local-build"
build.mkdir(mode=0o700, exist_ok=True)
metadata = build.lstat()
if not stat.S_ISDIR(metadata.st_mode) or metadata.st_uid != os.getuid() or metadata.st_mode & 0o022:
    raise SystemExit("The import reservation test needs a build directory owned by the current user")
with tempfile.TemporaryDirectory(prefix="openzfs-menu-reservation.", dir=build) as fixture:
    home = Path(fixture)
    library = home / "Library"
    library.mkdir(mode=0o700)
    (library / "Application Support").mkdir(mode=0o700)
    options = dict(cwd=home, env={"HOME": str(home), "CFFIXED_USER_HOME": str(home)})

    def command(mode):
        return [executable, "--test-import-reservation", mode]

    with subprocess.Popen(command("preflight"), stdin=subprocess.PIPE, stdout=subprocess.PIPE, **options) as early:
        try:
            if not select.select([early.stdout], [], [], 15)[0] or \
                    os.read(early.stdout.fileno(), 4096) != b"read-only preflight running\n":
                raise SystemExit("The early worker did not report its read-only preflight")
            subprocess.run(command("contend"), check=True, timeout=15, **options)
            early.communicate(b"\n", timeout=15)
            if early.returncode != 0:
                raise SystemExit("The early worker did not leave startup available after its preflight")
        finally:
            if early.poll() is None:
                early.kill()
    with subprocess.Popen(command("hold"), stdin=subprocess.PIPE, stdout=subprocess.PIPE, **options) as winner:
        try:
            if not select.select([winner.stdout], [], [], 15)[0] or \
                    os.read(winner.stdout.fileno(), 4096) != b"import reserved\n":
                raise SystemExit("The first worker did not report its import reservation")
            subprocess.run(command("contend"), check=True, timeout=15, **options)
            winner.kill()
            if winner.wait(timeout=15) != -signal.SIGKILL:
                raise SystemExit("The first worker did not terminate abruptly")
            subprocess.run(command("retry"), check=True, timeout=15, **options)
        finally:
            if winner.poll() is None:
                winner.kill()
    subprocess.run([executable, "--test-gui-activity"], check=True, timeout=15, **options)
    subprocess.run(command("export-mark"), check=True, timeout=15, **options)
    subprocess.run(command("export-verify"), check=True, timeout=15, **options)
    subprocess.run(command("late-intents"), check=True, timeout=15, **options)
    subprocess.run(command("late-publish"), check=True, timeout=15, **options)
print("FSKit menu early-to-login preflight handoff test passed.")
print("FSKit menu concurrent import reservation test passed.")
print("FSKit menu registered GUI activity test passed.")
PY

# Exercise the compiled startup entry points in a private synthetic home.
# Reject at the first signature call, before opening a pool or starting a job.
menu_bundle="$fixture/home/Applications/ZFSFSKit.app/Contents/Helpers/OpenZFSMenu.app"
menu_worker="$menu_bundle/Contents/MacOS/OpenZFSMenu"
mkdir -p "$menu_bundle/Contents/MacOS"
xcrun swiftc -parse-as-library -swift-version 6 -warnings-as-errors \
    -module-cache-path "$fixture/swift-cache" \
    -target arm64-apple-macos27.0 "$installer/EngineStrings.swift" "$installer/Foreground.swift" "$installer/Compression.swift" "$installer/PoolServiceBuild.swift" "$installer/ExtensionRuntime.swift" \
    "$installer"/menu/*.swift -o "$menu_worker"
if /usr/bin/strings "$menu_worker" | /usr/bin/grep -Eq 'com\.apple\.Terminal|/Terminal\.app(/|$)|^\.command$'; then
    echo "The menu must launch GUI work without Terminal or command scripts." >&2
    exit 1
fi
xcrun clang -Wall -Wextra -Werror -target arm64-apple-macos27.0 -dynamiclib -framework Security \
    -x c - -o "$fixture/menu-signature-probe.dylib" <<'C'
#include <Security/Security.h>
#include <pthread.h>
#include <stdio.h>

static OSStatus reject_signature(void)
{
    fputs(pthread_main_np() ? "signature on main thread\n" :
        "signature on worker thread\n", stderr);
    return errSecCSUnsigned;
}

static OSStatus reject_dynamic_code(SecCSFlags flags, SecCodeRef *code)
{
    (void)flags;
    (void)code;
    return reject_signature();
}

static OSStatus reject_static_code(CFURLRef path, SecCSFlags flags, SecStaticCodeRef *code)
{
    (void)path;
    (void)flags;
    (void)code;
    return reject_signature();
}

__attribute__((used, section("__DATA,__interpose")))
static const struct {
    const void *replacement;
    const void *original;
} probes[] = {
    { (const void *)reject_dynamic_code, (const void *)SecCodeCopySelf },
    { (const void *)reject_static_code, (const void *)SecStaticCodeCreateWithPath },
};
C
python3 -B - "$fixture" "$menu_worker" <<'PY'
import json
from pathlib import Path
import os
import plistlib
import subprocess
import sys

if os.getuid() == 0 or os.geteuid() != os.getuid():
    print("FSKit menu startup worker signature test requires an unprivileged user. Skipping.")
    sys.exit(0)

fixture, executable = map(Path, sys.argv[1:])
home = fixture / "home"
(executable.parents[1] / "Info.plist").write_bytes(plistlib.dumps({
    "CFBundleExecutable": executable.name,
    "CFBundleIdentifier": "org.example.fskit-test.menu",
    "CFBundlePackageType": "APPL",
}))
options = dict(env={"HOME": str(home), "CFFIXED_USER_HOME": str(home),
                    "DYLD_INSERT_LIBRARIES": str(fixture / "menu-signature-probe.dylib")},
               cwd=fixture, capture_output=True, timeout=15)
expected = "signature on worker thread\n✗ OpenZFS Menu – signature\n".encode()
for mode in ("early", "background", "login"):
    result = subprocess.run([executable, "--boot-mount", mode, "menu-test"], **options)
    if result.returncode != 1 or result.stdout or result.stderr != expected:
        raise SystemExit(f"{mode} startup must reject the signature off the main thread (exit {result.returncode}): "
                         f"{result.stderr.decode(errors='replace').strip()}")
    if (home / "Library").exists():
        raise SystemExit(f"{mode} startup accessed the pool registry before validating its signature")
print("FSKit menu early, background and login worker signature tests passed.")

for action in ("--access-ready", "--enable-access", "--action mount", "--action unmount"):
    arguments = action.split()
    if arguments[0] == "--action":
        arguments.append("menu-test")
    result = subprocess.run([executable] + arguments, **options)
    if result.returncode != 1 or result.stdout or result.stderr != expected:
        raise SystemExit(f"{action} must validate the signed menu before using system or pool state: "
                         f"{result.stderr.decode(errors='replace').strip()}")
    if (home / "Library").exists():
        raise SystemExit(f"{action} accessed the pool registry before validating its signature")
print("FSKit menu access and noninteractive mount signature tests passed.")

record = {"pool": "menu-test", "guid": "1", "layout": "MIRROR",
          "members": ["A0000000-0000-4000-8000-000000000001", "A0000000-0000-4000-8000-000000000002"],
          "sizes": [67108864, 67108864]}
result = subprocess.run([executable, "--mount-session", "menu-test", "1"],
                        input=json.dumps(record).encode(), **options)
if (result.returncode != 1 or result.stderr != expected
        or json.loads(result.stdout) != {"failed": {"_0": "OpenZFS Menu – signature"}}):
    raise SystemExit(f"GUI mount worker must report its rejected signature before starting "
                     f"(exit {result.returncode}): {result.stderr.decode(errors='replace').strip()}")
if (home / "Library").exists():
    raise SystemExit("GUI mount worker accessed the pool registry before validating its signature")
print("FSKit GUI mount worker signature test passed.")
PY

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
