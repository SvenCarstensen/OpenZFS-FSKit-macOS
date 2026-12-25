#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Mount a disposable file pool using an already enabled, developer-signed macOS app."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
import ctypes
import errno
import fcntl
import mmap
import os
from pathlib import Path
import plistlib
import re
import secrets
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unicodedata
from urllib.parse import unquote_to_bytes, urlsplit


ROOT = Path(__file__).resolve().parents[2]
ENV = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"}
TIMEOUT = 45
IMAGE_SIZE = 128 * 1024 * 1024
PAYLOAD_NAME = "signed-mount-payload.bin"
PAYLOAD_HARDLINK = "signed-mount-payload-hardlink.bin"
PAYLOAD_MODE = 0o755
PAYLOAD_FLAGS = stat.UF_HIDDEN | stat.UF_NODUMP
IMMUTABLE_NAME = "protection-immutable.bin"
IMMUTABLE_ALIAS = "protection-immutable-alias.bin"
IMPORTED_IMMUTABLE = "protection-imported-immutable.bin"
ATOMIC_SAVE_NAME = "protection-atomic-save.bin"
APPEND_REQUEST = "protection-append-request.bin"
APPEND_ALIAS = "protection-append-alias.bin"
IMPORTED_APPEND = "protection-imported-append-only.bin"
IMPORTED_APPEND_TO_CLEAR = "protection-imported-append-to-clear.bin"
PROTECTED_DIRECTORY = "protection-directory"
PROTECTION_ORIGINAL = b"original protected data\n"
PROTECTION_REPLACEMENT = b"data from an atomic save\n"
PROTECTION_SUFFIX = b"ordinary append after clearing protection\n"
APPEND_SUFFIX = b"append to a protected file\n"
APPEND_LARGE_SIZE = 22 * 1024 * 1024 + 407
APPEND_RECORD_SIZE = 4093
APPEND_WRITERS = 6
APPEND_RECORDS = 36
PAYLOAD_BTIME = (1_500_000_000, 987_654_321)
# Use microsecond precision for POSIX callers using futimes on macOS.
PAYLOAD_MTIME_NS = 1_600_000_000_123_456_000
FINDER_INFO_NAME = b"com.apple.FinderInfo"
# The big-endian Finder flags include kIsInvisible, matching UF_HIDDEN.
FINDER_INFO = b"TEXTttxt\x40\x00" + bytes(22)
RESOURCE_FORK_NAME = b"com.apple.ResourceFork"
LEGACY_DATA_NAME = "legacy-appledouble.bin"
LEGACY_COMPANION_NAME = f"._{LEGACY_DATA_NAME}"
LEGACY_DATA = b"legacy data fork\x00\xff"
LEGACY_FINDER_INFO = b"TEXTttxt" + bytes(24)
LEGACY_RESOURCE_FORK = b"legacy resource fork\x00\xff\x01"
APPLEDOUBLE_HEADER = bytes.fromhex("0005160700020000")
APPLEDOUBLE_MAX_SIZE = 64 * 1024 + 286
# XNU's empty resource fork consists of the header, padded sentinel and an empty map.
EMPTY_FORK_HEADER = struct.pack(">4I", 256, 256, 0, 30)
EMPTY_RESOURCE_FORK = (EMPTY_FORK_HEADER
                       + b"This resource fork intentionally left blank   ".ljust(240, b"\x00")
                       + EMPTY_FORK_HEADER + struct.pack(">I5H", 0, 0, 0, 28, 30, 0xffff))
COPYFILE_XATTR = 1 << 2
COPYFILE_EXCL = 1 << 17
COPYFILE_NOFOLLOW = (1 << 18) | (1 << 19)
COPYFILE_PACK = 1 << 22
ATTR_BIT_MAP_COUNT = 5
ATTR_CMN_CRTIME = 0x00000200
O_SYMLINK = 0x00200000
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


class AttrList(ctypes.Structure):
    # Darwin sys/attr.h.
    _fields_ = [
        ("bitmap_count", ctypes.c_uint16), ("reserved", ctypes.c_uint16),
        ("common", ctypes.c_uint32), ("volume", ctypes.c_uint32),
        ("directory", ctypes.c_uint32), ("file", ctypes.c_uint32),
        ("fork", ctypes.c_uint32),
    ]


class DarwinMetadata:
    # getattrlist packs its byte count and the 64-bit timespec on 4-byte boundaries.
    birth_time_read = struct.Struct("=Iqq")
    birth_time_write = struct.Struct("=qq")

    def __init__(self):
        self.libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
        attr_args = [ctypes.c_int, ctypes.POINTER(AttrList), ctypes.c_void_p,
                     ctypes.c_size_t, ctypes.c_uint]
        xattr_args = [ctypes.c_int, ctypes.c_char_p, ctypes.c_void_p,
                      ctypes.c_size_t, ctypes.c_uint32, ctypes.c_int]
        self.libc.fgetattrlist.argtypes = self.libc.fsetattrlist.argtypes = attr_args
        self.libc.fchflags.argtypes = [ctypes.c_int, ctypes.c_uint32]
        self.libc.mmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int,
                                  ctypes.c_int, ctypes.c_int, ctypes.c_int64]
        self.libc.mmap.restype = ctypes.c_void_p
        self.libc.munmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
        self.libc.mprotect.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int]
        self.libc.fgetxattr.argtypes = self.libc.fsetxattr.argtypes = xattr_args
        self.libc.fgetxattr.restype = ctypes.c_ssize_t
        self.libc.flistxattr.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int]
        self.libc.flistxattr.restype = ctypes.c_ssize_t
        self.libc.fremovexattr.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int]
        self.libc.copyfile.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_void_p,
                                       ctypes.c_uint32]

    @staticmethod
    def check(result, operation):
        if result < 0:
            error = ctypes.get_errno()
            raise OSError(error, f"{operation} failed. {os.strerror(error)}")
        return result

    def set_birth_time(self, fd, birth_time):
        attrs = AttrList(bitmap_count=ATTR_BIT_MAP_COUNT, common=ATTR_CMN_CRTIME)
        value = self.birth_time_write.pack(*birth_time)
        self.check(self.libc.fsetattrlist(fd, ctypes.byref(attrs), value, len(value), 0),
                   "Setting the creation time")

    def birth_time(self, fd):
        attrs = AttrList(bitmap_count=ATTR_BIT_MAP_COUNT, common=ATTR_CMN_CRTIME)
        buf = ctypes.create_string_buffer(self.birth_time_read.size)
        self.check(self.libc.fgetattrlist(fd, ctypes.byref(attrs), buf, len(buf), 0),
                   "Reading the creation time")
        size, seconds, nanoseconds = self.birth_time_read.unpack(buf.raw)
        if size != len(buf):
            raise TestError(f"Expected a {len(buf)}-byte creation time record, got {size} bytes.")
        return seconds, nanoseconds

    def set_flags(self, fd, flags):
        self.check(self.libc.fchflags(fd, flags), "Setting BSD flags")

    @contextmanager
    def shared_mapping(self, fd, size, protection=mmap.PROT_READ | mmap.PROT_WRITE):
        # Python's mmap can duplicate the descriptor. Use mmap(2) directly
        # so a shared writable mapping is the only retained write access.
        address = self.libc.mmap(None, size, protection, mmap.MAP_SHARED, fd, 0)
        if address == ctypes.c_void_p(-1).value:
            error = ctypes.get_errno()
            raise OSError(error, f"Mapping protection fixture failed. {os.strerror(error)}")
        try:
            yield address
        finally:
            self.check(self.libc.munmap(address, size), "Unmapping protection fixture")

    def protect_mapping(self, address, size, protection):
        self.check(self.libc.mprotect(address, size, protection), "Changing mapping protection")

    def set_xattr(self, fd, name, value):
        self.check(self.libc.fsetxattr(fd, name, value, len(value), 0, 0),
                   f"Setting {os.fsdecode(name)}")

    def xattr(self, fd, name, length):
        buf = ctypes.create_string_buffer(length)
        size = self.check(self.libc.fgetxattr(fd, name, buf, len(buf), 0, 0),
                          f"Reading {os.fsdecode(name)}")
        return buf.raw[:size]

    def xattr_size(self, fd, name):
        return self.check(self.libc.fgetxattr(fd, name, None, 0, 0, 0),
                          f"Reading the size of {os.fsdecode(name)}")

    def xattr_names(self, fd):
        buf = ctypes.create_string_buffer(4096)
        size = self.check(self.libc.flistxattr(fd, buf, len(buf), 0), "Listing extended attributes")
        if size == 0:
            return []
        names = buf.raw[:size].split(b"\x00")
        if names.pop() or b"" in names:
            raise TestError("Invalid extended attribute name list.")
        return names

    def remove_xattr(self, fd, name):
        self.check(self.libc.fremovexattr(fd, name, 0), f"Removing {os.fsdecode(name)}")

    def set_finder_info(self, fd, value=FINDER_INFO):
        self.set_xattr(fd, FINDER_INFO_NAME, value)

    def finder_info(self, fd):
        return self.xattr(fd, FINDER_INFO_NAME, len(FINDER_INFO))

    def pack_appledouble(self, source, destination):
        flags = COPYFILE_PACK | COPYFILE_XATTR | COPYFILE_EXCL | COPYFILE_NOFOLLOW
        self.check(self.libc.copyfile(os.fsencode(source), os.fsencode(destination), None, flags),
                   "Packing the legacy AppleDouble companion")


