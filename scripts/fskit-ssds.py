#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Select APFS volumes on four external physical disks for the userspace FSKit pool."""

import argparse
from contextlib import ExitStack
import errno
from functools import lru_cache
import os
from pathlib import Path
import plistlib
import re
import shlex
import stat
import subprocess
import sys
from ctypes import CDLL, POINTER, byref, c_int, c_void_p, get_errno
from dataclasses import dataclass
from typing import Optional
from uuid import UUID


PHYSICAL_BUS_PROTOCOLS = (
    "USB", "Thunderbolt", "PCI-Express", "SATA", "Serial ATA", "FireWire", "SAS",
    "USB 4", "Thunderbolt 3", "Thunderbolt 4",
)
VOLUMES = Path("/Volumes")
DEVELOPMENT = VOLUMES / "Entwicklung"
BACKEND = Path(__file__).resolve().parents[1] / "zfs-fskit-pool"
MIB = 1024 * 1024
MIN_MIB = 64
MAX_MIB = (2**63 - 1) // MIB
MAX_GENERATION = 16**12 - 1
WHOLE = re.compile(r"disk[0-9]+\Z")
PARTITION = re.compile(r"disk[0-9]+(?:s[0-9]+)+\Z")
POOL = re.compile(r"[A-Za-z][A-Za-z0-9_.-]{0,62}\Z")
DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
SOCKET_PATH_MAX = 103
ACL_TYPE_EXTENDED = 0x100
ACL_FIRST_ENTRY = 0
ACL_NEXT_ENTRY = -1
ACL_EXTENDED_DENY = 2


class SelectionError(Exception):
    pass


def require(condition, message):
    if not condition:
        raise SelectionError(message)


def uuid_text(value):
    try:
        result = UUID(value)
        if result.int:
            return str(result).upper()
    except (AttributeError, TypeError, ValueError):
        pass
    raise SelectionError("Expected a nonzero UUID in diskutil data or a member reference")


def disk_id(value, pattern=PARTITION):
    require(isinstance(value, str) and pattern.fullmatch(value),
            "Expected a disk identifier in diskutil data")
    return value


def plist_array(value, key):
    result = value.get(key)
    require(isinstance(result, list), f"diskutil data has no valid {key} list")
    return result


def plist_records(value, key):
    result = plist_array(value, key)
    require(all(isinstance(record, dict) for record in result),
            f"diskutil data has an invalid record in {key}")
    return result


def diskutil(*args):
    try:
        result = subprocess.run(["/usr/sbin/diskutil", *args], check=True,
                                capture_output=True, timeout=150)
        result = plistlib.loads(result.stdout)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        raise SelectionError(f"diskutil {shlex.join(args)} failed") from error
    require(isinstance(result, dict), "diskutil returned an invalid plist")
    return result


def external_disks(read):
    details = read("list", "-plist", "external", "physical")
    return {disk_id(item, WHOLE) for item in plist_array(details, "WholeDisks")}


def approved_whole_disk(info, identifier):
    return (info.get("DeviceIdentifier") == identifier and info.get("WholeDisk") is True and
            info.get("Internal") is False and info.get("OSInternalMedia") is False and
            info.get("VirtualOrPhysical") == "Physical" and
            info.get("BusProtocol") in PHYSICAL_BUS_PROTOCOLS)


def show_inventory(read):
    count = 0
    for identifier in sorted(external_disks(read), key=lambda item: int(item[4:])):
        info = read("info", "-plist", identifier)
        if approved_whole_disk(info, identifier):
            capacity = info.get("TotalSize")
            size = f"{capacity} bytes" if type(capacity) is int and capacity > 0 else "size unavailable"
            print(f"{identifier}  {info['BusProtocol']}  {size}")
            count += 1
    print(f"Matching external physical disks: {count}")
    return 0


