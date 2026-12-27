#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Exercise the local metadata comparison with independent, disposable APFS trees."""

import json
import ctypes
import os
from pathlib import Path
import stat
import struct
import subprocess
import sys
import tempfile


from test_mac_metadata import FINDER_INFO, RESOURCE_FORK, NativeMetadata, chmod_ace


LIBC = ctypes.CDLL(None, use_errno=True)
TEST_ATTR = b"org.openzfs.test"
# Darwin ATTR_CMN_CRTIME and FSOPT_NOFOLLOW.
CRTIME = 0x200
NOFOLLOW = 1
TIME = 1_700_000_000_123_456_789
FORK = b"A" * (2 * 1024 * 1024) + b"tail"


class AttrList(ctypes.Structure):
    _fields_ = [
        ("bitmapcount", ctypes.c_ushort), ("reserved", ctypes.c_uint16),
        ("common", ctypes.c_uint32), ("volume", ctypes.c_uint32),
        ("directory", ctypes.c_uint32), ("file", ctypes.c_uint32),
        ("fork", ctypes.c_uint32),
    ]


def checked(status):
    if status != 0:
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code))


def times(path, *, birth_time=TIME, modified=TIME):
    attrs = AttrList(bitmapcount=5, common=CRTIME)
    birth = (ctypes.c_long * 2)(*divmod(birth_time, 1_000_000_000))
    checked(LIBC.setattrlist(os.fsencode(path), ctypes.byref(attrs), ctypes.byref(birth),
                            ctypes.c_size_t(ctypes.sizeof(birth)), NOFOLLOW))
    os.utime(path, ns=(TIME, modified), follow_symlinks=False)


def birth_time_ns(path):
    attrs = AttrList(bitmapcount=5, common=CRTIME)
    # getattrlist aligns attributes on 4-byte boundaries after the byte count.
    value = ctypes.create_string_buffer(20)
    checked(LIBC.getattrlist(os.fsencode(path), ctypes.byref(attrs), value, ctypes.sizeof(value), NOFOLLOW))
    seconds, nanoseconds = struct.unpack_from("=qq", value, 4)
    return seconds * 1_000_000_000 + nanoseconds


def tree(root, native):
    root.mkdir()
    (root / "dir").mkdir()
    (root / "dir" / "data").write_bytes(b"identical data")
    (root / "link").symlink_to("../no-such-target")
    (root / "file").write_bytes(b"first data fork")
    (root / "missing-fork").write_bytes(b"other data fork")
    (root / "missing-acl").write_bytes(b"permissions")
    for first, second in [("a", "b"), ("c", "d")]:
        (root / first).write_bytes(b"linked data")
        os.link(root / first, root / second)
    native.set_xattr(root / "file", FINDER_INFO, b"TEXTttxt" + bytes(24))
    native.set_xattr(root / "file", RESOURCE_FORK, FORK)
    native.set_xattr(root / "file", TEST_ATTR, b"first value")
    native.set_xattr(root / "missing-fork", RESOURCE_FORK, b"nonempty fork")
    for name in ("file", "missing-acl"):
        chmod_ace(root / name, 0, "everyone allow read")
        chmod_ace(root / name, 1, "everyone deny writesecurity")
    for path in root.rglob("*"):
        times(path)
    times(root)


def compare(cli, source, destination, status):
    result = subprocess.run([cli, "compare", source, destination], text=True,
                            capture_output=True, timeout=30)
    assert result.returncode == status, (result.args, result.returncode, result.stdout, result.stderr)
    return result.stdout


