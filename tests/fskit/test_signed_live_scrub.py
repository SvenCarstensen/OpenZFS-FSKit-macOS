#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Exercise the owning service's live control while the lab mount is doing I/O."""
import argparse
from contextlib import contextmanager
import errno
import json
import os
from pathlib import Path
import re
import subprocess
import time

from test_signed_archive import ScopedMountTable, require, signed_app
from test_signed_mount import ENV, Fixture, ROOT, TestError, command


class LiveFixture(Fixture):
    def seed_protection(self):
        pass

    def request(self, operation, guid, error=0):
        result = subprocess.run([self.helper, operation, self.pool, str(guid)],
                                env=ENV, capture_output=True, timeout=40)
        if error:
            require(result.returncode != 0 and f"({error})".encode() in result.stderr,
                    f"Expected {error} for {operation}: {result.stderr!r}")
            return
        require(result.returncode == 0, f"{operation}: {result.stderr!r}")
        if operation == "live-status":
            status = json.loads(result.stdout)
            require(status["guid"] == str(guid) and status["healthy"] and
                    sorted(d["slot"] for d in status["members"]) == [1, 2, 3, 4] and
                    len({d["guid"] for d in status["members"]}) == 4 and
                    all(d["state"] == "ONLINE" and d["read"] == d["write"] == d["checksum"] == 0
                        for d in status["members"]), f"Invalid live member counters: {status!r}")
            return status

    def verify_payload(self, mount, read_only, payload):
        with self.mount_root(mount) as root:
            if read_only:
                self.request("live-scrub", self.guid, errno.EROFS)
                require(self.request("live-status", self.guid)["state"] == "finished", "Missing scrub after reimport")
                with os.fdopen(os.open(b"concurrent", os.O_RDONLY, dir_fd=root), "rb") as f:
                    require(f.read() == payload, "Concurrent payload differs after reimport")
                return
            with os.fdopen(os.open(b"seed", os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=root), "wb") as f:
                for _ in range(8):
                    f.write(os.urandom(2**20))
                f.flush()
                os.fsync(f.fileno())
            require(self.request("live-status", self.guid)["state"] == "none", "Unexpected prior scan")
            self.request("live-scrub", self.guid ^ 1, errno.ESTALE)
            self.request("live-scrub", self.guid)
            with os.fdopen(os.open(b"concurrent", os.O_RDWR | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=root), "w+b") as f:
                f.write(payload)
                f.flush()
                os.fsync(f.fileno())
                f.seek(0)
                require(f.read() == payload, "I/O failed during live scrub")
            limit = time.monotonic() + 120
            while time.monotonic() < limit:
                status = self.request("live-status", self.guid)
                if status["scan"] == "scrub" and status["state"] == "finished":
                    require(status["errors"] == 0 and status["examined"] > 0, "Invalid final scrub counters")
                    break
                require(status["state"] in ("running", "none"), f"Unexpected scrub state: {status!r}")
                time.sleep(0.25)
            else:
                raise TestError("Live scrub did not finish in time")
            self.mounts.check_descriptor(root, mount, self.pool)

    @contextmanager
    def mount_root(self, mount):
        root = os.open(mount.target, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            self.mounts.check_descriptor(root, mount, self.pool)
            yield root
        finally:
            os.close(root)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    args = parser.parse_args()
    host, helper, scheme = signed_app(args.app)
    require(scheme == "zfslab", "This test requires the separately entitled lab extension")
    mounts = ScopedMountTable(scheme)
    require(not any(e.source.startswith(b"zfslab://") for e in mounts.entries()), "Lab session is busy")
    fixture = LiveFixture(ROOT / ".local-build", host, helper, mounts)
    fixture.url = f"{scheme}://localhost/{fixture.pool}"
    try:
        fixture.create()
        header = command(helper, "status", fixture.pool, *fixture.members).splitlines()[0]
        match = re.fullmatch(re.escape(fixture.pool.encode()) + rb" guid=([1-9][0-9]*) RAIDZ1", header)
        require(match, "Could not identify disposable pool")
        fixture.guid = int(match[1])
        payload = os.urandom(2**20 + 297)
        fixture.session(False, payload)
        fixture.session(True, payload)
        print("Signed live status, four per-device error counters, online scrub, concurrent I/O, GUID guard and read-only reimport passed.")
    finally:
        fixture.cleanup()


if __name__ == "__main__":
    main()