@dataclass(frozen=True)
class Reference:
    volume_uuid: str
    store_uuid: str
    generation: str

    @classmethod
    def parse(cls, text):
        fields = text.split(":")
        require(len(fields) == 3 and re.fullmatch(r"[0-9a-f]{12}", fields[2]),
                "Expected VOLUME-UUID:STORE-UUID:GENERATION")
        return cls(uuid_text(fields[0]), uuid_text(fields[1]), fields[2])

    def __str__(self):
        return f"{self.volume_uuid}:{self.store_uuid}:{self.generation}"


@dataclass(frozen=True)
class Volume:
    mount: Path
    volume_uuid: str
    store_uuid: str
    parent: str
    identifier: str


class Inventory:
    def __init__(self, read=diskutil, is_mount=Path.is_mount,
                 volumes_root=VOLUMES, development=DEVELOPMENT):
        self.read = read
        self.is_mount = is_mount
        self.volumes_root = volumes_root
        self.containers = plist_records(read("apfs", "list", "-plist"), "Containers")
        self.external = external_disks(read)
        self.protected = self.parents(self.info("/"))
        if self.is_mount(development):
            self.protected.update(self.parents(self.info(str(development))))
        for container in self.containers:
            if any(str(volume.get("Name", "")).casefold() == "entwicklung" or
                   "System" in plist_array(volume, "Roles")
                   for volume in plist_records(container, "Volumes")):
                self.protected.update(self.store(store)[0] for store in
                                      plist_records(container, "PhysicalStores"))

    def info(self, target):
        return self.read("info", "-plist", target)

    def store(self, record):
        device = disk_id(record.get("DeviceIdentifier"))
        details = self.info(device)
        require(details.get("DeviceIdentifier") == device and
                details.get("WholeDisk") is False,
                "An APFS physical store did not resolve to a partition")
        parent = disk_id(details.get("ParentWholeDisk"), WHOLE)
        require(device.startswith(parent + "s"),
                "The APFS physical store has an inconsistent parent")
        return parent, details

    def parents(self, info):
        reference = info.get("APFSContainerReference")
        if reference:
            matches = [container for container in self.containers
                       if container.get("ContainerReference") == reference]
            require(len(matches) == 1, "Cannot identify a protected APFS container")
            stores = plist_records(matches[0], "PhysicalStores")
            require(stores, "Cannot identify a protected APFS physical store")
            return {self.store(store)[0] for store in stores}
        require(info.get("FilesystemType") != "apfs",
                "Cannot identify the physical parent of a protected APFS volume")
        return {disk_id(info.get("ParentWholeDisk") or info.get("DeviceIdentifier"),
                        WHOLE)}

    def find(self, volume_uuid):
        matches = [(container, volume) for container in self.containers
                   for volume in plist_records(container, "Volumes")
                   if uuid_text(volume.get("APFSVolumeUUID")) == volume_uuid]
        require(len(matches) <= 1, f"Duplicate mounted inventory UUID {volume_uuid}")
        return matches[0] if matches else None

    def from_mount(self, mount):
        mount = Path(mount)
        require(mount.parent == self.volumes_root and mount.is_absolute() and
                mount.resolve() == mount and self.is_mount(mount),
                f"Select an existing, canonical mount point under {self.volumes_root}")
        info = self.info(str(mount))
        result = self.from_uuid(uuid_text(info.get("VolumeUUID")), info, write=True)
        require(result is not None and result.mount == mount,
                f"{mount} does not match the APFS volume in diskutil")
        return result

    def from_uuid(self, volume_uuid, info=None, *, write):
        found = self.find(volume_uuid)
        if found is None:
            return None
        container, volume = found
        device = disk_id(volume.get("DeviceIdentifier"))
        info = self.info(device) if info is None else info
        require(info.get("DeviceIdentifier") == device and
                uuid_text(info.get("VolumeUUID")) == volume_uuid and
                info.get("APFSContainerReference") == container.get("ContainerReference") and
                info.get("FilesystemType") == "apfs",
                "The diskutil volume identity changed or did not match APFS")
        require(plist_array(volume, "Roles") == [] and
                str(info.get("VolumeName", "")).casefold() != "entwicklung",
                "Select a role-free data volume outside the system and development disks")
        stores = plist_records(container, "PhysicalStores")
        require(len(stores) == 1, "Select an APFS container with exactly one physical store")
        parent, details = self.store(stores[0])
        require(parent not in self.protected,
                "The selected volume is backed by a system or development disk")
        require(parent in self.external, "The selected volume has no external physical parent")
        store_uuid = uuid_text(stores[0].get("DiskUUID"))
        require(uuid_text(details.get("DiskUUID")) == store_uuid,
                "The APFS physical-store UUID changed")
        whole = self.info(parent)
        require(approved_whole_disk(whole, parent),
                f"{parent} requires an external physical whole disk with a supported bus protocol")
        if write:
            require(whole.get("WritableMedia") is True,
                    f"{parent} requires writable media")
            require(whole.get("SMARTStatus") in (None, "Not Supported", "Unknown", "Verified"),
                    f"{parent} has a non-verified SMART status")
        mount = info.get("MountPoint")
        if not mount:
            return None
        require(isinstance(mount, str), "Invalid mount point in diskutil data")
        mount = Path(mount)
        require(mount.parent == self.volumes_root and mount.resolve() == mount and
                self.is_mount(mount), f"The volume is not mounted canonically at {mount}")
        require(info.get("GlobalPermissionsEnabled") is True,
                f"{mount} requires ownership enforcement (disable Ignore ownership on this volume)")
        require(info.get("WritableVolume") is True,
                f"{mount} requires a writable volume")
        return Volume(mount, volume_uuid, store_uuid, parent, device)


