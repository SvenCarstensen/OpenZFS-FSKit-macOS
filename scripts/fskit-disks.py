#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Select four unmounted ZFS GPT slices for a direct FSKit pool."""

import argparse
import ctypes
from dataclasses import dataclass
import os
from pathlib import Path
import plistlib
import re
import shlex
import stat
import struct
import subprocess
import sys
from xml.parsers.expat import ExpatError


BACKEND = Path(__file__).resolve().parents[1] / "zfs-fskit-disks"
DEVELOPMENT = Path("/Volumes/Entwicklung")
GPT = "GUID_partition_scheme"
ZFS = "6A898CC3-1DD2-11B2-99A6-080020736631"
ZFS_CONTENT = frozenset((ZFS, "ZFS", "APPLE_ZFS"))
EFI_CONTENT = frozenset(("EFI", "C12A7328-F81F-11D2-BA4B-00A0C93EC93B"))
PHYSICAL_BUS_PROTOCOLS = (
    "USB", "Thunderbolt", "PCI-Express", "SATA", "Serial ATA", "FireWire", "SAS",
    "USB 4", "Thunderbolt 3", "Thunderbolt 4",
)
MAPPED_CONTENT = frozenset((
    "7C3457EF-0000-11AA-AA11-00306543ECAC",  # APFS
    "69646961-6700-11AA-AA11-00306543ECAC",  # APFS iBoot system container
    "52637672-7900-11AA-AA11-00306543ECAC",  # APFS recovery
    "EF57347C-0000-11AA-AA11-00306543ECAC",  # APFS volume
    "53746F72-6167-11AA-AA11-00306543ECAC",  # CoreStorage
    "52414944-0000-11AA-AA11-00306543ECAC",  # Apple RAID
    "52414944-5F4F-11AA-AA11-00306543ECAC",  # Apple RAID (offline)
    "FA709C7E-65B1-4593-BFD5-E71D61DE9B02",  # SoftRAID
    "BBBA6DF5-F46F-4A89-8F59-8765B2727503",  # SoftRAID cache
))
WHOLE = re.compile(r"disk(?:0|[1-9][0-9]*)")
SLICE = re.compile(r"(disk(?:0|[1-9][0-9]*))s[1-9][0-9]*")
DEVICE = re.compile(r"(disk(?:0|[1-9][0-9]*))(?:s[1-9][0-9]*)*")
UUID = re.compile(r"[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}", re.ASCII | re.I)
POOL = re.compile(r"[A-Za-z][A-Za-z0-9_.-]{0,62}")
MIN_SIZE = 64 * 1024 * 1024
BLOCK_SIZE = 4096
WRITES = frozenset(("create", "serve", "snapshot", "scrub"))
READ_ONLY = frozenset(("status", "serve-ro"))


class SelectionError(Exception):
    pass


def require(condition, message):
    if not condition:
        raise SelectionError(message)


def partition_uuid(value):
    require(isinstance(value, str) and UUID.fullmatch(value) and
            value != "00000000-0000-0000-0000-000000000000",
            "Expected a nonzero GPT partition UUID in hyphenated form")
    return value.upper()


def identifier(value, pattern):
    require(isinstance(value, str) and pattern.fullmatch(value),
            "Invalid BSD disk identifier in inventory")
    return value


def array(plist, key):
    entries = plist.get(key)
    require(isinstance(entries, list), f"Invalid {key} list in inventory")
    return entries


def records(plist, key):
    entries = array(plist, key)
    require(all(isinstance(entry, dict) for entry in entries),
            f"Invalid record in inventory {key}")
    return entries


def read_plist(command):
    try:
        process = subprocess.run(command, check=True, capture_output=True, timeout=120)
        result = plistlib.loads(process.stdout)
    except (OSError, ValueError, ExpatError, subprocess.SubprocessError) as error:
        raise SelectionError(f"{Path(command[0]).name} inventory query failed") from error
    require(isinstance(result, dict), f"{Path(command[0]).name} returned an invalid plist")
    return result


