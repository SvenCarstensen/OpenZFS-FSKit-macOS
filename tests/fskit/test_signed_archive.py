#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Verify signed archive publication and metadata comparison on disposable file vdevs."""

import argparse
import ctypes
import hashlib
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time

from test_mac_metadata import NativeMetadata, chmod_ace
from test_signed_mount import (
    ENV, IMAGE_SIZE, MNT_RDONLY, ROOT, TIMEOUT, Fixture, MountTable, StatFS,
    TestError, command, preflight, wait_ready,
)


ARCHIVE = "published.aar"
DATA_NAME = "Données"
FINDER_INFO = b"TEXTttxt" + bytes(24)
RESOURCE_FORK = bytes(range(251)) * 5615
TOOL_TIMEOUT = 120
O_NOFOLLOW_ANY = 0x20000000
MNT_IGNORE_OWNERSHIP = 0x00200000


def require(condition, detail):
    if not condition:
        raise TestError(detail)


def digest(path):
    checksum = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            checksum.update(chunk)
    return checksum.hexdigest()


class ScopedStatFS(StatFS):
    def has_pool_source(self, pool):
        plain = f"{self.scheme}://localhost/{pool}".encode()
        token = rb"[0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12}"
        return (self.source == plain or re.fullmatch(re.escape(plain) + rb"\?mount=" + token, self.source) is not None
                or (self.fstype == self.scheme.encode() and self.source == pool.encode()))


class ScopedMountTable(MountTable):
    def __init__(self, scheme):
        super().__init__()
        self.scheme = scheme

    def entries(self):
        scoped = [ScopedStatFS.from_buffer_copy(entry) for entry in super().entries()]
        for entry in scoped:
            entry.scheme = self.scheme
        return scoped

    def check_descriptor(self, fd, mount, pool):
        current = ScopedStatFS()
        current.scheme = self.scheme
        if self.libc.fstatfs(fd, ctypes.byref(current)) != 0:
            code = ctypes.get_errno()
            raise OSError(code, os.strerror(code))
        require(current.is_fskit_pool(pool) and current.target == mount.target
                and current.source == mount.source and current.owner == mount.owner
                and tuple(current.fsid) == tuple(mount.fsid),
                "The open mount directory does not belong to this test pool.")


def signed_app(location):
    location = location.expanduser().resolve(strict=True)
    if location.is_dir():
        app = location
    else:
        require(location.parts[-3:] == ("Contents", "MacOS", "ZFSFSKitActivator"),
                "Pass the installed signed app or its ZFSFSKitActivator executable.")
        app = location.parents[2]
    host, helper = preflight(app)
    extension = app / "Contents/Extensions/ZFSFSKit.appex/Contents/Info.plist"
    with extension.open("rb") as stream:
        metadata = plistlib.load(stream)["EXAppExtensionAttributes"]
    scheme = metadata["FSShortName"]
    require(scheme in ("zfs", "zfslab") and metadata["FSSupportedSchemes"] == [scheme],
            "Expected the signed OpenZFS zfs or zfslab URL extension.")
    return host, helper, scheme


def signed_executable(path, name):
    path = path.expanduser().resolve(strict=True)
    require(path.name == name and stat.S_ISREG(path.stat().st_mode) and os.access(path, os.X_OK),
            f"Pass the {name} executable.")
    command("/usr/bin/codesign", "--verify", "--strict", "--all-architectures",
            "-R=anchor apple generic", path)
    return path


def require_owned(process, argv):
    require(process is not None and process.args == argv and process.poll() is None
            and os.getpgid(process.pid) == process.pid,
            "The active helper must be the test's own process in its own session.")


def wait_stopped(process):
    deadline = time.monotonic() + TIMEOUT
    while time.monotonic() < deadline:
        pid, status = os.waitpid(process.pid, os.WUNTRACED | os.WNOHANG)
        if pid:
            if os.WIFSTOPPED(status):
                require(os.WSTOPSIG(status) == signal.SIGSTOP,
                        "The helper stopped for a signal other than SIGSTOP.")
                return
            process.returncode = os.waitstatus_to_exitcode(status)
            raise TestError("The helper exited before its publication checkpoint.")
        time.sleep(0.01)
    raise TestError("Timed out waiting for the test helper to stop.")


def result_detail(result):
    return result.stdout.decode(errors="replace") + result.stderr.decode(errors="replace")


def require_ok(result, label):
    require(result.returncode == 0,
            f"{label} exited with status {result.returncode}. {result_detail(result).strip()}")