def command(*args, env=ENV):
    result = subprocess.run(args, env=env, capture_output=True, timeout=TIMEOUT)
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


def verify_bsd_flags(info, expected, name):
    flags = info.st_flags & PAYLOAD_FLAGS
    if flags != expected:
        raise TestError(f"{name!r} has BSD flags {flags:#x}, expected {expected:#x}.")


@contextmanager
def open_protection_file(directory, name, flags):
    fd = os.open(name, flags | os.O_NOFOLLOW, 0o600, dir_fd=directory)
    try:
        yield fd
    except BaseException:
        # A deferred write error on close must not hide an unexpected pwrite success.
        try:
            os.close(fd)
        except OSError as error:
            print(f"Closing {name!r} also failed. {error}", file=sys.stderr)
        raise
    else:
        os.close(fd)


def verify_protection_file(fd, data, flags, phase="Checking protected file"):
    info = os.fstat(fd)
    actual_flags = info.st_flags & (stat.UF_IMMUTABLE | stat.UF_APPEND)
    actual_data = os.pread(fd, len(data) + 1, 0)
    if (not stat.S_ISREG(info.st_mode) or stat.S_IMODE(info.st_mode) != 0o600
            or info.st_uid != os.geteuid() or actual_flags != flags or actual_data != data
            or info.st_size != len(data)):
        raise TestError(f"{phase}. Mode {info.st_mode:#o} (expected 0o100600), "
                        f"UID {info.st_uid} (expected {os.geteuid()}), flags "
                        f"{actual_flags:#x} (expected {flags:#x}), "
                        f"stat size {info.st_size} (expected {len(data)}), "
                        f"read {actual_data!r} (expected {data!r}).")


def write_protection_file(fd, data):
    if os.write(fd, data) != len(data):
        raise TestError("A protection fixture write was incomplete.")


def expect_protection_denial(label, operation, *args, errors=(errno.EPERM,), **kwargs):
    try:
        operation(*args, **kwargs)
    except OSError as error:
        if error.errno in errors:
            return
        raise TestError(f"{label} returned {error.strerror} ({error.errno}).") from error
    raise TestError(f"{label} unexpectedly succeeded.")


def expect_write_open_denial(directory, name, flags):
    try:
        fd = os.open(name, flags | os.O_NOFOLLOW, dir_fd=directory)
    except OSError as error:
        if error.errno in (errno.EPERM, errno.EACCES):
            return
        raise TestError(f"Opening {name!r} for writing returned {error}.") from error
    os.close(fd)
    raise TestError(f"Opening protected {name!r} for writing unexpectedly succeeded.")


def verify_open_race(directory, metadata):
    barrier = threading.Barrier(2)
    release = threading.Event()

    def open_writer():
        barrier.wait(TIMEOUT)
        try:
            with open_protection_file(directory, IMMUTABLE_ALIAS, os.O_WRONLY):
                if not release.wait(TIMEOUT):
                    raise TestError("Waiting for the concurrent flag change timed out.")
                return True
        except OSError as error:
            if error.errno in (errno.EPERM, errno.EACCES):
                return False
            raise

    with (open_protection_file(directory, IMMUTABLE_NAME, os.O_RDONLY) as reader,
          ThreadPoolExecutor(max_workers=1) as worker):
        writer = worker.submit(open_writer)
        changed = False
        try:
            barrier.wait(TIMEOUT)
            try:
                metadata.set_flags(reader, stat.UF_IMMUTABLE)
                changed = True
            except OSError as error:
                if error.errno != errno.EBUSY:
                    raise
        finally:
            release.set()
        if writer.result(timeout=TIMEOUT) == changed:
            raise TestError("Concurrent write open and immutable flag change disagreed.")
        if changed:
            metadata.set_flags(reader, 0)


