#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Verify a cleanly exported signed scale fixture with released Linux OpenZFS."""

import argparse
import codecs
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import ctypes
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import resource
import select
import shutil
import stat
import subprocess
import sys
import tempfile
from threading import Lock
import time

from scale_workload import (APPLEDOUBLE, APP_SIZE, FINDER_INFO, file_metadata, require,
                            resource_fork, workload)


MIB = 1 << 20
MEMBERS = tuple(f"{slot}.img" for slot in range(1, 5))
GUEST_IDLE_TIMEOUT = 600
PROGRESS_INTERVAL = 30
PROGRESS_PREFIX = "Scale recovery progress: "
GUEST_INIT = """#!/bin/sh
set -eu
export PATH=/sbin:/bin:/usr/sbin:/usr/bin
export LC_ALL=C
finish() {
    code=$?
    printf '\\nGuest exit status: %s\\n' "$code"
    poweroff -f
}
trap finish EXIT
echo "Scale recovery progress: guest init started"
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev
mkdir -p /members /tmp /run
depmod -a
modprobe virtiofs
modprobe zfs zfs_arc_max=536870912
uname -r
mount -t virtiofs -o ro fskit-members /members
echo "Scale recovery progress: Linux modules and member share ready"
python3 -B /scale-recovery/test_upstream_scale_recovery.py verify{metadata_option}
umount /members
"""


def checkpoint(directory):
    fd = os.open(directory / "checkpoint.json", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd) as stream:
        require(stat.S_ISREG(os.fstat(fd).st_mode), "Invalid checkpoint file type")
        state = json.load(stream)
    require(state["format"] == 1 and re.fullmatch(r"fskit_smoke_[0-9a-f]{24}", state["pool"]) and
            type(state["guid"]) is int and state["guid"] > 0, "Invalid scale fixture identity")
    config = state["config"]
    plan = list(workload(config["logical_bytes"], config["objects"], config["waves"],
                         config["finder_percent"], config["rsync_jobs"]))
    require(state["pending"] is None and len(state["waves"]) == len(plan),
            "The fixture needs a complete checkpoint with no pending wave")
    for index, (row, branches) in enumerate(zip(state["waves"], plan)):
        require(row["wave"] == index and row["manifests"].keys() == {b.name for b in branches},
                f"Wrong manifest inventory in checkpoint wave {index}")
    return state, plan


def run(*args):
    return subprocess.run(args, check=True, text=True, stdout=subprocess.PIPE, timeout=120).stdout


def require_readonly(directory):
    require(os.path.ismount(directory) and os.statvfs(directory).f_flag & os.ST_RDONLY,
            f"Expected a read-only mount at {directory}")
    probe = directory / "linux-recovery-write-probe"
    try:
        fd = os.open(probe, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    except OSError as error:
        require(error.errno == errno.EROFS, f"Unexpected write rejection on {directory}: {error}")
    else:
        os.close(fd)
        raise RuntimeError(f"Read-only mount accepted a write at {probe}")
    print(f"Read-only mount at {directory} rejected a write with EROFS", flush=True)


def listing(directory, expected, *, sidecars=False, root=False):
    actual = {entry.name for entry in directory.iterdir()}
    require(expected <= actual, f"Missing entries in {directory}: {sorted(expected - actual)[:5]}")
    extras = actual - expected
    if root and ".zfs" in extras:
        require(stat.S_ISDIR((directory / ".zfs").lstat().st_mode), "Invalid .zfs directory")
        extras.remove(".zfs")
    for name in extras:
        path = directory / name
        require(sidecars and stat.S_ISREG(path.lstat().st_mode), f"Unexpected entry {path}")
        if name != ".DS_Store":
            require(name.startswith("._") and name[2:] in expected, f"Unexpected file {path}")
            with path.open("rb") as stream:
                require(stream.read(len(APPLEDOUBLE)) == APPLEDOUBLE, f"Invalid AppleDouble file {path}")
    return len(extras)


def read_file(path, size):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb", buffering=0) as stream:
        info = os.fstat(fd)
        require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_size == size,
                f"Wrong type, link count or size for {path}")
        return hashlib.file_digest(stream, "sha256").digest(), info


