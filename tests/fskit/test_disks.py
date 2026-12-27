#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Exercise the raw-disk wrapper against synthetic plist inventories."""

from contextlib import redirect_stdout
from copy import deepcopy
from importlib.util import module_from_spec, spec_from_file_location
from io import StringIO
import os
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch
from uuid import UUID


ROOT = Path(__file__).resolve().parents[2]
SPEC = spec_from_file_location("fskit_disks", ROOT / "scripts" / "fskit-disks.py")
disks = module_from_spec(SPEC)
sys.modules[SPEC.name] = disks
SPEC.loader.exec_module(disks)
SIZE = 192 * 1024 * 1024


class Fixture:
    def __init__(self):
        self.details = {"/": {"ParentWholeDisk": "disk0"}}
        self.containers = []
        self.images = []
        self.listing = []
        self.all_devices = []
        self.eligible = []
        self.uuids = []
        self.calls = []
        self.broker = []
        self.development = False
        for number in range(10, 14):
            parent = self.add_disk(number)
            self.eligible.append(parent)
            self.uuids.append(self.add_partition(parent, 1, number))

    def add_disk(self, number):
        parent = f"disk{number}"
        self.listing.append({"DeviceIdentifier": parent, "Content": disks.GPT,
                             "Partitions": []})
        self.all_devices.append(parent)
        self.details[parent] = {
            "DeviceIdentifier": parent, "DeviceNode": f"/dev/{parent}",
            "ParentWholeDisk": parent, "WholeDisk": True, "Internal": False,
            "OSInternalMedia": False, "SystemImage": False, "Content": disks.GPT,
            "MountPoint": "", "WritableMedia": True, "VirtualOrPhysical": "Physical",
            "BusProtocol": "USB", "SMARTStatus": "Verified",
        }
        return parent

    def add_partition(self, parent, index, number, content="ZFS"):
        uuid = str(UUID(int=number)).upper()
        device = f"{parent}s{index}"
        whole = next(entry for entry in self.listing if entry["DeviceIdentifier"] == parent)
        whole["Partitions"].append({"DeviceIdentifier": device, "Content": content,
                                    "DiskUUID": uuid, "Size": SIZE})
        self.all_devices.append(device)
        self.details[device] = {
            "DeviceIdentifier": device, "DeviceNode": f"/dev/{device}",
            "ParentWholeDisk": parent, "WholeDisk": False, "Content": content,
            "PartitionMapPartition": True, "DiskUUID": uuid, "MountPoint": "",
            "TotalSize": SIZE, "WritableMedia": True, "RAIDMaster": False, "RAIDSlice": False,
        }
        return uuid

    def make_virtual(self, directory):
        for parent in self.eligible:
            path = directory / f"{parent}.img"
            path.write_bytes(b"synthetic backing file")
            self.details[parent].update(VirtualOrPhysical="Virtual", BusProtocol="Disk Image")
            self.images.append({
                "writeable": True, "image-path": str(path),
                "system-entities": [
                    {"dev-entry": f"/dev/{parent}", "content-hint": disks.GPT},
                    {"dev-entry": f"/dev/{parent}s1", "content-hint": disks.ZFS},
                ],
            })

    def detach(self, parent):
        disk = next(entry for entry in self.listing if entry["DeviceIdentifier"] == parent)
        self.listing.remove(disk)
        self.eligible.remove(parent)
        for device in (parent, *(entry["DeviceIdentifier"] for entry in disk["Partitions"])):
            self.all_devices.remove(device)
            del self.details[device]
        self.images = [image for image in self.images
                       if image["system-entities"][0]["dev-entry"] != f"/dev/{parent}"]

    def read(self, *args):
        self.calls.append(args)
        if args == ("list", "-plist"):
            return {"AllDisks": self.all_devices, "AllDisksAndPartitions": self.listing}
        if args in (("list", "-plist", "external", "physical"), ("list", "-plist", "virtual")):
            return {"WholeDisks": self.eligible}
        if args == ("apfs", "list", "-plist"):
            return {"Containers": self.containers}
        if args[:2] == ("info", "-plist") and len(args) == 3:
            return self.details[args[2]]
        raise AssertionError(f"Unexpected inventory operation {args}")

    def read_images(self):
        self.calls.append(("hdiutil", "info", "-plist"))
        return {"images": self.images}

    def is_mount(self, path):
        return self.development and path == disks.DEVELOPMENT

    def run_backend(self, command, sudo):
        self.broker.append((command, sudo))
        return 7

    def run(self, operation="plan", *, prefix=(), suffix=(), pool="disk_lab", uuids=None):
        args = disks.parser().parse_args([*prefix, operation, pool,
                                         *(self.uuids if uuids is None else uuids), *suffix])
        output = StringIO()
        with redirect_stdout(output):
            result = disks.execute(args, os.getuid(), self.read, self.read_images,
                                   self.is_mount, self.run_backend)
        return result, output.getvalue()