def verify_immutable_and_atomic_save(directory, metadata):
    create = os.O_RDWR | os.O_CREAT | os.O_EXCL
    with open_protection_file(directory, ATOMIC_SAVE_NAME, create) as staged:
        write_protection_file(staged, PROTECTION_REPLACEMENT)
        os.fsync(staged)
    with open_protection_file(directory, IMMUTABLE_NAME, create) as writer:
        write_protection_file(writer, PROTECTION_ORIGINAL)
        os.fsync(writer)
        expect_protection_denial("Immutable flag through the original create handle",
                                 metadata.set_flags, writer, stat.UF_IMMUTABLE,
                                 errors=(errno.EBUSY,))
        verify_protection_file(writer, PROTECTION_ORIGINAL, 0)
    os.link(IMMUTABLE_NAME, IMMUTABLE_ALIAS, src_dir_fd=directory, dst_dir_fd=directory)
    with open_protection_file(directory, IMMUTABLE_ALIAS, os.O_RDWR) as writer:
        duplicate = os.dup(writer)
    try:
        with open_protection_file(directory, IMMUTABLE_NAME, os.O_RDONLY) as reader:
            expect_protection_denial("Immutable flag with a duplicated hard-link writer",
                                     metadata.set_flags, reader, stat.UF_IMMUTABLE,
                                     errors=(errno.EBUSY,))
            verify_protection_file(reader, PROTECTION_ORIGINAL, 0)
        with open_protection_file(directory, IMMUTABLE_NAME, os.O_RDONLY) as reader:
            expect_protection_denial("Immutable flag after closing another alias descriptor",
                                     metadata.set_flags, reader, stat.UF_IMMUTABLE,
                                     errors=(errno.EBUSY,))
    finally:
        os.close(duplicate)

    with ExitStack() as mapping:
        with open_protection_file(directory, IMMUTABLE_ALIAS, os.O_RDWR) as writer:
            address = mapping.enter_context(metadata.shared_mapping(writer, len(PROTECTION_ORIGINAL)))
        with open_protection_file(directory, IMMUTABLE_NAME, os.O_RDONLY) as reader:
            expect_protection_denial("Immutable flag with a retained writable mapping",
                                     metadata.set_flags, reader, stat.UF_IMMUTABLE,
                                     errors=(errno.EBUSY,))
            if ctypes.string_at(address, len(PROTECTION_ORIGINAL)) != PROTECTION_ORIGINAL:
                raise TestError("The retained mapping returned incorrect data.")

    verify_open_race(directory, metadata)
    with open_protection_file(directory, IMMUTABLE_NAME, os.O_RDONLY) as reader:
        metadata.set_flags(reader, stat.UF_IMMUTABLE)
        for name in (IMMUTABLE_NAME, IMMUTABLE_ALIAS):
            for flags in (os.O_WRONLY, os.O_RDWR, os.O_WRONLY | os.O_APPEND,
                          os.O_WRONLY | os.O_TRUNC):
                expect_write_open_denial(directory, name, flags)
            verify_protection_file(reader, PROTECTION_ORIGINAL, stat.UF_IMMUTABLE,
                                   "Reading after denied immutable write opens")
        expect_protection_denial("Immutable chmod", os.fchmod, reader, 0o640)
        entry_errors = (errno.EPERM, errno.EACCES)
        expect_protection_denial("Immutable rename", os.rename, IMMUTABLE_ALIAS,
                                 "protection-moved.bin", src_dir_fd=directory,
                                 dst_dir_fd=directory, errors=entry_errors)
        expect_protection_denial("Immutable unlink", os.unlink, IMMUTABLE_NAME,
                                 dir_fd=directory, errors=entry_errors)
        expect_protection_denial("Atomic replacement over an immutable destination",
                                 os.replace, ATOMIC_SAVE_NAME, IMMUTABLE_NAME,
                                 src_dir_fd=directory, dst_dir_fd=directory, errors=entry_errors)
        metadata.set_flags(reader, 0)
        verify_protection_file(reader, PROTECTION_ORIGINAL, 0)
    with open_protection_file(directory, ATOMIC_SAVE_NAME, os.O_RDONLY) as staged:
        verify_protection_file(staged, PROTECTION_REPLACEMENT, 0)
    os.replace(ATOMIC_SAVE_NAME, IMMUTABLE_NAME, src_dir_fd=directory, dst_dir_fd=directory)
    with open_protection_file(directory, IMMUTABLE_NAME, os.O_RDONLY) as saved:
        metadata.set_flags(saved, stat.UF_IMMUTABLE)
        verify_protection_file(saved, PROTECTION_REPLACEMENT, stat.UF_IMMUTABLE)
    with open_protection_file(directory, IMMUTABLE_ALIAS, os.O_RDONLY) as old:
        verify_protection_file(old, PROTECTION_ORIGINAL, 0)


def verify_existing_protection(directory, read_only, metadata):
    for name, flag in ((IMPORTED_IMMUTABLE, stat.UF_IMMUTABLE),
                       (IMPORTED_APPEND, stat.UF_APPEND),
                       (IMPORTED_APPEND_TO_CLEAR, stat.UF_APPEND)):
        with open_protection_file(directory, name, os.O_RDONLY) as reader:
            if read_only and name == IMPORTED_APPEND_TO_CLEAR:
                verify_protection_file(reader, PROTECTION_ORIGINAL + PROTECTION_SUFFIX, 0)
                continue
            verify_protection_file(reader, PROTECTION_ORIGINAL, flag)
            if not read_only:
                denied_modes = (os.O_WRONLY, os.O_RDONLY | os.O_TRUNC, os.O_RDWR)
                if flag != stat.UF_APPEND:
                    denied_modes += (os.O_WRONLY | os.O_APPEND,)
                for flags in denied_modes:
                    expect_write_open_denial(directory, name, flags)
                verify_protection_file(reader, PROTECTION_ORIGINAL, flag,
                                       "Reading an imported file after denied write opens")
                if name == IMPORTED_APPEND_TO_CLEAR:
                    metadata.set_flags(reader, 0)
    if not read_only:
        with open_protection_file(directory, IMPORTED_APPEND_TO_CLEAR,
                                  os.O_WRONLY | os.O_APPEND) as writer:
            write_protection_file(writer, PROTECTION_SUFFIX)
            os.fsync(writer)


def verify_protected_directory(directory, read_only, metadata):
    if not read_only:
        os.mkdir(PROTECTED_DIRECTORY, 0o700, dir_fd=directory)
    with open_protection_file(directory, PROTECTED_DIRECTORY, os.O_RDONLY | os.O_DIRECTORY) as child:
        if not read_only:
            entry_errors = (errno.EPERM, errno.EACCES)
            metadata.set_flags(child, stat.UF_IMMUTABLE)
            expect_protection_denial("Creating an entry in an immutable directory",
                                     os.mkdir, "created", dir_fd=child, errors=entry_errors)
            metadata.set_flags(child, 0)
            metadata.set_flags(child, stat.UF_APPEND)
            os.mkdir("created", 0o700, dir_fd=child)
            expect_protection_denial("Removing an entry from an append-only directory",
                                     os.rmdir, "created", dir_fd=child, errors=entry_errors)
        if os.fstat(child).st_flags & (stat.UF_APPEND | stat.UF_IMMUTABLE) != stat.UF_APPEND:
            raise TestError("The protected directory lost its append-only flag.")
        if not stat.S_ISDIR(os.stat("created", dir_fd=child, follow_symlinks=False).st_mode):
            raise TestError("The append-only directory lost its new child.")