def mac_xattr(path, name, expected):
    try:
        value = os.getxattr(path, f"user.macos:com.apple.{name}", follow_symlinks=False)
    except OSError as error:
        if error.errno in (errno.ENODATA, errno.EOPNOTSUPP):
            return 0
        raise
    require(value == expected, f"Unexpected {name} bytes at {path}")
    return 1


def verify_branch(root, metadata, row, branch, seed, progress):
    directory = root / branch.name
    require(stat.S_ISDIR(directory.lstat().st_mode), f"Expected a directory at {directory}")
    extras = listing(directory, {name for name, _ in branch.entries()}, sidecars=True)
    logical = files = 0
    mode_differences = mtime_differences = 0
    finder_info = fork = 0
    manifest_path = metadata / f"{branch.name}.sha256"
    with manifest_path.open("rb") as manifest:
        require(hashlib.file_digest(manifest, "sha256").hexdigest() == row["manifests"][branch.name],
                f"Wrong digest for {manifest_path}")
        manifest.seek(0)
        for group, entries in branch.entries():
            folder = directory / group
            require(stat.S_ISDIR(folder.lstat().st_mode), f"Expected a directory at {folder}")
            extras += listing(folder, {name for name, _, _ in entries}, sidecars=True)
            for name, index, size in entries:
                path = folder / name
                actual, info = read_file(path, size)
                require(actual == manifest.read(32), f"Wrong SHA-256 for {path}")
                mode, stamp = file_metadata(branch.index, index)
                mode_differences += stat.S_IMODE(info.st_mode) != mode
                mtime_differences += info.st_mtime_ns != stamp * 10**9
                if index == 0:
                    finder_info = mac_xattr(path, "FinderInfo", FINDER_INFO)
                    fork = mac_xattr(path, "ResourceFork", resource_fork(seed, branch.index))
                logical += size
                files += 1
                progress(row["wave"], branch.name, logical)
        require(not manifest.read(1), f"Trailing SHA-256 records in {manifest_path}")
    require((logical, files) == (branch.logical, branch.files), f"Wrong inventory in {directory}")
    return (logical, files, branch.directories + 1, extras, mode_differences, mtime_differences,
            finder_info, fork)


def verify_tree(root, metadata, state, plan):
    saves = root / "app-saves"
    sidecars = listing(root, {b.name for branches in plan for b in branches} | {saves.name},
                       sidecars=True, root=True)
    require(stat.S_ISDIR(saves.lstat().st_mode), "Expected the app-saves directory")
    listing(saves, {f"save-{row['wave']:05d}.bin" for row in state["waves"]})
    totals = [0] * 8
    modes_by_copy = {"finder": 0, "rsync": 0}
    start = last_report = time.monotonic()
    report_lock = Lock()

    def progress(wave, branch, verified_bytes):
        nonlocal last_report
        if time.monotonic() - last_report < PROGRESS_INTERVAL:
            return
        with report_lock:
            now = time.monotonic()
            if now - last_report >= PROGRESS_INTERVAL:
                print(f"{PROGRESS_PREFIX}wave {wave}, {branch}, {verified_bytes} branch bytes verified",
                      flush=True)
                last_report = now

    with ThreadPoolExecutor(max_workers=4) as readers:
        for row, branches in zip(state["waves"], plan):
            saved = saves / f"save-{row['wave']:05d}.bin"
            actual, _ = read_file(saved, APP_SIZE)
            require(actual.hex() == row["app_sha256"], f"Wrong SHA-256 for {saved}")
            results = readers.map(lambda branch: verify_branch(root, metadata, row, branch,
                                                               state["config"]["seed"], progress), branches)
            for branch, result in zip(branches, results):
                modes_by_copy["finder" if branch.finder else "rsync"] += result[4]
                totals = [total + count for total, count in zip(totals, result)]
            print(json.dumps(dict(phase="verified-wave", wave=row["wave"], bytes_verified=totals[0],
                                  objects_verified=totals[1] + totals[2])), flush=True)
    (logical, files, directories, branch_sidecars, mode_differences, mtime_differences,
     finder_info, forks) = totals
    require((logical, files + directories) == (state["config"]["logical_bytes"], state["config"]["objects"]),
            "Complete inventory differs from the checkpoint")
    branches_probed = sum(map(len, plan))
    print(json.dumps(dict(phase="verified-content", bytes_verified=logical, files_verified=files,
                          directories_verified=directories, final_app_saves=len(plan),
                          accepted_metadata_files=sidecars + branch_sidecars,
                          mode_differences=mode_differences, mtime_differences=mtime_differences,
                          mode_differences_by_copy=modes_by_copy,
                          finder_info_verified=finder_info, resource_forks_verified=forks,
                          branches_probed=branches_probed,
                          verifier_peak_rss_kib=resource.getrusage(resource.RUSAGE_SELF).ru_maxrss,
                          seconds=round(time.monotonic() - start, 3))), flush=True)
    require(finder_info == forks == branches_probed,
            f"Missing native macOS metadata: FinderInfo {finder_info}/{branches_probed}, "
            f"resource forks {forks}/{branches_probed}")
    return mode_differences, mtime_differences


