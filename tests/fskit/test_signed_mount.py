#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Mount a disposable file pool using an already enabled, developer-signed macOS app."""

import argparse
import ctypes
import errno
import os
from pathlib import Path
import plistlib
import re
import secrets
import stat
import subprocess
import sys
import tempfile
import time
import unicodedata
from urllib.parse import unquote_to_bytes, urlsplit


ROOT = Path(__file__).resolve().parents[2]
ENV = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"}
TIMEOUT = 45
IMAGE_SIZE = 128 * 1024 * 1024
PAYLOAD_MODE = 0o755
# Use microsecond precision for POSIX callers using futimes on macOS.
PAYLOAD_MTIME_NS = 1_600_000_000_123_456_000
MNT_RDONLY = 0x00000001
MNT_ROOTFS = 0x00004000
MNT_NOBLOCK = 0x00020000
MNT_NOFOLLOW = 0x08000000
MNT_EXT_FSKIT = 0x00000002
MNT_NOWAIT = 2


class TestError(Exception):
    pass


class StatFS(ctypes.Structure):
    # The 64-bit Darwin struct statfs from sys/mount.h.
    _fields_ = [
        ("bsize", ctypes.c_uint32), ("iosize", ctypes.c_int32),
        ("blocks", ctypes.c_uint64), ("bfree", ctypes.c_uint64),
        ("bavail", ctypes.c_uint64), ("files", ctypes.c_uint64),
        ("ffree", ctypes.c_uint64), ("fsid", ctypes.c_int32 * 2),
        ("owner", ctypes.c_uint32), ("type", ctypes.c_uint32),
        ("flags", ctypes.c_uint32), ("subtype", ctypes.c_uint32),
        ("fstype", ctypes.c_char * 16), ("target", ctypes.c_char * 1024),
        ("source", ctypes.c_char * 1024), ("flags_ext", ctypes.c_uint32),
        ("reserved", ctypes.c_uint32 * 7),
    ]

    def has_pool_source(self, pool):
        return (self.source == f"zfs://localhost/{pool}".encode()
                or (self.fstype == b"zfs" and self.source == pool.encode()))

    def is_fskit_pool(self, pool):
        return (self.has_pool_source(pool) and self.flags_ext & MNT_EXT_FSKIT
                and not self.flags & MNT_ROOTFS)