def append_records(writer):
    return [f"{writer}:{record}\n".encode().ljust(APPEND_RECORD_SIZE, bytes([writer + 33]))
            for record in range(APPEND_RECORDS)]


def large_append_data():
    pattern = bytes(range(251))
    return (pattern * (APPEND_LARGE_SIZE // len(pattern) + 1))[:APPEND_LARGE_SIZE]


def verify_append_payload(directory):
    prefix = PROTECTION_ORIGINAL + APPEND_SUFFIX
    expected = [record for writer in range(APPEND_WRITERS) for record in append_records(writer)]
    end_of_records = len(prefix) + len(expected) * APPEND_RECORD_SIZE
    length = end_of_records + APPEND_LARGE_SIZE
    with open_protection_file(directory, APPEND_REQUEST, os.O_RDONLY) as reader:
        info = os.fstat(reader)
        with os.fdopen(reader, "rb", closefd=False) as stream:
            data = stream.read(length + 1)
    if info.st_flags & (stat.UF_APPEND | stat.UF_IMMUTABLE) != stat.UF_APPEND:
        raise TestError("The appended file lost its append-only flag.")
    if info.st_size != length or len(data) != length or not data.startswith(prefix):
        raise TestError(f"The appended data prefix or length changed. "
                        f"stat size {info.st_size}, read size {len(data)}, expected {length}.")
    if data[end_of_records:] != large_append_data():
        raise TestError("The large append changed after synchronization or reimport.")
    records = [data[at:at + APPEND_RECORD_SIZE] for at in
               range(len(prefix), end_of_records, APPEND_RECORD_SIZE)]
    if sorted(records) != sorted(expected):
        raise TestError("Parallel appends split, changed, lost or duplicated a record.")
    alias = os.stat(APPEND_ALIAS, dir_fd=directory, follow_symlinks=False)
    if alias.st_ino != info.st_ino or alias.st_nlink != 2:
        raise TestError("The append-only file lost its hard-link identity.")


def verify_mounted_append(directory, metadata):
    create = os.O_RDWR | os.O_CREAT | os.O_EXCL
    with open_protection_file(directory, APPEND_REQUEST, create) as writer:
        write_protection_file(writer, PROTECTION_ORIGINAL)
        os.fsync(writer)
        expect_protection_denial("Adding append-only with an active writer", metadata.set_flags,
                                 writer, stat.UF_APPEND, errors=(errno.EBUSY,))
    os.link(APPEND_REQUEST, APPEND_ALIAS, src_dir_fd=directory, dst_dir_fd=directory)
    with open_protection_file(directory, APPEND_REQUEST, os.O_RDONLY) as reader:
        metadata.set_flags(reader, stat.UF_APPEND)
        for flags in (os.O_WRONLY, os.O_RDWR, os.O_WRONLY | os.O_TRUNC,
                      os.O_WRONLY | os.O_APPEND | os.O_TRUNC, os.O_RDONLY | os.O_TRUNC):
            expect_write_open_denial(directory, APPEND_REQUEST, flags)
        verify_protection_file(reader, PROTECTION_ORIGINAL, stat.UF_APPEND)
        with open_protection_file(directory, APPEND_REQUEST, os.O_RDWR | os.O_APPEND) as writer:
            expect_protection_denial("Append-only positioned overwrite", os.pwrite, writer, b"x", 0)
            verify_protection_file(reader, PROTECTION_ORIGINAL, stat.UF_APPEND,
                                   "Reading after a denied append-only positioned overwrite")
            with open_protection_file(directory, APPEND_ALIAS, os.O_RDONLY) as independent:
                verify_protection_file(independent, PROTECTION_ORIGINAL, stat.UF_APPEND,
                                       "Reading through an alias after a denied overwrite")
            expect_protection_denial("Append-only truncate", os.ftruncate, writer, 0)
            verify_protection_file(reader, PROTECTION_ORIGINAL, stat.UF_APPEND,
                                   "Reading after a denied append-only truncate")
            map_denials = (errno.EPERM, errno.EACCES, errno.ENOTSUP, errno.ENODEV)
            size = len(PROTECTION_ORIGINAL)
            try:
                with metadata.shared_mapping(writer, size):
                    raise TestError("Append-only file accepted a writable shared mapping.")
            except OSError as error:
                if error.errno not in map_denials:
                    raise
            with ExitStack() as mapping:
                try:
                    address = mapping.enter_context(metadata.shared_mapping(writer, size, mmap.PROT_READ))
                except OSError as error:
                    if error.errno not in map_denials:
                        raise
                else:
                    expect_protection_denial("Adding write access to an append-only shared mapping",
                                             metadata.protect_mapping, address, size,
                                             mmap.PROT_READ | mmap.PROT_WRITE, errors=map_denials)
            modes = fcntl.fcntl(writer, fcntl.F_GETFL)
            try:
                fcntl.fcntl(writer, fcntl.F_SETFL, modes & ~os.O_APPEND)
            except OSError as error:
                if error.errno not in (errno.EPERM, errno.EACCES):
                    raise
            else:
                expect_protection_denial("Writing after clearing O_APPEND", os.write, writer, b"x")
                expect_protection_denial("Positioned write at EOF after clearing O_APPEND",
                                         os.pwrite, writer, b"x", len(PROTECTION_ORIGINAL))
                verify_protection_file(reader, PROTECTION_ORIGINAL, stat.UF_APPEND,
                                       "Reading after denied writes without O_APPEND")
                fcntl.fcntl(writer, fcntl.F_SETFL, modes)
            write_protection_file(writer, APPEND_SUFFIX)
            os.fsync(writer)
        verify_protection_file(reader, PROTECTION_ORIGINAL + APPEND_SUFFIX, stat.UF_APPEND)

    barrier = threading.Barrier(APPEND_WRITERS)

    def append_records_through_alias(writer):
        name = APPEND_ALIAS if writer % 2 else APPEND_REQUEST
        with open_protection_file(directory, name, os.O_WRONLY | os.O_APPEND) as fd:
            barrier.wait(TIMEOUT)
            for record in append_records(writer):
                write_protection_file(fd, record)
            os.fsync(fd)

    with ThreadPoolExecutor(max_workers=APPEND_WRITERS) as workers:
        tuple(workers.map(append_records_through_alias, range(APPEND_WRITERS), timeout=TIMEOUT))
    with open_protection_file(directory, APPEND_ALIAS, os.O_WRONLY | os.O_APPEND) as writer:
        write_protection_file(writer, large_append_data())
        os.fsync(writer)
    verify_append_payload(directory)


def verify_file_protection(directory, read_only, metadata):
    verify_existing_protection(directory, read_only, metadata)
    verify_protected_directory(directory, read_only, metadata)
    if not read_only:
        verify_mounted_append(directory, metadata)
        verify_immutable_and_atomic_save(directory, metadata)
        return
    with open_protection_file(directory, IMMUTABLE_NAME, os.O_RDONLY) as immutable:
        verify_protection_file(immutable, PROTECTION_REPLACEMENT, stat.UF_IMMUTABLE)
    with open_protection_file(directory, IMMUTABLE_ALIAS, os.O_RDONLY) as old:
        verify_protection_file(old, PROTECTION_ORIGINAL, 0)
    verify_append_payload(directory)


def prepare_payload(directory, payload, metadata):
    create_flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
    fd = os.open(PAYLOAD_NAME, create_flags, 0o600, dir_fd=directory)
    with os.fdopen(fd, "wb") as stream:
        stream.write(payload)
        stream.flush()
        os.link(PAYLOAD_NAME, PAYLOAD_HARDLINK, src_dir_fd=directory, dst_dir_fd=directory,
                follow_symlinks=False)
        os.fchmod(fd, PAYLOAD_MODE)
        metadata.set_birth_time(fd, PAYLOAD_BTIME)
        os.utime(fd, ns=(PAYLOAD_MTIME_NS, PAYLOAD_MTIME_NS))
        metadata.set_flags(fd, PAYLOAD_FLAGS)
        verify_bsd_flags(os.fstat(fd), PAYLOAD_FLAGS, PAYLOAD_NAME)
        metadata.set_finder_info(fd)
        os.fsync(fd)


def verify_finder_info(fd, name, metadata, expected):
    try:
        actual = metadata.finder_info(fd)
    except OSError as error:
        if error.errno != errno.ENOATTR:
            raise
        raise TestError(f"{name!r} has no FinderInfo. Check whether only the other hard "
                        "link has an AppleDouble companion.") from error
    if actual != expected:
        raise TestError(f"{name!r} returned different FinderInfo bytes.")


def verify_payload_metadata(fd, name, metadata):
    info = os.fstat(fd)
    if not stat.S_ISREG(info.st_mode) or stat.S_IMODE(info.st_mode) != PAYLOAD_MODE:
        raise TestError(f"{name!r} has mode {info.st_mode:#o}, expected a regular file with "
                        f"permissions {PAYLOAD_MODE:#o}.")
    birth_time = metadata.birth_time(fd)
    if birth_time != PAYLOAD_BTIME:
        raise TestError(f"{name!r} has creation time {birth_time}, expected {PAYLOAD_BTIME}.")
    if info.st_mtime_ns != PAYLOAD_MTIME_NS:
        raise TestError(f"{name!r} has modification time {info.st_mtime_ns} ns, "
                        f"expected {PAYLOAD_MTIME_NS} ns.")
    verify_bsd_flags(info, PAYLOAD_FLAGS, name)
    verify_finder_info(fd, name, metadata, FINDER_INFO)
    if info.st_nlink != 2:
        raise TestError(f"{name!r} has link count {info.st_nlink}, expected 2.")
    return info


def verify_symlink_metadata(directory, target, read_only, metadata):
    """Exercise the mounted no-follow operations used by copy programs."""
    created = (1_566_000_000, 321_654_987)
    modified = 1_666_000_000_123_456_000
    accessed = modified - 1_000_000_000
    before = os.stat(target, dir_fd=directory, follow_symlinks=False)
    for name, text in (("payload-link", target), ("dangling-link", "missing-target")):
        if not read_only:
            os.symlink(text, name, dir_fd=directory)
        fd = os.open(name, os.O_RDONLY | O_SYMLINK, dir_fd=directory)
        try:
            if not stat.S_ISLNK(os.fstat(fd).st_mode):
                raise TestError(f"Opening {name!r} with O_SYMLINK did not return a symbolic link.")
            if not read_only:
                os.chmod(name, 0o751, dir_fd=directory, follow_symlinks=False)
                metadata.set_birth_time(fd, created)
                os.utime(name, ns=(accessed, modified), dir_fd=directory, follow_symlinks=False)
                metadata.set_flags(fd, stat.UF_NODUMP)
            link = os.fstat(fd)
            birth_time = metadata.birth_time(fd)
            if birth_time != created:
                raise TestError(f"The link {name!r} has creation time {birth_time}, expected {created}.")
        finally:
            os.close(fd)
        if (stat.S_IMODE(link.st_mode) != 0o751 or link.st_mtime_ns != modified
                or (not read_only and link.st_atime_ns != accessed)):
            raise TestError(f"The link {name!r} returned different permissions or timestamps.")
        verify_bsd_flags(link, stat.UF_NODUMP, name)
        if os.readlink(name, dir_fd=directory) != text:
            raise TestError(f"The link {name!r} returned a different target.")
    after = os.stat(target, dir_fd=directory, follow_symlinks=False)
    if (not os.path.samestat(before, after) or before.st_mode != after.st_mode
            or before.st_flags != after.st_flags or before.st_mtime_ns != after.st_mtime_ns
            or before.st_ctime_ns != after.st_ctime_ns):
        raise TestError("A symbolic link operation modified the target file.")


def verify_hardlinked_payload(directory, payload, metadata):
    names = (PAYLOAD_NAME, PAYLOAD_HARDLINK)
    stats = []
    for name in names:
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=directory)
        with os.fdopen(fd, "rb") as stream:
            stats.append(verify_payload_metadata(fd, name, metadata))
            if stream.read(len(payload) + 1) != payload:
                raise TestError(f"{name!r} returned different payload bytes.")
    if not os.path.samestat(*stats):
        raise TestError("The payload and its hard link refer to different files.")
    verify_no_appledouble_payload(directory, names)


def verify_finder_info_rename(directory, read_only, metadata):
    # Unlike prepare_payload, set FinderInfo before creating the second name.
    # Never populate a missing attribute through the alias to make it pass.
    original = "finder-info-original"
    alias = "finder-info-alias"
    renamed = "finder-info-renamed"
    first = b"TEXTttxt" + bytes(24)
    updated = b"PDF prvw" + bytes(24)
    before = None
    if not read_only:
        flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
        fd = os.open(original, flags, 0o600, dir_fd=directory)
        try:
            metadata.set_finder_info(fd, first)
            os.fsync(fd)
            before = os.fstat(fd)
        finally:
            os.close(fd)
        os.link(original, alias, src_dir_fd=directory, dst_dir_fd=directory, follow_symlinks=False)
        fd = os.open(alias, os.O_RDWR | os.O_NOFOLLOW, dir_fd=directory)
        try:
            if not os.path.samestat(before, os.fstat(fd)):
                raise TestError("The new hard link refers to a different file.")
            verify_finder_info(fd, alias, metadata, first)
            metadata.set_finder_info(fd, updated)
            os.fsync(fd)
        finally:
            os.close(fd)
        for name in (original, alias):
            fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=directory)
            try:
                verify_finder_info(fd, name, metadata, updated)
            finally:
                os.close(fd)
        verify_no_appledouble_payload(directory, (original, alias))
        verify_names_absent(directory, (renamed,))
        os.rename(original, renamed, src_dir_fd=directory, dst_dir_fd=directory)

    stats = []
    for name in (renamed, alias):
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=directory)
        try:
            stats.append(os.fstat(fd))
            verify_finder_info(fd, name, metadata, updated)
        finally:
            os.close(fd)
    if (not os.path.samestat(*stats) or any(info.st_nlink != 2 for info in stats)
            or (before is not None and not os.path.samestat(before, stats[0]))):
        raise TestError("Renaming a hard link changed its identity or link count.")
    verify_names_absent(directory, (original,))
    verify_no_appledouble_payload(directory, (original, renamed, alias))


