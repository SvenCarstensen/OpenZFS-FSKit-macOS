#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Exercise zfs-fskit-files against a disposable, writable test pool."""

import argparse
import ctypes
import errno
import os
from pathlib import Path
import stat
import subprocess
import tempfile
import uuid


FINDER_INFO = b"com.apple.FinderInfo"
RESOURCE_FORK = b"com.apple.ResourceFork"
MAX_FORK = 1024 * 1024
ACL_TYPE_EXTENDED = 0x100


class NativeMetadata:
    def __init__(self):
        self.libc = ctypes.CDLL(None, use_errno=True)
        args = [ctypes.c_int, ctypes.c_char_p, ctypes.c_void_p,
                ctypes.c_size_t, ctypes.c_uint32, ctypes.c_int]
        self.libc.fgetxattr.argtypes = self.libc.fsetxattr.argtypes = args
        self.libc.fgetxattr.restype = ctypes.c_ssize_t
        self.libc.fsetxattr.restype = ctypes.c_int
        self.libc.acl_get_fd_np.argtypes = [ctypes.c_int, ctypes.c_int]
        self.libc.acl_get_fd_np.restype = ctypes.c_void_p
        self.libc.acl_get_link_np.argtypes = [ctypes.c_char_p, ctypes.c_int]
        self.libc.acl_get_link_np.restype = ctypes.c_void_p
        self.libc.acl_size.argtypes = [ctypes.c_void_p]
        self.libc.acl_size.restype = ctypes.c_ssize_t
        self.libc.acl_copy_ext.argtypes = [ctypes.c_void_p, ctypes.c_void_p,
                                          ctypes.c_ssize_t]
        self.libc.acl_copy_ext.restype = ctypes.c_ssize_t
        self.libc.acl_free.argtypes = [ctypes.c_void_p]
        self.libc.acl_free.restype = ctypes.c_int

    @staticmethod
    def check(result):
        if result < 0:
            code = ctypes.get_errno()
            raise OSError(code, os.strerror(code))
        return result

    def set_xattr(self, path, name, value):
        with path.open("rb") as file:
            self.check(self.libc.fsetxattr(
                file.fileno(), name, value, len(value), 0, 0))

    def xattr(self, path, name):
        with path.open("rb") as file:
            fd = file.fileno()
            size = self.libc.fgetxattr(fd, name, None, 0, 0, 0)
            if size < 0 and ctypes.get_errno() == errno.ENOATTR:
                return None
            size = self.check(size)
            buffer = ctypes.create_string_buffer(size)
            actual = self.check(self.libc.fgetxattr(fd, name, buffer, size, 0, 0))
            assert actual == size
            return buffer.raw

    def acl(self, path):
        fd = os.open(path, os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW)
        try:
            return self._acl_bytes(self.libc.acl_get_fd_np(fd, ACL_TYPE_EXTENDED))
        finally:
            os.close(fd)

    def link_acl(self, path):
        return self._acl_bytes(self.libc.acl_get_link_np(os.fsencode(path), ACL_TYPE_EXTENDED))

    def _acl_bytes(self, acl):
        if acl is None and ctypes.get_errno() == errno.ENOENT:
            return None
        if acl is None:
            self.check(-1)
        try:
            size = self.check(self.libc.acl_size(acl))
            buffer = ctypes.create_string_buffer(size)
            assert self.check(self.libc.acl_copy_ext(buffer, acl, size)) == size
            return buffer.raw
        finally:
            self.check(self.libc.acl_free(acl))


def chmod_ace(path, index, ace, *, follow_symlinks=True):
    flags = [] if follow_symlinks else ["-h"]
    subprocess.run(["/bin/chmod", *flags, "+a#", str(index), ace, path], check=True)


