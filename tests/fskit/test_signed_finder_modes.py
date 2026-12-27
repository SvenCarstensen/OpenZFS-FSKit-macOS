#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Compare Finder and rsync mode preservation on APFS and a signed Lab mount."""

import argparse
import os
from pathlib import Path
import plistlib
import stat
import subprocess
import sys

from test_signed_archive import require, signed_app
from test_signed_copy_workload import rsync
from test_signed_mount import FINDER_INFO_NAME, RESOURCE_FORK_NAME, TestError, command
from test_signed_posix_sync import application_group
from test_signed_scale_workload import (FINDER_COPY, FINDER_INFO, ScaleFixture, on_disk_cdhash,
                                        resource_fork, save_json)


MODES = (0o600, 0o640)
DATA = bytes(range(233))
MTIME = 1_600_000_000
METHODS = ("finder-default", "finder-exact", "rsync")


def make_source(folder, metadata):
    folder.mkdir()
    for index, mode in enumerate(MODES):
        with (folder / f"{index}.bin").open("xb") as stream:
            stream.write(DATA)
            stream.flush()
            fd = stream.fileno()
            os.fchmod(fd, mode)
            metadata.set_xattr(fd, FINDER_INFO_NAME, FINDER_INFO)
            metadata.set_xattr(fd, RESOURCE_FORK_NAME, resource_fork(2452, index))
            os.utime(fd, (MTIME + index, MTIME + index))


def examine(folder, metadata):
    files = []
    for index, mode in enumerate(MODES):
        with (folder / f"{index}.bin").open("rb") as stream:
            fd = stream.fileno()
            properties = os.fstat(fd)
            fork = resource_fork(2452, index)
            result = dict(file=f"{index}.bin", mode=f"{stat.S_IMODE(properties.st_mode):04o}",
                          expected_mode=f"{mode:04o}", mtime_ns=properties.st_mtime_ns,
                          expected_mtime_ns=(MTIME + index) * 10**9, data_match=stream.read() == DATA)
            for field, attr, value in (("finder_info_match", FINDER_INFO_NAME, FINDER_INFO),
                                       ("resource_fork_match", RESOURCE_FORK_NAME, fork)):
                try:
                    result[field] = (metadata.xattr_size(fd, attr) == len(value) and
                                     metadata.xattr(fd, attr, len(value)) == value)
                except OSError:
                    result[field] = False
            files.append(result)
    return files


def verified(files):
    return all(info["mode"] == info["expected_mode"] and info["mtime_ns"] == info["expected_mtime_ns"]
               and info["data_match"] and info["finder_info_match"] and info["resource_fork_match"]
               for info in files)


def examine_copies(folder, metadata):
    return {method: examine(folder / method / ("source" if method.startswith("finder-") else ""),
                            metadata) for method in METHODS}


def copy(source, destination):
    script = FINDER_COPY.replace("86400 seconds", "30 seconds")
    for method in METHODS:
        target = destination / method
        target.mkdir()
        if method == "rsync":
            command(*rsync(source, target, "-p", "--whole-file", "--extended-attributes"))
        else:
            statements = script
            if method == "finder-exact":
                statements = script.replace("duplicate src to dst", "duplicate src to dst with exact copy")
            command("/usr/bin/osascript", "-e", statements, source, target)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path, help="enabled and separately signed Lab app")
    parser.add_argument("--work-dir", type=Path, required=True, help="existing external APFS test directory")
    cli = parser.parse_args()
    fixture = None
    try:
        require(sys.platform == "darwin" and os.geteuid() and os.getuid() == os.geteuid(),
                "Run as an ordinary macOS user.")
        os.umask(0o077)
        host, helper, scheme = signed_app(cli.app)
        extension = host.parents[1] / "Extensions/ZFSFSKit.appex"
        group = application_group(extension)
        require(scheme == "zfslab" and group == application_group(helper), "Use the signed Lab app.")
        info = plistlib.loads((extension / "Contents/Info.plist").read_bytes())
        module = extension / "Contents/MacOS" / info["CFBundleExecutable"]
        hashes = dict(extension=on_disk_cdhash(module), helper=on_disk_cdhash(helper))
        fixture = ScaleFixture(cli.work_dir.expanduser().absolute(), host, helper, group, module,
                               2452, hashes)
        print(f"Fixture {fixture.work}", flush=True)
        source = fixture.work / "source"
        make_source(source, fixture.metadata)
        result = dict(build=info["CFBundleVersion"], source=examine(source, fixture.metadata))
        require(verified(result["source"]), "The APFS source metadata differs from the fixture.")
        apfs = fixture.work / "apfs"
        apfs.mkdir()
        copy(source, apfs)
        result["apfs"] = examine_copies(apfs, fixture.metadata)
        fixture.create_reserved(64)
        with fixture.mounted(False) as (mount, _):
            destination = Path(os.fsdecode(mount.target))
            fixture.runtime(False)
            copy(source, destination)
            result["lab_writable"] = examine_copies(destination, fixture.metadata)
        with fixture.mounted(True) as (mount, _):
            fixture.runtime(True)
            result["lab_readonly"] = examine_copies(Path(os.fsdecode(mount.target)), fixture.metadata)
        save_json(fixture.work / "finder-modes.json", result)
        for stage in ("apfs", "lab_writable", "lab_readonly"):
            for method, files in result[stage].items():
                observed = ", ".join(f"{row['file']} {row['mode']} (expected {row['expected_mode']})"
                                     for row in files)
                print(f"{stage} {method}: {observed}; all verified={verified(files)}")
        return 0 if all(verified(files) for stage in ("apfs", "lab_writable", "lab_readonly")
                        for files in result[stage].values()) else 1
    except (OSError, ValueError, KeyError, subprocess.TimeoutExpired, TestError, KeyboardInterrupt) as error:
        print(f"Mode reproduction failed. {str(error) or 'Interrupted.'}", file=sys.stderr)
        if fixture is not None:
            print(f"Fixture kept at {fixture.work} for {fixture.url}.", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