def confirm_distinct(volumes):
    for key in ("volume_uuid", "store_uuid", "parent"):
        require(len({getattr(volume, key) for volume in volumes}) == len(volumes),
                "Each pool slot must use a different external physical disk")


@lru_cache(maxsize=1)
def acl_api():
    library = CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
    library.acl_get_fd_np.argtypes = [c_int, c_int]
    library.acl_get_fd_np.restype = c_void_p
    library.acl_free.argtypes = [c_void_p]
    library.acl_get_entry.argtypes = [c_void_p, c_int, POINTER(c_void_p)]
    library.acl_get_tag_type.argtypes = [c_void_p, POINTER(c_int)]
    return library


def require_private_acl(fd, volume_root=False):
    library = acl_api()
    acl = library.acl_get_fd_np(fd, ACL_TYPE_EXTENDED)
    if not acl:
        failure = get_errno()
        if failure != errno.ENOENT:
            raise OSError(failure, os.strerror(failure))
        return
    try:
        require(volume_root, "The private directory or file must have no extended ACL")
        # A mounted volume root may have a deny-only ACL, such as everyone deny delete.
        entry = c_void_p()
        index = ACL_FIRST_ENTRY
        while library.acl_get_entry(acl, index, byref(entry)) == 0:
            tag = c_int()
            require(library.acl_get_tag_type(entry, byref(tag)) == 0 and
                    tag.value == ACL_EXTENDED_DENY,
                    "The volume root must have no extended ACL entries granting access")
            index = ACL_NEXT_ENTRY
        failure = get_errno()
        if failure != errno.EINVAL:
            raise OSError(failure, os.strerror(failure))
    finally:
        library.acl_free(acl)


@dataclass
class Member:
    slot: int
    volume: Volume
    reference: Reference
    root_fd: int
    path: Path
    directory_fd: Optional[int]
    size: Optional[int]