class SelectionTests(unittest.TestCase):
    def setUp(self):
        self.fixture = Fixture()

    def reject(self, error, *args, **kwargs):
        with self.assertRaisesRegex(disks.SelectionError, error):
            self.fixture.run(*args, **kwargs)
        self.assertEqual(self.fixture.broker, [])

    def test_plan_reports_uuid_disk_and_size_in_requested_order(self):
        wanted = self.fixture.uuids[::-1]
        result, output = self.fixture.run(uuids=[uuid.lower() for uuid in wanted])
        self.assertEqual(result, 0)
        self.assertEqual([line.split()[1] for line in output.splitlines()[1:5]], wanted)
        self.assertIn(f"/dev/disk13s1  (disk13, {SIZE} bytes)", output)
        self.assertEqual(self.fixture.broker, [])
        self.assertNotIn(("hdiutil", "info", "-plist"), self.fixture.calls)

    def test_apple_zfs_and_canonical_guid_are_valid_gpt_types(self):
        self.fixture.listing[0]["Partitions"][0]["Content"] = "Apple_ZFS"
        self.fixture.details["disk10s1"]["Content"] = disks.ZFS.lower()
        self.assertEqual(self.fixture.run()[0], 0)

    def test_create_requires_explicit_confirmation_before_inventory(self):
        self.reject("explicit --confirm-destroy", "create")
        self.assertEqual(self.fixture.calls, [])
        self.assertEqual(self.fixture.run("create", suffix=("--confirm-destroy",))[0], 7)
        self.assertEqual(self.fixture.broker,
                         [(["--confirm-destroy", "create", "disk_lab", *self.fixture.uuids], True)])

    def test_operations_delegate_canonical_uuids_and_snapshot(self):
        for operation in ("serve", "serve-ro", "status", "snapshot", "scrub"):
            with self.subTest(operation=operation):
                suffix = ["vor-test"] if operation == "snapshot" else []
                self.fixture.run(operation, suffix=suffix)
                self.assertEqual(self.fixture.broker[-1],
                                 ([operation, "disk_lab", *self.fixture.uuids, *suffix], True))

    def test_rejects_aliases_null_and_duplicate_references_before_inventory(self):
        uuid = self.fixture.uuids[0]
        for invalid in ("disk10s1", "/dev/disk10s1", "{" + uuid + "}", uuid.replace("-", ""),
                        uuid + " ", str(UUID(int=0)), self.fixture.uuids[1].lower()):
            with self.subTest(invalid=invalid):
                self.reject("UUID", uuids=[invalid, *self.fixture.uuids[1:]])
                self.assertEqual(self.fixture.calls, [])

    def test_rejects_snapshot_dataset_and_shell_payload(self):
        for value in ("pool@my-snap", "dataset/snap", "snap;touch", ".."):
            with self.subTest(value=value):
                self.reject("snapshot name", "snapshot", suffix=(value,))
        self.assertEqual(self.fixture.calls, [])

    def test_duplicate_partition_uuid_even_on_an_ineligible_disk(self):
        self.fixture.add_partition(self.fixture.add_disk(20), 1, 10)
        self.reject("exactly one GPT partition")

    def test_two_slices_on_same_disk(self):
        second = self.fixture.add_partition("disk10", 2, 20)
        self.reject("separate whole disk", uuids=[*self.fixture.uuids[:3], second])

    def test_accepts_hdds_and_ssds_with_mixed_or_missing_names(self):
        self.fixture.details["disk10"].update(MediaName="Fixture HDD", SolidState=False,
                                              BusProtocol="SAS", SMARTStatus="Not Supported")
        self.fixture.details["disk11"].update(IORegistryEntryName="Another Fixture Media",
                                              SolidState=True, BusProtocol="Thunderbolt 3")
        self.fixture.details["disk12"].pop("SMARTStatus")
        self.assertEqual(self.fixture.run()[0], 0)

    def test_accepts_listed_physical_bus_protocols(self):
        for protocol in ("USB", "Thunderbolt", "PCI-Express", "SATA", "Serial ATA", "FireWire",
                         "SAS", "USB 4", "Thunderbolt 3", "Thunderbolt 4"):
            with self.subTest(protocol=protocol):
                self.fixture.details["disk10"]["BusProtocol"] = protocol
                self.assertEqual(self.fixture.run()[0], 0)

    def test_requires_consistent_external_physical_inventory(self):
        original = self.fixture.details["disk10"]
        for key, value, error in (
            ("Internal", True, "external GPT"),
            ("Internal", None, "external GPT"),
            ("OSInternalMedia", True, "external GPT"),
            ("OSInternalMedia", None, "external GPT"),
            ("VirtualOrPhysical", "Virtual", "external physical disk"),
            ("VirtualOrPhysical", "Unknown", "external physical disk"),
            ("VirtualOrPhysical", None, "external physical disk"),
            ("BusProtocol", "Disk Image", "supported bus protocol"),
            ("BusProtocol", "Network", "supported bus protocol"),
            ("BusProtocol", ["USB"], "supported bus protocol"),
            ("BusProtocol", None, "supported bus protocol"),
            ("SMARTStatus", "Failing", "SMART"),
        ):
            with self.subTest(key=key, value=value):
                details = original.copy()
                if value is None:
                    details.pop(key)
                else:
                    details[key] = value
                self.fixture.details["disk10"] = details
                self.reject(error)
        self.fixture.details["disk10"] = original
        self.fixture.eligible.remove("disk10")
        self.reject("ineligible")

    def test_startup_development_and_apfs_store_parents(self):
        self.fixture.details["/"] = {"ParentWholeDisk": "disk10"}
        self.reject("system, Entwicklung or APFS")
        self.fixture.details["/"] = {"ParentWholeDisk": "disk0"}
        self.fixture.development = True
        self.fixture.details[str(disks.DEVELOPMENT)] = {"ParentWholeDisk": "disk10"}
        self.reject("system, Entwicklung or APFS")
        self.fixture.development = False
        self.fixture.containers = [{"ContainerReference": "disk30",
                                    "PhysicalStores": [{"DeviceIdentifier": "disk10s2"}]}]
        self.reject("system, Entwicklung or APFS")

    def test_mount_or_mapping_on_any_sibling_prevents_all_operations(self):
        self.fixture.add_partition("disk10", 2, 20, "EFI")
        sibling = self.fixture.details["disk10s2"]
        sibling["MountPoint"] = "/Volumes/Synthetic"
        self.reject("mounted volume", "status")
        sibling["MountPoint"] = ""
        sibling["RAIDSlice"] = True
        self.reject("mapped or reserved", "serve-ro")
        sibling["RAIDSlice"] = False
        self.fixture.listing[0]["Partitions"][1]["Content"] = "Apple_CoreStorage"
        self.reject("mapped or reserved")

    def test_only_one_idle_efi_sibling_is_eligible(self):
        self.fixture.add_partition("disk10", 2, 20, "EFI")
        self.assertEqual(self.fixture.run()[0], 0)
        self.fixture.add_partition("disk10", 3, 21, "EFI")
        self.reject("only one unmounted EFI sibling")

    def test_refuses_unlisted_children_and_inconsistent_device_and_partition(self):
        self.fixture.all_devices.append("disk10s1s1")
        self.reject("nested or unlisted")
        self.fixture.all_devices.pop()
        actual = self.fixture.details["disk10s1"]
        for changes, error in (
            ({"DeviceNode": "/dev/rdisk10s1"}, "identity"),
            ({"ParentWholeDisk": "disk18"}, "identity"),
            ({"DiskUUID": self.fixture.uuids[1]}, "matching UUID"),
            ({"Content": "Microsoft Basic Data"}, "ZFS GPT partition type"),
            ({"PartitionType": "Apple_HFS"}, "ZFS GPT partition type"),
            ({"PartitionMapPartition": False}, "ZFS GPT partition type"),
            ({"TotalSize": SIZE - 1}, "consistent size"),
        ):
            with self.subTest(changes=changes):
                self.fixture.details["disk10s1"] = dict(actual, **changes)
                self.reject(error)

    def test_readonly_operations_allow_readonly_media(self):
        for device in ("disk10", "disk10s1"):
            with self.subTest(device=device):
                self.fixture.details[device]["WritableMedia"] = False
                self.reject("writable media", "serve")
                self.assertEqual(self.fixture.run("serve-ro")[0], 7)
                self.fixture.broker.clear()
                self.fixture.details[device]["WritableMedia"] = True

    def test_readonly_recovery_preserves_each_missing_slot(self):
        for operation in ("status", "serve-ro"):
            for slot in range(4):
                with self.subTest(operation=operation, slot=slot):
                    fixture = Fixture()
                    missing = f"disk{slot + 10}"
                    fixture.detach(missing)
                    refs = fixture.uuids.copy()
                    refs[slot] = "-"
                    result, _ = fixture.run(operation, uuids=[ref.lower() for ref in refs])
                    self.assertEqual(result, 7)
                    self.assertEqual(fixture.broker, [([operation, "disk_lab", *refs], True)])
                    queried = {call[2] for call in fixture.calls if call[:2] == ("info", "-plist")}
                    self.assertEqual(queried, set(fixture.details))

    def test_explicit_missing_slot_excludes_even_a_listed_partition(self):
        self.fixture.details["disk10s1"]["MountPoint"] = "/Volumes/Synthetic"
        self.reject("mounted volume", "status")
        self.fixture.calls.clear()
        refs = ["-", *self.fixture.uuids[1:]]
        self.assertEqual(self.fixture.run("status", uuids=refs)[0], 7)
        self.assertNotIn(("info", "-plist", "disk10"), self.fixture.calls)
        self.assertNotIn(("info", "-plist", "disk10s1"), self.fixture.calls)

    def test_rejects_missing_marker_on_other_operations_before_inventory(self):
        refs = self.fixture.uuids[:3] + ["-"]
        for operation, suffix in (("plan", ()), ("serve", ()), ("scrub", ()),
                                  ("snapshot", ("vor-test",)),
                                  ("create", ("--confirm-destroy",))):
            with self.subTest(operation=operation):
                self.reject("only by status and serve-ro", operation, uuids=refs, suffix=suffix)
        self.assertEqual(self.fixture.calls, [])

    def test_rejects_multiple_markers_or_invalid_survivor_uuid_before_inventory(self):
        first, second, third, fourth = self.fixture.uuids
        for operation in ("status", "serve-ro"):
            for refs, error in (
                (["-", second, "-", fourth], "at most one missing"),
                ([first, second.lower(), second, "-"], "different GPT partition UUIDs"),
                (["-", second, third, "disk13s1"], "nonzero GPT partition UUID"),
                ([first, "-", third, str(UUID(int=0))], "nonzero GPT partition UUID"),
            ):
                with self.subTest(operation=operation, refs=refs):
                    self.reject(error, operation, uuids=refs)
        self.assertEqual(self.fixture.calls, [])

    def test_never_implicitly_skips_an_unavailable_uuid(self):
        self.fixture.detach("disk11")
        for operation in ("status", "serve-ro"):
            with self.subTest(operation=operation):
                self.reject("exactly one GPT partition", operation)
                self.reject("exactly one GPT partition", operation,
                            uuids=[*self.fixture.uuids[:3], "-"])

    def test_degraded_selection_rechecks_survivor_identity_and_separation(self):
        refs = self.fixture.uuids[:3] + ["-"]
        original = self.fixture.details["disk10s1"]
        for changes, error in (
            ({"DeviceNode": "/dev/rdisk10s1"}, "identity"),
            ({"DiskUUID": self.fixture.uuids[3]}, "matching UUID"),
            ({"MountPoint": "/Volumes/Synthetic"}, "mounted volume"),
        ):
            with self.subTest(changes=changes):
                self.fixture.details["disk10s1"] = dict(original, **changes)
                self.reject(error, "serve-ro", uuids=refs)
        self.fixture.details["disk10s1"] = original
        duplicate = self.fixture.add_partition("disk10", 2, 20)
        self.reject("separate whole disk", "serve-ro", uuids=[*refs[:2], duplicate, "-"])


