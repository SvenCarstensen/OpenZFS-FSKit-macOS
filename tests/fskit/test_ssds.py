# SPDX-License-Identifier: CDDL-1.0
"""Exercise the APFS volume selector without consulting diskutil or a live pool."""

from contextlib import ExitStack, redirect_stderr, redirect_stdout
import importlib.util
import io
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch
from uuid import UUID


REPO = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("fskit_ssds", REPO / "scripts/fskit-ssds.py")
ssds = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = ssds
SPEC.loader.exec_module(ssds)
SIZED_MIB = 3072
GENERATION = "000000000001"


def synthetic_uuid(number):
    return str(UUID(int=number)).upper()


class PlistFixture:
    def __init__(self, base):
        self.base = base
        self.development = base / "Entwicklung"
        self.devices = {}
        self.mounts = {}
        self.containers = []
        self.external = []
        self.add_volume(900, 600, "System Fixture", roles=["System"], external=False)
        self.devices["/"] = self.devices["disk1100s1"].copy()
        self.devices["/"]["MountPoint"] = "/"
        for number in range(1, 6):
            self.add_volume(number, number, f"Fixture {number}")

    def add_volume(self, index, parent_index, label, roles=None, external=True):
        mount = self.base / label
        mount.mkdir(mode=0o700)
        parent = f"disk{parent_index}"
        store = f"{parent}s{index}"
        container = f"disk{index + 200}"
        volume = f"{container}s1"
        volume_uuid = synthetic_uuid(index)
        store_uuid = synthetic_uuid(1000 + index)
        self.devices[parent] = {"DeviceIdentifier": parent, "WholeDisk": True,
                                "VirtualOrPhysical": "Physical", "BusProtocol": "USB",
                                "WritableMedia": True, "SMARTStatus": "Verified",
                                "TotalSize": 2000000000000,
                                "Internal": not external, "OSInternalMedia": not external}
        self.devices[store] = {"DeviceIdentifier": store, "DiskUUID": store_uuid,
                              "WholeDisk": False, "ParentWholeDisk": parent}
        details = {"DeviceIdentifier": volume, "VolumeUUID": volume_uuid,
                   "VolumeName": label, "APFSContainerReference": container,
                   "FilesystemType": "apfs", "MountPoint": str(mount),
                   "GlobalPermissionsEnabled": True, "WritableVolume": True}
        self.devices[volume] = self.devices[str(mount)] = details
        self.mounts[index] = mount
        self.containers.append({"ContainerReference": container,
                                "PhysicalStores": [{"DeviceIdentifier": store,
                                                    "DiskUUID": store_uuid}],
                                "Volumes": [{"DeviceIdentifier": volume,
                                             "APFSVolumeUUID": volume_uuid,
                                             "Name": label, "Roles": roles or []}]})
        if external and parent not in self.external:
            self.external.append(parent)

    def unplug(self, index):
        device = self.devices[str(self.mounts[index])]["DeviceIdentifier"]
        self.containers = [container for container in self.containers
                           if all(record["DeviceIdentifier"] != device
                                  for record in container["Volumes"])]
        del self.devices[str(self.mounts[index])]

    def renumber(self, index, parent_number, synth_number):
        mount = str(self.mounts[index])
        self.devices[mount]["DeviceIdentifier"] = f"disk{synth_number}s1"
        self.devices[mount]["APFSContainerReference"] = f"disk{synth_number}"
        self.devices[f"disk{synth_number}s1"] = self.devices[mount]
        store = self.devices.pop(f"disk{index}s{index}")
        store["DeviceIdentifier"] = f"disk{parent_number}s{index}"
        store["ParentWholeDisk"] = f"disk{parent_number}"
        self.devices[store["DeviceIdentifier"]] = store
        whole = self.devices.pop(f"disk{index}")
        whole["DeviceIdentifier"] = f"disk{parent_number}"
        self.devices[whole["DeviceIdentifier"]] = whole
        self.external.remove(f"disk{index}")
        self.external.append(whole["DeviceIdentifier"])
        container = self.containers[index]
        container["ContainerReference"] = f"disk{synth_number}"
        container["PhysicalStores"][0]["DeviceIdentifier"] = store["DeviceIdentifier"]
        container["Volumes"][0]["DeviceIdentifier"] = self.devices[mount]["DeviceIdentifier"]

    def read(self, *args):
        if args == ("apfs", "list", "-plist"):
            result = {"Containers": self.containers}
        elif args == ("list", "-plist", "external", "physical"):
            result = {"WholeDisks": self.external}
        elif args[:2] == ("info", "-plist"):
            result = self.devices[args[2]]
        else:
            raise AssertionError(f"Unexpected diskutil command {args!r}")
        return plistlib.loads(plistlib.dumps(result))

    def inventory(self):
        return ssds.Inventory(self.read, lambda path: str(path) in self.devices,
                              self.base, self.development)