class Workspace:
    def __init__(self, inventory, stack, uid, check_acl=require_private_acl):
        self.inventory = inventory
        self.stack = stack
        self.uid = uid
        self.check_acl = check_acl
        self.dirname = f"OpenZFS-FSKit-{uid}"

    def pin(self, path, flags, parent=None):
        fd = os.open(path, flags, dir_fd=parent)
        self.stack.callback(os.close, fd)
        return fd

    def open_directory(self, root_fd):
        fd = self.pin(self.dirname, DIR_FLAGS, root_fd)
        details = os.fstat(fd)
        require(details.st_uid == self.uid and stat.S_IMODE(details.st_mode) == 0o700 and
                details.st_dev == os.fstat(root_fd).st_dev,
                f"{self.dirname} must be a private, user-owned directory on its selected volume")
        self.check_acl(fd)
        return fd

    def check_member(self, pool, slot, volume, reference, new=False, missing=False):
        require(reference.store_uuid == volume.store_uuid,
                f"Physical store changed for slot {slot} ({volume.mount})")
        root_fd = self.pin(volume.mount, DIR_FLAGS)
        root = os.fstat(root_fd)
        require(root.st_uid in (0, self.uid) and not root.st_mode & 0o022,
                f"The volume root {volume.mount} must be writable only by its owner")
        self.check_acl(root_fd, volume_root=True)
        name = f"{pool}.{slot}.{reference.generation}.vdev"
        path = volume.mount / self.dirname / name
        require(len(os.fsencode(path)) < 1024, "The derived vdev path is too long")
        try:
            directory_fd = self.open_directory(root_fd)
        except FileNotFoundError:
            if missing:
                return None
            require(new, f"Missing private vdev directory for slot {slot}")
            directory_fd = None
        details = None
        if directory_fd is not None:
            try:
                details = os.stat(name, dir_fd=directory_fd, follow_symlinks=False)
            except FileNotFoundError:
                pass
        if missing:
            require(details is None, f"Slot {slot} is present. Use replace instead of recover")
            return None
        if new:
            require(details is None, f"The new vdev path already exists: {path}")
            require(directory_fd is not None or os.access(volume.mount, os.W_OK | os.X_OK),
                    f"Cannot create a private vdev directory at {volume.mount}")
            return Member(slot, volume, reference, root_fd, path, directory_fd, None)
        require(details is not None and stat.S_ISREG(details.st_mode) and
                details.st_nlink == 1 and details.st_uid == self.uid and
                stat.S_IMODE(details.st_mode) == 0o600 and details.st_dev == root.st_dev,
                f"Expected a private, user-owned regular vdev file at {path}")
        fd = self.pin(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, directory_fd)
        pinned = os.fstat(fd)
        require(pinned == details, f"The vdev file changed during selection: {path}")
        self.check_acl(fd)
        require(details.st_size % MIB == 0 and MIN_MIB <= details.st_size // MIB <= MAX_MIB,
                f"Invalid vdev size at {path}")
        return Member(slot, volume, reference, root_fd, path, directory_fd, details.st_size)

    def new_member(self, pool, slot, mount, generation):
        volume = self.inventory.from_mount(mount)
        reference = Reference(volume.volume_uuid, volume.store_uuid, generation)
        return self.check_member(pool, slot, volume, reference, new=True)

    def existing_member(self, pool, slot, text, *, write, missing=False):
        reference = Reference.parse(text)
        volume = self.inventory.from_uuid(reference.volume_uuid, write=write and not missing)
        if volume is None and missing:
            return None
        require(volume is not None, f"Slot {slot} is unavailable. Attach its recorded APFS volume")
        return self.check_member(pool, slot, volume, reference, missing=missing)

    def check_space(self, member, mib):
        fd = member.directory_fd if member.directory_fd is not None else member.root_fd
        details = os.fstatvfs(fd)
        available = max(0, details.f_bavail) * details.f_frsize
        require(available >= mib * MIB,
                f"Slot {member.slot} at {member.volume.mount} has {available // MIB} MiB available, "
                f"but requires {mib} MiB")

    def prepare(self, member):
        if member.directory_fd is None:
            try:
                os.mkdir(self.dirname, mode=0o700, dir_fd=member.root_fd)
            except FileExistsError:
                pass
            member.directory_fd = self.open_directory(member.root_fd)

    def recheck_path(self, member):
        require(os.path.samestat(os.fstat(member.root_fd), member.volume.mount.lstat()) and
                self.inventory.is_mount(member.volume.mount),
                f"The mount changed during selection: {member.volume.mount}")
        info = self.inventory.info(str(member.volume.mount))
        require(info.get("DeviceIdentifier") == member.volume.identifier and
                uuid_text(info.get("VolumeUUID")) == member.reference.volume_uuid and
                info.get("GlobalPermissionsEnabled") is True and
                info.get("WritableVolume") is True,
                f"The volume identity or ownership changed: {member.volume.mount}")
        if member.directory_fd is not None:
            require(os.path.samestat(os.fstat(member.directory_fd), member.path.parent.lstat()),
                    f"The vdev directory changed during selection: {member.path.parent}")