def verify_guest(allow_metadata_differences):
    require(sys.platform == "linux" and os.geteuid() == 0, "Run inside a disposable Linux guest")
    metadata = Path(__file__).parent
    state, plan = checkpoint(metadata)
    share = Path("/members")
    require_readonly(share)
    listing(share, set(MEMBERS))
    require(not run("zpool", "list", "-H", "-o", "name").strip(), "Guest already has an imported pool")
    print(run("zfs", "version"), end="", flush=True)
    guid = str(state["guid"])
    image_size = state["config"]["member_mib"] * MIB
    paths = [share / name for name in MEMBERS]
    leaves = set()
    for image in paths:
        info = image.lstat()
        require(stat.S_ISREG(info.st_mode) and info.st_size == image_size, f"Wrong member file {image}")
        labels = run("zdb", "-l", image)
        require(set(re.findall(r"(?m)^    pool_guid: ([0-9]+)$", labels)) == {guid} and
                set(re.findall(r"(?m)^    state: ([0-9]+)$", labels)) == {"1"},
                f"{image} must have exported labels for the expected pool")
        member_guid = set(re.findall(r"(?m)^    guid: ([1-9][0-9]*)$", labels))
        require(len(member_guid) == 1 and not (member_guid & leaves), f"Invalid vdev GUID at {image}")
        leaves.update(member_guid)
        print(f"Verified exported labels for pool {guid}, {image}, vdev {next(iter(member_guid))}", flush=True)
    pool = state["pool"]
    with tempfile.TemporaryDirectory(prefix="fskit-scale-linux.") as temporary:
        run("zpool", "import", "-N", "-R", temporary, "-o", "readonly=on",
            *(option for image in paths for option in ("-d", image)), guid)
        try:
            for prop, expected in (("readonly", "on"), ("guid", guid)):
                require(run("zpool", "get", "-H", "-o", "value", prop, pool).strip() == expected,
                        f"Unexpected pool property {prop}")
            run("zfs", "mount", "-o", "ro", pool)
            root = Path(run("zfs", "get", "-H", "-o", "value", "mountpoint", pool).strip())
            require(root.is_relative_to(Path(temporary)), "Unexpected mount path")
            require_readonly(root)
            print(f"{PROGRESS_PREFIX}pool mounted; verifying payload", flush=True)
            differences = verify_tree(root, metadata, state, plan)
            status = run("zpool", "status", "-P", pool)
            print(status, end="", flush=True)
            require(re.search(r"(?m)^\s*state: ONLINE$", status) and
                    "errors: No known data errors" in status, "Pool reported recovery errors")
            for path in ("raidz1-0", *map(str, paths)):
                require(re.search(rf"(?m)^\s*{re.escape(path)}\s+ONLINE\s+0\s+0\s+0$", status),
                        f"Wrong state or recovery errors for {path}")
            require(allow_metadata_differences or not any(differences),
                    "POSIX mode or mtime differs from the fixture plan")
        finally:
            run("zpool", "export", pool)
    print("Independent OpenZFS scale readback passed", flush=True)


def identity(info):
    return (info.st_dev, info.st_ino, info.st_size, info.st_mode, info.st_nlink,
            info.st_mtime_ns, info.st_ctime_ns, info.st_blocks)


def digest_fd(fd):
    with os.fdopen(os.dup(fd), "rb") as stream:
        stream.seek(0)
        return hashlib.file_digest(stream, "sha256").hexdigest()