class APFSSelectionTest(unittest.TestCase):
    def setUp(self):
        build = REPO / ".local-build"
        build.mkdir(exist_ok=True)
        self.temp = self.enter_temp(build)
        self.fixture = PlistFixture(self.temp)
        self.commands = []
        self.sockets = []
        self.refs = [str(ssds.Reference(synthetic_uuid(number),
                                      synthetic_uuid(number + 1000), GENERATION))
                     for number in range(1, 5)]
        self.mounts = [str(self.fixture.mounts[number]) for number in range(1, 5)]
        self.available_mib = SIZED_MIB * 2
        self.uid = os.geteuid()

    def enter_temp(self, parent):
        temporary = tempfile.TemporaryDirectory(prefix="", dir=parent)
        self.addCleanup(temporary.cleanup)
        return Path(temporary.name)

    def leaf_dir(self, index):
        return self.fixture.mounts[index] / f"OpenZFS-FSKit-{self.uid}"

    def leaf_path(self, index, slot, generation=GENERATION):
        return self.leaf_dir(index) / f"pool_demo.{slot}.{generation}.vdev"

    def invoke(self, *args, simulate=True):
        def backend(command, socket_path):
            self.commands.append(command)
            self.sockets.append(socket_path)
            if simulate and command[0] == "create-sized":
                paths = command[2:6]
            elif simulate and command[0] in ("replace-sized", "recover-sized"):
                paths = [command[-2]]
            else:
                paths = []
            for path in paths:
                fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
                with os.fdopen(fd, "wb") as handle:
                    handle.truncate(int(command[-1]) * ssds.MIB)
            return 0

        with ExitStack() as stack, redirect_stdout(io.StringIO()) as output:
            workspace = ssds.Workspace(self.fixture.inventory(), stack, self.uid,
                                       check_acl=lambda fd, volume_root=False: None)
            with patch.object(ssds.os, "fstatvfs", return_value=SimpleNamespace(
                    f_bavail=self.available_mib, f_frsize=ssds.MIB)):
                self.assertEqual(ssds.execute(ssds.parser().parse_args(args), workspace, backend), 0)
        return output.getvalue()

    def plan(self, *mounts):
        return self.invoke("plan", "pool_demo", str(SIZED_MIB), *(mounts or self.mounts))

    def create(self):
        return self.invoke("create", "pool_demo", str(SIZED_MIB), *self.mounts)

    def test_diskutil_allows_up_to_150_seconds_for_a_passive_query(self):
        fixture = {"WholeDisks": []}
        process = SimpleNamespace(stdout=plistlib.dumps(fixture))
        with patch.object(ssds.subprocess, "run", return_value=process) as run:
            self.assertEqual(ssds.diskutil("list", "-plist", "external", "physical"), fixture)
        run.assert_called_once_with(["/usr/sbin/diskutil", "list", "-plist", "external", "physical"],
                                    check=True, capture_output=True, timeout=150)

    def test_serve_commands_pass_only_the_explicit_socket(self):
        self.create()
        self.assertIsNone(self.sockets[-1])
        socket_path = str(self.temp / "s")
        for command in ("serve", "serve-ro"):
            self.invoke(command, "pool_demo", *self.refs, "--socket", socket_path)
            self.assertEqual(self.commands[-1][0], command)
            self.assertEqual(self.sockets[-1], socket_path)
        run_count = len(self.commands)
        self.assertIn(f"Local socket: {socket_path}", self.invoke(
            "serve", "pool_demo", *self.refs, "--dry-run", "--socket", socket_path))
        self.assertEqual(len(self.commands), run_count)
        self.assertFalse(Path(socket_path).exists())
        with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as failure:
            ssds.parser().parse_args(["status", "pool_demo", *self.refs, "--socket", socket_path])
        self.assertEqual(failure.exception.code, 2)

    def test_socket_requires_a_private_canonical_directory_and_unused_path(self):
        with ExitStack() as stack:
            workspace = ssds.Workspace(None, stack, self.uid, check_acl=lambda fd: None)
            with self.assertRaisesRegex(ssds.SelectionError, "canonical absolute file path"):
                ssds.socket_destination("relative/s", workspace)
            with self.assertRaisesRegex(ssds.SelectionError, "at most 103 bytes"):
                ssds.socket_destination(str(self.temp / ("ü" * 52)), workspace)
            limit_name = "s" * (103 - len(os.fsencode(self.temp)) - 1)
            limit_path = str(self.temp / limit_name)
            self.assertEqual(len(os.fsencode(limit_path)), 103)
            self.assertEqual(ssds.socket_destination(limit_path, workspace), limit_path)
            # Keep the symlink case within sun_path even in a longer checkout.
            alias = self.temp.with_name(self.temp.name + "a")
            alias.symlink_to(self.temp, target_is_directory=True)
            self.addCleanup(alias.unlink)
            with self.assertRaisesRegex(ssds.SelectionError, "existing canonical directory"):
                ssds.socket_destination(str(alias / "s"), workspace)
            existing = self.temp / "s"
            existing.symlink_to(self.temp / "missing")
            with self.assertRaisesRegex(ssds.SelectionError, "already exists"):
                ssds.socket_destination(str(existing), workspace)
            self.assertTrue(existing.is_symlink())
            self.temp.chmod(0o755)
            with self.assertRaisesRegex(ssds.SelectionError, "with mode 0700"):
                ssds.socket_destination(str(self.temp / "n"), workspace)
            self.temp.chmod(0o700)
            workspace.uid += 1
            with self.assertRaisesRegex(ssds.SelectionError, "owned by the current user"):
                ssds.socket_destination(str(self.temp / "n"), workspace)

    def test_backend_drops_ambient_socket_environment(self):
        executable = self.temp / "b"
        executable.touch(mode=0o700)
        with patch.object(ssds, "BACKEND", executable), patch.dict(
                os.environ, {"ZFS_FSKIT_SOCKET": "/ambient/socket", "OTHER": "kept"}, clear=True), \
                patch.object(ssds.subprocess, "Popen") as launch:
            launch.return_value.__enter__.return_value.wait.return_value = 0
            self.assertEqual(ssds.backend(["serve", "pool_demo"]), 0)
            launch.assert_called_once_with([str(executable), "serve", "pool_demo"],
                                          env={"OTHER": "kept"})
            launch.reset_mock()
            self.assertEqual(ssds.backend(["serve-ro", "pool_demo"], "/explicit/socket"), 0)
            launch.assert_called_once_with([str(executable), "serve-ro", "pool_demo"],
                                          env={"OTHER": "kept", "ZFS_FSKIT_SOCKET": "/explicit/socket"})

    def test_inventory_lists_external_physical_disks_without_apfs(self):
        self.fixture.containers.clear()
        self.fixture.devices["disk1"].update(MediaName="Fixture HDD", SolidState=False,
                                             BusProtocol="SAS")
        self.fixture.devices["disk2"].update(IORegistryEntryName="Fixture SSD", SolidState=True,
                                             BusProtocol="Thunderbolt 4")
        self.fixture.devices["disk4"].pop("VirtualOrPhysical")
        self.fixture.devices["disk5"].update(VirtualOrPhysical="Virtual", BusProtocol="Disk Image")
        with redirect_stdout(io.StringIO()) as output:
            self.assertEqual(ssds.show_inventory(self.fixture.read), 0)
        lines = output.getvalue().splitlines()
        self.assertEqual(lines, ["disk1  SAS  2000000000000 bytes",
                                 "disk2  Thunderbolt 4  2000000000000 bytes",
                                 "disk3  USB  2000000000000 bytes",
                                 "Matching external physical disks: 3"])

    def test_plan_and_dry_run_leave_volumes_unchanged(self):
        plan = self.plan()
        self.assertIn("Proposed member references: " + " ".join(self.refs), plan)
        self.assertEqual(plan, self.invoke("create", "pool_demo", str(SIZED_MIB),
                                          *self.mounts, "--dry-run"))
        self.assertEqual(self.commands, [])
        self.assertTrue(all(not self.leaf_dir(index).exists() for index in range(1, 5)))

    def test_create_and_maintenance_resolve_renumbered_disks(self):
        self.assertIn("Member references: " + " ".join(self.refs), self.create())
        paths = [str(self.leaf_path(index, index)) for index in range(1, 5)]
        self.assertEqual(self.commands[-1], ["create-sized", "pool_demo", *paths, str(SIZED_MIB)])
        self.fixture.renumber(2, 55, 66)
        for command in ("status", "scrub", "serve", "serve-ro"):
            self.invoke(command, "pool_demo", *self.refs)
            self.assertEqual(self.commands[-1], [command, "pool_demo", *paths])
        self.invoke("snapshot", "pool_demo", "before", *self.refs)
        self.assertEqual(self.commands[-1], ["snapshot", "pool_demo", *paths, "before"])

    def test_replace_preserves_original_and_uses_same_reserved_size(self):
        self.create()
        self.invoke("replace", "pool_demo", "2", str(self.fixture.mounts[5]), *self.refs,
                    "--dry-run")
        self.assertEqual(len(self.commands), 1)
        self.assertFalse(self.leaf_dir(5).exists())
        announce = self.invoke("replace", "pool_demo", "2", str(self.fixture.mounts[5]), *self.refs)
        new = self.leaf_path(5, 2, "000000000002")
        self.assertEqual(self.commands[-1], ["replace-sized", "pool_demo",
                         *(str(self.leaf_path(index, index)) for index in range(1, 5)),
                         "2", str(new), str(SIZED_MIB)])
        self.assertTrue(self.leaf_path(2, 2).exists())
        self.assertEqual(new.stat().st_size, SIZED_MIB * ssds.MIB)
        replacement_ref = str(ssds.Reference(synthetic_uuid(5), synthetic_uuid(1005), "000000000002"))
        self.assertIn(replacement_ref, announce)
        self.invoke("status", "pool_demo", self.refs[0], replacement_ref, *self.refs[2:])

    def test_recover_requires_a_missing_file_and_only_dashes_that_slot(self):
        self.create()
        new_mount = str(self.fixture.mounts[5])
        with self.assertRaisesRegex(ssds.SelectionError, "Slot 3 is present"):
            self.invoke("recover", "pool_demo", "3", new_mount, *self.refs)
        self.fixture.unplug(3)
        self.invoke("recover", "pool_demo", "3", new_mount, *self.refs)
        self.assertEqual(self.commands[-1], ["recover-sized", "pool_demo",
                         str(self.leaf_path(1, 1)), str(self.leaf_path(2, 2)),
                         "-", str(self.leaf_path(4, 4)),
                         str(self.leaf_path(5, 3, "000000000002")), str(SIZED_MIB)])

    def test_recover_allows_a_missing_file_on_the_original_volume(self):
        self.create()
        self.leaf_path(3, 3).unlink()
        self.invoke("recover", "pool_demo", "3", self.mounts[2], *self.refs)
        self.assertTrue(self.leaf_path(3, 3, "000000000002").exists())

    def test_recover_can_leave_unwritable_media_with_a_missing_vdev(self):
        self.create()
        self.leaf_path(3, 3).unlink()
        self.fixture.devices["disk3"]["WritableMedia"] = False
        self.invoke("recover", "pool_demo", "3", str(self.fixture.mounts[5]), *self.refs)
        self.assertEqual(self.commands[-1][4], "-")
        self.assertTrue(self.leaf_path(5, 3, "000000000002").exists())

    def test_rejects_two_containers_on_one_physical_parent(self):
        self.fixture.add_volume(10, 1, "Another Container")
        with self.assertRaisesRegex(ssds.SelectionError, "different external physical disk"):
            self.plan(str(self.fixture.mounts[10]), *self.mounts[:3])

    def test_rejects_multistore_container(self):
        self.fixture.containers[1]["PhysicalStores"].append(
            self.fixture.containers[2]["PhysicalStores"][0])
        with self.assertRaisesRegex(ssds.SelectionError, "exactly one physical store"):
            self.plan()

    def test_protects_the_entire_development_disk_and_system_disk(self):
        self.fixture.add_volume(11, 1, "Entwicklung")
        with self.assertRaisesRegex(ssds.SelectionError, "system or development disk"):
            self.plan()
        self.fixture.add_volume(12, 600, "Sibling of OS", external=False)
        with self.assertRaisesRegex(ssds.SelectionError, "system or development disk"):
            self.plan(str(self.fixture.mounts[12]), *self.mounts[1:])

    def test_accepts_hdds_and_ssds_with_mixed_or_missing_names(self):
        self.fixture.devices["disk1"].update(MediaName="Fixture HDD", SolidState=False,
                                             BusProtocol="SATA", SMARTStatus="Not Supported")
        self.fixture.devices["disk2"].update(IORegistryEntryName="Another Fixture Media",
                                             SolidState=True, BusProtocol="Thunderbolt 4")
        self.fixture.devices["disk3"].pop("SMARTStatus")
        self.fixture.devices["disk4"]["SMARTStatus"] = "Unknown"
        self.assertIn("Proposed member references: " + " ".join(self.refs), self.plan())

    def test_accepts_listed_physical_bus_protocols(self):
        for protocol in ("USB", "Thunderbolt", "PCI-Express", "SATA", "Serial ATA", "FireWire",
                         "SAS", "USB 4", "Thunderbolt 3", "Thunderbolt 4"):
            with self.subTest(protocol=protocol):
                self.fixture.devices["disk1"]["BusProtocol"] = protocol
                self.assertIn("Proposed member references: " + " ".join(self.refs), self.plan())

    def test_requires_consistent_external_physical_inventory(self):
        original = self.fixture.devices["disk1"]
        for key, value in (("Internal", True), ("Internal", None),
                           ("OSInternalMedia", True), ("OSInternalMedia", None),
                           ("VirtualOrPhysical", "Virtual"), ("VirtualOrPhysical", "Unknown"),
                           ("VirtualOrPhysical", None), ("BusProtocol", "Disk Image"),
                           ("BusProtocol", "Network"), ("BusProtocol", ["USB"]),
                           ("BusProtocol", None)):
            with self.subTest(key=key, value=value):
                details = original.copy()
                if value is None:
                    details.pop(key)
                else:
                    details[key] = value
                self.fixture.devices["disk1"] = details
                with self.assertRaisesRegex(ssds.SelectionError, "external physical whole disk"):
                    self.plan()
        self.fixture.devices["disk1"] = original
        self.fixture.external.remove("disk1")
        with self.assertRaisesRegex(ssds.SelectionError, "no external physical parent"):
            self.plan()
        self.assertEqual(self.commands, [])

    def test_write_checks_physical_media_writability_and_smart(self):
        self.create()
        original = self.fixture.devices["disk1"]
        for value, error in (({"WritableMedia": False}, "writable media"),
                             ({"SMARTStatus": "Failing"}, "non-verified SMART status")):
            with self.subTest(value=value):
                self.fixture.devices["disk1"] = dict(original, **value)
                with self.assertRaisesRegex(ssds.SelectionError, error):
                    self.invoke("scrub", "pool_demo", *self.refs)
                self.assertEqual(self.commands[-1][0], "create-sized")
        self.invoke("status", "pool_demo", *self.refs)
        original.pop("WritableMedia")
        self.fixture.devices["disk1"] = original
        with self.assertRaisesRegex(ssds.SelectionError, "writable media"):
            self.plan()
        self.invoke("serve-ro", "pool_demo", *self.refs)
        self.assertEqual([command[0] for command in self.commands],
                         ["create-sized", "status", "serve-ro"])

    def test_rejects_noowners_insufficient_space_and_unsafe_mounts(self):
        info = self.fixture.devices[self.mounts[0]]
        info["GlobalPermissionsEnabled"] = False
        with self.assertRaisesRegex(ssds.SelectionError, "requires ownership enforcement"):
            self.plan()
        info["GlobalPermissionsEnabled"] = True
        self.available_mib = SIZED_MIB - 1
        with self.assertRaisesRegex(ssds.SelectionError, "requires 3072 MiB"):
            self.plan()
        with self.assertRaisesRegex(ssds.SelectionError, "canonical mount point"):
            self.plan("/dev/disk1", *self.mounts[1:])
        self.assertEqual(self.commands, [])

    def test_rejects_collisions_and_leaves_existing_file_alone(self):
        self.create()
        with self.assertRaisesRegex(ssds.SelectionError, "new vdev path already exists"):
            self.create()
        self.invoke("create", "pool_demo", str(SIZED_MIB), *self.mounts, "--generation", "2")
        self.assertTrue(self.leaf_path(1, 1).exists())
        self.assertTrue(self.leaf_path(1, 1, "000000000002").exists())

    def test_rejects_world_readable_vdev_symlink_and_hard_link(self):
        self.create()
        leaf = self.leaf_path(1, 1)
        leaf.chmod(0o644)
        with self.assertRaisesRegex(ssds.SelectionError, "private, user-owned regular vdev"):
            self.invoke("status", "pool_demo", *self.refs)
        leaf.chmod(0o600)
        extra_link = leaf.with_suffix(".extra")
        os.link(leaf, extra_link)
        with self.assertRaisesRegex(ssds.SelectionError, "private, user-owned regular vdev"):
            self.invoke("status", "pool_demo", *self.refs)
        leaf.unlink()
        leaf.symlink_to(extra_link)
        with self.assertRaisesRegex(ssds.SelectionError, "private, user-owned regular vdev"):
            self.invoke("status", "pool_demo", *self.refs)

    def test_rejects_changed_store_uuid_for_a_recorded_volume(self):
        self.create()
        self.fixture.devices["disk2s2"]["DiskUUID"] = synthetic_uuid(9876)
        self.fixture.containers[2]["PhysicalStores"][0]["DiskUUID"] = synthetic_uuid(9876)
        with self.assertRaisesRegex(ssds.SelectionError, "Physical store changed for slot 2"):
            self.invoke("status", "pool_demo", *self.refs)

    @unittest.skipUnless(sys.platform == "darwin", "macOS ACL API")
    def test_default_private_directory_has_no_extended_acl(self):
        fd = os.open(self.temp, os.O_RDONLY | os.O_DIRECTORY)
        self.addCleanup(os.close, fd)
        ssds.require_private_acl(fd)

    @unittest.skipUnless(sys.platform == "darwin", "macOS ACL API")
    def test_denies_grant_acl_on_volume_root_and_any_acl_on_private_directory(self):
        fd = os.open(self.temp, os.O_RDONLY | os.O_DIRECTORY)
        self.addCleanup(os.close, fd)
        self.addCleanup(subprocess.run, ["/bin/chmod", "-N", str(self.temp)], check=True)
        subprocess.run(["/bin/chmod", "+a", "everyone deny delete", str(self.temp)], check=True)
        ssds.require_private_acl(fd, volume_root=True)
        with self.assertRaisesRegex(ssds.SelectionError, "must have no extended ACL"):
            ssds.require_private_acl(fd)
        subprocess.run(["/bin/chmod", "+a", "everyone allow add_file", str(self.temp)], check=True)
        with self.assertRaisesRegex(ssds.SelectionError, "granting access"):
            ssds.require_private_acl(fd, volume_root=True)


if __name__ == "__main__":
    unittest.main()