def exercise(binary, pool, work_dir):
    def cli(operation, *args, fail=False, error_text=None):
        result = subprocess.run([binary, operation, pool, *args], text=True,
                                capture_output=True)
        assert (result.returncode != 0) == fail, (
            operation, args, result.returncode, result.stdout, result.stderr)
        if error_text is not None:
            assert error_text in result.stderr, result.stderr
        return result.stdout.splitlines()

    native = NativeMetadata()
    prefix = "mac-metadata-" + uuid.uuid4().hex
    source = work_dir / "source"
    payload = b"data fork\0" * 2048
    finder_info = b"TEXTttxt" + bytes(24)
    fork = (bytes(range(251)) * (MAX_FORK // 251 + 1))[:MAX_FORK]
    source.write_bytes(payload)
    native.set_xattr(source, FINDER_INFO, finder_info)
    native.set_xattr(source, RESOURCE_FORK, fork)
    chmod_ace(source, 0, "everyone deny execute")
    chmod_ace(source, 1, "everyone allow read,readextattr")
    saved_acl = native.acl(source)
    assert saved_acl is not None
    assert native.xattr(source, FINDER_INFO) == finder_info
    assert native.xattr(source, RESOURCE_FORK) == fork

    inheriting = work_dir / "inheriting"
    inheriting.mkdir(mode=0o700)
    chmod_ace(inheriting, 0,
              "everyone allow write,writeextattr,file_inherit,directory_inherit")
    inheriting_probe = inheriting / "probe"
    inheriting_probe.touch()
    assert native.acl(inheriting_probe) is not None

    cli("put-mac", source, prefix)
    cli("put-mac", source, prefix, fail=True)
    destination = inheriting / "restored"
    cli("get-mac", prefix, destination)
    assert destination.read_bytes() == payload
    assert stat.S_IMODE(destination.stat().st_mode) == 0o600
    assert native.xattr(destination, FINDER_INFO) == finder_info
    assert native.xattr(destination, RESOURCE_FORK) == fork
    assert native.acl(destination) == saved_acl
    cli("get-mac", prefix, destination, fail=True)
    assert native.acl(destination) == saved_acl
    assert destination.read_bytes() == payload

    plain_destination = work_dir / "plain-download"
    cli("get", prefix, plain_destination)
    assert plain_destination.read_bytes() == payload
    assert native.xattr(plain_destination, FINDER_INFO) is None
    assert native.xattr(plain_destination, RESOURCE_FORK) is None
    assert native.acl(plain_destination) is None

    cli("put", source, prefix + "-plain")
    without_acl = inheriting / "restored-without-acl"
    cli("get-mac", prefix + "-plain", without_acl)
    assert without_acl.read_bytes() == payload
    assert native.acl(without_acl) is None
    assert native.xattr(without_acl, FINDER_INFO) is None
    assert native.xattr(without_acl, RESOURCE_FORK) is None

    companion = work_dir / "companion"
    companion.write_bytes(b"synthetic AppleDouble companion")
    orphan_name = prefix + "-orphan"
    cli("put", companion, "._" + orphan_name)
    cli("put-mac", source, orphan_name, fail=True, error_text="AppleDouble")
    cli("put", companion, "._" + prefix)
    blocked_destination = work_dir / "blocked-by-companion"
    cli("get-mac", prefix, blocked_destination, fail=True,
        error_text="AppleDouble")
    assert not blocked_destination.exists()

    native.set_xattr(source, RESOURCE_FORK, fork + b"\0")
    cli("put-mac", source, prefix + "-oversize", fail=True)
    symlink = work_dir / "symlink"
    symlink.symlink_to(source)
    cli("put-mac", symlink, prefix + "-symlink", fail=True)
    cli("get-mac", prefix + "-plain", symlink, fail=True)
    assert symlink.is_symlink() and symlink.readlink() == source
    assert source.read_bytes() == payload
    names = cli("ls")
    assert orphan_name not in names
    assert prefix + "-oversize" not in names
    assert prefix + "-symlink" not in names


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("pool")
    parser.add_argument("--work-dir", type=Path, required=True,
                        help="local directory on a native macOS filesystem")
    args = parser.parse_args()
    os.umask(0o077)
    with tempfile.TemporaryDirectory(dir=args.work_dir.resolve()) as work:
        subprocess.run(["/bin/chmod", "-N", work], check=True)
        exercise(args.binary.resolve(), args.pool, Path(work))
    print("macOS metadata and data fork round trip passed")


if __name__ == "__main__":
    main()
