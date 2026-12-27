#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Exercise sized file vdevs with the FSKit binaries in the build directory."""

from contextlib import contextmanager
import errno
import hashlib
import os
from pathlib import Path
import random
import select
import signal
import socket
import stat
import subprocess
import tempfile
import time
import unittest


POOL = "fskit_lab"
SIZE_MIB = 96
SIZE_BYTES = SIZE_MIB * 1024 * 1024
READY_TIMEOUT = 30
COMMAND_TIMEOUT = 120


def digest(path):
    checksum = hashlib.sha256()
    with path.open("rb") as image:
        for block in iter(lambda: image.read(1024 * 1024), b""):
            checksum.update(block)
    return checksum.hexdigest()


class SizedPoolTests(unittest.TestCase):
    def setUp(self):
        self.build = Path.cwd()
        temporary_root = self.build / ".local-build"
        self.assertFalse(temporary_root.is_symlink())
        temporary_root.mkdir(mode=0o700, exist_ok=True)
        temporary = tempfile.TemporaryDirectory(prefix="", dir=temporary_root)
        self.addCleanup(temporary.cleanup)
        self.work = Path(temporary.name)
        socket_temp = tempfile.TemporaryDirectory(prefix="fskit-sized-", dir=Path("/tmp").resolve())
        self.addCleanup(socket_temp.cleanup)
        self.socket_dir = Path(socket_temp.name)
        self.endpoint = self.socket_dir / "s"
        self.env = os.environ.copy()
        self.env["ZFS_FSKIT_SOCKET"] = str(self.endpoint)
        self.env.pop("FSKIT_TEST_DRAIN", None)
        self.members = [self.work / f"{slot}.img" for slot in range(1, 5)]

    def run_tool(self, name, *args, expected=0):
        result = subprocess.run(
            [self.build / name, *args], env=self.env, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT, text=True, timeout=COMMAND_TIMEOUT,
        )
        self.assertEqual(result.returncode, expected, result.stdout)
        return result.stdout

    def run_pool(self, operation, *args, expected=0):
        return self.run_tool("zfs-fskit-pool", operation, POOL, *args,
                             expected=expected)

    def run_files(self, operation, *args, expected=0):
        return self.run_tool("zfs-fskit-files", operation, POOL, *args,
                             expected=expected)

    def assert_allocated(self, path):
        info = path.lstat()
        self.assertTrue(stat.S_ISREG(info.st_mode), str(path))
        self.assertEqual(info.st_size, SIZE_BYTES, str(path))
        self.assertGreaterEqual(info.st_blocks * 512, SIZE_BYTES, str(path))

    def assert_unallocated(self, path):
        try:
            info = path.lstat()
        except FileNotFoundError:
            return
        self.assertTrue(stat.S_ISREG(info.st_mode), str(path))
        self.assertEqual((info.st_size, info.st_blocks), (0, 0), str(path))

    def assert_online(self, members):
        status = self.run_pool("status", *members)
        lines = [line.strip() for line in status.splitlines()]
        self.assertIn("ashift=12", lines, status)
        self.assertRegex(
            status, r"(?m)^compression uncompressed_bytes=[1-9][0-9]* "
            r"compressed_bytes=[1-9][0-9]*\n"
            r"dataset available_bytes=[1-9][0-9]* used_bytes=[1-9][0-9]*\n\Z",
        )
        leaves = [line for line in lines if line.startswith("file ")]
        self.assertCountEqual(
            leaves, [f"file {path} ONLINE read=0 write=0 checksum=0"
                     for path in members], status,
        )

    @staticmethod
    def stop_process(process):
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
        if process.stdin is not None:
            process.stdin.close()

    def start_process(self, name, *args, log, drain=False, endpoint=None):
        env = self.env.copy()
        if drain:
            env["FSKIT_TEST_DRAIN"] = "1"
        if endpoint is not None:
            env["ZFS_FSKIT_SOCKET"] = str(endpoint)
        with log.open("wb") as output:
            process = subprocess.Popen(
                [self.build / name, *args], env=env, stdout=output,
                stderr=subprocess.STDOUT, text=True,
                stdin=subprocess.PIPE if drain else subprocess.DEVNULL,
            )
        self.addCleanup(self.stop_process, process)
        return process

    def wait_for_output(self, process, log, line):
        deadline = time.monotonic() + READY_TIMEOUT
        while time.monotonic() < deadline:
            output = log.read_text(errors="replace")
            if line in output.splitlines():
                return
            self.assertIsNone(process.poll(), output)
            time.sleep(0.02)
        self.fail(f"Timed out waiting for {line!r}\n{log.read_text(errors='replace')}")

    def start_service(self, operation, members):
        log = self.work / f"{operation}.log"
        service = self.start_process("zfs-fskit-pool", operation, POOL, *members,
                                     log=log)
        self.wait_for_output(service, log, f"Serving zfs://localhost/{POOL}")
        return service, log

    def assert_exits_cleanly(self, process, log):
        try:
            result = process.wait(timeout=READY_TIMEOUT)
        except subprocess.TimeoutExpired:
            self.fail(f"Timed out waiting for {log.name}\n{log.read_text(errors='replace')}")
        self.assertEqual(result, 0, log.read_text(errors="replace"))

    @contextmanager
    def serving(self, operation, members):
        service, log = self.start_service(operation, members)
        yield
        service.terminate()
        self.assert_exits_cleanly(service, log)

    def run_remote(self, mode, members):
        with self.serving("serve", members):
            self.run_tool("fskit-remote-test", mode)

    def assert_service_drains(self, members):
        service, service_log = self.start_service("serve-ro", members)
        client_log = self.work / "readonly.log"
        client = self.start_process("fskit-remote-test", "readonly",
                                    log=client_log, drain=True)
        self.wait_for_output(client, client_log, "Ready to drain")
        service.terminate()

        # Wait until SIGTERM closes admission while the client is still open.
        deadline = time.monotonic() + READY_TIMEOUT
        while time.monotonic() < deadline:
            with socket.socket(socket.AF_UNIX) as probe:
                probe.settimeout(0.1)
                try:
                    probe.connect(str(self.endpoint))
                except (ConnectionRefusedError, FileNotFoundError):
                    break
                except socket.timeout:
                    pass
            time.sleep(0.02)
        else:
            self.fail("Service listener did not close after SIGTERM")
        self.assertIsNone(service.poll(), service_log.read_text(errors="replace"))
        self.assertIsNone(client.poll(), client_log.read_text(errors="replace"))

        client.stdin.write("G\n")
        client.stdin.close()
        self.assert_exits_cleanly(client, client_log)
        self.assert_exits_cleanly(service, service_log)

    def test_create_sized_releases_partial_reservations(self):
        # The missing parent lets preflight pass and makes the last open fail.
        unavailable = self.work / "missing" / "4.img"
        self.run_pool("create-sized", *self.members[:3], unavailable,
                      str(SIZE_MIB), expected=1)
        for path in (*self.members[:3], unavailable):
            self.assert_unallocated(path)

    def test_create_sized_preserves_existing_file(self):
        existing = self.members[-1]
        existing.write_bytes(b"synthetic file that must survive a failed create\n")
        before = existing.stat()
        checksum = digest(existing)
        self.run_pool("create-sized", *self.members, str(SIZE_MIB), expected=1)
        after = existing.stat()
        self.assertEqual((after.st_dev, after.st_ino, after.st_mode,
                          after.st_size, after.st_blocks, after.st_mtime_ns),
                         (before.st_dev, before.st_ino, before.st_mode,
                          before.st_size, before.st_blocks, before.st_mtime_ns))
        self.assertEqual(digest(existing), checksum)
        for path in self.members[:-1]:
            self.assert_unallocated(path)

    def test_file_cli_roundtrip(self):
        members = self.members
        self.run_pool("create-sized", *members, str(SIZE_MIB))
        source = self.work / "source.bin"
        source.write_bytes(random.Random(0).randbytes(1024 * 1024 + 19))
        checksum = digest(source)
        name = "payload.bin"
        collision = self.work / "existing.bin"
        sentinel = b"synthetic file that must survive a failed download\n"
        collision.write_bytes(sentinel)
        with self.serving("serve", members):
            self.run_files("put", source, name)
            self.run_files("put", collision, name, expected=1)
            self.run_files("put", source, "../escape", expected=1)
            self.assertEqual(self.run_files("ls").splitlines(), [name])

        for path in members:
            path.chmod(0o400)
        with self.serving("serve-ro", members):
            self.run_files("put", source, "denied.bin", expected=1)
            self.assertEqual(self.run_files("ls").splitlines(), [name])
            target = self.work / "download.bin"
            self.run_files("get", name, target)
            self.assertEqual(digest(target), checksum)
            self.run_files("get", name, collision, expected=1)
            self.assertEqual(collision.read_bytes(), sentinel)
            invalid_target = self.work / "invalid.bin"
            self.run_files("get", "../escape", invalid_target, expected=1)
            self.assertFalse(invalid_target.exists())

    def test_file_survives_pool_enospc(self):
        self.run_pool("create-sized", *self.members, str(SIZE_MIB))
        source = self.work / "source.bin"
        source.write_bytes(random.Random(0).randbytes(1024 * 1024 + 19))
        oversized = self.work / "oversized.bin"
        block = random.Random(1).randbytes(1024 * 1024)
        # Exceed the raw pool capacity while keeping all fixtures under 1 GiB.
        with oversized.open("wb") as stream:
            for _ in range(SIZE_MIB * len(self.members) + 1):
                stream.write(block)

        name = "synced.bin"
        with self.serving("serve", self.members):
            self.run_files("put", source, name)
            output = self.run_files("put", oversized, "oversized.bin", expected=1)
            self.assertIn(f"upload file: {os.strerror(errno.ENOSPC)}", output)
            self.assertIn("the new pool file may be incomplete", output)

        with self.serving("serve-ro", self.members):
            target = self.work / "download.bin"
            self.run_files("get", name, target)
            self.assertEqual(digest(target), digest(source))

    def relay_until_eof(self, client, service):
        peers = {client: service, service: client}
        while True:
            ready, _, _ = select.select(peers, [], [], READY_TIMEOUT)
            self.assertTrue(ready, "Timed out relaying the file CLI connection")
            for sender in ready:
                data = sender.recv(64 * 1024)
                if not data:
                    return sender
                peers[sender].sendall(data)

    def test_file_survives_service_kill_after_sync(self):
        self.run_pool("create-sized", *self.members, str(SIZE_MIB))
        source = self.work / "source.bin"
        source.write_bytes(random.Random(0).randbytes(1024 * 1024 + 19))
        name = "synced.bin"
        service, service_log = self.start_service("serve", self.members)
        proxy_path = self.socket_dir / "p"
        upload_log = self.work / "upload.log"

        with socket.socket(socket.AF_UNIX) as proxy:
            proxy.settimeout(READY_TIMEOUT)
            proxy.bind(str(proxy_path))
            proxy.listen(1)
            uploader = self.start_process("zfs-fskit-files", "put", POOL,
                                          source, name, log=upload_log,
                                          endpoint=proxy_path)
            # The file CLI probes the service before opening its upload session.
            for upload in (False, True):
                client, _ = proxy.accept()
                with client, socket.socket(socket.AF_UNIX) as upstream:
                    client.settimeout(READY_TIMEOUT)
                    upstream.settimeout(READY_TIMEOUT)
                    upstream.connect(str(self.endpoint))
                    eof = self.relay_until_eof(client, upstream)
                    if upload:
                        # The CLI exits successfully only after the explicit sync.
                        # Keep the upstream open so the service cannot sync on disconnect.
                        self.assertIs(eof, client)
                        self.assert_exits_cleanly(uploader, upload_log)
                        self.assertIsNone(service.poll())
                        service.kill()
                        self.assertEqual(service.wait(timeout=READY_TIMEOUT),
                                         -signal.SIGKILL,
                                         service_log.read_text(errors="replace"))

        self.endpoint = self.socket_dir / "r"
        self.env["ZFS_FSKIT_SOCKET"] = str(self.endpoint)
        with self.serving("serve-ro", self.members):
            target = self.work / "download.bin"
            self.run_files("get", name, target)
            self.assertEqual(digest(target), digest(source))

    def test_sized_pool(self):
        members = self.members
        self.run_pool("create-sized", *members, str(SIZE_MIB))
        for path in members:
            self.assert_allocated(path)
        self.run_remote("write", members)

        for path in members:
            path.chmod(0o400)
        before = [digest(path) for path in members]
        self.assert_online(members)
        self.assertEqual([digest(path) for path in members], before)
        self.assert_service_drains(members)
        self.assertEqual([digest(path) for path in members], before)
        for path in members:
            path.chmod(0o600)

        replacement = self.work / "replacement.img"
        self.run_pool("replace-sized", *members, "2", replacement, str(SIZE_MIB))
        self.assert_allocated(replacement)
        members[1] = replacement
        self.assert_online(members)
        self.run_remote("verify", members)

        members[2].rename(self.work / "lost.img")
        recovery = self.work / "recovery.img"
        self.run_pool("recover-sized", members[0], members[1], "-", members[3],
                      recovery, str(SIZE_MIB))
        self.assert_allocated(recovery)
        members[2] = recovery
        self.assert_online(members)
        self.run_remote("verify", members)


if __name__ == "__main__":
    unittest.main()