def verify_resource_fork_links(directory, names, metadata, payload, expected, before):
    stats = []
    for name in names:
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=directory)
        with os.fdopen(fd, "rb") as stream:
            stats.append(os.fstat(fd))
            if stream.read(len(payload) + 1) != payload:
                raise TestError(f"{name!r} returned different data fork bytes.")
            try:
                size = metadata.xattr_size(fd, RESOURCE_FORK_NAME)
            except OSError as error:
                if error.errno != errno.ENOATTR:
                    raise
                if expected is not None:
                    raise TestError(f"{name!r} is missing its resource fork.") from error
            else:
                if expected is None:
                    raise TestError(f"{name!r} still has a resource fork after removal.")
                actual = metadata.xattr(fd, RESOURCE_FORK_NAME, len(expected) + 1)
                if size != len(expected) or actual != expected:
                    raise TestError(f"{name!r} returned different resource fork bytes.")
    if (not os.path.samestat(*stats) or any(info.st_nlink != 2 for info in stats)
            or (before is not None and not os.path.samestat(before, stats[0]))):
        raise TestError("The resource fork hard links changed identity or link count.")
    return verify_no_appledouble_payload(directory, names)


def verify_named_resource_forks(directory, names, expected):
    unavailable = []
    for name in names:
        try:
            fd = os.open(f"{name}/..namedfork/rsrc", os.O_RDONLY | os.O_NOFOLLOW,
                         dir_fd=directory)
        except OSError as error:
            if error.errno not in (errno.ENOENT, errno.ENOTDIR, errno.ENOTSUP):
                raise
            unavailable.append(f"{name!r} ({error.strerror})")
            continue
        with os.fdopen(fd, "rb") as stream:
            if stream.read(len(expected) + 1) != expected:
                raise TestError(f"{name!r} returned different named resource fork bytes.")
    if unavailable and len(unavailable) != len(names):
        raise TestError(f"Named resource fork unavailable through {', '.join(unavailable)}.")
    if unavailable:
        print(f"Named resource fork opens unavailable through {', '.join(unavailable)}. "
              "Verified the resource fork through fgetxattr.", file=sys.stderr)


