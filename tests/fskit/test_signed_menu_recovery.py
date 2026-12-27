#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Reconnect an interrupted signed zfslab mount through the menu recovery code."""

import argparse
import fcntl
import json
import os
from pathlib import Path
import re
import select
import shutil
import signal
import subprocess
import sys
import uuid

from test_signed_archive import digest, require, signed_app
from test_signed_mount import ENV, MNT_RDONLY, ROOT, TIMEOUT, TestError, command
from test_signed_posix_sync import CREATE, DIRECTORY, SyncFixture, application_group


AFTER_RECONNECT = "after-reconnect.bin"


class MenuFixture(SyncFixture):
    def __init__(self, base, host, helper, group):
        super().__init__(base, host, helper, group, "file")
        self.worker = self.work / "menu-recovery"
        self.registration = self.work / "record.json"
        fixture_home = self.work / "home"
        support = fixture_home / "Library" / "Application Support"
        support.mkdir(mode=0o700, parents=True)
        self.activity = support / "OpenZFS-FSKit" / ".menu"
        self.env = {**ENV, "CFFIXED_USER_HOME": str(fixture_home)}
        self.new_payload = os.urandom(2 * 1024 * 1024 + 53)
        self.publisher = None
        self.stage = None

    def build_worker(self):
        installer = ROOT / "cmd/os/macos/ZFSFSKit/installer"
        sources = ["EngineStrings.swift", "Foreground.swift", "Compression.swift", "PoolServiceBuild.swift", "ExtensionRuntime.swift",
                   "menu/PoolState.swift", "menu/Sessions.swift", "menu/Actions.swift", "menu/CreatePool.swift",
                   "menu/ArchiveAction.swift", "menu/Boot.swift", "menu/BootInstall.swift"]
        subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-swift-version", "6", "-warnings-as-errors",
                        "-module-cache-path", self.work / "swift-cache", "-target", "arm64-apple-macos27.0",
                        *(installer / path for path in sources), ROOT / "tests/fskit/test_signed_menu_recovery.swift",
                        "-o", self.worker], check=True, timeout=120)

    def worker_args(self, action):
        return [self.worker, action, self.registration, self.helper, self.host]

    def worker_run(self, action, succeeds=True):
        result = subprocess.run(self.worker_args(action), env=self.env, stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=TIMEOUT)
        detail = result.stderr.decode(errors="replace").strip()
        if succeeds:
            require(result.returncode == 0, f"The menu test worker could not {action}. {detail}")
        else:
            require(result.returncode == 1 and detail and not result.stdout,
                    f"The menu test worker unexpectedly accepted {action}. {detail}")

    def verify_original(self, mount):
        current = self.mounts.identify(mount.target, self.pool)
        require(tuple(current.fsid) == tuple(mount.fsid) and current.source == mount.source
                and current.owner == mount.owner, "The rejected recovery changed the existing mount.")

    def request_mount(self, read_only):
        if read_only:
            return super().request_mount(read_only)
        if self.stage == "late":
            # The recording worker exits before this second process uses the
            # original URL to model FSKit's delayed publication on the Lab app.
            result = subprocess.run(self.worker_args("delayed-source"), env=self.env, stdin=subprocess.DEVNULL,
                                    capture_output=True, check=True, timeout=TIMEOUT)
            source = result.stdout.decode().removesuffix("\n")
            token = r"[0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12}"
            require(re.fullmatch(re.escape(self.url) + r"\?mount=" + token, source), "The delayed mount URL changed.")
            return command(self.host, "mount", source).removesuffix(b"\n")
        log = self.work / "menu-publisher.log"
        with log.open("xb") as error:
            self.publisher = subprocess.Popen(self.worker_args("publish"), env=self.env, stdin=subprocess.PIPE,
                                              stdout=subprocess.PIPE, stderr=error, start_new_session=True)
        require(select.select([self.publisher.stdout], [], [], TIMEOUT)[0], "Timed out waiting for the publisher.")
        path = self.publisher.stdout.readline().removesuffix(b"\n")
        require(path == os.fsencode(f"/Volumes/{self.pool}"), "The publisher could not mount the fixture. " + log.read_text())
        return path

    def stop_publisher(self):
        if self.publisher is not None:
            if self.publisher.poll() is None:
                self.publisher.kill()
                require(self.publisher.wait(timeout=TIMEOUT) == -signal.SIGKILL, "Expected the mount worker to receive SIGKILL.")
            self.publisher.stdin.close()
            self.publisher.stdout.close()
            self.publisher = None

    def write_after_reconnect(self, mount):
        directory = os.open(mount.target, DIRECTORY)
        try:
            self.mounts.check_descriptor(directory, mount, self.pool)
            with os.fdopen(os.open(AFTER_RECONNECT, CREATE, 0o600, dir_fd=directory), "wb") as stream:
                stream.write(self.new_payload)
                stream.flush()
                os.fsync(stream.fileno())
            os.fsync(directory)
        finally:
            os.close(directory)

    def verify_after_export(self):
        self.crashed = False
        mount, args = self.start_mount(read_only=True)
        try:
            require(mount.flags & MNT_RDONLY, "The verification mount must be read-only.")
            require(b"?mount=" not in mount.source, "The read-only import must use the untagged resource URL.")
            self.verify_recovery(mount)
            directory = os.open(mount.target, DIRECTORY)
            try:
                self.mounts.check_descriptor(directory, mount, self.pool)
                fd = os.open(AFTER_RECONNECT, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=directory)
                with os.fdopen(fd, "rb") as stream:
                    require(stream.read() == self.new_payload, "The file written after reconnect changed after export.")
            finally:
                os.close(directory)
        finally:
            self.finish_mount(mount, args)

    def recover(self, old_mount):
        with (self.work / "menu-worker-stderr.log").open("xb") as error:
            with subprocess.Popen(self.worker_args("recover"), env=self.env, stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=error, start_new_session=True) as worker:
                try:
                    require(select.select([worker.stdout], [], [], 90)[0], "Timed out waiting for menu recovery.")
                    line = worker.stdout.readline()
                    require(line == old_mount.target + b"\n", "The menu did not reconnect the signed Lab volume. "
                            + (self.work / "menu-worker-stderr.log").read_text())
                    volume = self.mounts.identify(line.rstrip(b"\n"), self.pool)
                    require(tuple(volume.fsid) != tuple(old_mount.fsid), "Recovery reused the disconnected mount.")
                    require(not volume.flags & MNT_RDONLY, "The recovered menu mount must allow writes.")
                    self.verify_recovery(volume)
                    self.write_after_reconnect(volume)
                finally:
                    worker.stdin.close()
                    try:
                        status = worker.wait(timeout=60)
                    except subprocess.TimeoutExpired:
                        worker.kill()
                        raise
                require(status == 0, "The recovered menu session did not export cleanly. "
                        + (self.work / "menu-worker-stderr.log").read_text())

    def run(self, stage):
        self.stage = stage
        self.build_worker()
        self.create()
        report = command(self.helper, "status", self.pool, *self.members)
        status = re.match(rb"[A-Za-z0-9_]+ guid=([1-9][0-9]*) RAIDZ1\n", report)
        require(status is not None, "The signed file-vdev status did not return a pool GUID.")
        guid = status[1].decode()
        record = {"pool": self.pool, "guid": guid, "layout": "RAIDZ1",
                  "members": [str(uuid.uuid4()).upper() for _ in self.members],
                  "sizes": [path.stat().st_size for path in self.members]}
        self.registration.write_text(json.dumps(record))
        self.worker_run("prepare")
        try:
            mount, args = self.start_mount()
        except BaseException:
            self.stop_publisher()
            raise
        try:
            token = mount.source.rsplit(b"?mount=", 1)[-1].decode()
            receipts = list(self.activity.glob(f"mount-attempt-*.{token}.json"))
            require(len(receipts) == 1, "The tagged fixture must have its own mount attempt record.")
            receipt = receipts[0]
            intent = json.loads(receipt.read_bytes())
            require(intent.get("mount") is None and intent["source"].encode() == mount.source,
                    "FSKit did not publish the exact pre-mount intent before a final receipt existed.")
            self.worker_run("recover", succeeds=False)
            self.verify_original(mount)
            if stage == "receipt":
                self.publisher.stdin.write(b"remember\n")
                self.publisher.stdin.flush()
                require(select.select([self.publisher.stdout], [], [], TIMEOUT)[0] and
                        self.publisher.stdout.readline() == b"remembered\n", "The final mount receipt was not written.")
            self.stop_publisher()
            self.worker_run("recover", succeeds=False)
            self.verify_original(mount)
            require(self.service.poll() is None, "Recovery touched the live writer.")

            self.write_and_crash(mount, args)
            self.verify_original(mount)
            self.service = None
            with (self.activity / f"{self.pool}.lock").open("r+b") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                self.worker_run("recover", succeeds=False)
                self.verify_original(mount)
            original = receipt.read_bytes()
            changed = json.loads(original)
            if stage == "receipt":
                changed["mount"]["id"][0] ^= 1
            else:
                require(changed.get("mount") is None, "The fixture must crash before the final receipt.")
                changed["source"] = self.url + "?mount=" + str(uuid.uuid4()).upper()
            try:
                receipt.unlink()
                self.worker_run("recover", succeeds=False)
                self.verify_original(mount)
                receipt.write_text(json.dumps(changed))
                self.worker_run("recover", succeeds=False)
                self.verify_original(mount)
            finally:
                receipt.write_bytes(original)

            pending = self.activity / f"export-{guid}.pending"
            require(pending.exists() == (stage != "late"), "Unexpected export marker at the recovery boundary.")
            self.recover(mount)
            self.require_absent()
            require(not self.endpoint.exists() and not pending.exists() and not receipt.exists(),
                    "Clean export must release the endpoint and clear the recovery records.")
        except BaseException:
            self.stop_publisher()
            if self.service is not None and not self.crashed:
                self.finish_mount(mount, args)
            raise
        before = [digest(member) for member in self.members]
        self.verify_after_export()
        require(before == [digest(member) for member in self.members], "Read-only reimport changed the Lab vdevs.")
        shutil.rmtree(self.work)
        print(f"Signed menu recovery from {stage} preserved both fsynced payloads through clean export and read-only reimport.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path, help="enabled and separately signed Lab app")
    parser.add_argument("--work-dir", type=Path, default=ROOT / ".local-build")
    parser.add_argument("--stage", choices=("intent", "receipt", "late", "both", "all"), default="all")
    args = parser.parse_args()
    fixture = None
    try:
        require(sys.platform == "darwin" and os.geteuid() and os.getuid() == os.geteuid(), "Run as an ordinary macOS user.")
        os.umask(0o077)
        host, helper, scheme = signed_app(args.app)
        group = application_group(host.parents[1] / "Extensions" / "ZFSFSKit.appex")
        require(scheme == "zfslab" and group == application_group(helper), "Use the dedicated signed zfslab extension and helper.")
        stages = {"both": ("intent", "receipt"), "all": ("intent", "receipt", "late")}.get(args.stage, (args.stage,))
        for stage in stages:
            fixture = MenuFixture(args.work_dir.expanduser().resolve(), host, helper, group)
            fixture.run(stage)
    except (OSError, ValueError, TestError, subprocess.SubprocessError, KeyboardInterrupt) as error:
        print(f"Signed menu recovery failed. {error}", file=sys.stderr)
        if fixture is not None and fixture.work.exists():
            print(f"Fixture kept at {fixture.work} for {fixture.url}.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