def clone_members(fixture, share, state, stack, hash_members):
    libc = ctypes.CDLL(None, use_errno=True)
    clone = libc.fclonefileat
    clone.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_char_p, ctypes.c_int]
    clone.restype = ctypes.c_int
    destination = os.open(share, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    stack.callback(os.close, destination)
    expected_size = state["config"]["member_mib"] * MIB
    sources = []
    started = time.monotonic()
    for name, pair in zip(MEMBERS, state["members"], strict=True):
        fd = os.open(fixture / name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        stack.callback(os.close, fd)
        info = os.fstat(fd)
        require(stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid() and
                info.st_mode & 0o077 == 0 and info.st_nlink == 1 and
                (info.st_dev, info.st_ino) == tuple(pair) and info.st_size == expected_size,
                f"Wrong source fixture identity for {name}")
        require(info.st_dev == os.fstat(destination).st_dev, "Use a work directory on the fixture volume")
        if clone(fd, destination, os.fsencode(name), 0) != 0:
            code = ctypes.get_errno()
            raise OSError(code, os.strerror(code), str(share / name))
        copy = (share / name).lstat()
        require(stat.S_ISREG(copy.st_mode) and copy.st_dev == info.st_dev and
                copy.st_ino != info.st_ino and copy.st_size == info.st_size,
                f"APFS clone has unexpected identity for {name}")
        sources.append((name, fd, identity(info)))
    listing(share, set(MEMBERS))
    print(f"Cloned four members on APFS in {time.monotonic() - started:.3f}s, "
          f"{expected_size * len(sources)} logical bytes", flush=True)
    digests = {}
    if hash_members:
        for name, fd, _ in sources:
            digest = digest_fd(fd)
            with (share / name).open("rb") as image:
                require(hashlib.file_digest(image, "sha256").hexdigest() == digest, f"Wrong clone SHA-256 for {name}")
            digests[name] = digest
    return sources, digests


def build_guest(work, fixture, plan, initramfs, allow_metadata_differences):
    source = Path(__file__).parent
    runner = work / "upstream_scale_vm"
    entitlement = work / "virtualization.plist"
    entitlement.write_bytes(plistlib.dumps({"com.apple.security.virtualization": True}))
    subprocess.run(["swiftc", source / "upstream_scale_vm.swift", "-o", runner], check=True)
    subprocess.run(["codesign", "-s", "-", "--entitlements", entitlement, runner], check=True)

    overlay = work / "overlay"
    metadata = overlay / "scale-recovery"
    metadata.mkdir(parents=True)
    init = overlay / "init"
    option = " --allow-metadata-differences" if allow_metadata_differences else ""
    init.write_text(GUEST_INIT.replace("{metadata_option}", option))
    init.chmod(0o700)
    for name in (Path(__file__).name, "scale_workload.py"):
        shutil.copyfile(source / name, metadata / name)
    for name in ("checkpoint.json", *(f"{b.name}.sha256" for branches in plan for b in branches)):
        with os.fdopen(os.open(fixture / name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as data:
            require(stat.S_ISREG(os.fstat(data.fileno()).st_mode), f"Invalid fixture metadata file {name}")
            with (metadata / name).open("xb") as staged:
                shutil.copyfileobj(data, staged, MIB)
    ramdisk = work / "initramfs.gz"
    with ramdisk.open("xb") as staged, initramfs.open("rb") as base:
        shutil.copyfileobj(base, staged, MIB)
        entries = ["init", "scale-recovery", *(str(path.relative_to(overlay)) for path in metadata.iterdir())]
        subprocess.run(["cpio", "-o", "--format", "newc", "--owner", "0:0", "-z"], cwd=overlay,
                       input=("\n".join(entries) + "\n").encode(), stdout=staged, check=True)
    return runner, ramdisk


def boot_guest(runner, kernel, ramdisk, share, log, *, idle_timeout=GUEST_IDLE_TIMEOUT):
    with log.open("xb") as output, subprocess.Popen([runner, kernel, ramdisk, share],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as guest:
        accepted = stopped = False
        success = b"Independent OpenZFS scale readback passed"
        shutdown = b"Guest exit status: 0"
        progress_markers = (PROGRESS_PREFIX.encode(), b"Verified exported labels for pool ",
                            b'{"phase": "verified-wave",', b'{"phase": "verified-content",')
        deadline = time.monotonic() + idle_timeout
        pending = b""
        decoder = codecs.getincrementaldecoder("utf-8")(errors="replace")
        try:
            while True:
                remaining = deadline - time.monotonic()
                if remaining <= 0 or not select.select([guest.stdout], [], [], remaining)[0]:
                    message = f"Guest made no progress for {idle_timeout:g}s. See {log}"
                    output.write(f"\nHost watchdog: {message}\n".encode())
                    raise TimeoutError(message)
                chunk = os.read(guest.stdout.fileno(), 64 * 1024)
                if not chunk:
                    print(decoder.decode(b"", final=True), end="", flush=True)
                    break
                output.write(chunk)
                output.flush()
                print(decoder.decode(chunk), end="", flush=True)
                *lines, pending = (pending + chunk).split(b"\n")
                pending = pending[-4096:]
                for line in lines:
                    line = line.rstrip()
                    accepted |= line == success
                    stopped |= line == shutdown
                    if line.startswith(progress_markers) or line in (success, shutdown):
                        deadline = time.monotonic() + idle_timeout
            require(guest.wait(timeout=30) == 0 and accepted and stopped, f"Guest verification failed. See {log}")
        finally:
            if guest.poll() is None:
                guest.kill()
                guest.wait(timeout=10)


def verify_host(fixture, kernel, initramfs, base, hash_members, allow_metadata_differences):
    require(sys.platform == "darwin" and os.getuid() == os.geteuid() != 0,
            "Run as an ordinary macOS user")
    os.umask(0o077)
    fixture = fixture.resolve(strict=True)
    kernel = kernel.resolve(strict=True)
    initramfs = initramfs.resolve(strict=True)
    base = base.resolve(strict=True)
    info = fixture.lstat()
    require(fixture.name.startswith("signed-mount-") and stat.S_ISDIR(info.st_mode) and
            info.st_uid == os.geteuid() and info.st_mode & 0o077 == 0,
            "Supply a private signed scale fixture directory")
    work = Path(tempfile.mkdtemp(prefix="linux-scale-readback.", dir=base))
    print(f"Evidence directory {work}", flush=True)
    with ExitStack() as stack:
        lock = os.open(fixture / "controller.lock", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        stack.callback(os.close, lock)
        info = os.fstat(lock)
        require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_uid == os.geteuid(),
                "Invalid fixture controller lock")
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        state, plan = checkpoint(fixture)
        clones = tempfile.TemporaryDirectory(prefix="members.", dir=work)
        share = Path(stack.enter_context(clones))
        sources, digests = clone_members(fixture, share, state, stack, hash_members)
        log = work / "guest.log"
        try:
            runner, ramdisk = build_guest(work, fixture, plan, initramfs, allow_metadata_differences)
            boot_guest(runner, kernel, ramdisk, share, log)
        finally:
            clones.cleanup()
            unchanged = {}
            for name, fd, original in sources:
                require(identity(os.fstat(fd)) == identity((fixture / name).lstat()) == original,
                        f"Source metadata changed for {name}")
                if hash_members:
                    require(digest_fd(fd) == digests[name], f"Source SHA-256 changed for {name}")
                unchanged[name] = {"device": original[0], "inode": original[1], "size": original[2],
                                   "mtime_ns": original[5], "ctime_ns": original[6],
                                   "sha256": digests.get(name)}
            (work / "source-images.json").write_text(json.dumps(unchanged, indent=2) + "\n")
            print("Source member identities, sizes and timestamps remained unchanged", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="operation", required=True)
    host = commands.add_parser("run", help="clone an exported fixture and launch the Linux verifier")
    host.add_argument("fixture", type=Path)
    host.add_argument("kernel", type=Path)
    host.add_argument("initramfs", type=Path)
    host.add_argument("--work-dir", type=Path, default=Path.cwd() / ".local-build")
    host.add_argument("--hash-members", action="store_true", help="also stream full SHA-256 of every source image")
    guest = commands.add_parser("verify", help="verify the read-only fixture inside the Linux guest")
    for command in (host, guest):
        command.add_argument("--allow-metadata-differences", action="store_true",
                             help="report mode or mtime differences while validating older builds")
    args = parser.parse_args()
    if args.operation == "verify":
        verify_guest(args.allow_metadata_differences)
    else:
        verify_host(args.fixture, args.kernel, args.initramfs, args.work_dir, args.hash_members,
                    args.allow_metadata_differences)


if __name__ == "__main__":
    main()