def verify_resource_fork_rename(directory, read_only, metadata):
    original = "resource-fork-original"
    alias = "resource-fork-alias"
    renamed = "resource-fork-renamed"
    payload = b"data fork\x00\xff"
    # Distinct binary records across the 64 KiB boundary catch misplaced chunks.
    record = bytes(range(256))
    first = b"".join(struct.pack("!I", i) + record for i in range(300))
    updated = first[::-1] + b"\x00\xff"
    before = None
    if not read_only:
        flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
        fd = os.open(original, flags, 0o600, dir_fd=directory)
        with os.fdopen(fd, "wb") as stream:
            stream.write(payload)
            stream.flush()
            metadata.set_xattr(fd, RESOURCE_FORK_NAME, first)
            os.fsync(fd)
            before = os.fstat(fd)
        os.link(original, alias, src_dir_fd=directory, dst_dir_fd=directory, follow_symlinks=False)
        names = (original, alias)
        verify_resource_fork_links(directory, names, metadata, payload, first, before)
        fd = os.open(alias, os.O_RDWR | os.O_NOFOLLOW, dir_fd=directory)
        try:
            metadata.remove_xattr(fd, RESOURCE_FORK_NAME)
            os.fsync(fd)
            verify_resource_fork_links(directory, names, metadata, payload, None, before)
            metadata.set_xattr(fd, RESOURCE_FORK_NAME, updated)
            os.fsync(fd)
        finally:
            os.close(fd)
        verify_resource_fork_links(directory, names, metadata, payload, updated, before)
        verify_names_absent(directory, (renamed,))
        os.rename(original, renamed, src_dir_fd=directory, dst_dir_fd=directory)

    names = (renamed, alias)
    verify_resource_fork_links(directory, names, metadata, payload, updated, before)
    verify_named_resource_forks(directory, names, updated)
    verify_names_absent(directory, (original,))
    verify_no_appledouble_payload(directory, (original, renamed, alias))


def verify_combined_finder_info_and_list(directory, names, metadata, finder_info, resource_fork):
    attributes = (FINDER_INFO_NAME, RESOURCE_FORK_NAME)
    expected_names = sorted(attr for attr, value in zip(attributes, (finder_info, resource_fork))
                            if value is not None)
    listed = 0
    for name in names:
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=directory)
        try:
            if finder_info is None:
                try:
                    metadata.xattr_size(fd, FINDER_INFO_NAME)
                except OSError as error:
                    if error.errno != errno.ENOATTR:
                        raise
                else:
                    raise TestError(f"{name!r} still has FinderInfo after removal.")
            else:
                verify_finder_info(fd, name, metadata, finder_info)
            try:
                actual = metadata.xattr_names(fd)
            except OSError as error:
                if error.errno not in (errno.ENOTSUP, errno.ENOSYS):
                    raise
            else:
                if sorted(attr for attr in actual if attr in attributes) != expected_names:
                    raise TestError(f"{name!r} listed unexpected FinderInfo or resource fork names.")
                listed += 1
        finally:
            os.close(fd)
    if listed not in (0, len(names)):
        raise TestError("Extended attribute listing was available through only one hard link.")
    return listed != 0