class MountTable:
    def __init__(self):
        self.libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
        self.libc.getmntinfo_r_np.argtypes = [
            ctypes.POINTER(ctypes.POINTER(StatFS)), ctypes.c_int]
        self.libc.getmntinfo_r_np.restype = ctypes.c_int
        self.libc.fstatfs.argtypes = [ctypes.c_int, ctypes.POINTER(StatFS)]
        self.libc.fstatfs.restype = ctypes.c_int
        self.libc.unmount.argtypes = [ctypes.c_char_p, ctypes.c_int]
        self.libc.unmount.restype = ctypes.c_int
        self.libc.free.argtypes = [ctypes.c_void_p]
        self.libc.free.restype = None

    def entries(self):
        records = ctypes.POINTER(StatFS)()
        try:
            count = self.libc.getmntinfo_r_np(ctypes.byref(records), MNT_NOWAIT)
            if count <= 0 or not records:
                raise TestError("Could not read the macOS mount table.")
            return [StatFS.from_buffer_copy(records[index]) for index in range(count)]
        finally:
            self.libc.free(records)

    def identify(self, target, pool):
        entries = self.entries()
        at_target = [entry for entry in entries if entry.target == target]
        related = [entry for entry in entries if entry.has_pool_source(pool)]
        if (len(at_target) != 1 or len(related) != 1
                or not at_target[0].is_fskit_pool(pool)):
            raise TestError(f"Could not identify the test pool at {os.fsdecode(target)}.")
        return at_target[0]

    def check_descriptor(self, fd, mount, pool):
        current = StatFS()
        if self.libc.fstatfs(fd, ctypes.byref(current)) != 0:
            raise OSError(ctypes.get_errno(), "Could not verify the open mount directory")
        if (tuple(current.fsid) != tuple(mount.fsid) or current.target != mount.target
                or current.source != mount.source or not current.is_fskit_pool(pool)):
            raise TestError("The mount identity changed.")

    def recheck_mount(self, mount, pool):
        current = self.identify(mount.target, pool)
        if tuple(current.fsid) != tuple(mount.fsid) or current.source != mount.source:
            raise TestError("The mount identity changed before unmount.")
        fd = os.open(mount.target, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            self.check_descriptor(fd, mount, pool)
        finally:
            os.close(fd)

    def unmount(self, mount, pool):
        self.recheck_mount(mount, pool)
        if self.libc.unmount(mount.target, MNT_NOFOLLOW | MNT_NOBLOCK) != 0:
            error = ctypes.get_errno()
            if error in (errno.EPERM, errno.EACCES):
                self.recheck_mount(mount, pool)
                command("/usr/sbin/diskutil", "unmount", os.fsdecode(mount.target))
            else:
                message = os.strerror(error)
                if error == errno.EBUSY:
                    message += ". Close open files on the test volume"
                raise TestError(f"Could not unmount {os.fsdecode(mount.target)}. {message}.")
        if any(tuple(entry.fsid) == tuple(mount.fsid) or entry.has_pool_source(pool)
               for entry in self.entries()):
            raise TestError("The test mount is still present after unmount.")


def command(*args):
    result = subprocess.run(args, env=ENV, capture_output=True, timeout=TIMEOUT)
    if result.returncode:
        detail = result.stderr.decode(errors="replace").strip()
        raise TestError(f"{Path(args[0]).name} exited with status {result.returncode}."
                        + (f" {detail}" if detail else ""))
    return result.stdout


def extension_path(location):
    url = urlsplit(location.strip())
    if url.scheme == b"file" and url.netloc in (b"", b"localhost") and not (
            url.query or url.fragment):
        path = Path(os.fsdecode(unquote_to_bytes(url.path)))
        if path.is_absolute():
            return path.resolve(strict=True)
    raise TestError("The host did not report a local filesystem extension bundle.")


def preflight(app):
    app = app.expanduser().resolve(strict=True)
    if app.suffix != ".app" or not app.is_dir():
        raise TestError("Supply the packaged ZFSFSKit .app directory.")
    command("/usr/bin/codesign", "--verify", "--deep", "--strict", "--all-architectures",
            "-R=anchor apple generic", app)
    with (app / "Contents/Info.plist").open("rb") as stream:
        module_id = plistlib.load(stream)["CFBundleIdentifier"] + ".fsext"
    host = app / "Contents/MacOS/ZFSFSKitActivator"
    extension = (app / "Contents/Extensions/ZFSFSKit.appex").resolve(strict=True)
    helper = app / "Contents/Helpers/zfs-fskit-pool.app/Contents/MacOS/zfs-fskit-pool"
    if not all(path.is_file() and os.access(path, os.X_OK) for path in (host, helper)):
        raise TestError("The signed app must contain the ZFSFSKit host and pool helper.")
    pattern = rb"\s*\[ENABLED\s*\]\s+" + re.escape(module_id.encode())
    lines = command(host, "list").splitlines()
    enabled = [index for index, line in enumerate(lines) if re.fullmatch(pattern, line)]
    if not enabled:
        raise TestError("Enable the signed app's filesystem extension before running this test.")
    if len(enabled) != 1 or enabled[0] + 1 >= len(lines):
        raise TestError("The host did not identify one enabled copy of the filesystem extension.")
    if extension_path(lines[enabled[0] + 1]) != extension:
        raise TestError("The enabled filesystem extension belongs to a different app copy.")
    return host, helper


def wait_ready(service, log, url):
    deadline = time.monotonic() + TIMEOUT
    expected = f"Serving {url}\n".encode()
    while time.monotonic() < deadline:
        status = service.poll()
        if status is not None:
            detail = log.read_text(errors="replace").strip()
            raise TestError(f"{log.stem} exited with status {status}. {detail}".rstrip())
        if expected in log.read_bytes().splitlines(keepends=True):
            return
        time.sleep(0.1)
    raise TestError(f"Timed out waiting for {log.name}.")


def unicode_name_forms(name):
    return tuple(unicodedata.normalize(form, name).encode("utf-8")
                 for form in ("NFC", "NFD"))


def verify_payload_metadata(fd):
    info = os.fstat(fd)
    if stat.S_IMODE(info.st_mode) != PAYLOAD_MODE:
        raise TestError("The test file lost its executable permissions.")
    if info.st_mtime_ns != PAYLOAD_MTIME_NS:
        raise TestError("The test file has a different modification time.")


def verify_symlink_metadata(directory, target, read_only):
    """Exercise the mounted no-follow operations used by copy programs."""
    modified = 1_666_000_000_123_456_000
    accessed = modified - 1_000_000_000
    before = os.stat(target, dir_fd=directory, follow_symlinks=False)
    for name, text in (("payload-link", target), ("dangling-link", "missing-target")):
        if not read_only:
            os.symlink(text, name, dir_fd=directory)
            os.chmod(name, 0o751, dir_fd=directory, follow_symlinks=False)
            os.utime(name, ns=(accessed, modified), dir_fd=directory, follow_symlinks=False)
        link = os.stat(name, dir_fd=directory, follow_symlinks=False)
        if (not stat.S_ISLNK(link.st_mode) or stat.S_IMODE(link.st_mode) != 0o751
                or link.st_mtime_ns != modified
                or (not read_only and link.st_atime_ns != accessed)
                or os.readlink(name, dir_fd=directory) != text):
            raise TestError(f"Incorrect metadata or contents on the link {name!r}.")
    after = os.stat(target, dir_fd=directory, follow_symlinks=False)
    if (not os.path.samestat(before, after) or before.st_mode != after.st_mode
            or before.st_mtime_ns != after.st_mtime_ns or before.st_ctime_ns != after.st_ctime_ns):
        raise TestError("A symbolic link operation modified the target file.")


def verify_unicode_file(directory, names, original, payload):
    for name in names:
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=directory)
        with os.fdopen(fd, "rb") as stream:
            if not os.path.samestat(os.fstat(stream.fileno()), original):
                raise TestError(f"The filename {name!r} resolved to a different file.")
            if stream.read(len(payload) + 1) != payload:
                raise TestError(f"The filename {name!r} returned different payload bytes.")


