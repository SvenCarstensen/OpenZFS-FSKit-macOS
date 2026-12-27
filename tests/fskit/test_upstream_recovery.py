#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Create an FSKit fixture and check it in an isolated Linux OpenZFS guest."""

import argparse
from contextlib import ExitStack, contextmanager
import errno
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import stat
import struct
import subprocess
import sys
import tempfile
from uuid import UUID


POOL = "fskit_lab"  # Fixed by the private RPC fixture writer.
SNAPSHOT = "recovery_checkpoint"
MIB = 1024 * 1024
MEMBER_BYTES = 128 * MIB
GPT_DISK_MIB = 192
ZFS_PARTITION_TYPE = UUID("6A898CC3-1DD2-11B2-99A6-080020736631")
HDIUTIL = "/usr/bin/hdiutil"
DISKUTIL = "/usr/sbin/diskutil"
FINDER_INFO = "user.macos:com.apple.FinderInfo"


def require(condition, detail):
    if not condition:
        raise RuntimeError(detail)


def checksum(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def describe(payload, mode, mtime_ns=None):
    entry = {"size": len(payload), "sha256": hashlib.sha256(payload).hexdigest(),
             "mode": mode}
    if mtime_ns is not None:
        entry["mtime_ns"] = mtime_ns
    return entry


def gpt_partition(disk):
    with disk.open("rb") as stream:
        stream.seek(512)
        signature, entries = struct.unpack_from("<8s64xQ", stream.read(512))
        require(signature == b"EFI PART" and entries == 2, f"Unexpected GPT header on {disk}")
        stream.seek(entries * 512)
        kind, guid, first, last = struct.unpack_from("<16s16sQQ", stream.read(128))
    require(UUID(bytes_le=kind) == ZFS_PARTITION_TYPE and first <= last,
            f"Expected a ZFS GPT partition on {disk}")
    return {"guid": str(UUID(bytes_le=guid)).upper(), "start": first, "sectors": last - first + 1}


@contextmanager
def attach_gpt(image, guid, env):
    from soak_batch import run_command

    source = image.lstat()
    require(stat.S_ISREG(source.st_mode) and source.st_uid == os.getuid() and
            source.st_nlink == 1 and image.resolve(strict=True) == image,
            f"Expected a private disk image at {image}")

    def attached_disk():
        inventory = plistlib.loads(run_command([HDIUTIL, "info", "-plist"], env))
        matches = [item for item in inventory["images"] if item.get("image-path") == str(image)]
        require(len(matches) <= 1, f"Ambiguous attachment of {image}")
        if not matches:
            return None
        require(os.path.samestat(source, image.lstat()), f"Changed image identity for {image}")
        entities = matches[0]["system-entities"]
        whole = [entity["dev-entry"] for entity in entities
                 if entity.get("content-hint") == "GUID_partition_scheme" and
                 re.fullmatch(r"/dev/disk[0-9]+", entity["dev-entry"])]
        require(len(whole) == 1 and all(not entity.get("mount-point") for entity in entities),
                f"Expected an unmounted GPT attachment for {image}")
        return whole[0]

    require(attached_disk() is None, f"Image already attached: {image}")
    try:
        output = run_command([HDIUTIL, "attach", "-nomount", "-plist", "-imagekey",
                              "diskimage-class=CRawDiskImage", image], env, timeout=60)
        disk = attached_disk()
        require(disk is not None, f"Image was not attached: {image}")
        slice_path = disk + "s1"
        nodes = {item["dev-entry"] for item in plistlib.loads(output)["system-entities"]}
        require(nodes == {disk, slice_path}, f"Expected one image partition: {image}")
        detail = plistlib.loads(run_command([DISKUTIL, "info", "-plist", slice_path], env))
        require(detail.get("DeviceNode") == slice_path and detail.get("WholeDisk") is False and
                detail.get("ParentWholeDisk") == Path(disk).name and
                str(detail.get("DiskUUID")).upper() == guid and not detail.get("MountPoint"),
                f"Wrong image partition identity for {image}")
        yield
    finally:
        disk = attached_disk()
        if disk is not None:
            run_command([HDIUTIL, "detach", disk], env, timeout=60)
            require(attached_disk() is None, f"Image still attached: {image}")


@contextmanager
def recovery_service(command, files_tool, endpoint, env, log, *, interrupt=False):
    from soak_batch import run_command
    from test_powercut import start_process, wait_for_log

    require(not os.path.lexists(endpoint), f"Socket already exists: {endpoint}")
    with start_process(command, env, log) as service:
        wait_for_log(service, log, rf"^Serving zfs(?:lab)?://localhost/{POOL}$")
        socket = endpoint.lstat()
        require(stat.S_ISSOCK(socket.st_mode) and socket.st_uid == os.getuid(),
                f"Unexpected private service socket: {endpoint}")
        run_command([files_tool, "ls", POOL], env)
        yield
        action = signal.SIGKILL if interrupt else signal.SIGTERM
        service.send_signal(action)
        expected = -signal.SIGKILL if interrupt else 0
        status = service.wait(timeout=30)
        require(status == expected, f"Private service exited {status} after {action.name}\n{log.read_text()}")
    if not interrupt:
        require(not os.path.lexists(endpoint), f"Private service left a socket: {endpoint}")


def create(build, pool_tool, files_tool, writer, interrupt, disk_tool):
    from block_fixture import fixture
    from soak_batch import run_command

    require(sys.platform == "darwin" and os.getuid() == os.geteuid() != 0,
            "Use an unprivileged macOS user")
    os.umask(0o077)
    local = build / ".local-build"
    local.mkdir(exist_ok=True)
    owner = local.lstat()
    require(stat.S_ISDIR(owner.st_mode) and owner.st_uid == os.getuid(),
            "Use a build directory with an owned .local-build")
    work = Path(tempfile.mkdtemp(prefix="upstream-fixture.", dir=local))
    print(f"Fixture directory {work}", flush=True)
    images = [work / f"member-{slot}.img" for slot in range(1, 5)]
    pool_tool = (pool_tool or build / "zfs-fskit-pool").resolve(strict=True)
    files_tool = (files_tool or build / "zfs-fskit-files").resolve(strict=True)
    writer = (writer or build / "fskit-remote-test").resolve(strict=True)
    if disk_tool is not None:
        disk_tool = disk_tool.resolve(strict=True)
        require(disk_tool.with_name("zfs-fskit-pool").resolve(strict=True) == pool_tool,
                "The disk tool must be next to the selected pool tool")
    env = {key: value for key, value in os.environ.items()
           if not key.startswith(("ZFS_", "ZPOOL_", "FSKIT_", "DYLD_"))}
    env["LC_ALL"] = "C"

    partitions = {}

    def pool(operation, *extra):
        if disk_tool is None:
            return [pool_tool, operation, POOL, *images, *extra]
        flags = []
        if operation == "create":
            flags = ["--confirm-destroy"]
            operation = "create-raidz1"
        elif operation == "serve-checked":
            flags = ["--socket", endpoint]
        return [disk_tool, "--virtual", *flags, operation, POOL,
                *(partition["guid"] for partition in partitions.values()), *extra]

    # test_remote.c writes this payload and sets an exact mode and mtime.
    data = bytes((index * 13 + index // 123) & 255 for index in range(2 * MIB + 19))
    payload = hashlib.shake_256(b"FSKit upstream recovery payload").digest(8 * MIB + 383)
    if interrupt:
        after_name = "after-sync.bin"
        after = hashlib.shake_256(b"FSKit confirmed write before interruption").digest(8 * MIB + 461)
    else:
        after_name = "after.txt"
        after = b"A file created after the recovery checkpoint.\n"
    expected = {"data": describe(data, 0o755, 1700000000123456789),
                "payload.bin": describe(payload, 0o600),
                after_name: describe(after, 0o600)}
    expected["data"]["finder_info"] = data[:32].hex()

    def put(content, name):
        source = work / name
        source.write_bytes(content)
        run_command([files_tool, "put", POOL, source, name], env, timeout=120)

    # Keep the Unix socket path short without exposing a production endpoint.
    with (tempfile.TemporaryDirectory(prefix="fskit-upstream.", dir="/private/tmp") as temp,
          ExitStack() as disks):
        endpoint = Path(temp) / "s"
        env["ZFS_FSKIT_SOCKET"] = str(endpoint)
        if disk_tool is not None:
            for image in images:
                guid = fixture(image, size_mib=GPT_DISK_MIB)
                partition = gpt_partition(image)
                require(partition["guid"] == guid, f"Unexpected fixture partition GUID for {image}")
                partitions[image.name] = partition
                disks.enter_context(attach_gpt(image, guid, env))

        run_command(pool("create"), env, timeout=120)
        status = run_command(pool("status"), env, timeout=120)
        (work / "producer-status.txt").write_bytes(status)
        header = re.fullmatch(rb"fskit_lab guid=([1-9][0-9]*) RAIDZ1", status.splitlines()[0])
        require(header is not None, "Unexpected fixture identity or topology")
        pool_guid = header.group(1).decode("ascii")
        if partitions:
            start_service = pool("serve-checked", pool_guid)
            make_snapshot = pool("snapshot-checked", SNAPSHOT, pool_guid)
        else:
            start_service = pool("serve")
            make_snapshot = pool("snapshot", SNAPSHOT)

        with recovery_service(start_service, files_tool, endpoint, env, work / "initial.log"):
            report = run_command([writer, "write"], env, timeout=120)
            (work / "writer.log").write_bytes(report)
            put(payload, "payload.bin")
        run_command(make_snapshot, env, timeout=120)
        with recovery_service(start_service, files_tool, endpoint, env, work / "after.log",
                              interrupt=interrupt):
            put(after, after_name)  # put returns success after the pool sync acknowledgement.
        if interrupt:
            message = "Confirmed file sync returned before SIGKILL of the private pool service."
            (work / "checkpoint.log").write_text(message + "\n")
            print(message, flush=True)

    members = {image.name: checksum(image) for image in images}
    manifest = {"pool_guid": pool_guid, "files": expected,
                "snapshot_files": ["data", "payload.bin"], "members": members,
                "interrupted_after_sync": interrupt}
    if partitions:
        manifest["gpt_partitions"] = partitions
    (work / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    images_manifest = "".join(f"{digest}  {name}\n" for name, digest in members.items())
    (work / "members.sha256").write_text(images_manifest)
    print(images_manifest, end="")


def run(*args):
    return subprocess.run(args, check=True, text=True, stdout=subprocess.PIPE,
                          timeout=120).stdout


def check_tree(root, expected):
    require(root.is_dir(), f"Missing mounted directory {root}")
    require({path.name for path in root.iterdir()} - {".zfs"} == expected.keys(),
            f"Unexpected directory entries in {root}")
    for name, entry in sorted(expected.items()):
        path = root / name
        attributes = path.lstat()
        require(stat.S_ISREG(attributes.st_mode), f"{path} is not a regular file")
        require(attributes.st_size == entry["size"], f"Unexpected size for {path}")
        require(stat.S_IMODE(attributes.st_mode) == entry["mode"], f"Unexpected mode for {path}")
        metadata = f"mode {stat.S_IMODE(attributes.st_mode):04o}"
        if "mtime_ns" in entry:
            require(attributes.st_mtime_ns == entry["mtime_ns"], f"Unexpected mtime for {path}")
            metadata += f", mtime {attributes.st_mtime_ns} ns"
        if "finder_info" in entry:
            finder_info = os.getxattr(path, FINDER_INFO).hex()
            require(finder_info == entry["finder_info"], f"Unexpected FinderInfo for {path}")
            metadata += f", FinderInfo {finder_info}"
        digest = checksum(path)
        require(digest == entry["sha256"], f"Unexpected SHA-256 for {path}")
        print(f"Verified {path}: {attributes.st_size} bytes, {metadata}, SHA-256 {digest}", flush=True)


def receive_devices(temporary, devices, members, partitions):
    filenames = {f"member-{slot}.img" for slot in range(1, 5)}
    require(members.keys() == filenames and len(set(members.values())) == 4,
            "Expected four distinct fixture member hashes")
    by_digest = {digest: name for name, digest in members.items()}
    staging = temporary / "staging.img"
    imports = []
    disk_size = GPT_DISK_MIB * MIB if partitions else MEMBER_BYTES
    if partitions:
        require(partitions.keys() == members.keys() and
                len({part["guid"] for part in partitions.values()}) == 4,
                "Expected distinct GPT partition UUIDs for all four fixture images")
    for device in devices:
        require(re.fullmatch(r"/dev/vd[a-z]+", str(device)) is not None and
                stat.S_ISBLK(device.lstat().st_mode), f"Invalid fixture device {device}")
        block = Path("/sys/class/block", device.name)
        require((block / "ro").read_text().strip() == "1", f"Fixture device is writable: {device}")
        require(int((block / "size").read_text()) * 512 == disk_size,
                f"Unexpected size for fixture device {device}")
        if partitions:
            name = by_digest.pop(checksum(device), None)
            require(name is not None, f"Fixture disk does not match an expected member: {device}")
            partition = device.with_name(device.name + "1")
            info = block / partition.name
            expected = partitions[name]
            require(gpt_partition(device) == expected and stat.S_ISBLK(partition.lstat().st_mode) and
                    (info / "partition").read_text().strip() == "1" and
                    (info / "ro").read_text().strip() == "1" and
                    int((info / "start").read_text()) == expected["start"] and
                    int((info / "size").read_text()) == expected["sectors"],
                    f"Wrong read-only GPT partition: {partition}")
            imports.append((name, device, partition))
            print(f"Verified read-only disk {device}, GPT partition {partition}, "
                  f"UUID {expected['guid']} as {name}", flush=True)
        else:
            # File-vdev labels need regular files instead of the transport blocks.
            with device.open("rb") as source, staging.open("xb") as target:
                shutil.copyfileobj(source, target, MIB)
            name = by_digest.pop(checksum(staging), None)
            require(name is not None and staging.stat().st_size == MEMBER_BYTES,
                    f"Fixture device does not match an expected member: {device}")
            image = temporary / name
            staging.rename(image)
            image.chmod(0o400)
            imports.append((name, device, image))
            print(f"Verified read-only transport {device} as {name}", flush=True)
    return imports


def verify(manifest_file, devices):
    require(sys.platform == "linux" and os.geteuid() == 0, "Run the verification inside a disposable Linux guest")
    require(len(devices) in (3, 4) and len(set(devices)) == len(devices),
            "Expected three or four distinct read-only fixture devices")
    require(not run("zpool", "list", "-H", "-o", "name").strip(),
            "Use a guest without an imported pool")
    print(run("zfs", "version"), end="", flush=True)
    manifest = json.loads(manifest_file.read_text())
    guid = manifest["pool_guid"]
    require(re.fullmatch(r"[1-9][0-9]*", guid) is not None, "Invalid fixture pool GUID")
    expected_state = "ONLINE" if len(devices) == 4 else "DEGRADED"
    with tempfile.TemporaryDirectory(prefix="fskit-openzfs.") as temporary:
        work = Path(temporary)
        partitions = manifest.get("gpt_partitions")
        imports = receive_devices(work, devices, manifest["members"], partitions)
        search = [argument for _, _, image in imports for argument in ("-d", str(image))]
        altroot = work / "root"
        altroot.mkdir()
        interrupted = manifest.get("interrupted_after_sync") is True
        if partitions:
            # OpenZFS labels use 0 for an active pool and 1 for an exported pool.
            label_state = "0" if interrupted else "1"
            for _, _, image in imports:
                labels = run("zdb", "-l", str(image))
                require(set(re.findall(r"(?m)^    pool_guid: ([0-9]+)$", labels)) == {guid} and
                        set(re.findall(r"(?m)^    state: ([0-9]+)$", labels)) == {label_state},
                        f"Unexpected on-disk label identity or state for {image}")
                state_name = "active" if interrupted else "exported"
                print(f"Verified {image} labels for pool {guid}, state {state_name}", flush=True)
        active = ["-f"] if interrupted else []
        run("zpool", "import", "-N", "-R", str(altroot), "-o", "readonly=on",
            *active, *search, guid)
        try:
            require(run("zpool", "get", "-H", "-o", "value", "guid", POOL).strip() == guid,
                    "Unexpected imported pool GUID")
            require(run("zpool", "get", "-H", "-o", "value", "readonly", POOL).strip() == "on",
                    "Imported fixture is writable")
            run("zfs", "mount", "-o", "ro", POOL)
            mountpoint = Path(run("zfs", "get", "-H", "-o", "value", "mountpoint", POOL).strip())
            require(mountpoint.is_relative_to(altroot) and os.path.ismount(mountpoint),
                    "Fixture is not mounted under the temporary guest root")
            require(os.statvfs(mountpoint).f_flag & os.ST_RDONLY, "Fixture mount is writable")
            try:
                descriptor = os.open(mountpoint / "write-probe", os.O_WRONLY | os.O_CREAT | os.O_EXCL)
            except OSError as error:
                require(error.errno == errno.EROFS, f"Unexpected write rejection: {error}")
            else:
                os.close(descriptor)
                raise RuntimeError("The read-only fixture accepted a write")
            print(f"Pool {guid} imported with readonly=on and mounted read-only. Write returned EROFS.",
                  flush=True)
            check_tree(mountpoint, manifest["files"])
            snapshot = mountpoint / ".zfs" / "snapshot" / SNAPSHOT
            check_tree(snapshot, {name: manifest["files"][name] for name in manifest["snapshot_files"]})
            status = run("zpool", "status", "-P", POOL)
            print(status, end="", flush=True)
            require(re.search(rf"(?m)^\s*state: {expected_state}$", status) is not None,
                    f"Expected pool state {expected_state}")
            require(re.search(rf"(?m)^\s*raidz1-0\s+{expected_state}\s+0\s+0\s+0$", status)
                    is not None, "Unexpected RAIDZ1 status or I/O errors")
            for _, _, image in imports:
                require(re.search(rf"(?m)^\s*{re.escape(str(image))}\s+ONLINE\s+0\s+0\s+0$",
                                  status) is not None, f"Unexpected status or I/O errors for {image}")
            require("errors: No known data errors" in status, "OpenZFS reported data errors")
        finally:
            run("zpool", "export", POOL)
        for name, device, image in imports:
            require(checksum(device) == manifest["members"][name], f"Changed fixture disk {device}")
            if not partitions:
                require(checksum(image) == manifest["members"][name], f"Changed member {image}")
    print(f"Independent OpenZFS recovery passed ({expected_state}, {len(devices)} attached members)")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="operation", required=True)
    make = subparsers.add_parser("create", help="create a fresh private macOS fixture")
    make.add_argument("--build", type=Path, default=Path.cwd())
    make.add_argument("--pool-tool", type=Path)
    make.add_argument("--disk-tool", type=Path,
                      help="create GPT partition vdevs through this disk tool")
    make.add_argument("--files-tool", type=Path)
    make.add_argument("--writer", type=Path, help="matching fskit-remote-test binary")
    make.add_argument("--interrupt-after-sync", action="store_true",
                      help="kill the private service after the last synchronized file write")
    recover = subparsers.add_parser("verify", help="read a fixture in a disposable Linux guest")
    recover.add_argument("manifest", type=Path)
    recover.add_argument("devices", nargs="+", type=Path)
    args = parser.parse_args()
    if args.operation == "create":
        create(args.build.resolve(), args.pool_tool, args.files_tool, args.writer,
               args.interrupt_after_sync, args.disk_tool)
    else:
        verify(args.manifest, args.devices)


if __name__ == "__main__":
    main()