def verify_combined_metadata_rename(directory, read_only, metadata):
    original = "combined-metadata-original"
    alias = "combined-metadata-alias"
    renamed = "combined-metadata-renamed"
    payload = b"combined data fork\x00\xff"
    finder_info = b"TEXTZFS " + bytes(24)
    updated_finder_info = b"PDF ZFS " + bytes(24)
    record = bytes(range(256))
    resource_fork = b"".join(struct.pack(">I", i) + record for i in range(270))
    updated_resource_fork = resource_fork[::-1] + b"\x00\xff"
    sidecars = set()

    def verify_links(names, finder, fork, before):
        sidecars.update(verify_resource_fork_links(directory, names, metadata, payload, fork, before))
        return verify_combined_finder_info_and_list(directory, names, metadata, finder, fork)

    before = None
    if not read_only:
        flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
        fd = os.open(original, flags, 0o600, dir_fd=directory)
        with os.fdopen(fd, "wb") as stream:
            stream.write(payload)
            stream.flush()
            metadata.set_finder_info(fd, finder_info)
            metadata.set_xattr(fd, RESOURCE_FORK_NAME, resource_fork)
            os.fsync(fd)
            before = os.fstat(fd)
        os.link(original, alias, src_dir_fd=directory, dst_dir_fd=directory, follow_symlinks=False)
        names = (original, alias)
        verify_links(names, finder_info, resource_fork, before)
        fd = os.open(alias, os.O_RDWR | os.O_NOFOLLOW, dir_fd=directory)
        try:
            metadata.remove_xattr(fd, RESOURCE_FORK_NAME)
            os.fsync(fd)
            verify_links(names, finder_info, None, before)
            metadata.set_xattr(fd, RESOURCE_FORK_NAME, updated_resource_fork)
            os.fsync(fd)
        finally:
            os.close(fd)
        verify_links(names, finder_info, updated_resource_fork, before)
        fd = os.open(original, os.O_RDWR | os.O_NOFOLLOW, dir_fd=directory)
        try:
            metadata.remove_xattr(fd, FINDER_INFO_NAME)
            os.fsync(fd)
            verify_links(names, None, updated_resource_fork, before)
            metadata.set_finder_info(fd, updated_finder_info)
            os.fsync(fd)
        finally:
            os.close(fd)
        verify_links(names, updated_finder_info, updated_resource_fork, before)
        verify_names_absent(directory, (renamed,))
        os.rename(original, renamed, src_dir_fd=directory, dst_dir_fd=directory)

    names = (renamed, alias)
    if not verify_links(names, updated_finder_info, updated_resource_fork, before):
        print("Combined metadata xattr listing unavailable through both hard links.", file=sys.stderr)
    verify_named_resource_forks(directory, names, updated_resource_fork)
    verify_names_absent(directory, (original,))
    sidecars.update(verify_no_appledouble_payload(directory, (original, renamed, alias)))
    phase = "read-only" if read_only else "writable"
    print(f"Combined metadata {phase} verification observed {len(sidecars)} system-only AppleDouble names.")


def verify_unicode_file(directory, names, original, payload):
    for name in names:
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=directory)
        with os.fdopen(fd, "rb") as stream:
            if not os.path.samestat(os.fstat(stream.fileno()), original):
                raise TestError(f"The filename {name!r} resolved to a different file.")
            if stream.read(len(payload) + 1) != payload:
                raise TestError(f"The filename {name!r} returned different payload bytes.")


def verify_names_absent(directory, names):
    for name in names:
        try:
            os.stat(name, dir_fd=directory, follow_symlinks=False)
        except FileNotFoundError:
            continue
        raise TestError(f"Unexpected directory entry {name!r}.")


