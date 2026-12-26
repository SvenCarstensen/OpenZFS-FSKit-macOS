#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Exercise Finder and rsync on disposable file vdevs with the signed Lab app."""

import argparse
import concurrent.futures
import math
import os
import re
from pathlib import Path
import shutil
import signal
import subprocess
import time
import unicodedata

from test_signed_archive import digest, require, require_owned, signed_app, wait_stopped
from test_signed_mount import ENV, ROOT, command
from test_signed_posix_sync import SyncFixture, application_group


def inventory(root, finder=False):
    result = {}
    def fail(error):
        raise error

    for folder, directories, files in os.walk(root, onerror=fail):
        for name in directories + files:
            path = Path(folder) / name
            if path.name == ".DS_Store":
                continue
            # Finder can write AppleDouble companions for macOS-only attributes.
            # The generated source has no such entries. Recognize actual headers
            # and a corresponding sibling before omitting them from the data tree.
            if finder and path.name.startswith("._") and path.with_name(path.name[2:]).exists():
                with path.open("rb") as stream:
                    require(stream.read(8) == bytes.fromhex("0005160700020000"),
                            "Unexpected extra file in Finder copy.")
                continue
            name = unicodedata.normalize("NFC", path.relative_to(root).as_posix())
            require(name not in result, "Duplicate canonical path in fixture.")
            result[name] = None if path.is_dir() else digest(path)
    return result


def generate(path, count):
    with path.open("xb") as stream:
        while count:
            size = min(count, 4 << 20)
            stream.write(os.urandom(size))
            count -= size


def rsync(source, destination, *options):
    return ["/usr/bin/rsync", "-rlt", "--exclude=.DS_Store", *options,
            str(source) + "/", str(destination) + "/"]


def interrupt_copy(source, destination):
    destination.mkdir()
    with subprocess.Popen(rsync(source, destination, "--bwlimit=4096", "--partial"),
                          start_new_session=True, env=ENV) as copy:
        try:
            deadline = time.monotonic() + 60
            while copy.poll() is None and time.monotonic() < deadline:
                if any(p.is_file() and p.stat().st_size >= 1 << 20 for p in destination.iterdir()):
                    break
                time.sleep(0.1)
            else:
                raise RuntimeError("rsync did not start writing before interruption.")
        finally:
            if copy.poll() is None:
                os.killpg(copy.pid, signal.SIGINT)
        require(copy.wait(timeout=45) != 0, "Expected an interrupted rsync.")
        # On macOS openrsync's sender can exit while the local receiver
        # still has to close and publish the partial file. Give both the
        # same opportunity to finish that a second terminal run would.
        deadline = time.monotonic() + 45
        while time.monotonic() < deadline:
            try:
                os.killpg(copy.pid, 0)
            except ProcessLookupError:
                break
            time.sleep(0.05)
        else:
            raise RuntimeError("The interrupted rsync receiver is still active.")