class VirtualTests(unittest.TestCase):
    def setUp(self):
        build = ROOT / ".local-build"
        build.mkdir(exist_ok=True)
        temp = TemporaryDirectory(prefix="", dir=build)
        self.addCleanup(temp.cleanup)
        self.directory = Path(temp.name).resolve()
        self.fixture = Fixture()
        self.fixture.make_virtual(self.directory)
        local = patch.object(disks, "local_volume", return_value=True)
        self.local = local.start()
        self.addCleanup(local.stop)

    def run_virtual(self, operation="plan", prefix=(), suffix=()):
        return self.fixture.run(operation, prefix=("--virtual", *prefix), suffix=suffix)

    def test_virtual_broker_runs_without_sudo_by_default(self):
        self.assertEqual(self.run_virtual()[0], 0)
        self.assertEqual(self.run_virtual("status")[0], 7)
        self.assertEqual(self.run_virtual("status", prefix=("--sudo",))[0], 7)
        command = ["--virtual", "status", "disk_lab", *self.fixture.uuids]
        self.assertEqual(self.fixture.broker, [(command, False), (command, True)])

    def test_virtual_recovery_requires_three_distinct_verified_images(self):
        self.fixture.detach("disk11")
        refs = self.fixture.uuids.copy()
        refs[1] = "-"
        self.assertEqual(self.fixture.run("serve-ro", prefix=("--virtual",), uuids=refs)[0], 7)
        self.assertEqual(self.fixture.broker, [(["--virtual", "serve-ro", "disk_lab", *refs], False)])
        self.assertEqual(self.local.call_count, 3)
        self.fixture.broker.clear()
        self.fixture.images[1]["image-path"] = self.fixture.images[0]["image-path"]
        with self.assertRaisesRegex(disks.SelectionError, "separate image file"):
            self.fixture.run("serve-ro", prefix=("--virtual",), uuids=refs)
        self.assertEqual(self.fixture.broker, [])

    def test_virtual_requires_diskutil_and_hdiutil(self):
        with self.assertRaisesRegex(disks.SelectionError, "external physical disk"):
            self.fixture.run()
        image = self.fixture.images[0]
        for update, key in (
            ({"content-hint": "Apple_HFS"}, "type hints"),
            ({"mount-point": "/Volumes/Synthetic"}, "mounted, mapped"),
            ({"dev-entry": "/dev/disk15s1"}, "mounted, mapped"),
        ):
            with self.subTest(update=update):
                image["system-entities"][1].update(update)
                with self.assertRaisesRegex(disks.SelectionError, key):
                    self.run_virtual()
                image["system-entities"][1] = {
                    "dev-entry": "/dev/disk10s1", "content-hint": disks.ZFS,
                }
        self.fixture.images.append(deepcopy(image))
        with self.assertRaisesRegex(disks.SelectionError, "exactly one hdiutil"):
            self.run_virtual()
        self.assertEqual(self.fixture.broker, [])

    def test_rejects_shared_linked_or_nonlocal_image(self):
        image = self.fixture.images[1]
        original = Path(image["image-path"])
        image["image-path"] = self.fixture.images[0]["image-path"]
        with self.assertRaisesRegex(disks.SelectionError, "separate image file"):
            self.run_virtual()
        link = self.directory / "linked.img"
        link.symlink_to(original)
        image["image-path"] = str(link)
        with self.assertRaisesRegex(disks.SelectionError, "canonical image file"):
            self.run_virtual()
        link.unlink()
        os.link(original, link)
        image["image-path"] = str(original)
        with self.assertRaisesRegex(disks.SelectionError, "one link"):
            self.run_virtual()
        link.unlink()
        self.local.return_value = False
        with self.assertRaisesRegex(disks.SelectionError, "local volume"):
            self.run_virtual()
        self.assertEqual(self.fixture.broker, [])

    def test_serve_socket_requires_private_canonical_directory(self):
        temp = TemporaryDirectory(prefix="fskit-disks-", dir=Path("/tmp").resolve())
        self.addCleanup(temp.cleanup)
        socket_dir = Path(temp.name)
        socket = socket_dir / "s"
        self.run_virtual("serve-ro", suffix=("--socket", str(socket)))
        self.assertEqual(self.fixture.broker[0][0][:4],
                         ["--virtual", "--socket", str(socket), "serve-ro"])
        socket.touch()
        with self.assertRaisesRegex(disks.SelectionError, "already exists"):
            self.run_virtual("serve-ro", suffix=("--socket", str(socket)))
        socket.unlink()
        socket_dir.chmod(0o755)
        with self.assertRaisesRegex(disks.SelectionError, "mode 0700"):
            self.run_virtual("serve-ro", suffix=("--socket", str(socket)))


if __name__ == "__main__":
    unittest.main()
