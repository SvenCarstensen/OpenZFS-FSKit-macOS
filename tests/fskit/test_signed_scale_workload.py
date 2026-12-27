#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Copy a bounded-stage synthetic workload to a disposable signed Lab pool."""

import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager, ExitStack, suppress
import ctypes
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time

from scale_workload import APPLEDOUBLE, APP_SIZE, STAGING_LIMIT, file_metadata, workload
from test_signed_archive import ScopedMountTable, digest, require, require_owned, signed_app
from test_signed_copy_workload import rsync
from test_signed_mount import (DarwinMetadata, ENV, FINDER_INFO_NAME, RESOURCE_FORK_NAME,
                               ROOT, TIMEOUT, TestError, command)
from test_signed_posix_sync import CREATE, DIRECTORY, SyncFixture, application_group


MIB = 1 << 20
GIB = 1 << 30
RECORD = 128 << 10
FLOOR = 120 * GIB
SAVE_INTERVAL = 5
FINDER_INFO = b"TEXTttxt" + bytes(24)
FINDER_COPY = """on run argv
    set src to POSIX file (item 1 of argv) as alias
    set dst to POSIX file (item 2 of argv) as alias
    with timeout of 86400 seconds
        tell application "Finder" to duplicate src to dst
    end timeout
end run"""


class FreeSpaceError(TestError):
    pass