def diskutil(*args):
    return read_plist(["/usr/sbin/diskutil", *args])


def hdiutil():
    return read_plist(["/usr/bin/hdiutil", "info", "-plist"])


def local_volume(fd):
    # Darwin's attrlist ABI: bitmap count 5, with ATTR_VOL_INFO and ATTR_VOL_MOUNTFLAGS.
    attributes = struct.pack("=HHIIIII", 5, 0, 0, 0x80004000, 0, 0, 0)
    result = (ctypes.c_uint32 * 2)()
    query = ctypes.CDLL("/usr/lib/libSystem.B.dylib").fgetattrlist
    query.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_void_p,
                      ctypes.c_size_t, ctypes.c_ulong]
    return (query(fd, attributes, result, ctypes.sizeof(result), 0) == 0 and
            result[0] == ctypes.sizeof(result) and bool(result[1] & 0x00001000))  # MNT_LOCAL


def content(info):
    value = info.get("Content")
    require(isinstance(value, str) and value, "Inventory has no valid media content type")
    return value.upper()


def check_unmounted(info, device):
    require(info.get("MountPoint") == "" and info.get("Mounted", False) is False,
            f"{device} has a mounted volume or unknown mount state")


def protected_name(info):
    for key in ("VolumeName", "MediaName", "IORegistryEntryName"):
        value = info.get(key)
        if isinstance(value, str) and value.casefold() == "entwicklung":
            return True
    return False


def mapped(info):
    media_type = content(info)
    return (media_type in MAPPED_CONTENT or
            media_type.startswith(("APPLE_APFS", "APPLE_CORESTORAGE", "APPLE_RAID")) or
            str(info.get("FilesystemType", "")).casefold() == "apfs" or
            any(info.get(key) for key in (
                "APFSContainerReference", "APFSPhysicalStores", "CoreStorageLogicalVolumeUUID",
                "CoreStoragePhysicalVolumeUUID", "CoreStorageLogicalVolumeGroupUUID",
                "RAIDMaster", "RAIDSlice",
            )))


@dataclass(frozen=True)
class Member:
    uuid: str
    parent: str
    device: str
    size: int