def verify_unicode_absent(directory, names):
    for name in names:
        try:
            os.stat(name, dir_fd=directory, follow_symlinks=False)
        except FileNotFoundError:
            continue
        raise TestError(f"The removed name {name!r} still resolves.")


def verify_unicode_names(root, payload):
    directory_nfc, directory_nfd = unicode_name_forms("Geräte")
    file_nfc, file_nfd = unicode_name_forms("20mmbox-čřšřěá.stl")
    renamed_nfc, renamed_nfd = b"renamed-" + file_nfc, b"renamed-" + file_nfd

    os.mkdir(directory_nfc, 0o700, dir_fd=root)
    original_directory = os.stat(directory_nfc, dir_fd=root, follow_symlinks=False)
    directory = os.open(directory_nfd, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW,
                        dir_fd=root)
    try:
        if not os.path.samestat(os.fstat(directory), original_directory):
            raise TestError("The NFD directory path resolved to a different directory.")
        flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
        fd = os.open(file_nfd, flags, 0o600, dir_fd=directory)
        with os.fdopen(fd, "wb") as stream:
            stream.write(payload)
            stream.flush()
            os.fsync(stream.fileno())
            original = os.fstat(stream.fileno())
            verify_unicode_file(directory, (file_nfc, file_nfd), original, payload)
            os.rename(file_nfc, renamed_nfd, src_dir_fd=directory, dst_dir_fd=directory)
            verify_unicode_absent(directory, (file_nfc, file_nfd))
            verify_unicode_file(directory, (renamed_nfc, renamed_nfd), original, payload)
        os.unlink(renamed_nfc, dir_fd=directory)
        verify_unicode_absent(directory, (renamed_nfc, renamed_nfd))
    finally:
        os.close(directory)
    os.rmdir(directory_nfd, dir_fd=root)
    verify_unicode_absent(root, (directory_nfc, directory_nfd))