class CopyFixture(SyncFixture):
    def run_copy(self, large_mib, small_files):
        self.require_absent()
        # One Finder and one rsync copy coexist, plus the source and RAIDZ parity.
        space_needed = ((large_mib + 16) << 20) + small_files * 16384
        require(shutil.disk_usage(self.work).free > space_needed * 5 + (2 << 30),
                "Insufficient free space on the fixture volume.")
        member_mib = max(128, math.ceil(space_needed / (1 << 20)) * 2)
        command(self.helper, "create-sized", self.pool, *self.members, str(member_mib))
        source = self.work / "Données"
        source.mkdir()
        large = source / "00-large.bin"
        generate(large, large_mib << 20)
        for i in range(small_files):
            folder = source / f"d-{i // 128:05d}"
            folder.mkdir(exist_ok=True)
            generate(folder / f"{i:07d}-řěá", 32 + i % 8192)
        original = inventory(source)
        require(sum(value is not None for value in original.values()) == small_files + 1,
                "The source manifest is incomplete.")
        mount, args = self.start_mount()
        destination = Path(os.fsdecode(mount.target))
        try:
            self.mounts.recheck_mount(mount, self.pool)
            # Pause only the freshly spawned fixture service. The write must
            # remain pending beyond the handshake timeout and succeed on resume.
            probe = destination / "delayed-commit"
            with probe.open("xb", buffering=0) as writer:
                require_owned(self.service, args)
                self.service.send_signal(signal.SIGSTOP)
                with concurrent.futures.ThreadPoolExecutor(1) as tasks:
                    try:
                        wait_stopped(self.service)
                        pending = tasks.submit(self.commit, writer)
                        time.sleep(35)
                        require(not pending.done(), "The blocked commit returned before the pool resumed.")
                    finally:
                        self.service.send_signal(signal.SIGCONT)
                    pending.result(timeout=90)
            print("A 35-second service pause preserved the pending write and fsync.", flush=True)
            copy_script = """on run argv
                set src to POSIX file (item 1 of argv) as alias
                set dst to POSIX file (item 2 of argv) as alias
                with timeout of 86400 seconds
                    tell application "Finder" to duplicate src to dst
                end timeout
            end run"""
            started = time.monotonic()
            subprocess.run(["/usr/bin/osascript", "-e", copy_script, source, destination],
                           check=True, env=ENV)
            elapsed = time.monotonic() - started
            require(inventory(destination / source.name, finder=True) == original, "Finder copy differs.")
            print(f"Finder duplicate completed in {elapsed:.1f}s and verified.", flush=True)
            target = destination / "rsync"
            interrupt_copy(source, target)
            partial = target / large.name
            require(partial.is_file() and 0 < partial.stat().st_size < large.stat().st_size,
                    "rsync did not retain an incomplete prefix.")
            transfer = subprocess.run(rsync(source, target, "--checksum", "--partial",
                                            "--no-whole-file", "--stats"),
                                      check=True, env=ENV, capture_output=True, text=True)
            matched = re.search(r"^Matched data:\s*([0-9][0-9,]*)", transfer.stdout, re.MULTILINE)
            require(matched and int(matched[1].replace(",", "")) > 0,
                    "rsync did not reuse bytes from the interrupted copy.")
            print(f"rsync reused {matched[1]} bytes.", flush=True)
            require(inventory(target) == original, "The resumed rsync differs.")
            print("Interrupted rsync resumed and verified.", flush=True)
            # Exercise a same-size modification with an unchanged timestamp.
            stamp = large.stat()
            with large.open("r+b") as output:
                output.seek(large_mib << 19)
                output.write(os.urandom(65536))
            os.utime(large, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
            generate(source / "delta", 513)
            subprocess.run(rsync(source, target, "--checksum"), check=True, env=ENV)
            updated = inventory(source)
            require(inventory(target) == updated, "Incremental rsync differs.")
        finally:
            self.finish_mount(mount, args)
        mount, args = self.start_mount(read_only=True)
        try:
            directory = Path(os.fsdecode(mount.target))
            require(inventory(directory / source.name, finder=True) == original and
                    inventory(directory / "rsync") == updated, "Read-only reimport differs.")
            require((directory / "delayed-commit").read_bytes() == b"confirmed after pause",
                    "Delayed commit was lost.")
        finally:
            self.finish_mount(mount, args)
        self.require_absent()
        shutil.rmtree(self.work)
        print(f"Verified both trees after read-only import, {large_mib} MiB + "
              f"{small_files} small files per initial copy.", flush=True)

    @staticmethod
    def commit(writer):
        require(writer.write(b"confirmed after pause") == len(b"confirmed after pause"), "Unexpected short write.")
        os.fsync(writer.fileno())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--large-mib", type=int, default=1024)
    parser.add_argument("--small-files", type=int, default=1024)
    args = parser.parse_args()
    require(args.large_mib >= 16 and args.small_files >= 1, "Invalid workload size.")
    os.umask(0o077)
    host, helper, scheme = signed_app(args.app)
    group = application_group(helper)
    require(scheme == "zfslab" and group == application_group(host.parents[1] / "Extensions/ZFSFSKit.appex"),
            "This test requires the dedicated signed Lab app.")
    fixture = CopyFixture(ROOT / ".local-build", host, helper, group, "copy")
    print(f"Test fixture {fixture.work.name} ({fixture.pool}).", flush=True)
    fixture.run_copy(args.large_mib, args.small_files)