class Inventory:
    def __init__(self, read, read_images, is_mount, virtual):
        self.read = read
        self.virtual = virtual
        self.images = records(read_images(), "images") if virtual else []
        category = ("virtual",) if virtual else ("external", "physical")
        filtered = read("list", "-plist", *category)
        self.allowed = {identifier(value, WHOLE) for value in array(filtered, "WholeDisks")}
        listing = read("list", "-plist")
        self.devices = {identifier(value, DEVICE) for value in array(listing, "AllDisks")}
        self.whole = {}
        self.partitions = {}
        for disk in records(listing, "AllDisksAndPartitions"):
            parent = identifier(disk.get("DeviceIdentifier"), WHOLE)
            require(parent not in self.whole, "Duplicate whole disk in inventory")
            self.whole[parent] = disk
            if disk.get("Content") != GPT:
                continue
            for entry in records(disk, "Partitions") if "Partitions" in disk else []:
                device = identifier(entry.get("DeviceIdentifier"), SLICE)
                require(SLICE.fullmatch(device)[1] == parent and device in self.devices,
                        "A GPT partition has an inconsistent whole parent")
                uuid = partition_uuid(entry.get("DiskUUID"))
                self.partitions.setdefault(uuid, []).append((parent, device))
        require(self.allowed <= self.whole.keys(), "Filtered and full disk inventories disagree")
        self.containers = records(read("apfs", "list", "-plist"), "Containers")
        self.protected = self.protected_parents()
        self.protected.update(self.parents(self.info("/")))
        if is_mount(DEVELOPMENT):
            self.protected.update(self.parents(self.info(str(DEVELOPMENT))))

    def info(self, target):
        return self.read("info", "-plist", target)

    def checked_info(self, device, whole):
        info = self.info(device)
        parent = device if whole else SLICE.fullmatch(device)[1]
        require(info.get("DeviceIdentifier") == device and
                info.get("DeviceNode") == f"/dev/{device}" and
                info.get("ParentWholeDisk") == parent and
                info.get("WholeDisk") is whole,
                f"Inventory identity or parent changed for {device}")
        return info

    def container_parents(self, container):
        stores = records(container, "PhysicalStores")
        require(stores, "An APFS container has no physical stores in inventory")
        parents = set()
        for store in stores:
            device = identifier(store.get("DeviceIdentifier"), DEVICE)
            if WHOLE.fullmatch(device):
                parents.add(device)
            else:
                parents.add(SLICE.fullmatch(identifier(device, SLICE))[1])
        return parents

    def protected_parents(self):
        parents = set()
        for container in self.containers:
            parents.update(self.container_parents(container))
        return parents

    def parents(self, info):
        container = info.get("APFSContainerReference")
        if container:
            container = identifier(container, WHOLE)
            matches = [entry for entry in self.containers
                       if entry.get("ContainerReference") == container]
            require(len(matches) == 1, "Cannot identify a protected APFS container")
            return self.container_parents(matches[0])
        require(str(info.get("FilesystemType", "")).casefold() != "apfs",
                "Cannot identify the parent of a protected APFS volume")
        return {identifier(info.get("ParentWholeDisk") or info.get("DeviceIdentifier"), WHOLE)}

    def image_identity(self, parent, children, device, write):
        whole = f"/dev/{parent}"
        attachments = []
        for image in self.images:
            entities = records(image, "system-entities")
            if any(entity.get("dev-entry") == whole for entity in entities):
                attachments.append((image, entities))
        require(len(attachments) == 1, f"{parent} requires exactly one hdiutil attachment")
        image, entities = attachments[0]
        paths = {f"/dev/{child}" for child in children} | {whole}
        attached = {entity.get("dev-entry") for entity in entities
                    if isinstance(entity.get("dev-entry"), str)}
        require(attached == paths and len(entities) == len(paths) and
                all(entity.get("mount-point", "") == "" for entity in entities),
                f"{parent} has mounted, mapped or inconsistent hdiutil devices")
        hints = {entity["dev-entry"]: entity.get("content-hint") for entity in entities}
        require(hints.get(whole) == GPT and str(hints.get(f"/dev/{device}")).upper() == ZFS,
                f"{parent} requires matching GPT and ZFS type hints in hdiutil")
        require(image.get("system-image", False) is False and not image.get("shadow-path") and
                (not write or image.get("writeable") is True),
                f"{parent} requires a standalone hdiutil image eligible for this operation")
        value = image.get("image-path")
        require(isinstance(value, str) and "\0" not in value, f"{parent} has no image path")
        path = Path(value)
        require(path.is_absolute() and str(path) == value and path.resolve(strict=True) == path,
                f"{parent} requires a canonical image file path")
        details = path.lstat()
        require(stat.S_ISREG(details.st_mode) and details.st_nlink == 1,
                f"{parent} requires a regular image file with one link")
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        try:
            require(os.fstat(fd) == details and local_volume(fd),
                    f"{parent} requires a stable image file on a local volume")
            return (details.st_dev, details.st_ino)
        finally:
            os.close(fd)

    def select(self, uuids, write, *, degraded=False):
        require(len(uuids) == (3 if degraded else 4) and (not degraded or not write),
                "Disk selection requires four members or three for read-only recovery")
        targets = []
        for uuid in uuids:
            matches = self.partitions.get(uuid, [])
            require(len(matches) == 1, f"Expected exactly one GPT partition with UUID {uuid}")
            parent, device = matches[0]
            targets.append((uuid, parent, device))
        require(len({parent for _, parent, _ in targets}) == len(targets),
                "Each member requires a separate whole disk")
        members = []
        image_files = set()
        for uuid, parent, device in targets:
            disk = self.whole[parent]
            require(parent in self.allowed and parent not in self.protected and
                    parent in self.devices and not protected_name(disk),
                    f"{parent} is ineligible or backs a system, Entwicklung or APFS volume")
            whole = self.checked_info(parent, whole=True)
            check_unmounted(whole, parent)
            require(whole.get("Content") == GPT and whole.get("Internal") is False and
                    whole.get("OSInternalMedia") is False and not whole.get("SystemImage") and
                    not protected_name(whole) and not mapped(whole),
                    f"{parent} requires an external GPT whole disk")
            if self.virtual:
                require(whole.get("VirtualOrPhysical") == "Virtual" and
                        whole.get("BusProtocol") == "Disk Image",
                        f"{parent} requires a virtual Disk Image in diskutil")
            else:
                require(whole.get("VirtualOrPhysical") == "Physical" and
                        whole.get("BusProtocol") in PHYSICAL_BUS_PROTOCOLS,
                        f"{parent} requires an external physical disk with a supported bus protocol")
                require(whole.get("SMARTStatus") in (None, "Not Supported", "Verified"),
                        f"{parent} has a non-verified SMART status")
            require(not write or whole.get("WritableMedia") is True,
                    f"{parent} requires writable media")
            children = {}
            efi = 0
            for entry in records(disk, "Partitions"):
                child = entry["DeviceIdentifier"]
                require(child not in children, f"Duplicate partition {child} in inventory")
                details = self.checked_info(child, whole=False)
                check_unmounted(details, child)
                require(not mapped(details) and not mapped(entry) and
                        not any(record.get("OSInternalMedia") or record.get("OSInternal") or
                                record.get("SystemImage") or protected_name(record)
                                for record in (details, entry)),
                        f"{child} is mapped or reserved for the system or Entwicklung")
                if child != device:
                    efi += 1
                    require(efi == 1 and content(entry) in EFI_CONTENT and
                            content(details) in EFI_CONTENT,
                            f"{parent} permits only one unmounted EFI sibling")
                children[child] = (entry, details)
            require({child for child in self.devices if child.startswith(parent + "s")} ==
                    children.keys(), f"{parent} has nested or unlisted child devices")
            if self.virtual:
                image_file = self.image_identity(parent, children, device, write)
                require(image_file not in image_files, "Each member requires a separate image file")
                image_files.add(image_file)
            entry, details = children[device]
            require(partition_uuid(details.get("DiskUUID")) == uuid and
                    details.get("PartitionMapPartition") is True and
                    content(entry) in ZFS_CONTENT and content(details) in ZFS_CONTENT and
                    str(details.get("PartitionType", ZFS)).upper() in ZFS_CONTENT,
                    f"{device} requires the ZFS GPT partition type {ZFS} and matching UUID")
            require(not write or details.get("WritableMedia") is True,
                    f"{device} requires writable media")
            size = details.get("TotalSize")
            require(type(size) is int and size >= MIN_SIZE and size % BLOCK_SIZE == 0 and
                    entry.get("Size") == size,
                    f"{device} requires a consistent size of at least 64 MiB in 4 KiB multiples")
            members.append(Member(uuid, parent, device, size))
        return members