class Fixture:
    def __init__(self, base, host, helper, mounts):
        base.mkdir(mode=0o700, exist_ok=True)
        info = base.lstat()
        if (not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid()
                or info.st_mode & 0o022):
            raise TestError(".local-build must be an owned directory with no shared write access.")
        self.work = Path(tempfile.mkdtemp(prefix="signed-mount-", dir=base))
        self.members = [self.work / f"{slot}.img" for slot in range(1, 5)]
        self.logs = [self.work / f"{operation}.log" for operation in ("serve", "serve-ro")]
        self.pool = "fskit_smoke_" + secrets.token_hex(12)
        self.url = f"zfs://localhost/{self.pool}"
        self.host = host
        self.helper = helper
        self.mounts = mounts
        self.service = None
        self.safe_to_remove = True

    def require_absent(self):
        directory = os.fsencode(self.work)
        if any(entry.has_pool_source(self.pool) or entry.target == directory
               or entry.target.startswith(directory + b"/") for entry in self.mounts.entries()):
            raise TestError("A mount still refers to the test pool or fixture directory.")

    def create(self):
        self.require_absent()
        # The helper creates each sparse image with O_EXCL and mode 0600.
        command(self.helper, "create", self.pool, *self.members)
        for member in self.members:
            info = member.lstat()
            if (not stat.S_ISREG(info.st_mode) or info.st_size != IMAGE_SIZE
                    or info.st_uid != os.geteuid() or info.st_nlink != 1 or info.st_mode & 0o077):
                raise TestError("The helper did not create the expected private image files.")

    def session(self, read_only, payload):
        self.require_absent()
        log = self.logs[read_only]
        self.safe_to_remove = False
        with log.open("xb") as output:
            self.service = subprocess.Popen(
                [self.helper, log.stem, self.pool, *self.members], env=ENV,
                stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT,
                start_new_session=True,
            )
        mount = None
        requested = False
        try:
            wait_ready(self.service, log, self.url)
            self.require_absent()
            requested = True
            target = command(self.host, "mount", self.url, *(["ro"] if read_only else []))
            target = target.removesuffix(b"\n")
            if not re.fullmatch(rb"/Volumes/[^/\x00\r\n]+", target) or target in (
                    b"/Volumes/.", b"/Volumes/.."):
                raise TestError("The host returned an unexpected mount path.")
            mount = self.mounts.identify(target, self.pool)
            self.verify_payload(mount, read_only, payload)
        finally:
            if mount is not None:
                self.mounts.unmount(mount, self.pool)
            # A failed or interrupted host command can leave an outstanding
            # FSKit mount request, even with no matching mount in the table yet.
            if mount is not None or not requested:
                self.require_absent()
                if self.service.poll() is None:
                    self.service.terminate()
                    if self.service.wait(timeout=TIMEOUT) != 0:
                        raise TestError(f"The helper did not export the pool cleanly. See {log.name}.")
                elif requested:
                    raise TestError(f"The helper exited unexpectedly. See {log.name}.")
                self.service = None
                self.safe_to_remove = True

    def verify_payload(self, mount, read_only, payload):
        if bool(mount.flags & MNT_RDONLY) != read_only:
            raise TestError("The reported mount access differs from the requested access.")
        fd = os.open(mount.target, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            self.mounts.check_descriptor(fd, mount, self.pool)
            name = "signed-mount-payload.bin"
            create_flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
            if not read_only:
                with os.fdopen(os.open(name, create_flags, 0o600, dir_fd=fd), "wb") as stream:
                    stream.write(payload)
                    stream.flush()
                    os.fchmod(stream.fileno(), PAYLOAD_MODE)
                    os.utime(stream.fileno(), ns=(PAYLOAD_MTIME_NS, PAYLOAD_MTIME_NS))
                    os.fsync(stream.fileno())
                verify_unicode_names(fd, payload)
            verify_symlink_metadata(fd, name, read_only)
            with os.fdopen(os.open(name, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=fd), "rb") as stream:
                verify_payload_metadata(stream.fileno())
                if stream.read(len(payload) + 1) != payload:
                    raise TestError("The mounted pool returned different payload bytes.")
            if read_only:
                try:
                    probe = os.open("signed-mount-readonly-probe.bin", create_flags, 0o600, dir_fd=fd)
                except OSError as error:
                    if error.errno != errno.EROFS:
                        raise TestError(f"Expected EROFS when creating a file. {error.strerror}.") from error
                else:
                    os.close(probe)
                    raise TestError("The read-only mount accepted an exclusive create.")
        finally:
            os.close(fd)

    def cleanup(self):
        if self.safe_to_remove:
            self.require_absent()
            for path in (*self.members, *self.logs):
                if os.path.lexists(path):
                    if not stat.S_ISREG(path.lstat().st_mode):
                        raise TestError(f"Unexpected fixture entry {path.name}.")
                    path.unlink()
            self.work.rmdir()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path, help="path to the signed ZFSFSKit.app")
    args = parser.parse_args()
    fixture = None
    try:
        if sys.platform != "darwin" or ctypes.sizeof(ctypes.c_void_p) != 8:
            raise TestError("This test requires 64-bit macOS.")
        if not os.geteuid() or os.getuid() != os.geteuid():
            raise TestError("Run as an ordinary user.")
        host, helper = preflight(args.app)
        fixture = Fixture(ROOT / ".local-build", host, helper, MountTable())
        try:
            payload = secrets.token_bytes(32787)
            fixture.create()
            fixture.session(read_only=False, payload=payload)
            fixture.session(read_only=True, payload=payload)
        finally:
            fixture.cleanup()
    except (OSError, ValueError, KeyError, TypeError, subprocess.TimeoutExpired, TestError,
            KeyboardInterrupt) as error:
        print(f"Signed mount test failed. {str(error) or 'Interrupted.'}", file=sys.stderr)
        if fixture is not None and fixture.work.exists():
            print(f"Fixture kept at {fixture.work} for {fixture.url}.", file=sys.stderr)
            if fixture.service is not None and fixture.service.poll() is None:
                print(f"Helper PID {fixture.service.pid} remains running. Unmount the test volume "
                      "before stopping it or removing the fixture.", file=sys.stderr)
        return 1
    print("Signed FSKit mount, payload write, Unicode names and read-only reimport passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
