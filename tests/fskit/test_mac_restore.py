#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Restore macOS files after service loss and file-vdev replacement.

Run from the configured build directory with the regular FSKit lab binaries
built. The test only uses new files and private sockets under .local-build.
"""

from functools import partial
import hashlib
import os
from pathlib import Path
import random
import re
import shutil
import signal
import stat
import subprocess
import tempfile
import uuid

from soak_batch import check_status, run_command, serve
from test_mac_metadata import (FINDER_INFO, MAX_FORK, RESOURCE_FORK,
                               NativeMetadata, chmod_ace)
from test_powercut import (MIB, TIMEOUT, UNIX_PATH_MAX, make_payload, require,
                           sha256, start_process, wait_for_log)


IMAGE_MIB = "96"


def store_fixtures(work, native, files):
    finder = b"TEXTttxt" + bytes(24)
    fork = random.Random(2442).randbytes(MAX_FORK)
    fixtures = (
        ("all-metadata", 9 * MIB + 137, finder, fork, True),
        ("finder-only", 0, finder, None, False),
        ("fork-only", 4097, None, b"resource\x00fork\xff", False),
        ("acl-only", 131073, None, None, True),
        ("plain", 1, None, None, False),
    )
    expected = {}
    for seed, (name, size, finder_info, resource_fork, has_acl) in enumerate(fixtures):
        source = work / name
        make_payload(source, size, seed)
        if finder_info is not None:
            native.set_xattr(source, FINDER_INFO, finder_info)
        if resource_fork is not None:
            native.set_xattr(source, RESOURCE_FORK, resource_fork)
        if has_acl:
            chmod_ace(source, 0, "everyone deny execute")
            chmod_ace(source, 1, "everyone allow read,readextattr")
        acl = native.acl(source)
        require((acl is not None) == has_acl, f"{name}: unexpected source ACL")
        require(native.xattr(source, FINDER_INFO) == finder_info and
                native.xattr(source, RESOURCE_FORK) == resource_fork,
                f"{name}: unexpected source xattrs")

        expected[name] = (size, sha256(source), finder_info, resource_fork, acl)
        files("put-mac", source, name)
        source.unlink()
    return expected


def verify_restore(destination, native, expected):
    size, checksum, finder_info, fork, acl = expected
    attrs = destination.lstat()
    require(stat.S_ISREG(attrs.st_mode) and stat.S_IMODE(attrs.st_mode) == 0o600,
            f"{destination.name}: expected a regular file with mode 0600")
    require(attrs.st_size == size and sha256(destination) == checksum,
            f"{destination.name}: data fork size or SHA-256 mismatch")
    require(native.xattr(destination, FINDER_INFO) == finder_info,
            f"{destination.name}: FinderInfo mismatch")
    require(native.xattr(destination, RESOURCE_FORK) == fork,
            f"{destination.name}: resource fork mismatch")
    require(native.acl(destination) == acl, f"{destination.name}: native ACL mismatch")
    fork_summary = "absent" if fork is None else (
        f"{len(fork)} bytes SHA-256={hashlib.sha256(fork).hexdigest()}")
    print(f"{destination.name}: {size} bytes SHA-256={checksum} "
          f"FinderInfo={finder_info.hex() if finder_info else 'absent'} "
          f"resource fork={fork_summary} ACL={'absent' if acl is None else 'matched'}",
          flush=True)


def verify_manifest(destination, native, expected, files):
    destination.mkdir(mode=0o700)
    inheriting = destination / "inheriting"
    inheriting.mkdir(mode=0o700)
    chmod_ace(inheriting, 0,
              "everyone allow write,writeextattr,file_inherit,directory_inherit")
    probe = inheriting / "probe"
    probe.touch()
    require(native.acl(probe) is not None, "Destination ACL inheritance is inactive")

    listing = files("ls").decode("ascii").splitlines()
    require(sorted(listing) == sorted(expected), f"Unexpected pool listing: {listing}")
    for name, metadata in expected.items():
        target = inheriting / name
        files("get-mac", name, target)
        verify_restore(target, native, metadata)

    plain = destination / "plain-download"
    files("get", "all-metadata", plain)
    size, checksum, *_ = expected["all-metadata"]
    verify_restore(plain, native, (size, checksum, None, None, None))


def exercise(build, work):
    for name in ("zfs-fskit-pool", "zfs-fskit-files"):
        candidate = build / name
        require(stat.S_ISREG(candidate.lstat().st_mode),
                f"Expected a regular lab executable at {candidate}")
        binary = work / name
        shutil.copyfile(candidate, binary)
        binary.chmod(0o500)
        print(f"{name} SHA-256={sha256(binary)}", flush=True)

    pool_tool = work / "zfs-fskit-pool"
    files_tool = work / "zfs-fskit-files"
    pool = "fskit_mac_restore_" + uuid.uuid4().hex[:16]
    images = [work / f"vdev-{index}.img" for index in range(4)]
    upload_socket = work / "u"
    require(len(os.fsencode(upload_socket)) <= UNIX_PATH_MAX, "Socket path too long")
    env = {key: value for key, value in os.environ.items()
           if not key.startswith(("DYLD_", "ZFS_", "ZPOOL_", "FSKIT_"))}
    upload_env = {**env, "ZFS_FSKIT_SOCKET": str(upload_socket)}

    def pool_command(operation, *extra):
        return [pool_tool, operation, pool, *images, *extra]

    def files(client_env, operation, *args):
        return run_command([files_tool, operation, pool, *args], client_env)

    def restore(phase, socket_name):
        endpoint = work / socket_name
        client_env = {**env, "ZFS_FSKIT_SOCKET": str(endpoint)}
        print(f"Restoring after {phase}", flush=True)
        with serve(pool_command("serve-ro"), client_env, endpoint, work / f"{phase}.log"):
            verify_manifest(work / phase, native, expected, partial(files, client_env))

    native = NativeMetadata()
    run_command(pool_command("create-sized", IMAGE_MIB), env, timeout=90)
    original_identity = run_command(pool_command("status"), env).splitlines()[0]
    upload_log = work / "upload.log"
    with start_process(pool_command("serve"), upload_env, upload_log) as service:
        wait_for_log(service, upload_log, rf"^Serving zfs://localhost/{pool}$")
        expected = store_fixtures(work, native, partial(files, upload_env))
        service.kill()
        require(service.wait(timeout=TIMEOUT) == -signal.SIGKILL, upload_log.read_text())
    print(f"Stopped pool service with SIGKILL after {len(expected)} acknowledged uploads",
          flush=True)

    before = [sha256(image) for image in images]
    restore("service-crash", "c")
    require([sha256(image) for image in images] == before,
            "Read-only restore changed a file-vdev before replacement")
    print("All four file-vdev SHA-256 digests unchanged across read-only restore",
          flush=True)

    missing_slot = 2
    lost = images[missing_slot]
    lost.unlink()
    replacement = work / "replacement.img"
    images[missing_slot] = "-"
    run_command(pool_command("recover-sized", replacement, IMAGE_MIB), env, timeout=90)
    images[missing_slot] = replacement
    status = run_command(pool_command("status"), env)
    require(status.splitlines()[0] == original_identity, "Pool identity changed")
    resilver = re.search(rb"^scan resilver finished errors=0 processed=[1-9][0-9]*$",
                         status, re.MULTILINE)
    require(resilver is not None, status.decode())
    print(f"Recovered RAIDZ1 with replacement for image {missing_slot + 1}", flush=True)
    print(resilver[0].decode("ascii"), flush=True)

    run_command(pool_command("scrub"), env, timeout=90)
    status = run_command(pool_command("status"), env)
    check_status(status, pool, images)
    require(status.splitlines()[0] == original_identity, "Pool identity changed")
    print(status.decode(), end="", flush=True)
    restore("member-recovery", "r")


def main():
    require(os.getuid() == os.geteuid() != 0, "Run as an ordinary user")
    os.umask(0o077)
    build = Path.cwd()
    root = build / ".local-build"
    root.mkdir(mode=0o700, exist_ok=True)
    require(not root.is_symlink() and root.stat().st_uid == os.getuid(),
            "Run in the build directory with an owned .local-build")
    with tempfile.TemporaryDirectory(prefix="mr.", dir=root) as work:
        subprocess.run(["/bin/chmod", "-N", work], check=True)
        exercise(build, Path(work))
    print("macOS restore after file-vdev recovery passed")


if __name__ == "__main__":
    main()