def synthetic_blocks(seed, branch, index, size):
    # Most blocks contain a short, unique repeated tile. Keep a deterministic
    # mixture of fully high-entropy blocks and small files as well. Every byte
    # is materialized in a staged ordinary file and transferred through FSKit.
    domain = f"fskit-scale-v1/{seed}/{branch}/{index}/".encode()
    for block, offset in enumerate(range(0, size, RECORD)):
        length = min(RECORD, size - offset)
        entropy = hashlib.shake_256(domain + str(block).encode())
        rank = (branch * 29 + index * 17 + block * 13) % 32
        if length < 4096 or rank <= 1:
            yield entropy.digest(length)
        else:
            period = (37, 269, 769)[rank % 3]
            tile = entropy.digest(period)
            yield (tile * ((length + period - 1) // period))[:length]


def resource_fork(seed, branch):
    return hashlib.shake_256(f"fskit-scale-fork/{seed}/{branch}".encode()).digest(733)


def external_volume(base):
    require(base == base.resolve(strict=True) and base.is_dir(),
            "Supply the canonical path of an existing fixture directory.")
    volume = next(path for path in (base, *base.parents) if path.is_mount())
    info = plistlib.loads(command("/usr/sbin/diskutil", "info", "-plist", volume))
    require(info.get("MountPoint") == str(volume) and info.get("Internal") is False
            and info.get("WritableVolume") is True and info.get("FilesystemType") == "apfs",
            "The fixture requires an existing writable external APFS volume.")
    containers = plistlib.loads(command("/usr/sbin/diskutil", "apfs", "list", "-plist",
                                       info["APFSContainerReference"]))["Containers"]
    roles = [item["Roles"] for container in containers for item in container["Volumes"]
             if item["DeviceIdentifier"] == info["DeviceIdentifier"]]
    require(len(roles) == 1 and set(roles[0]) <= {"Data"}, "Use an ordinary APFS data volume.")
    require(base != volume and os.access(base, os.W_OK) and base.stat().st_dev == volume.stat().st_dev,
            "Supply a writable fixture directory beneath the external volume root.")
    return volume, volume.stat().st_dev


def on_disk_cdhash(executable):
    result = subprocess.run(["/usr/bin/codesign", "--display", "--verbose=4", "--arch",
                             platform.machine(), executable], env=ENV, capture_output=True,
                            timeout=TIMEOUT)
    matches = re.findall(rb"^CDHash=([0-9a-f]{40})$", result.stderr, re.MULTILINE)
    require(result.returncode == 0 and len(matches) == 1,
            f"Could not identify the CDHash of {executable.name}.")
    return matches[0].decode()


def running_cdhash(pid):
    # CS_OPS_CDHASH returns the kernel-cached code identity of this process.
    csops = ctypes.CDLL(None, use_errno=True).csops
    csops.argtypes = [ctypes.c_int, ctypes.c_uint, ctypes.c_void_p, ctypes.c_size_t]
    csops.restype = ctypes.c_int
    value = (ctypes.c_ubyte * 20)()
    if csops(pid, 5, value, len(value)) == -1:
        code = ctypes.get_errno()
        raise OSError(code, f"Could not read the running code signature for PID {pid}.")
    return bytes(value).hex()


@contextmanager
def opened_directory(name, parent=None):
    fd = os.open(name, DIRECTORY, dir_fd=parent)
    try:
        yield fd
    finally:
        os.close(fd)


def read_file(directory, name, size, attributes=None, xattrs=(), differences=None):
    require(differences is not None or not (attributes or xattrs),
            "Supply a destination for metadata differences.")
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(fd)
        require(stat.S_ISREG(info.st_mode) and info.st_size == size,
                f"Incorrect type or size for {name}.")
        if attributes is not None:
            mode, mtime = attributes
            actual_mode = stat.S_IMODE(info.st_mode)
            if actual_mode != mode:
                differences.append(("mode", f"{mode:04o}", f"{actual_mode:04o}"))
            if info.st_mtime_ns != mtime * 10**9:
                differences.append(("mtime_ns", mtime * 10**9, info.st_mtime_ns))
        if xattrs:
            metadata = DarwinMetadata()
            for key, value in xattrs:
                try:
                    length = metadata.xattr_size(fd, key)
                    actual = metadata.xattr(fd, key, len(value)) if length == len(value) else None
                except OSError as error:
                    differences.append((key.decode(), f"{len(value)} bytes", error.strerror))
                else:
                    if actual != value:
                        expected = f"{len(value)} bytes, SHA-256 {hashlib.sha256(value).hexdigest()}"
                        observed = f"{length} bytes"
                        if actual is not None:
                            observed += f", SHA-256 {hashlib.sha256(actual).hexdigest()}"
                        differences.append((key.decode(), expected, observed))
        checksum = hashlib.sha256()
        count = 0
        while buf := stream.read(MIB):
            count += len(buf)
            checksum.update(buf)
        require(count == size, f"Read {count} bytes from {name}, expected {size}.")
        return checksum.digest()


def check_listing(directory, expected, finder=False):
    actual = set(os.listdir(directory))
    extras = actual - expected
    require(not (expected - actual), f"Missing entries: {sorted(expected - actual)[:5]}.")
    if ".DS_Store" in extras:
        require(stat.S_ISREG(os.stat(".DS_Store", dir_fd=directory, follow_symlinks=False).st_mode),
                "Unexpected .DS_Store object type.")
    for name in extras - {".DS_Store"}:
        require(finder and name.startswith("._") and name[2:] in expected,
                f"Unexpected entry {name!r}.")
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
        with os.fdopen(fd, "rb") as stream:
            require(stat.S_ISREG(os.fstat(fd).st_mode) and stream.read(8) == APPLEDOUBLE,
                    f"Invalid AppleDouble companion {name!r}.")
    return len(extras)


def copy_wrote_data(destination):
    # Finder creates the destination root early. An actual file with bytes
    # under it, rather than the root alone, establishes that copying began.
    try:
        with os.scandir(destination) as folders:
            for folder in folders:
                if not folder.is_dir(follow_symlinks=False):
                    continue
                with os.scandir(folder.path) as entries:
                    for entry in entries:
                        if (re.fullmatch(r"\.?\d{7}\.bin(?:\.[A-Za-z0-9]+)?", entry.name)
                                and entry.is_file(follow_symlinks=False) and entry.stat().st_size):
                            return True
    except FileNotFoundError:
        pass  # Finder may still be establishing the tree or rsync may rename a temporary.
    return False


def save_json(path, payload):
    fd, temporary = tempfile.mkstemp(prefix=f".{path.name}-", dir=path.parent)
    try:
        with os.fdopen(fd, "w") as stream:
            json.dump(payload, stream, indent=2)
            stream.write("\n")
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
        with opened_directory(path.parent) as directory:
            os.fsync(directory)
    finally:
        with suppress(FileNotFoundError):
            os.unlink(temporary)


class ScaleFixture(SyncFixture):
    def __init__(self, base, host, helper, group, module, seed, hashes, existing=None):
        self.volume, self.device = external_volume(base)
        if existing is None:
            super().__init__(base, host, helper, group, "scale")
        else:
            require(existing == existing.resolve(strict=True) and existing.parent == base
                    and existing.stat().st_dev == self.device,
                    "Resume only the original fixture under the selected work directory.")
            info = existing.lstat()
            require(stat.S_ISDIR(info.st_mode) and info.st_uid == os.geteuid()
                    and info.st_mode & 0o077 == 0,
                    "The existing fixture must be a private owned directory.")
            self.work = existing
            self.members = [existing / f"{slot}.img" for slot in range(1, 5)]
            self.host, self.helper = host, helper
            self.endpoint = Path.home() / "Library" / "Group Containers" / group / "zfs" / "s"
            self.mounts = ScopedMountTable("zfslab")
            self.metadata = DarwinMetadata()
            self.bound_socket = self.service = None
            self.crashed = False
            self.url = None
        self.seed = seed
        self.module = module
        self.hashes = hashes
        self.guid = None
        self.member_ids = None
        self.lowest_free = shutil.disk_usage(self.volume).free

    def space(self, extra=0):
        require(self.volume.stat().st_dev == self.device and self.work.stat().st_dev == self.device,
                "The fixture's external backing volume changed.")
        free = shutil.disk_usage(self.volume).free
        self.lowest_free = min(self.lowest_free, free)
        if free <= FLOOR + extra:
            raise FreeSpaceError(f"{self.volume} needs {FLOOR + extra} free bytes, has {free}.")

    def check_members(self, members=None):
        if members is None:
            members = [member.lstat() for member in self.members]
        for info in members:
            require(stat.S_ISREG(info.st_mode) and info.st_mode & 0o077 == 0
                    and info.st_nlink == 1 and info.st_uid == os.geteuid()
                    and info.st_dev == self.device and info.st_size == self.member_size
                    and info.st_blocks * 512 >= self.member_size,
                    "A disposable image is missing, unreserved, or changed type.")
        identities = [(info.st_dev, info.st_ino) for info in members]
        require(len(set(identities)) == 4 and self.member_ids in (None, identities),
                "A disposable image changed identity.")
        self.member_ids = identities
        return sum(info.st_blocks * 512 for info in members)

    def status(self):
        self.require_absent()
        self.check_members()
        result = command(self.helper, "status", self.pool, *self.members)
        header = re.fullmatch(re.escape(self.pool.encode()) + rb" guid=([1-9][0-9]*) RAIDZ1",
                              result.splitlines()[0])
        counters = re.search(rb"^compression uncompressed_bytes=(\d+) compressed_bytes=(\d+)$",
                             result, re.MULTILINE)
        dataset = re.search(rb"^dataset available_bytes=(\d+) used_bytes=(\d+)$",
                            result, re.MULTILINE)
        require(header and counters and dataset, "Missing private pool GUID or ZFS counters.")
        require(self.guid in (None, int(header[1])), "The exported fixture GUID changed.")
        self.guid = int(header[1])
        raw, compressed = map(int, counters.groups())
        available, used = map(int, dataset.groups())
        require(0 < compressed <= raw, "Inconsistent ZFS compression counters.")
        return dict(uncompressed_bytes=raw, compressed_bytes=compressed,
                    zfs_available_bytes=available, zfs_used_bytes=used)

    def create_reserved(self, member_mib):
        self.require_lab_idle()
        self.member_size = member_mib * MIB
        self.space(4 * self.member_size + STAGING_LIMIT)
        # The signed helper opens only these four new files with O_EXCL.
        args = [self.helper, "create-sized", self.pool, *self.members, str(member_mib)]
        log = self.work / "create-sized.log"
        try:
            with log.open("xb") as output:
                process = subprocess.Popen(args, env=ENV, stdin=subprocess.DEVNULL, stdout=output,
                                           stderr=subprocess.STDOUT, start_new_session=True)
                deadline = time.monotonic() + 600
                try:
                    while process.poll() is None:
                        self.space(STAGING_LIMIT)
                        require(time.monotonic() < deadline, "Timed out reserving disposable images.")
                        time.sleep(0.1)
                finally:
                    stop_copy(process)
            require(process.returncode == 0, f"Could not create fixture. See {log.name}.")
            self.space(STAGING_LIMIT)
        except TestError:
            self.remove_members(unpublished=True)
            raise
        return self.status()

    def remove_members(self, unpublished=False):
        self.require_absent()
        # Pin the owned fixture directory and check every candidate before
        # removing any file. An incomplete reservation can leave a subset.
        with opened_directory(self.work) as root, ExitStack() as locks:
            folder = os.fstat(root)
            require(folder.st_dev == self.device and folder.st_uid == os.geteuid()
                    and folder.st_mode & 0o077 == 0,
                    "The private image directory changed ownership or volume.")
            images = []
            for member in self.members:
                try:
                    info = os.stat(member.name, dir_fd=root, follow_symlinks=False)
                except FileNotFoundError:
                    if unpublished:
                        continue
                    raise
                require(stat.S_ISREG(info.st_mode) and info.st_dev == self.device
                        and info.st_uid == os.geteuid() and info.st_nlink == 1
                        and info.st_mode & 0o077 == 0,
                        "An image path no longer names a private, unshared test file.")
                fd = os.open(member.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=root)
                locks.callback(os.close, fd)
                require(os.path.samestat(info, os.fstat(fd)), "A private image changed before removal.")
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                images.append((member.name, fd, info))
            if not unpublished:
                self.check_members([info for _, _, info in images])
            for name, fd, _ in images:
                require(os.path.samestat(os.fstat(fd), os.stat(name, dir_fd=root, follow_symlinks=False)),
                        "A private image changed during removal.")
                os.unlink(name, dir_fd=root)
            os.fsync(root)

    def remove_verified_pool(self, config):
        state = self.checkpoint(config, True)
        report = json.loads((self.work / "summary.json").read_text())
        require(state["pending"] is None and len(state["waves"]) == config["waves"]
                and report["phase"] == "complete" and report["pool"] == self.pool
                and report["guid"] == str(self.guid)
                and report["logical_bytes_verified"] == config["logical_bytes"]
                and report["objects_verified"] == config["objects"],
                "Image removal requires a successful report for this exported test pool.")
        self.require_lab_idle()
        self.remove_members()
        print(json.dumps(dict(phase="images_removed", work=str(self.work), guid=str(self.guid))),
              flush=True)

    def require_lab_idle(self):
        self.require_absent()
        require(not os.path.lexists(self.endpoint) and
                not any(row.source.startswith(b"zfslab://") or row.fstype == b"zfslab"
                        for row in self.mounts.entries()), "The dedicated Lab endpoint is busy.")

    def check_socket(self):
        current = self.endpoint.lstat()
        require(os.path.samestat(current, self.bound_socket)
                and stat.S_ISSOCK(current.st_mode) and current.st_uid == os.geteuid()
                and current.st_mode & 0o077 == 0,
                "The Lab socket changed identity.")

    def live(self):
        self.check_socket()
        info = json.loads(command(self.helper, "live-status", self.pool, str(self.guid)))
        require(info["guid"] == str(self.guid) and info["healthy"] and info["errors"] == 0
                and sorted(row["slot"] for row in info["members"]) == [1, 2, 3, 4]
                and all(row["state"] == "ONLINE" and row["read"] == row["write"] ==
                        row["checksum"] == 0 for row in info["members"]),
                f"The Lab socket did not report the expected healthy test pool: {info!r}.")

    def runtime(self, read_only):
        def find_module():
            pids = []
            for line in command("/bin/ps", "-axww", "-o", "pid=,uid=,comm=").splitlines():
                pid, uid, path = line.split(maxsplit=2)
                if int(uid) == os.geteuid() and os.fsdecode(path) == str(self.module):
                    pids.append(int(pid))
            return pids

        modules = find_module()
        require(len(modules) == 1, "Could not identify one exact running zfslab extension.")
        args = [self.helper, "serve-ro" if read_only else "serve", self.pool, *self.members]
        require_owned(self.service, args)
        evidence = {}
        for key, path, pid in (("extension", self.module, modules[0]),
                               ("helper", self.helper, self.service.pid)):
            checksum = running_cdhash(pid)
            require(checksum == self.hashes[key] == on_disk_cdhash(path),
                    f"The loaded and signed CDHashes differ for {path.name}.")
            evidence[key] = dict(pid=pid, cdhash=checksum)
        evidence["read_only"] = read_only
        save_json(self.work / f"runtime-{time.time_ns()}.json", evidence)
        print(json.dumps(dict(phase="runtime", **evidence)), flush=True)

    def request_mount(self, read_only):
        # A live status request succeeds only after an extension connects.
        # Before the mount ENOTCONN is returned after validating pool and GUID.
        try:
            self.check_socket()
            result = subprocess.run([self.helper, "live-status", self.pool, str(self.guid)],
                                    env=ENV, capture_output=True, timeout=TIMEOUT)
            require(result.returncode == 1 and
                    result.stderr.rstrip().endswith(f"({errno.ENOTCONN})".encode()),
                    f"The expected Lab pool GUID was not verified: {result.stderr!r}.")
        except (OSError, TestError, subprocess.TimeoutExpired):
            self.require_absent()
            args = [self.helper, "serve-ro" if read_only else "serve", self.pool, *self.members]
            require_owned(self.service, args)
            self.service.terminate()
            require(self.service.wait(timeout=TIMEOUT) == 0, "The test service did not export.")
            raise
        return super().request_mount(read_only)

    @contextmanager
    def mounted(self, read_only):
        self.require_lab_idle()
        self.check_members()
        operation = "serve-ro" if read_only else "serve"
        mount, args = self.start_mount(read_only=read_only,
                                       log_name=f"{operation}-{time.time_ns()}.log")
        try:
            self.mounts.recheck_mount(mount, self.pool)
            self.live()
            with opened_directory(mount.target) as directory:
                self.mounts.check_descriptor(directory, mount, self.pool)
                yield mount, directory
        finally:
            self.finish_mount(mount, args)

    def stage(self, branch):
        source = self.work / branch.name
        source.mkdir()
        with (self.work / f"{branch.name}.sha256").open("xb") as manifest:
            for folder, entries in branch.entries():
                self.space()
                group = source / folder
                group.mkdir()
                for name, index, size in entries:
                    checksum = hashlib.sha256()
                    mode, stamp = file_metadata(branch.index, index)
                    with (group / name).open("xb") as stream:
                        for buf in synthetic_blocks(self.seed, branch.index, index, size):
                            require(stream.write(buf) == len(buf), "Short source write.")
                            checksum.update(buf)
                        stream.flush()
                        fd = stream.fileno()
                        os.fchmod(fd, mode)
                        if index == 0:
                            self.metadata.set_xattr(fd, FINDER_INFO_NAME, FINDER_INFO)
                            self.metadata.set_xattr(fd, RESOURCE_FORK_NAME,
                                                    resource_fork(self.seed, branch.index))
                        os.utime(fd, (stamp, stamp))
                        info = os.fstat(fd)
                        require((stat.S_IMODE(info.st_mode), info.st_mtime_ns) ==
                                (mode, stamp * 10**9), f"Source metadata differs for {name}.")
                    manifest.write(checksum.digest())
            manifest.flush()
            os.fsync(manifest.fileno())
        return source

    def atomic_save(self, directory, wave, generation):
        name = f"save-{wave:05d}.bin"
        temporary = name + ".tmp"
        fd = os.open(temporary, CREATE, 0o600, dir_fd=directory)
        with os.fdopen(fd, "wb") as stream:
            checksum = hashlib.sha256()
            for buf in synthetic_blocks(self.seed, -1 - wave, generation, APP_SIZE):
                require(stream.write(buf) == len(buf), "Short atomic-save write.")
                checksum.update(buf)
            stream.flush()
            os.fsync(stream.fileno())
            os.replace(temporary, name, src_dir_fd=directory, dst_dir_fd=directory)
            os.fsync(directory)
        return checksum.digest()

    def transfer(self, mount, root, apps, wave, branches, state):
        started = time.monotonic()
        with ThreadPoolExecutor(len(branches)) as staging:
            sources = list(staging.map(self.stage, branches))
        self.mounts.recheck_mount(mount, self.pool)
        self.live()
        self.space()
        state["pending"]["phase"] = "copying"
        save_json(self.checkpoint_path(), state)
        destination = Path(os.fsdecode(mount.target))
        commands = [["/usr/bin/osascript", "-e", FINDER_COPY, sources[0], destination]]
        for branch, source in zip(branches[1:], sources[1:]):
            os.mkdir(branch.name, dir_fd=root)
            commands.append(rsync(source, destination / branch.name, "-p", "--whole-file",
                                  "--extended-attributes", "--timeout=300"))
        checksum = self.atomic_save(apps, wave, 0)
        launched = time.monotonic()
        jobs, finished, started_io = [], {}, set()
        next_save = launched
        next_report = launched + 30
        runtime_checked = False
        with ExitStack() as stack:
            for branch, cmd in zip(branches, commands):
                log = stack.enter_context((self.work / f"{branch.name}.log").open("xb"))
                process = subprocess.Popen(cmd, env=ENV, stdin=subprocess.DEVNULL,
                                           stdout=log, stderr=subprocess.STDOUT,
                                           start_new_session=True)
                stack.callback(stop_copy, process)
                jobs.append((branch, process))
            overlap = 0
            generation = 0
            while len(finished) != len(branches):
                self.space()
                active = []
                now = time.monotonic()
                for branch, process in jobs:
                    code = process.poll()
                    require(code in (0, None), f"{branch.name} failed with status {code}.")
                    if code == 0:
                        finished.setdefault(branch.name, round(now - launched, 3))
                    else:
                        active.append((branch, process))
                        if branch.name not in started_io and copy_wrote_data(destination / branch.name):
                            started_io.add(branch.name)
                copying = [(branch, process) for branch, process in active if branch.name in started_io]
                both = len({branch.finder for branch, _ in copying}) == 2
                if both and wave == 0 and not runtime_checked:
                    self.runtime(False)
                    runtime_checked = True
                if copying and (now >= next_save or both and not overlap):
                    generation += 1
                    checksum = self.atomic_save(apps, wave, generation)
                    remaining = {branch.finder for branch, process in copying if process.poll() is None}
                    if len(remaining) == 2:
                        overlap += 1
                    next_save = time.monotonic() + SAVE_INTERVAL
                if now >= next_report:
                    print(json.dumps(dict(phase="copy_in_progress", wave=wave,
                                          pending=[branch.name for branch, _ in active],
                                          saves=generation + 1, elapsed_seconds=round(now - launched, 3))),
                          flush=True)
                    next_report = now + 30
                time.sleep(0.1)
        for branch in branches:
            with opened_directory(branch.name, root) as directory:
                self.mounts.check_descriptor(directory, mount, self.pool)
        os.fsync(root)
        return dict(wave=wave, finder_bytes=branches[0].logical, finder_objects=branches[0].objects,
                    rsync_bytes=sum(branch.logical for branch in branches[1:]),
                    rsync_objects=sum(branch.objects for branch in branches[1:]),
                    saves=generation + 1, app_sha256=checksum.hex(), overlapping_saves=overlap,
                    stage_seconds=round(launched - started, 3), copy_seconds=finished,
                    manifests={branch.name: digest(self.work / f"{branch.name}.sha256")
                               for branch in branches})

    def clear_stage(self, branches, include_manifests=False):
        for branch in branches:
            source = self.work / branch.name
            if source.exists():
                info = source.lstat()
                require(stat.S_ISDIR(info.st_mode) and info.st_dev == self.device,
                        "Staged source changed type or moved off the external volume.")
                shutil.rmtree(source)
            if include_manifests:
                (self.work / f"{branch.name}.sha256").unlink(missing_ok=True)

    def verify(self, root, branch):
        extras = logical = objects = files = 0
        mismatches = Counter()
        examples = []
        with opened_directory(branch.name, root) as directory:
            groups = list(branch.entries())
            extras += check_listing(directory, {name for name, _ in groups}, True)
            objects += 1
            with (self.work / f"{branch.name}.sha256").open("rb") as manifest:
                for group, entries in groups:
                    with opened_directory(group, directory) as child:
                        extras += check_listing(child, {name for name, _, _ in entries}, True)
                        objects += 1
                        for name, index, size in entries:
                            attrs = ((FINDER_INFO_NAME, FINDER_INFO),
                                     (RESOURCE_FORK_NAME, resource_fork(self.seed, branch.index))) if index == 0 else ()
                            differences = []
                            require(read_file(child, name, size, file_metadata(branch.index, index),
                                              attrs, differences) == manifest.read(32),
                                    f"SHA-256 differs at {branch.name}/{group}/{name}.")
                            for field, expected, actual in differences:
                                mismatches[field] += 1
                                if len(examples) < 3:
                                    examples.append(dict(path=f"{branch.name}/{group}/{name}",
                                                         field=field, expected=expected, actual=actual))
                            logical += size
                            objects += 1
                            files += 1
                require(not manifest.read(1), f"Trailing manifest data for {branch.name}.")
        require((logical, objects, files) == (branch.logical, branch.objects, branch.files),
                f"Inventory differs for {branch.name}.")
        return (logical, objects, files, extras), mismatches, examples

    @contextmanager
    def controller_lock(self):
        path = self.work / "controller.lock"
        fd = os.open(path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        try:
            info = os.fstat(fd)
            require(stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid()
                    and info.st_nlink == 1 and info.st_mode & 0o077 == 0,
                    "Invalid fixture controller lock.")
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as error:
                raise TestError("A controller is already running for this fixture.") from error
            yield
        finally:
            os.close(fd)

    def checkpoint_path(self):
        return self.work / "checkpoint.json"

    def checkpoint(self, config, resume):
        self.member_size = config["member_mib"] * MIB
        if resume:
            state = json.loads(self.checkpoint_path().read_text())
            require(state["format"] == 1 and state["config"] == config,
                    "The original workload and signed build must match the checkpoint.")
            require(re.fullmatch(r"fskit_smoke_[0-9a-f]{24}", state["pool"])
                    and isinstance(state["guid"], int) and state["guid"] > 0,
                    "Invalid fixture pool identity in checkpoint.")
            self.pool = state["pool"]
            self.url = f"zfslab://localhost/{self.pool}"
            self.guid = state["guid"]
            self.member_ids = [tuple(identity) for identity in state["members"]]
            self.lowest_free = min(self.lowest_free, state.get("minimum_apfs_free_bytes", self.lowest_free))
            self.require_lab_idle()
            self.status()
            return state
        baseline = self.create_reserved(config["member_mib"])
        state = dict(format=1, config=config, pool=self.pool, guid=self.guid, members=self.member_ids,
                     baseline=baseline, waves=[], pending=None, minimum_apfs_free_bytes=self.lowest_free)
        save_json(self.checkpoint_path(), state)
        print(json.dumps(dict(phase="created", pool=self.pool, guid=str(self.guid),
                              apfs_reserved_bytes=self.check_members(), **baseline)), flush=True)
        return state

    def run(self, config, plan, keep_pool, resume, verify_only, interrupted):
        started = time.monotonic()
        state = self.checkpoint(config, resume)
        waves = state["waves"]
        require(len(waves) <= len(plan), "Checkpoint includes unplanned waves.")
        for index, row in enumerate(waves):
            require(row["wave"] == index and set(row["manifests"]) ==
                    {branch.name for branch in plan[index]}, "Checkpoint manifests differ from plan.")
            for name, sha256 in row["manifests"].items():
                require(digest(self.work / f"{name}.sha256") == sha256,
                        f"Manifest checksum changed: {name}.")
        if not verify_only and len(waves) < len(plan):
            if resume:
                for branches in plan[:len(waves)]:
                    self.clear_stage(branches)
            pending = state["pending"]
            if pending is not None:
                require(pending == dict(wave=len(waves), phase="preparing"),
                        "Original wave was interrupted while copying. Use --verify-only for the "
                        "committed prefix after the Lab endpoint is idle.")
                self.clear_stage(plan[len(waves)], include_manifests=True)
                state["pending"] = None
                save_json(self.checkpoint_path(), state)
            with self.mounted(False) as (mount, root):
                if not waves:
                    try:
                        os.mkdir("app-saves", dir_fd=root)
                    except FileExistsError:
                        require(resume, "The new pool already contains app-saves.")
                with opened_directory("app-saves", root) as apps:
                    for index in range(len(waves), len(plan)):
                        if interrupted():
                            break
                        state["pending"] = dict(wave=index, phase="preparing")
                        save_json(self.checkpoint_path(), state)
                        row = self.transfer(mount, root, apps, index, plan[index], state)
                        waves.append(row)
                        state["pending"] = None
                        state["minimum_apfs_free_bytes"] = self.lowest_free
                        save_json(self.checkpoint_path(), state)
                        self.clear_stage(plan[index])
                        print(json.dumps(dict(phase="transfer", **row)), flush=True)
                self.live()
        if interrupted():
            print(json.dumps(dict(phase="paused", committed_waves=len(waves))), flush=True)
            return 2
        require(waves, "The checkpoint contains no completed waves to verify.")
        populated = self.status()
        print(json.dumps(dict(phase="exported", **populated)), flush=True)
        complete = state["pending"] is None and len(waves) == len(plan)
        counters = [0, 0, 0, 0]
        metadata_errors = {"finder": Counter(), "rsync": Counter()}
        metadata_examples = {"finder": [], "rsync": []}
        verify_started = time.monotonic()
        root_extras = app_extras = 0
        with self.mounted(True) as (_, root):
            self.runtime(True)
            names = {branch.name for branches in plan[:len(waves)] for branch in branches}
            if complete:
                root_extras = check_listing(root, names | {"app-saves"}, True)
            with opened_directory("app-saves", root) as apps:
                if complete:
                    app_extras = check_listing(apps, {f"save-{index:05d}.bin" for index in range(len(waves))})
                for row in waves:
                    name = f"save-{row['wave']:05d}.bin"
                    require(read_file(apps, name, APP_SIZE).hex() == row["app_sha256"],
                            f"Recovered atomic save {name} differs.")
            with ThreadPoolExecutor(len(plan[0])) as readers:
                for index, branches in enumerate(plan[:len(waves)]):
                    if interrupted():
                        break
                    self.space()
                    results = list(readers.map(lambda branch: self.verify(root, branch), branches))
                    counts = [sum(count) for count in zip(*(result[0] for result in results))]
                    for branch, (_, mismatches, examples) in zip(branches, results):
                        method = "finder" if branch.finder else "rsync"
                        metadata_errors[method].update(mismatches)
                        seen = metadata_examples[method]
                        seen.extend(examples[:max(0, 10 - len(seen))])
                    counters = [a + b for a, b in zip(counters, counts)]
                    print(json.dumps(dict(phase="verified", wave=index, bytes=counts[0],
                                          objects=counts[1], files=counts[2],
                                          cumulative_bytes=counters[0],
                                          cumulative_objects=counters[1])), flush=True)
            self.live()
        if interrupted():
            state["minimum_apfs_free_bytes"] = self.lowest_free
            save_json(self.checkpoint_path(), state)
            print(json.dumps(dict(phase="verification_paused", committed_waves=len(waves),
                                  verified_bytes=counters[0], verified_objects=counters[1])), flush=True)
            return 2
        final = self.status()
        require(populated == final, "ZFS accounting changed during the read-only verification.")
        verify_seconds = time.monotonic() - verify_started
        logical, objects, files, sidecars = counters
        sidecars += root_extras + app_extras
        require(not complete or (logical, objects) == (config["logical_bytes"], config["objects"]),
                "The complete pool inventory differs from the requested totals.")
        overlaps = sum(row["overlapping_saves"] for row in waves)
        overlap_waves = sum(row["overlapping_saves"] > 0 for row in waves)
        metadata_valid = not any(metadata_errors.values())
        verified = complete and overlap_waves == len(waves) and metadata_valid
        report = dict(phase="complete" if verified else "partial", pool=self.pool,
                      guid=str(self.guid), seed=self.seed, complete_inventory=complete,
                      build=config["build"], signed_cdhashes=config["hashes"],
                      logical_bytes_verified=logical, objects_verified=objects,
                      files_verified=files, directories_verified=objects - files,
                      finder_bytes=sum(row["finder_bytes"] for row in waves),
                      finder_objects=sum(row["finder_objects"] for row in waves),
                      rsync_bytes=sum(row["rsync_bytes"] for row in waves),
                      rsync_objects=sum(row["rsync_objects"] for row in waves),
                      posix_and_apple_metadata_match=metadata_valid,
                      finder_info_and_fork_probes=sum(len(wave) for wave in plan[:len(waves)]),
                      metadata_mismatches=metadata_errors, metadata_examples=metadata_examples,
                      ignored_metadata_files=sidecars, final_app_saves=len(waves),
                      final_app_save_bytes=len(waves) * APP_SIZE,
                      total_atomic_saves=sum(row["saves"] for row in waves),
                      overlapping_saves=overlaps, waves_with_overlap=overlap_waves,
                      apfs_reserved_bytes=self.check_members(),
                      minimum_apfs_free_bytes=self.lowest_free, baseline=state["baseline"],
                      verify_seconds=round(verify_seconds, 3),
                      elapsed_seconds=round(time.monotonic() - started, 3), **final)
        save_json(self.work / "summary.json", report)
        state["minimum_apfs_free_bytes"] = self.lowest_free
        save_json(self.checkpoint_path(), state)
        print(json.dumps(report), flush=True)
        if verified and not keep_pool and not verify_only:
            self.require_lab_idle()
            self.remove_members()
        return 0 if verified else 2


def stop_copy(process):
    if process.poll() is None:
        with suppress(ProcessLookupError):
            os.killpg(process.pid, signal.SIGTERM)
        try:
            process.wait(timeout=10)
        except subprocess.TimeoutExpired:
            with suppress(ProcessLookupError):
                os.killpg(process.pid, signal.SIGKILL)
            process.wait(timeout=10)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--work-dir", type=Path, default=ROOT / ".local-build")
    parser.add_argument("--logical-bytes", type=int, default=512 * MIB)
    parser.add_argument("--objects", type=int, default=4096)
    parser.add_argument("--waves", type=int, default=2)
    parser.add_argument("--member-mib", type=int, default=256)
    parser.add_argument("--seed", type=int, default=2452)
    parser.add_argument("--finder-percent", type=int, default=5)
    parser.add_argument("--rsync-jobs", type=int, default=3)
    parser.add_argument("--keep-pool", action="store_true")
    parser.add_argument("--resume", type=Path, help="continue an exported fixture at a wave boundary")
    parser.add_argument("--verify-only", action="store_true",
                        help="reimport and verify the completed part of an exported --resume fixture")
    parser.add_argument("--remove-images", action="store_true",
                        help="delete only the four files of a verified, exported --resume fixture")
    cli = parser.parse_args()
    fixture = None
    try:
        require(sys.platform == "darwin" and os.geteuid() and os.getuid() == os.geteuid(),
                "Run as an ordinary macOS user.")
        require(not cli.verify_only or cli.resume, "--verify-only requires --resume.")
        require(not cli.remove_images or cli.resume and not cli.verify_only and not cli.keep_pool,
                "--remove-images requires --resume on its own.")
        os.umask(0o077)
        host, helper, scheme = signed_app(cli.app)
        require(scheme == "zfslab", "Use the signed zfslab app.")
        extension = host.parents[1] / "Extensions/ZFSFSKit.appex"
        group = application_group(extension)
        require(group == application_group(helper), "The helper's Lab App Group differs.")
        bundles = [plistlib.loads((bundle / "Contents/Info.plist").read_bytes())
                   for bundle in (host.parents[2], extension, helper.parents[2])]
        versions = [info["CFBundleVersion"] for info in bundles]
        require(len(set(versions)) == 1, f"Bundle builds differ: {versions!r}.")
        module = extension / "Contents/MacOS" / bundles[1]["CFBundleExecutable"]
        hashes = dict(extension=on_disk_cdhash(module), helper=on_disk_cdhash(helper))
        build = versions[0]
        base = cli.work_dir.expanduser().absolute()
        existing = cli.resume.expanduser().absolute() if cli.resume else None
        fixture = ScaleFixture(base, host, helper, group, module, cli.seed, hashes, existing)
        with fixture.controller_lock():
            if cli.resume:
                config = json.loads(fixture.checkpoint_path().read_text())["config"]
                require(config["build"] == build and config["hashes"] == hashes,
                        "The original signed build is required to resume.")
            else:
                config = dict(logical_bytes=cli.logical_bytes, objects=cli.objects, waves=cli.waves,
                              member_mib=cli.member_mib, seed=cli.seed, finder_percent=cli.finder_percent,
                              rsync_jobs=cli.rsync_jobs, build=build, hashes=hashes)
            require(config["member_mib"] >= 64, "Each reserved image must be at least 64 MiB.")
            if cli.remove_images:
                fixture.remove_verified_pool(config)
                return 0
            fixture.seed = config["seed"]
            plan = list(workload(config["logical_bytes"], config["objects"], config["waves"],
                                 config["finder_percent"], config["rsync_jobs"]))
            print(json.dumps(dict(phase="planned", work=str(fixture.work), **config)), flush=True)
            stop_requested = False

            def pause(_signal, _frame):
                nonlocal stop_requested
                stop_requested = True

            signal.signal(signal.SIGINT, pause)
            signal.signal(signal.SIGTERM, pause)
            return fixture.run(config, plan, cli.keep_pool, bool(cli.resume), cli.verify_only,
                               lambda: stop_requested)
    except (OSError, ValueError, KeyError, subprocess.TimeoutExpired, TestError,
            KeyboardInterrupt) as error:
        print(f"Signed scale workload failed. {str(error) or 'Interrupted.'}", file=sys.stderr)
        if fixture is not None:
            print(f"Fixture kept at {fixture.work} for {fixture.url}.", file=sys.stderr)
            if fixture.service is not None and fixture.service.poll() is None:
                print(f"Test helper PID {fixture.service.pid} remains running.", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