def parser():
    result = argparse.ArgumentParser(description=__doc__)
    commands = result.add_subparsers(dest="operation", required=True)
    commands.add_parser("inventory", help="list matching external physical disks")
    for operation in ("plan", "create", "status", "serve", "serve-ro", "snapshot",
                      "scrub", "replace", "recover"):
        command = commands.add_parser(operation)
        command.add_argument("pool")
        if operation in ("plan", "create"):
            command.add_argument("mib", type=int, help="reserved MiB per physical disk")
            command.add_argument("volumes", nargs=4, metavar="MOUNT")
        else:
            if operation == "snapshot":
                command.add_argument("snapshot")
            if operation in ("replace", "recover"):
                command.add_argument("slot", type=int, choices=range(1, 5))
                command.add_argument("new_volume", metavar="NEW-MOUNT")
            command.add_argument("references", nargs=4, metavar="MEMBER")
        if operation in ("plan", "create", "replace", "recover"):
            command.add_argument("--generation", type=int,
                                 help="use a different positive generation for the new file")
        if operation in ("serve", "serve-ro"):
            command.add_argument("--socket", metavar="ABSOLUTE_PATH",
                                 help="use a local socket in an existing private directory")
        if operation != "plan":
            command.add_argument("--dry-run", action="store_true", help="validate without writing")
    return result


def generation_text(value):
    require(1 <= value <= MAX_GENERATION,
            f"Specify a generation from 1 to {MAX_GENERATION}")
    return f"{value:012x}"


def socket_destination(value, workspace):
    path = Path(value)
    require(path.is_absolute() and value == str(path) and path.name not in ("", "..") and
            "\0" not in value, "The socket requires a canonical absolute file path")
    require(len(os.fsencode(value)) <= SOCKET_PATH_MAX,
            f"The socket path must be at most {SOCKET_PATH_MAX} bytes")
    directory = path.parent
    require(directory.resolve(strict=True) == directory,
            "The socket parent must be an existing canonical directory")
    fd = workspace.pin(directory, DIR_FLAGS)
    details = os.fstat(fd)
    require(os.path.samestat(directory.lstat(), details) and details.st_uid == workspace.uid and
            stat.S_IMODE(details.st_mode) == 0o700,
            "The socket parent must be owned by the current user with mode 0700")
    workspace.check_acl(fd)
    try:
        os.stat(path.name, follow_symlinks=False, dir_fd=fd)
    except FileNotFoundError:
        return str(path)
    raise SelectionError("The socket path already exists")