class SignedArchiveFixture(Fixture):
    def __init__(self, base, host, helper, scheme, archive_cli, files_helper):
        super().__init__(base, host, helper, ScopedMountTable(scheme))
        self.url = f"{scheme}://localhost/{self.pool}"
        self.archive_cli = archive_cli
        self.files_helper = files_helper
        self.native_work = None
        self.checkpoint = [self.work / f"checkpoint-{slot}.img" for slot in range(1, 5)]
        self.archive_digest = None
        self.reader = None
        self.socket_dir = None
        self.protected_payloads = {}

    def seed_protection(self):
        """Use the freshly created file pool for the archive publication test."""

    def prepare_source(self):
        native_temp = Path(subprocess.check_output(["/usr/bin/getconf", "DARWIN_USER_TEMP_DIR"],
                                                   text=True).strip()).resolve(strict=True)
        self.native_work = Path(tempfile.mkdtemp(prefix="fskit-signed-archive-", dir=native_temp))
        fd = os.open(self.native_work, os.O_RDONLY | os.O_DIRECTORY | O_NOFOLLOW_ANY)
        try:
            info = StatFS()
            self.metadata.check(self.mounts.libc.fstatfs(fd, ctypes.byref(info)), "Inspect native scratch volume")
            require(info.fstype == b"apfs" and not info.flags & MNT_IGNORE_OWNERSHIP,
                    "The native source and restore fixture requires APFS with ownership enabled.")
        finally:
            os.close(fd)
        os.chown(self.native_work, -1, os.getgid())
        self.source = self.native_work / "original"
        self.source.mkdir(mode=0o700)
        self.data = os.urandom(383593)
        path = self.source / DATA_NAME
        path.write_bytes(self.data)
        path.chmod(0o640)
        os.link(path, self.source / "alias")
        os.symlink(DATA_NAME, self.source / "symlink")
        self.native = NativeMetadata()
        self.native.set_xattr(path, b"com.apple.FinderInfo", FINDER_INFO)
        self.native.set_xattr(path, b"com.apple.ResourceFork", RESOURCE_FORK)
        chmod_ace(path, 0, "everyone deny writeattr")
        chmod_ace(path, 1, "everyone allow read,readattr")
        self.acl = self.native.acl(path)
        require(self.acl is not None, "The native fixture must expose its extended ACL.")
        os.chflags(path, stat.UF_IMMUTABLE, follow_symlinks=False)
        self.record_protected_payload(self.source)

    def record_protected_payload(self, directory):
        path = directory / DATA_NAME
        info = path.lstat()
        alias = (directory / "alias").lstat()
        require(stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid()
                and os.path.samestat(info, alias) and info.st_nlink == 2
                and info.st_flags == stat.UF_IMMUTABLE,
                f"Expected two names for the same immutable fixture inode at {path}.")
        self.protected_payloads[path] = info

    def cli(self, *args):
        return subprocess.run([self.archive_cli, *args], env=ENV, capture_output=True,
                              timeout=TOOL_TIMEOUT)

    def verify_payload(self, mount, read_only, payload):
        require(not read_only and not mount.flags & MNT_RDONLY,
                "Archive publication requires a verified writable test mount.")
        require(re.fullmatch(r"fskit_smoke_[0-9a-f]{24}", self.pool)
                and mount.is_fskit_pool(self.pool),
                "Expected the uniquely named disposable pool.")
        root = Path(os.fsdecode(mount.target))
        fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            self.mounts.check_descriptor(fd, mount, self.pool)
            os.mkdir("direct", mode=0o700, dir_fd=fd)
            direct = os.open("direct", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
            try:
                flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
                data_fd = os.open(DATA_NAME, flags, 0o640, dir_fd=direct)
                with os.fdopen(data_fd, "wb") as stream:
                    stream.write(self.data)
            finally:
                os.close(direct)
        finally:
            os.close(fd)

        self.mounts.recheck_mount(mount, self.pool)
        self.verify_direct_copy(root / "direct")
        self.mounts.recheck_mount(mount, self.pool)
        archive = root / ARCHIVE
        result = self.cli("--gui", "archive", "create", self.source, archive)
        try:
            if result.returncode == 0:
                self.capture_checkpoint()
        finally:
            (self.work / "archive-create.log").write_text(result_detail(result))
        require_ok(result, "Archive creation on the signed mount")
        require(result.stdout.splitlines()[-1:] == [b"OpenZFS-Archive-DeviceFlush"],
                "The mounted pool did not return a confirmed publication to the graphical caller.")

        info = archive.lstat()
        require(stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid()
                and stat.S_IMODE(info.st_mode) == 0o600,
                "Expected an owner-only regular archive on the test mount.")
        self.archive_digest = digest(archive)
        print("Signed archive publication checkpoint captured.", flush=True)

    def verify_direct_copy(self, destination):
        comparison = self.cli("compare", self.source, destination)
        output = result_detail(comparison)
        (self.work / "direct-compare.log").write_text(output)
        require(comparison.returncode == 1, f"Expected direct comparison differences. {output}")
        diagnostics = [line.split("\t", 3) for line in output.splitlines()]
        require(any(len(row) == 4 and row[:3] in (
                    ["unsupported", f'"{DATA_NAME}"', "ACL"],
                    ["missing", f'"{DATA_NAME}"', "ACL"])
                    and row[3].startswith("destination") for row in diagnostics),
                f"Expected a destination ACL diagnostic for {DATA_NAME}. {output}")
        require(any(row[:3] == ["different", f'"{DATA_NAME}"', "BSD flags (hex)"]
                    for row in diagnostics),
                f"Expected a BSD flags diagnostic for {DATA_NAME}. {output}")
        for path, field in (
            (DATA_NAME, '"com.apple.FinderInfo"'),
            (DATA_NAME, "com.apple.ResourceFork"),
            ("alias", "entry (including any descendants)"),
            ("symlink", "entry (including any descendants)"),
        ):
            require(["missing", f'"{path}"', field, "destination"] in diagnostics,
                    f"Expected a destination diagnostic for {path} and {field}. {output}")
        print("Direct mounted comparison reported ACL, BSD flags, FinderInfo, resource fork "
              "and missing links.", flush=True)

    def capture_checkpoint(self):
        writer = self.service
        args = [self.helper, "serve", self.pool, *self.members]
        require_owned(writer, args)
        try:
            writer.send_signal(signal.SIGSTOP)
            wait_stopped(writer)
            for original, copy in zip(self.members, self.checkpoint):
                info = original.lstat()
                require(original.parent == self.work and copy.parent == self.work
                        and stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid()
                        and info.st_nlink == 1 and info.st_size == IMAGE_SIZE
                        and not os.path.lexists(copy),
                        "Expected a new checkpoint path and a private file vdev.")
                command("/bin/cp", "-c", original, copy)
        finally:
            if writer.poll() is None:
                require_owned(writer, args)
                writer.send_signal(signal.SIGCONT)

    def recover_checkpoint(self):
        self.require_absent()
        require(self.archive_digest is not None, "No archive was published.")
        before = [digest(image) for image in self.checkpoint]
        self.socket_dir = Path(tempfile.mkdtemp(prefix="fskit-recovery-", dir="/private/tmp"))
        endpoint = self.socket_dir / "s"
        require(len(os.fsencode(endpoint)) <= 103 and not os.path.lexists(endpoint),
                "Expected a new private read-only UNIX socket path.")
        env = {**ENV, "ZFS_FSKIT_SOCKET": str(endpoint)}
        archive = self.work / "recovered.aar"
        args = [self.helper, "serve-ro", self.pool, *self.checkpoint]
        with self.logs[1].open("xb") as log:
            self.reader = subprocess.Popen(args, env=env, stdin=subprocess.DEVNULL,
                                           stdout=log, stderr=subprocess.STDOUT,
                                           start_new_session=True)
        try:
            wait_ready(self.reader, self.logs[1], self.url)
            result = subprocess.run([self.files_helper, "get", self.pool, ARCHIVE, archive],
                                    env=env, capture_output=True, timeout=TOOL_TIMEOUT)
            require_ok(result, "Reading the recovered archive")
        finally:
            if self.reader.poll() is None:
                require_owned(self.reader, args)
                self.reader.terminate()
            require(self.reader.wait(timeout=TIMEOUT) == 0,
                    "The checkpoint reader failed to exit cleanly.")
            self.reader = None
            self.socket_dir.rmdir()
            self.socket_dir = None
        require(before == [digest(image) for image in self.checkpoint],
                "The read-only import changed a checkpoint image.")
        require(digest(archive) == self.archive_digest, "The recovered archive bytes differ.")
        self.verify_restore(archive)
        self.require_absent()

    def verify_restore(self, archive):
        target = self.native_work / "restored"
        result = self.cli("--gui", "archive", "restore", archive, target)
        (self.work / "archive-restore.log").write_text(result_detail(result))
        require_ok(result, "Restoring from the read-only checkpoint")
        require(result.stdout.splitlines()[-1:] in ([b"OpenZFS-Archive-DeviceFlush"], [b"OpenZFS-Archive-FileSync"]),
                "The restore did not return a confirmation to the graphical caller.")
        restored = target / self.source.name
        payload = restored / DATA_NAME
        self.record_protected_payload(restored)
        require(payload.read_bytes() == self.data, "Restored data fork differs.")
        require((restored / "symlink").is_symlink()
                and os.readlink(restored / "symlink") == DATA_NAME, "Restored symbolic link differs.")
        for name in (DATA_NAME, "alias"):
            require(self.native.acl(restored / name) == self.acl,
                    f"Restored ordered ACL differs at {name}.")
        require(self.native.xattr(payload, b"com.apple.FinderInfo") == FINDER_INFO,
                "Restored FinderInfo differs.")
        require(self.native.xattr(payload, b"com.apple.ResourceFork") == RESOURCE_FORK,
                "Restored resource fork differs.")
        comparison = self.cli("compare", self.source, restored)
        (self.work / "restore-compare.log").write_text(result_detail(comparison))
        require_ok(comparison, "Comparing source and restored trees")
        print(f"Recovered SHA-256={self.archive_digest} and verified the restored tree.", flush=True)

    def remove_successful_fixture(self):
        require(self.safe_to_remove and self.service is None and self.reader is None,
                "Only remove the fixture after both test services have exited.")
        self.require_absent()
        for path, recorded in self.protected_payloads.items():
            fd = os.open(path, os.O_RDONLY | O_NOFOLLOW_ANY | os.O_NONBLOCK | os.O_CLOEXEC)
            try:
                current = os.fstat(fd)
                require(stat.S_ISREG(current.st_mode) and current.st_uid == os.geteuid()
                        and os.path.samestat(current, recorded) and current.st_nlink == 2
                        and current.st_flags == stat.UF_IMMUTABLE,
                        f"Unexpected protected fixture inode at {path}.")
                self.metadata.set_flags(fd, current.st_flags & ~stat.UF_IMMUTABLE)
            finally:
                os.close(fd)
        shutil.rmtree(self.work)
        shutil.rmtree(self.native_work)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("host", type=Path, help="enabled signed app or its ZFSFSKitActivator executable")
    parser.add_argument("archive_cli", type=Path, help="signed zfs-fskit executable")
    parser.add_argument("files_helper", type=Path, help="signed standalone zfs-fskit-files executable")
    parser.add_argument("--work-dir", type=Path, default=ROOT / ".local-build",
                        help="owned APFS directory for the four file vdevs and checkpoint")
    args = parser.parse_args()
    fixture = None
    try:
        require(sys.platform == "darwin" and ctypes.sizeof(ctypes.c_void_p) == 8,
                "This test requires 64-bit macOS.")
        require(os.geteuid() and os.getuid() == os.geteuid(), "Run as an ordinary user.")
        os.umask(0o077)
        host, helper, scheme = signed_app(args.host)
        archive_cli = signed_executable(args.archive_cli, "zfs-fskit")
        files_helper = signed_executable(args.files_helper, "zfs-fskit-files")
        base = args.work_dir.expanduser().resolve()
        fixture = SignedArchiveFixture(base, host, helper, scheme, archive_cli, files_helper)
        fixture.prepare_source()
        fixture.create()
        fixture.session(read_only=False, payload=None)
        fixture.recover_checkpoint()
        fixture.remove_successful_fixture()
    except (OSError, ValueError, KeyError, TypeError, subprocess.TimeoutExpired, TestError,
            KeyboardInterrupt) as error:
        print(f"Signed archive regression failed. {str(error) or 'Interrupted.'}", file=sys.stderr)
        if fixture is not None:
            if fixture.work.exists():
                print(f"Fixture kept at {fixture.work} for {fixture.url}.", file=sys.stderr)
            if fixture.native_work is not None and fixture.native_work.exists():
                print(f"Native APFS fixture kept at {fixture.native_work}.", file=sys.stderr)
            if fixture.service is not None and fixture.service.poll() is None:
                print(f"Writer PID {fixture.service.pid} remains running. Unmount its test volume "
                      "before stopping it or removing the fixture.", file=sys.stderr)
            if fixture.reader is not None and fixture.reader.poll() is None:
                print(f"Read-only test helper PID {fixture.reader.pid} remains running.", file=sys.stderr)
            if fixture.socket_dir is not None:
                print(f"Private recovery socket directory {fixture.socket_dir} retained.", file=sys.stderr)
        return 1
    print("Signed archive publication, independent read-only recovery and comparison passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