def verify_system_appledouble(directory, name):
    companion = f"._{name}"
    try:
        fd = os.open(companion, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
    except FileNotFoundError:
        return False
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or not 82 <= info.st_size <= APPLEDOUBLE_MAX_SIZE:
            raise TestError(f"Invalid AppleDouble file or size for {companion!r}.")
        data = stream.read(info.st_size + 1)
    if len(data) != info.st_size or not data.startswith(APPLEDOUBLE_HEADER):
        raise TestError(f"Invalid AppleDouble header for {companion!r}.")

    count, finder_id, finder_offset, finder_length, fork_id, fork_offset, fork_length = (
        struct.unpack_from(">H6I", data, 24))
    if (count != 2 or finder_id != 9 or finder_offset != 50 or finder_length < 32
            or fork_id != 2 or finder_offset + finder_length != fork_offset
            or fork_offset + fork_length != len(data)):
        raise TestError(f"Invalid AppleDouble entries for {companion!r}.")
    if any(data[finder_offset:finder_offset + 32]):
        raise TestError(f"{companion!r} contains FinderInfo data.")
    fork = data[fork_offset:]
    if fork not in (b"", EMPTY_RESOURCE_FORK):
        raise TestError(f"{companion!r} contains resource fork data.")

    if finder_length == 32:
        return True
    # macOS places the ATTR block after FinderInfo and its two alignment bytes.
    if fork_offset < 120 or any(data[82:84]):
        raise TestError(f"Invalid AppleDouble attribute header for {companion!r}.")
    magic, _, total, start, length, reserved, flags, count = struct.unpack_from(
        ">4s4I12s2H", data, 84)
    if (magic != b"ATTR" or total != fork_offset or start < 120 or start + length > total
            or any(reserved) or flags or count > 1):
        raise TestError(f"Invalid or unexpected AppleDouble attributes for {companion!r}.")
    if count == 0:
        if length or any(data[120:total]):
            raise TestError(f"Unaccounted AppleDouble attribute data for {companion!r}.")
        return True

    if start < 131:
        raise TestError(f"Truncated AppleDouble attribute entry for {companion!r}.")
    offset, size, flags, name_length = struct.unpack_from(">IIHB", data, 120)
    name_end = 131 + name_length
    entry_end = (name_end + 3) & ~3
    # macOS leaves the provenance entry empty on some volumes.
    if (offset != start or size not in (0, 11) or size != length or flags or entry_end > start
            or data[131:name_end] != b"com.apple.provenance\x00"
            or any(data[name_end:start]) or any(data[start + length:total])):
        raise TestError(f"Invalid or unexpected AppleDouble attribute data for {companion!r}.")
    return True


def verify_no_appledouble_payload(directory, names):
    return {name for name in names if verify_system_appledouble(directory, name)}


def make_legacy_appledouble(work, metadata):
    with tempfile.TemporaryDirectory(prefix="appledouble-", dir=work) as local:
        source = Path(local) / LEGACY_DATA_NAME
        companion = Path(local) / LEGACY_COMPANION_NAME
        with source.open("xb") as stream:
            stream.write(LEGACY_DATA)
            stream.flush()
            metadata.set_xattr(stream.fileno(), RESOURCE_FORK_NAME, LEGACY_RESOURCE_FORK)
            metadata.set_finder_info(stream.fileno(), LEGACY_FINDER_INFO)
        metadata.pack_appledouble(source, companion)
        packed = companion.read_bytes()
        if not packed.startswith(APPLEDOUBLE_HEADER):
            raise TestError("copyfile did not produce an AppleDouble companion.")
        return packed


def seed_legacy_appledouble(directory, companion):
    # Simulate files written when Finder metadata was stored in a separate companion.
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
    for name, value in ((LEGACY_COMPANION_NAME, companion), (LEGACY_DATA_NAME, LEGACY_DATA)):
        fd = os.open(name, flags, 0o600, dir_fd=directory)
        with os.fdopen(fd, "wb") as stream:
            stream.write(value)
            stream.flush()
            os.fsync(fd)


def verify_legacy_appledouble(directory, companion, metadata):
    flags = os.O_RDONLY | os.O_NOFOLLOW
    for name, expected in ((LEGACY_DATA_NAME, LEGACY_DATA), (LEGACY_COMPANION_NAME, companion)):
        fd = os.open(name, flags, dir_fd=directory)
        with os.fdopen(fd, "rb") as stream:
            if not stat.S_ISREG(os.fstat(fd).st_mode) or stream.read(len(expected) + 1) != expected:
                raise TestError(f"Legacy AppleDouble fixture file {name!r} differs after reimport.")

    failures = []
    fd = os.open(LEGACY_DATA_NAME, flags, dir_fd=directory)
    try:
        for attr, expected in ((FINDER_INFO_NAME, LEGACY_FINDER_INFO),
                               (RESOURCE_FORK_NAME, LEGACY_RESOURCE_FORK)):
            try:
                actual = metadata.xattr(fd, attr, len(expected) + 1)
            except OSError as error:
                failures.append(f"{os.fsdecode(attr)} could not be read "
                                f"({os.strerror(error.errno)}, errno {error.errno})")
            else:
                if actual != expected:
                    failures.append(f"{os.fsdecode(attr)} returned different bytes")
    finally:
        os.close(fd)
    if failures:
        raise TestError(f"Legacy AppleDouble companion bytes survived reimport for {LEGACY_DATA_NAME!r}. "
                        + ". ".join(failures) + ".")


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
            verify_names_absent(directory, (file_nfc, file_nfd))
            verify_unicode_file(directory, (renamed_nfc, renamed_nfd), original, payload)
        os.unlink(renamed_nfc, dir_fd=directory)
        verify_names_absent(directory, (renamed_nfc, renamed_nfd))
    finally:
        os.close(directory)
    os.rmdir(directory_nfd, dir_fd=root)
    verify_names_absent(root, (directory_nfc, directory_nfd))


class Fixture:
    def __init__(self, base, host, helper, mounts, seeder=ROOT / "fskit-remote-test"):
        base.mkdir(mode=0o700, exist_ok=True)
        info = base.lstat()
        if (not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid()
                or info.st_mode & 0o022):
            raise TestError(".local-build must be an owned directory with no shared write access.")
        self.work = Path(tempfile.mkdtemp(prefix="signed-mount-", dir=base))
        self.members = [self.work / f"{slot}.img" for slot in range(1, 5)]
        self.logs = [self.work / f"{operation}.log"
                     for operation in ("serve", "serve-ro", "seed-protection")]
        self.pool = "fskit_smoke_" + secrets.token_hex(12)
        self.url = f"zfs://localhost/{self.pool}"
        self.host = host
        self.helper = helper
        self.seeder = seeder
        self.mounts = mounts
        self.metadata = DarwinMetadata()
        self.legacy_appledouble = None
        self.service = None
        self.safe_to_remove = True

    def require_absent(self):
        directory = os.fsencode(self.work)
        if any(entry.has_pool_source(self.pool) or entry.target == directory
               or entry.target.startswith(directory + b"/") for entry in self.mounts.entries()):
            raise TestError("A mount still refers to the test pool or fixture directory.")

    def create(self):
        self.require_absent()
        self.legacy_appledouble = make_legacy_appledouble(self.work, self.metadata)
        # The helper creates each sparse image with O_EXCL and mode 0600.
        command(self.helper, "create", self.pool, *self.members)
        for member in self.members:
            info = member.lstat()
            if (not stat.S_ISREG(info.st_mode) or info.st_size != IMAGE_SIZE
                    or info.st_uid != os.geteuid() or info.st_nlink != 1 or info.st_mode & 0o077):
                raise TestError("The helper did not create the expected private image files.")
        self.seed_protection()

    def seed_protection(self):
        # Leave the App Group socket untouched while seeding real ZPL flags.
        with tempfile.TemporaryDirectory(prefix="fskit-seed-") as private:
            env = {**ENV, "ZFS_FSKIT_SOCKET": str(Path(private) / "s")}
            log = self.logs[2]
            with log.open("xb") as output:
                self.service = subprocess.Popen(
                    [self.helper, "serve", self.pool, *self.members], env=env,
                    stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT,
                    start_new_session=True,
                )
            self.safe_to_remove = False
            try:
                wait_ready(self.service, log, self.url)
                command(self.seeder, "--seed-protection", self.pool, env=env)
            finally:
                if self.service.poll() is None:
                    self.service.terminate()
                if self.service.wait(timeout=TIMEOUT) != 0:
                    raise TestError(f"The seed service did not export cleanly. See {log.name}.")
                self.service = None
                self.safe_to_remove = True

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
            if not read_only:
                prepare_payload(fd, payload, self.metadata)
                verify_unicode_names(fd, payload)
            verify_symlink_metadata(fd, PAYLOAD_NAME, read_only, self.metadata)
            verify_hardlinked_payload(fd, payload, self.metadata)
            verify_finder_info_rename(fd, read_only, self.metadata)
            verify_resource_fork_rename(fd, read_only, self.metadata)
            verify_combined_metadata_rename(fd, read_only, self.metadata)
            verify_file_protection(fd, read_only, self.metadata)
            if read_only:
                create_flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
                try:
                    probe = os.open("signed-mount-readonly-probe.bin", create_flags, 0o600, dir_fd=fd)
                except OSError as error:
                    if error.errno != errno.EROFS:
                        raise TestError(f"Expected EROFS when creating a file. {error.strerror}.") from error
                else:
                    os.close(probe)
                    raise TestError("The read-only mount accepted an exclusive create.")
                verify_legacy_appledouble(fd, self.legacy_appledouble, self.metadata)
            else:
                seed_legacy_appledouble(fd, self.legacy_appledouble)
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
    parser.add_argument("--protection-seeder", type=Path, default=ROOT / "fskit-remote-test",
                        help="matching lab fskit-remote-test executable")
    args = parser.parse_args()
    fixture = None
    try:
        if sys.platform != "darwin" or ctypes.sizeof(ctypes.c_void_p) != 8:
            raise TestError("This test requires 64-bit macOS.")
        if not os.geteuid() or os.getuid() != os.geteuid():
            raise TestError("Run as an ordinary user.")
        seeder = args.protection_seeder.expanduser().resolve(strict=True)
        if not seeder.is_file() or not os.access(seeder, os.X_OK):
            raise TestError("Expected the matching executable lab fskit-remote-test.")
        host, helper = preflight(args.app)
        fixture = Fixture(ROOT / ".local-build", host, helper, MountTable(), seeder)
        try:
            payload = secrets.token_bytes(32787)
            fixture.create()
            fixture.session(read_only=False, payload=payload)
            fixture.session(read_only=True, payload=payload)
            fixture.require_absent()
            status = command(helper, "status", fixture.pool, *fixture.members)
            counters = re.findall(rb"^compression uncompressed_bytes=([0-9]+) "
                                  rb"compressed_bytes=([0-9]+)\ndataset ", status, re.MULTILINE)
            if len(counters) != 1:
                raise TestError("Expected one pair of ZFS counters from the signed pool service.")
            raw, stored = map(int, counters[0])
            if not (0 < stored <= raw <= 2**64 - 1 and raw >= len(payload)):
                raise TestError("Inconsistent referenced block counters after reimport.")
            print(f"Signed ZFS compression counters verified. {raw} bytes before, {stored} bytes after.")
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
    print("Signed FSKit mount, file protection, payload and link metadata, Unicode names "
          "and read-only reimport passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