def execute(args, workspace, run_backend):
    operation = args.operation
    pool = args.pool
    require(POOL.fullmatch(pool) and pool not in ("mirror", "raidz", "draid", "spare", "log"),
            "Use a pool name of up to 63 letters, digits, dots, underscores or hyphens, "
            "beginning with a letter")
    new = []
    if operation in ("plan", "create"):
        mib = args.mib
        require(MIN_MIB <= mib <= MAX_MIB, f"Specify {MIN_MIB} to {MAX_MIB} MiB per member")
        generation = generation_text(1 if args.generation is None else args.generation)
        members = [workspace.new_member(pool, slot, mount, generation)
                   for slot, mount in enumerate(args.volumes, 1)]
        new = members
        command = ["create-sized", pool, *(str(member.path) for member in members), str(mib)]
        final = members
    else:
        parsed = [Reference.parse(reference) for reference in args.references]
        require(len({ref.volume_uuid for ref in parsed}) == 4 and
                len({ref.store_uuid for ref in parsed}) == 4,
                "The member references must describe four distinct volumes and stores")
        write = operation not in ("status", "serve-ro")
        members = [workspace.existing_member(pool, slot, reference, write=write,
                                             missing=operation == "recover" and slot == args.slot)
                   for slot, reference in enumerate(args.references, 1)]
        present = [member for member in members if member is not None]
        confirm_distinct([member.volume for member in present])
        sizes = {member.size for member in present}
        require(len(sizes) == 1, "The existing vdev files must have the same size")
        mib = sizes.pop() // MIB
        paths = [str(member.path) if member is not None else "-" for member in members]
        command = [operation, pool, *paths]
        final = members.copy()
        if operation in ("replace", "recover"):
            next_generation = int(parsed[args.slot - 1].generation, 16) + 1
            generation = generation_text(
                next_generation if args.generation is None else args.generation)
            replacement = workspace.new_member(pool, args.slot, args.new_volume, generation)
            final[args.slot - 1] = replacement
            new = [replacement]
            extra = [str(args.slot)] if operation == "replace" else []
            command = [operation + "-sized", pool, *paths, *extra, str(replacement.path), str(mib)]
        elif operation == "snapshot":
            command.append(args.snapshot)
    confirm_distinct([member.volume for member in final])
    for member in new:
        workspace.check_space(member, mib)
    selected = [member for member in members if member is not None]
    if operation in ("replace", "recover"):
        selected += new
    for member in selected:
        workspace.recheck_path(member)
    socket_option = getattr(args, "socket", None)
    socket_path = None
    if socket_option is not None:
        socket_path = socket_destination(socket_option, workspace)
    dry_run = operation == "plan" or args.dry_run
    if dry_run or new:
        print(f"{mib} MiB per member")
        for member in final:
            print(f"  {member.slot}: {member.path} [{member.volume.parent}]")
        if socket_path is not None:
            print(f"Local socket: {socket_path}")
        references = shlex.join(str(member.reference) for member in final)
        print(f"Proposed member references: {references}", flush=True)
    if dry_run:
        return 0
    for member in new:
        workspace.prepare(member)
        workspace.recheck_path(member)
    result = run_backend(command, socket_path)
    if not result and new:
        print(f"Member references: {references}", flush=True)
    return result


def backend(command, socket_path=None):
    require(BACKEND.is_file() and os.access(BACKEND, os.X_OK),
            "Build zfs-fskit-pool with scripts/fskit-build.sh first")
    environment = os.environ.copy()
    environment.pop("ZFS_FSKIT_SOCKET", None)
    if socket_path is not None:
        environment["ZFS_FSKIT_SOCKET"] = socket_path
    with subprocess.Popen([str(BACKEND), *command], env=environment) as process:
        try:
            return process.wait()
        except KeyboardInterrupt:
            # The foreground process receives the terminal interrupt, exports and exits.
            return process.wait()


def main(argv=None):
    args = parser().parse_args(argv)
    try:
        require(sys.platform == "darwin", "This tool requires macOS and diskutil")
        require(os.geteuid() and os.geteuid() == os.getuid(), "Run as an ordinary user")
        if args.operation == "inventory":
            return show_inventory(diskutil)
        if args.operation != "plan" and not args.dry_run:
            require(BACKEND.is_file() and os.access(BACKEND, os.X_OK),
                    "Build zfs-fskit-pool with scripts/fskit-build.sh first")
        os.umask(0o077)
        with ExitStack() as stack:
            return execute(args, Workspace(Inventory(), stack, os.geteuid()), backend)
    except (SelectionError, OSError) as error:
        print(f"fskit-ssds: {error}", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        return 130


if __name__ == "__main__":
    sys.exit(main())