def parser():
    result = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    result.add_argument("--virtual", action="store_true", help="use separate HDI images")
    result.add_argument("--sudo", action="store_true", help="elevate a virtual disk operation")
    commands = result.add_subparsers(dest="operation", required=True)
    for operation in ("plan", "serve", "serve-ro", "status", "snapshot", "scrub", "create"):
        command = commands.add_parser(operation, allow_abbrev=False)
        command.add_argument("pool")
        command.add_argument("uuids", nargs=4, metavar="UUID",
                             help="use '-' in the missing member's slot for read-only recovery"
                             if operation in READ_ONLY else None)
        if operation == "snapshot":
            command.add_argument("snapshot")
        if operation == "create":
            command.add_argument("--confirm-destroy", action="store_true",
                                 help="authorize initializing the four specified slices")
        if operation in ("serve", "serve-ro"):
            command.add_argument("--socket", metavar="ABSOLUTE_PATH",
                                 help="use a socket in an existing private directory")
    return result


def socket_destination(value, uid):
    path = Path(value)
    require(path.is_absolute() and value == str(path) and path.name not in ("", "..") and
            "\0" not in value and len(os.fsencode(value)) <= 103,
            "The socket requires a canonical absolute path of at most 103 bytes")
    parent = path.parent
    require(parent.resolve(strict=True) == parent, "The socket parent must be canonical")
    details = parent.lstat()
    require(stat.S_ISDIR(details.st_mode) and details.st_uid == uid and
            stat.S_IMODE(details.st_mode) == 0o700,
            "The socket parent must be an existing directory owned by the caller with mode 0700")
    require(not os.path.lexists(path), "The socket path already exists")
    return value


