#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Verify POSIX fsync on a signed zfslab mount across a pool service crash."""

import argparse
import ctypes
import errno
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import stat
import subprocess
import sys
import time

from test_signed_archive import ScopedMountTable, digest, require, require_owned, signed_app
from test_signed_mount import (ENV, MNT_RDONLY, MNT_NOFOLLOW, MNT_NOBLOCK, ROOT,
                               TIMEOUT, Fixture, TestError, command, wait_ready)


MNT_FORCE = 0x00080000
CREATE = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
DIRECTORY = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
FILE_NAME = "saved.bin"
TEMP_NAME = ".replacement.bin"


def application_group(path):
    entitlements = command("/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", path)
    groups = plistlib.loads(entitlements)["com.apple.security.application-groups"]
    require(len(groups) == 1 and re.fullmatch(r"(?:group|[A-Z0-9]{10})\.[A-Za-z0-9.-]+\.lab",
                                             groups[0]),
            "The extension and helper must use a dedicated Lab App Group.")
    return groups[0]


class SyncFixture(Fixture):
    def __init__(self, base, host, helper, group, case):
        super().__init__(base, host, helper, ScopedMountTable("zfslab"))
        self.url = f"zfslab://localhost/{self.pool}"
        self.case = case
        self.payload = os.urandom(8 * 1024 * 1024 + 383)
        self.endpoint = Path.home() / "Library" / "Group Containers" / group / "zfs" / "s"
        self.bound_socket = None
        self.crashed = False

    def seed_protection(self):
        pass

    def request_mount(self, read_only):
        return command(self.host, "mount", self.url, *(["ro"] if read_only else [])).removesuffix(b"\n")

    def start_mount(self, read_only=False, log_name=None):
        self.require_absent()
        stale = self.bound_socket if self.crashed and read_only else None
        if stale is None:
            require(not os.path.lexists(self.endpoint), "The Lab pool service socket must be idle.")
        else:
            current = self.endpoint.lstat()
            require(os.path.samestat(current, stale) and stat.S_ISSOCK(current.st_mode),
                    "Read-only recovery must start with the crashed writer's socket still present.")
        operation = "serve-ro" if read_only else "serve"
        log = self.logs[read_only] if log_name is None else self.work / log_name
        self.safe_to_remove = False
        args = [self.helper, operation, self.pool, *self.members]
        with log.open("xb") as output:
            self.service = subprocess.Popen(args, env=ENV, stdin=subprocess.DEVNULL,
                                            stdout=output, stderr=subprocess.STDOUT,
                                            start_new_session=True)
        wait_ready(self.service, log, self.url)
        self.bound_socket = self.endpoint.lstat()
        require(stat.S_ISSOCK(self.bound_socket.st_mode) and self.bound_socket.st_uid == os.geteuid(),
                "Expected an owned Lab pool service socket.")
        if stale is not None:
            require(not os.path.samestat(self.bound_socket, stale),
                    "The read-only service did not replace the crashed writer's socket.")
        self.require_absent()
        target = self.request_mount(read_only)
        require(re.fullmatch(rb"/Volumes/fskit_smoke_[0-9a-f]{24}", target)
                and target == os.fsencode(f"/Volumes/{self.pool}"),
                "The host did not report this fixture's private mount path.")
        mount = self.mounts.identify(target, self.pool)
        require(bool(mount.flags & MNT_RDONLY) == read_only, "Unexpected mount access mode.")
        return mount, args

    def finish_mount(self, mount, args):
        if self.crashed and args[1] == "serve":
            # There is no live backend. Identify the exact mount without
            # opening a vnode before requesting force-unmount of this fixture.
            records = self.mounts.entries()
            if any(row.has_pool_source(self.pool) or row.target == mount.target for row in records):
                current = self.mounts.identify(mount.target, self.pool)
                require(tuple(current.fsid) == tuple(mount.fsid) and current.source == mount.source
                        and current.owner == mount.owner,
                        "The dead test mount changed identity before unmount.")
                if self.mounts.libc.unmount(mount.target, MNT_FORCE | MNT_NOFOLLOW | MNT_NOBLOCK):
                    error = ctypes.get_errno()
                    if error not in (errno.EPERM, errno.EACCES):
                        raise OSError(error, os.strerror(error), os.fsdecode(mount.target))
                    current = self.mounts.identify(mount.target, self.pool)
                    require(tuple(current.fsid) == tuple(mount.fsid) and current.source == mount.source
                            and current.owner == mount.owner,
                            "The dead test mount changed identity before diskutil unmount.")
                    command("/usr/sbin/diskutil", "unmount", "force", os.fsdecode(mount.target))
            current = self.endpoint.lstat()
            require(os.path.samestat(current, self.bound_socket) and stat.S_ISSOCK(current.st_mode),
                    "The Lab socket changed identity after the test writer crashed.")
        else:
            self.mounts.unmount(mount, self.pool)
            require_owned(self.service, args)
            self.service.terminate()
            require(self.service.wait(timeout=TIMEOUT) == 0, "The test service did not exit cleanly.")
            require(not os.path.lexists(self.endpoint), "The clean shutdown left a Lab socket.")
        self.require_absent()
        self.service = None
        self.safe_to_remove = True

    def stop_after_sync(self, fd, args):
        require_owned(self.service, args)
        os.fsync(fd)
        os.kill(self.service.pid, signal.SIGKILL)
        self.crashed = True
        require(self.service.wait(timeout=TIMEOUT) == -signal.SIGKILL,
                "The test writer must exit by the signal immediately after fsync.")

    def copy_and_check(self, mount):
        source = self.work / "copy-source.bin"
        destination = Path(os.fsdecode(mount.target)) / "copy-result.bin"
        source.write_bytes(os.urandom(40 * 1024 * 1024 + 31))
        self.mounts.recheck_mount(mount, self.pool)
        started = time.monotonic()
        command("/bin/cp", source, destination)
        elapsed = time.monotonic() - started
        require(digest(source) == digest(destination), "The ordinary copy's bytes differ.")
        print(f"Ordinary cp verified in {elapsed:.3f}s.", flush=True)

    def write_and_crash(self, mount, args):
        if self.case == "file":
            self.copy_and_check(mount)
        directory = os.open(mount.target, DIRECTORY)
        try:
            self.mounts.check_descriptor(directory, mount, self.pool)
            name = FILE_NAME if self.case == "file" else TEMP_NAME
            with os.fdopen(os.open(name, CREATE, 0o640, dir_fd=directory), "wb") as stream:
                os.fchmod(stream.fileno(), 0o640)
                stream.write(self.payload)
                stream.flush()
                if self.case == "file":
                    self.stop_after_sync(stream.fileno(), args)
                else:
                    os.fsync(stream.fileno())
                    os.replace(TEMP_NAME, FILE_NAME, src_dir_fd=directory, dst_dir_fd=directory)
                    self.stop_after_sync(directory, args)
        finally:
            os.close(directory)

    def verify_recovery(self, mount):
        directory = os.open(mount.target, DIRECTORY)
        try:
            self.mounts.check_descriptor(directory, mount, self.pool)
            fd = os.open(FILE_NAME, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=directory)
            with os.fdopen(fd, "rb") as stream:
                require(os.fstat(stream.fileno()).st_mode & 0o777 == 0o640,
                        "The recovered file mode differs.")
                actual = stream.read()
                require(actual == self.payload, f"The recovered file contents differ. "
                        f"Expected {len(self.payload)} bytes, found {len(actual)} bytes.")
            require(TEMP_NAME not in os.listdir(directory), "The temporary rename source survived.")
        finally:
            os.close(directory)

    def run(self):
        self.create()
        if self.case == "rename":
            mount, args = self.start_mount(log_name="seed-rename.log")
            try:
                directory = os.open(mount.target, DIRECTORY)
                try:
                    self.mounts.check_descriptor(directory, mount, self.pool)
                    fd = os.open(FILE_NAME, CREATE, 0o600, dir_fd=directory)
                    with os.fdopen(fd, "wb") as stream:
                        stream.write(b"old version\n")
                finally:
                    os.close(directory)
            finally:
                self.finish_mount(mount, args)
        mount, args = self.start_mount()
        try:
            self.write_and_crash(mount, args)
        finally:
            self.finish_mount(mount, args)
        initial = [digest(path) for path in self.members]
        mount, args = self.start_mount(read_only=True)
        try:
            self.verify_recovery(mount)
        finally:
            self.finish_mount(mount, args)
        require(initial == [digest(path) for path in self.members], "Read-only recovery changed the vdevs.")
        shutil.rmtree(self.work)
        print(f"POSIX {self.case} fsync survived a writer service crash.", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path, help="enabled and separately signed Lab app")
    parser.add_argument("--case", choices=("file", "rename", "all"), default="all")
    parser.add_argument("--work-dir", type=Path, default=ROOT / ".local-build")
    args = parser.parse_args()
    fixture = None
    try:
        require(sys.platform == "darwin" and ctypes.sizeof(ctypes.c_void_p) == 8,
                "This test requires 64-bit macOS.")
        require(os.geteuid() and os.geteuid() == os.getuid(), "Run as an ordinary user.")
        os.umask(0o077)
        host, helper, scheme = signed_app(args.app)
        extension = host.parents[1] / "Extensions" / "ZFSFSKit.appex"
        group = application_group(extension)
        require(scheme == "zfslab" and group == application_group(helper),
                "Use the dedicated signed zfslab extension and helper.")
        for case in ("file", "rename") if args.case == "all" else (args.case,):
            fixture = SyncFixture(args.work_dir.expanduser().resolve(), host, helper, group, case)
            fixture.run()
    except (OSError, ValueError, KeyError, TypeError, subprocess.TimeoutExpired, TestError,
            KeyboardInterrupt) as error:
        print(f"Signed POSIX durability test failed. {str(error) or 'Interrupted.'}", file=sys.stderr)
        if fixture is not None and fixture.work.exists():
            print(f"Fixture kept at {fixture.work} for {fixture.url}.", file=sys.stderr)
            if fixture.service is not None and fixture.service.poll() is None:
                print(f"Test helper PID {fixture.service.pid} remains running.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
