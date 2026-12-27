#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Exercise full-volume saves, failure reporting and recovery on a private Lab mount."""
import argparse
import concurrent.futures
import errno
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time

from test_signed_archive import digest, require, signed_app
from test_signed_mount import ENV, IMAGE_SIZE, ROOT
from test_signed_posix_sync import DIRECTORY, SyncFixture, application_group


MIB = 1024 * 1024


def write_all(stream, data):
    pending = memoryview(data)
    while pending:
        size = stream.write(pending)
        require(size is not None and size > 0, "A write returned without making progress.")
        pending = pending[size:]


def fill(destination):
    limit = 4 * IMAGE_SIZE
    attempted = 0
    operation = "open"
    try:
        with destination.open("xb", buffering=0) as stream:
            while attempted < limit:
                chunk = os.urandom(2 * MIB)
                operation = "write"
                write_all(stream, chunk)
                attempted += len(chunk)
                operation = "fsync"
                os.fsync(stream.fileno())
            operation = "close"
    except OSError as error:
        if error.errno != errno.ENOSPC:
            raise
        print(f"Filler received ENOSPC during {operation} after {attempted} bytes written.", flush=True)
        return
    raise RuntimeError("The fixed-size pool accepted more random data than its four members.")


def atomic_save(path, payload):
    """Publish only after a complete write, file fsync and successful close."""
    stage = path.with_suffix(".stage")
    try:
        with stage.open("xb", buffering=0) as stream:
            write_all(stream, payload)
            os.fsync(stream.fileno())
        os.replace(stage, path)
        fd = os.open(path.parent, DIRECTORY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
    finally:
        stage.unlink(missing_ok=True)


class FullVolumeFixture(SyncFixture):
    def run(self):
        self.create()
        original = {"document": os.urandom(2007), "rsync-document": os.urandom(4099)}
        replacement = os.urandom(24 * MIB + 63)
        source = self.work / "rsync-document"
        source.write_bytes(os.urandom(24 * MIB + 71))
        expected = {"document": hashlib.sha256(replacement).hexdigest(),
                    "rsync-document": digest(source)}
        mount, service = self.start_mount()
        target = Path(os.fsdecode(mount.target))
        rsync = ["/usr/bin/rsync", "-rt", str(source), str(target) + "/"]
        try:
            self.mounts.recheck_mount(mount, self.pool)
            for name, payload in original.items():
                atomic_save(target / name, payload)
            fill(target / "filler.bin")

            with concurrent.futures.ThreadPoolExecutor(max_workers=1) as tasks:
                copy = tasks.submit(subprocess.run, rsync, env={**ENV, "LC_ALL": "C"},
                                    capture_output=True, text=True, timeout=120)
                try:
                    atomic_save(target / "document", replacement)
                except OSError as error:
                    if error.errno != errno.ENOSPC:
                        raise
                else:
                    raise RuntimeError("The replacement unexpectedly succeeded on the filled pool.")
                result = copy.result(timeout=125)
            require(result.returncode != 0 and "no space left" in result.stderr.lower(),
                    f"rsync did not report ENOSPC (exit {result.returncode}): {result.stderr[-600:]}")
            for name, data in original.items():
                require((target / name).read_bytes() == data, f"Failed save altered {name}.")
            print("Both concurrent writers reported ENOSPC. The two original files match.", flush=True)

        finally:
            self.finish_mount(mount, service)
        mount, service = self.start_mount(read_only=True, log_name="serve-ro-full.log")
        try:
            self.mounts.recheck_mount(mount, self.pool)
            target = Path(os.fsdecode(mount.target))
            for name, data in original.items():
                require((target / name).read_bytes() == data, f"Original {name} differs on read-only reimport.")
            print("Both originals still match after exporting and reimporting the full pool read-only.", flush=True)
        finally:
            self.finish_mount(mount, service)
        mount, service = self.start_mount(log_name="serve-after-full.log")
        try:
            self.mounts.recheck_mount(mount, self.pool)
            target = Path(os.fsdecode(mount.target))
            (target / "filler.bin").unlink()
            # ZFS can reclaim unlinked blocks in subsequent transaction groups.
            until = time.monotonic() + 120
            while shutil.disk_usage(target).free < 80 * MIB:
                require(time.monotonic() < until, "Space did not return after unlink.")
                time.sleep(0.5)
            with concurrent.futures.ThreadPoolExecutor(max_workers=1) as tasks:
                copy = tasks.submit(subprocess.run, rsync, env=ENV, capture_output=True,
                                    text=True, timeout=120)
                atomic_save(target / "document", replacement)
                result = copy.result(timeout=125)
                require(result.returncode == 0, f"rsync retry failed: {result.stderr[-600:]}")
            for name in expected:
                fd = os.open(target / name, os.O_RDONLY | os.O_NOFOLLOW)
                try:
                    os.fsync(fd)
                finally:
                    os.close(fd)
            root = os.open(target, DIRECTORY)
            try:
                os.fsync(root)
            finally:
                os.close(root)
        finally:
            self.finish_mount(mount, service)
        before = [digest(member) for member in self.members]
        mount, service = self.start_mount(read_only=True)
        try:
            self.mounts.recheck_mount(mount, self.pool)
            target = Path(os.fsdecode(mount.target))
            for name, checksum in expected.items():
                require(digest(target / name) == checksum, f"Retry of {name} differs after reimport.")
            require(not (target / "document.stage").exists() and not (target / "filler.bin").exists(),
                    "Staging data survived cleanup.")
        finally:
            self.finish_mount(mount, service)
        require(before == [digest(member) for member in self.members], "Read-only import changed members.")
        print("Space reclaimed. Both saves passed SHA-256 after clean export and read-only reimport.")
        shutil.rmtree(self.work)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--work-dir", type=Path, default=ROOT / ".local-build")
    args = parser.parse_args()
    require(sys.platform == "darwin" and os.getuid() == os.geteuid() != 0, "Use a macOS user account.")
    os.umask(0o077)
    activator, helper, scheme = signed_app(args.app)
    group = application_group(activator.parents[1] / "Extensions/ZFSFSKit.appex")
    require(scheme == "zfslab" and group == application_group(helper), "A separate signed Lab app is required.")
    fixture = FullVolumeFixture(args.work_dir.expanduser().resolve(), activator, helper, group, "file")
    try:
        fixture.run()
    except BaseException:
        print(f"Inspect private test fixture {fixture.work} ({fixture.pool}).", file=sys.stderr)
        raise


if __name__ == "__main__":
    main()