def execute(args, uid, read, read_images, is_mount, run_backend):
    operation = args.operation
    require(POOL.fullmatch(args.pool) and args.pool not in ("mirror", "raidz", "draid", "spare", "log"),
            "Use a pool name of up to 63 letters, digits, dots, underscores or hyphens, "
            "beginning with a letter")
    require(len(args.uuids) == 4, "Specify all four member slots in order")
    missing = args.uuids.count("-")
    require(missing <= 1, "Specify '-' for at most one missing pool member")
    require(not missing or operation in READ_ONLY,
            "A missing member is supported only by status and serve-ro")
    refs = [uuid if uuid == "-" else partition_uuid(uuid) for uuid in args.uuids]
    uuids = [uuid for uuid in refs if uuid != "-"]
    require(len(set(uuids)) == len(uuids), "Specify different GPT partition UUIDs")
    require(not args.sudo or args.virtual and operation != "plan",
            "--sudo applies only to virtual disk operations that invoke the broker")
    if operation == "create":
        require(args.confirm_destroy, "Create requires explicit --confirm-destroy")
    if operation == "snapshot":
        require(POOL.fullmatch(args.snapshot),
                "Use a snapshot name of up to 63 letters, digits, dots, underscores or hyphens, "
                "beginning with a letter")
    flags = ["--virtual"] if args.virtual else []
    if operation == "create":
        flags.append("--confirm-destroy")
    if getattr(args, "socket", None) is not None:
        flags.extend(("--socket", socket_destination(args.socket, uid)))
    inventory = Inventory(read, read_images, is_mount, args.virtual)
    members = inventory.select(uuids, write=operation in WRITES or operation == "plan",
                               degraded=bool(missing))
    if operation in ("plan", "create"):
        print(f"Pool {args.pool}")
        for slot, member in enumerate(members, 1):
            print(f"  {slot}  {member.uuid}  /dev/{member.device}  "
                  f"({member.parent}, {member.size} bytes)")
        print(f"Partition UUIDs  {shlex.join(uuids)}", flush=True)
    if operation == "plan":
        return 0
    command = [*flags, operation, args.pool, *refs]
    if operation == "snapshot":
        command.append(args.snapshot)
    return run_backend(command, sudo=not args.virtual or args.sudo)


def backend(command, sudo):
    require(BACKEND.is_file() and not BACKEND.is_symlink() and os.access(BACKEND, os.X_OK),
            "Build zfs-fskit-disks first")
    prefix = ["/usr/bin/sudo", "--"] if sudo else []
    environment = os.environ.copy()
    environment.pop("ZFS_FSKIT_SOCKET", None)
    with subprocess.Popen([*prefix, str(BACKEND), *command], env=environment) as process:
        try:
            result = process.wait()
        except KeyboardInterrupt:
            result = process.wait()
    return result if result >= 0 else 128 - result


def main(argv=None):
    args = parser().parse_args(argv)
    try:
        require(sys.platform == "darwin", "This tool requires macOS and diskutil")
        uid = os.geteuid()
        require(uid and uid == os.getuid(), "Run the wrapper as an ordinary user")
        return execute(args, uid, diskutil, hdiutil, Path.is_mount, backend)
    except (SelectionError, OSError, RuntimeError) as error:
        print(f"fskit-disks: {error}", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        return 130


if __name__ == "__main__":
    sys.exit(main())