def exercise(cli, work):
    os.chown(work, -1, os.getgid())
    source, destination = work / "original", work / "copy"
    native = NativeMetadata()
    tree(source, native)
    tree(destination, native)
    expected = compare(cli, source, destination, 0)
    report = subprocess.run([cli, "--gui", "archive", "check-source", source],
                            capture_output=True, check=True, timeout=30)
    summary = json.loads(report.stdout)
    assert summary["ownershipEnabled"] and summary["aclReadable"], summary
    assert summary["nativeACLs"] == 2 and summary["largeResourceForks"] == 1, summary
    assert summary["unchecked"] == 0, summary
    direct = subprocess.run([cli, "archive", "check-source", source], capture_output=True, text=True)
    assert direct.returncode == 1 and '"file"\tnative ACL' in direct.stdout, direct
    clean = work / "plain"
    clean.mkdir()
    (clean / "only-data").write_bytes(b"copy")
    subprocess.run([cli, "archive", "check-source", clean], check=True, timeout=30)
    entry = clean / "only-data"
    native.set_xattr(entry, TEST_ATTR, b"small custom metadata")
    result = subprocess.run([cli, "archive", "check-source", clean], capture_output=True, text=True, timeout=30)
    assert result.returncode == 1 and '"only-data"\textended attribute "org.openzfs.test" has no native storage' in result.stdout, result
    result = subprocess.run([cli, "--gui", "archive", "check-source", clean],
                            capture_output=True, check=True, timeout=30)
    summary = json.loads(result.stdout)
    assert summary["nonNativeExtendedAttributes"] == 1 and summary["largeExtendedAttributes"] == 0, summary
    assert summary["examples"] == ['"only-data"'], summary
    checked(LIBC.removexattr(os.fsencode(entry), TEST_ATTR, NOFOLLOW))
    comment = b"com.apple.metadata:kMDItemFinderComment"
    keywords = b"com.apple.metadata:kMDItemKeywords"
    native.set_xattr(entry, comment, b"c" * 32768)
    native.set_xattr(entry, keywords, b"k" * 32768)
    result = subprocess.run([cli, "--gui", "archive", "check-source", clean],
                            capture_output=True, check=True, timeout=30)
    summary = json.loads(result.stdout)
    assert (summary["nonNativeExtendedAttributes"], summary["largeExtendedAttributes"],
            summary["oversizedNativeAttributeSets"]) == (0, 0, 1), summary
    checked(LIBC.removexattr(os.fsencode(entry), comment, NOFOLLOW))
    checked(LIBC.removexattr(os.fsencode(entry), keywords, NOFOLLOW))
    native.set_xattr(entry, comment, b"c" * 65470)
    result = subprocess.run([cli, "--gui", "archive", "check-source", clean],
                            capture_output=True, check=True, timeout=30)
    summary = json.loads(result.stdout)
    assert (summary["largeExtendedAttributes"], summary["oversizedNativeAttributeSets"]) == (0, 1), summary
    checked(LIBC.removexattr(os.fsencode(entry), comment, NOFOLLOW))
    os.mkfifo(clean / "pipe")
    result = subprocess.run([cli, "--gui", "archive", "check-source", clean],
                            capture_output=True, check=True, timeout=30)
    summary = json.loads(result.stdout)
    assert (summary["specialFiles"], summary["unchecked"]) == (1, 0), summary
    (clean / "pipe").unlink()
    for length in (262143, 262144):
        native.set_xattr(clean / "only-data", RESOURCE_FORK, b"r" * length)
        result = subprocess.run([cli, "archive", "check-source", clean], capture_output=True, text=True)
        assert result.returncode == int(length == 262144), (length, result)
    (clean / "external-link").symlink_to(source)
    limited = subprocess.run([cli, "--gui", "archive", "check-source", clean],
                             capture_output=True, check=True, timeout=30)
    summary = json.loads(limited.stdout)
    assert summary["entries"] == 3 and summary["nativeACLs"] == 0, summary
    entry.chmod(0o4755)
    os.chflags(entry, stat.UF_OPAQUE)
    native.set_xattr(entry, comment, b"x" * 65537)
    result = subprocess.run([cli, "--gui", "archive", "check-source", clean],
                            capture_output=True, check=True, timeout=30)
    summary = json.loads(result.stdout)
    assert (summary["specialModes"], summary["limitedFlags"], summary["largeExtendedAttributes"]) == (1, 1, 1), summary
    clean.chmod(0o000)
    try:
        assert subprocess.run([cli, "archive", "check-source", clean], capture_output=True).returncode != 0
    finally:
        clean.chmod(0o700)
    assert "0 issue(s)" in expected, expected

    # Compare corresponding aliases even when the link count on each path is unchanged.
    (destination / "b").unlink()
    (destination / "c").unlink()
    os.link(destination / "d", destination / "b")
    os.link(destination / "a", destination / "c")
    (destination / "file").write_bytes(b"other data fork")
    native.set_xattr(destination / "file", FINDER_INFO, b"BINAtxtt" + bytes(24))
    native.set_xattr(destination / "file", RESOURCE_FORK, FORK[:-1] + b"!")
    native.set_xattr(destination / "file", TEST_ATTR, b"other value")
    (destination / "file").chmod(0o640)
    os.chflags(destination / "file", stat.UF_NODUMP)
    times(destination / "file", birth_time=TIME + 1, modified=TIME + 2)
    subprocess.run(["/bin/chmod", "-N", destination / "file", destination / "missing-acl"], check=True)
    chmod_ace(destination / "file", 0, "everyone deny writesecurity")
    chmod_ace(destination / "file", 1, "everyone allow read")
    checked(LIBC.removexattr(os.fsencode(destination / "missing-fork"), RESOURCE_FORK, NOFOLLOW))
    (destination / "link").unlink()
    (destination / "link").symlink_to("../other-missing-target")
    times(destination / "link")
    (source / "source-only").mkdir()
    (source / "source-only" / "file").touch()
    (destination / "line\nbreak").touch()
    for root in (source, destination):
        os.mkfifo(root / "pipe")
        (root / "unreadable").mkdir(mode=0o000)

    try:
        output = compare(cli, source, destination, 1)
        for marker in (
            'different\t"b"\thard-link topology',
            'different\t"file"\tACL',
            'different\t"file"\tPOSIX mode (octal)',
            'different\t"file"\tBSD flags (hex)',
            'different\t"file"\tmodification time',
            'different\t"file"\tcreation time',
            'different\t"file"\t"com.apple.FinderInfo"',
            'different\t"file"\t"org.openzfs.test"',
            'different\t"file"\tcom.apple.ResourceFork\tbytes differ in block starting at 2097152',
            'different\t"file"\tdata fork',
            'different\t"link"\tsymlink target',
            'missing\t"missing-acl"\tACL\tdestination',
            'missing\t"missing-fork"\tcom.apple.ResourceFork\tdestination',
            'missing\t"source-only"\tentry (including any descendants)\tdestination',
            'missing\t"line\\nbreak"\tentry (including any descendants)\tsource',
            'unsupported\t"pipe"\tentry type',
            'error\t"unreadable"\tdirectory and its descendants\tsource:',
            'error\t"unreadable"\tdirectory and its descendants\tdestination:',
        ):
            assert marker in output, (marker, output)
    finally:
        for root in (source, destination):
            (root / "unreadable").chmod(0o700)

    assert "non-overlapping" in compare(cli, source, source / "dir", 1)
    assert "non-overlapping" in compare(cli, source, source, 1)
    (work / "symlink-root").symlink_to(source)
    assert "open root" in compare(cli, work / "symlink-root", destination, 1)
    assert "open root" in compare(cli, work / "symlink-root" / "dir", destination, 1)
    assert 'missing\t"."\tentry\tsource:' in compare(cli, work / "absent", destination, 1)
    usage = subprocess.run([cli, "compare", source], text=True, capture_output=True, timeout=30)
    assert usage.returncode == 2 and "Usage:" in usage.stdout, usage


if __name__ == "__main__":
    if len(sys.argv) != 2 or os.geteuid() == 0:
        raise SystemExit("Usage: test_mac_metadata_compare.py /path/to/zfs-fskit (as ordinary user)")
    with tempfile.TemporaryDirectory(prefix="fskit-compare-") as directory:
        exercise(Path(sys.argv[1]).resolve(), Path(directory).resolve())
    print("local metadata comparison passed")
