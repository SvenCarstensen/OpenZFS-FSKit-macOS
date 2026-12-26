#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Verify macOS volume renaming with private file vdevs and a signed extension."""

import argparse
import ctypes
import errno
import os
from pathlib import Path
import re
import secrets
import struct
import subprocess
import sys

from test_signed_archive import ScopedMountTable, require, signed_app
from test_signed_mount import ATTR_BIT_MAP_COUNT, AttrList, Fixture, MNT_RDONLY, ROOT, TestError, command


ATTR_VOL_NAME = 0x00002000
ATTR_VOL_INFO = 0x80000000
FSOPT_NOFOLLOW = 0x00000001
O_NOFOLLOW_ANY = 0x20000000
PAYLOAD_NAME = b"signed-volume-label-payload.bin"


class VolumeLabelFixture(Fixture):
    def __init__(self, base, host, helper, mounts):
        super().__init__(base, host, helper, mounts)
        self.url = f"{mounts.scheme}://localhost/{self.pool}"
        self.label = "FSKit Lab 東京 " + self.pool.removeprefix("fskit_smoke_")
        self.mount_target = None
        self.metadata.libc.setattrlistat.argtypes = [
            ctypes.c_int, ctypes.c_char_p, ctypes.POINTER(AttrList), ctypes.c_void_p,
            ctypes.c_size_t, ctypes.c_uint32,
        ]

    def seed_protection(self):
        """Use only the freshly created private file pool."""

    def pool_guid(self):
        status = command(self.helper, "status", self.pool, *self.members)
        header = re.fullmatch(rb"%s guid=([1-9][0-9]*) RAIDZ1" % self.pool.encode(), status.partition(b"\n")[0])
        require(header and b"root  ONLINE read=0 write=0 checksum=0" in status,
                "The stored ZFS pool name could not be imported with every member healthy.")
        return header[1]

    def volume_name(self, fd, request):
        data = ctypes.create_string_buffer(1024)
        self.metadata.check(self.metadata.libc.fgetattrlist(fd, ctypes.byref(request), data,
                                                           len(data), 0), "Read volume name")
        returned, offset, length = struct.unpack_from("=IiI", data)
        start = 4 + offset
        require(12 <= start and 0 < length <= 256 and start + length <= returned <= len(data),
                "The kernel returned an invalid volume name attribute.")
        name = data.raw[start:start + length]
        require(name.find(b"\0") == len(name) - 1, "The kernel returned an invalid volume name.")
        return name[:-1].decode("utf-8")

    def verify_payload(self, mount, read_only, payload):
        require(bool(mount.flags & MNT_RDONLY) == read_only,
                "The reported mount access differs from the requested access.")
        fd = os.open(mount.target, os.O_RDONLY | os.O_DIRECTORY | O_NOFOLLOW_ANY)
        try:
            self.mounts.check_descriptor(fd, mount, self.pool)
            request = AttrList(bitmap_count=ATTR_BIT_MAP_COUNT, volume=ATTR_VOL_INFO | ATTR_VOL_NAME)
            create_flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | O_NOFOLLOW_ANY
            if not read_only:
                require(self.volume_name(fd, request) == self.pool, "Unexpected initial volume name.")
                name = self.label.encode("utf-8") + b"\0"
                padded_name = name + bytes((-len(name)) % 4)
                data = struct.pack("=iI", 8, len(name)) + padded_name
                self.metadata.check(self.metadata.libc.setattrlistat(
                    fd, b".", ctypes.byref(request), data, len(data), FSOPT_NOFOLLOW,
                ), "Rename volume")
                self.mounts.check_descriptor(fd, mount, self.pool)
                self.mount_target = mount.target
                with os.fdopen(os.open(PAYLOAD_NAME, create_flags, 0o600, dir_fd=fd), "wb") as stream:
                    stream.write(payload)
                    stream.flush()
                    os.fsync(stream.fileno())
            require(self.volume_name(fd, request) == self.label,
                    "macOS did not report the new volume display name.")
            if read_only:
                require(mount.target == self.mount_target, "The mount path changed after reimport.")
                payload_fd = os.open(PAYLOAD_NAME, os.O_RDONLY | O_NOFOLLOW_ANY, dir_fd=fd)
                with os.fdopen(payload_fd, "rb") as stream:
                    require(stream.read(len(payload) + 1) == payload,
                            "The writable payload changed after read-only reimport.")
                try:
                    probe = os.open(b"signed-volume-label-readonly-probe.bin", create_flags, 0o600, dir_fd=fd)
                except OSError as error:
                    if error.errno != errno.EROFS:
                        raise TestError(f"Expected EROFS on the read-only mount. {error.strerror}.") from error
                else:
                    os.close(probe)
                    raise TestError("The read-only mount accepted an exclusive create.")
        finally:
            os.close(fd)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path, help="enabled signed app with an idle zfs or zfslab filesystem")
    args = parser.parse_args()
    fixture = None
    try:
        require(sys.platform == "darwin" and os.getuid() != 0 and os.getuid() == os.geteuid(),
                "Run as an ordinary macOS user.")
        host, helper, scheme = signed_app(args.app)
        mounts = ScopedMountTable(scheme)
        if scheme == "zfs":
            require(not any(entry.fstype == b"zfs" and not entry.source.startswith(b"zfslab://localhost/")
                            for entry in mounts.entries()), "The production extension must be idle.")
        else:
            require(not any(entry.source.startswith(b"zfslab://localhost/") or entry.fstype == b"zfslab"
                            for entry in mounts.entries()), "The lab extension needs an idle test session.")
        fixture = VolumeLabelFixture(ROOT / ".local-build", host, helper, mounts)
        try:
            fixture.create()
            guid = fixture.pool_guid()
            payload = secrets.token_bytes(4097)
            fixture.session(read_only=False, payload=payload)
            fixture.session(read_only=True, payload=payload)
            fixture.require_absent()
            require(fixture.pool_guid() == guid, "The stored ZFS pool GUID changed.")
        finally:
            fixture.cleanup()
    except (OSError, ValueError, KeyError, TypeError, subprocess.TimeoutExpired, TestError,
            KeyboardInterrupt) as error:
        print(f"Signed FSKit volume label test failed. {str(error) or 'Interrupted.'}", file=sys.stderr)
        if fixture is not None and fixture.work.exists():
            print(f"Fixture kept at {fixture.work} for {fixture.url}.", file=sys.stderr)
            if fixture.service is not None and fixture.service.poll() is None:
                print(f"Helper PID {fixture.service.pid} remains running. Unmount the test volume "
                      "before stopping it or removing the fixture.", file=sys.stderr)
        return 1
    print("Signed FSKit volume label, mount path and payload persisted across read-only reimport.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
