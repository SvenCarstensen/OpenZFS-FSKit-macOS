#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Exercise abrupt loss of a file-vdev write-back cache in a private lab.

From the configured build directory with the regular FSKit lab binaries built:
    make -f Makefile -f tests/fskit/powercut.mk powercut-lab
    python3 tests/fskit/test_powercut.py

The lab gives each image a process-local volatile cache. Killing the lab
preserves completed leaf flushes and discards buffered writes. This models
flush boundaries on file vdevs with an intact host filesystem.
"""

import argparse
from contextlib import contextmanager, ExitStack
import hashlib
import os
from pathlib import Path
import random
import re
import select
import signal
import socket
import struct
import subprocess
import tempfile
import time
import uuid


MIB = 1024 * 1024
TIMEOUT = 30
MEMBER_MIB = 96
UNIX_PATH_MAX = 103
CONFIRMED = {"empty": 0, "small": MIB + 19, "large": 9 * MIB + 137}
CANDIDATE = "candidate"
CANDIDATE_SIZE = 18 * MIB + 155
BOUNDARIES = ("upload", "write-cache", "first-flush", "after-sync")


def require(condition, detail):
    if not condition:
        raise AssertionError(detail)


def sha256(path, limit=None):
    checksum = hashlib.sha256()
    with path.open("rb") as stream:
        while limit != 0:
            block = stream.read(MIB if limit is None else min(MIB, limit))
            if not block:
                break
            checksum.update(block)
            if limit is not None:
                limit -= len(block)
    require(limit in (None, 0), f"Short read from {path}")
    return checksum.hexdigest()


def make_payload(path, size, seed):
    generator = random.Random(seed)
    with path.open("xb") as stream:
        for offset in range(0, size, MIB):
            stream.write(generator.randbytes(min(MIB, size - offset)))


def run_tool(command, env):
    result = subprocess.run(command, env=env, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, text=True, timeout=TIMEOUT)
    require(result.returncode == 0, f"{command!r}\n{result.stdout}")
    return result.stdout


@contextmanager
def start_process(command, env, log):
    with log.open("xb") as output:
        process = subprocess.Popen(command, env=env, stdout=output,
                                   stderr=subprocess.STDOUT)
    try:
        yield process
    finally:
        if process.poll() is None:
            process.kill()
            process.wait(timeout=TIMEOUT)


def wait_for_log(process, log, pattern):
    deadline = time.monotonic() + TIMEOUT
    while time.monotonic() < deadline:
        content = log.read_text(errors="replace")
        match = re.search(pattern, content, re.MULTILINE)
        if match:
            return match
        require(process.poll() is None, f"{log.name} exited early\n{content}")
        time.sleep(0.01)
    raise AssertionError(f"Timed out waiting for {pattern}\n{content}")


def recv_exact(peer, length):
    data = bytearray()
    while len(data) < length:
        chunk = peer.recv(length - len(data))
        require(chunk, f"RPC closed after {len(data)} of {length} bytes")
        data.extend(chunk)
    return data


class RpcLayout:
    def __init__(self, tool, env):
        (self.request_size, self.reply_size, self.metadata_size,
         self.request_value_offset, self.reply_value_offset, self.version,
         self.probe, self.open, self.root, self.create, self.write,
         self.sync) = map(int, run_tool([tool], env).split())

    def reply(self, upstream, client):
        reply = recv_exact(upstream, self.reply_size)
        version, error = struct.unpack_from("=II", reply)
        count, = struct.unpack_from("=Q", reply, self.reply_value_offset)
        require(version == self.version and error == 0,
                f"Invalid RPC reply version={version:#x} error={error}")
        client.sendall(reply)
        return count

    def request(self, client):
        request = recv_exact(client, self.request_size)
        version, operation, length = struct.unpack_from("=III", request)
        require(version == self.version, f"Invalid RPC request version={version:#x}")
        return request, operation, length


class Case:
    def __init__(self, build, lab, work, sockets, boundary, rpc, env):
        self.build = build
        self.lab = lab
        self.work = work
        self.boundary = boundary
        self.rpc = rpc
        self.pool = f"fskit_powercut_{uuid.uuid4().hex[:16]}"
        self.members = [work / f"{slot}.img" for slot in range(1, 5)]
        self.env = env
        self.endpoint = sockets / "s"
        self.proxy = sockets / "p"
        self.recovery = sockets / "r"
        self.candidate = work / CANDIDATE
        self.service_log = work / "cut.log"
        self.upload_log = work / "uploader.log"

    def pool_command(self, tool, operation, *args):
        return [tool, operation, self.pool, *self.members, *args]

    def files_command(self, operation, *args):
        return [self.build / "zfs-fskit-files", operation, self.pool, *args]

    def files(self, endpoint, operation, *args):
        return run_tool(self.files_command(operation, *args),
                        {**self.env, "ZFS_FSKIT_SOCKET": str(endpoint)})

    @contextmanager
    def serving(self, tool, operation, endpoint, log, **settings):
        env = {**self.env, **settings, "ZFS_FSKIT_SOCKET": str(endpoint)}
        with start_process(self.pool_command(tool, operation), env, log) as service:
            wait_for_log(service, log, rf"^Serving zfs://localhost/{self.pool}$")
            yield service
            if service.poll() is None:
                service.terminate()
                require(service.wait(timeout=TIMEOUT) == 0, log.read_text())

    @contextmanager
    def connect(self, listener):
        client, _ = listener.accept()
        with client, socket.socket(socket.AF_UNIX) as upstream:
            client.settimeout(TIMEOUT)
            upstream.settimeout(TIMEOUT)
            upstream.connect(str(self.endpoint))
            yield client, upstream

    def exchange(self, client, upstream, expected, length):
        request, operation, actual = self.rpc.request(client)
        require((operation, actual) == (expected, length),
                f"Expected RPC operation {expected} with length {length}, got {operation}/{actual}")
        upstream.sendall(request + recv_exact(client, length))
        self.rpc.reply(upstream, client)

    def cut(self, service, uploader):
        require(service.poll() is None, self.service_log.read_text())
        if self.boundary != "after-sync":
            require(uploader.poll() is None, self.upload_log.read_text())
        service.kill()
        require(service.wait(timeout=TIMEOUT) == -signal.SIGKILL, self.service_log.read_text())

    def relay_upload(self, client, upstream, service, uploader):
        for operation, length in ((self.rpc.open, 0), (self.rpc.root, 0),
                                  (self.rpc.create, self.rpc.metadata_size)):
            self.exchange(client, upstream, operation, length)

        written = 0
        while written < CANDIDATE_SIZE:
            request, operation, length = self.rpc.request(client)
            offset, = struct.unpack_from("=Q", request, self.rpc.request_value_offset)
            require(operation == self.rpc.write and 0 < length <= MIB and offset == written,
                    f"Expected WRITE at {written}, got op={operation} offset={offset} length={length}")
            if self.boundary == "upload" and written:
                partial = length // 2
                require(0 < partial < length, "Expected an incomplete write frame")
                upstream.sendall(request + recv_exact(client, partial))
                require(not select.select([upstream], [], [], 0)[0],
                        "Service replied before receiving the full WRITE frame")
                print(f"  RPC cut during WRITE, acknowledged={written} partial={partial}", flush=True)
                self.cut(service, uploader)
                return written + partial
            upstream.sendall(request + recv_exact(client, length))
            require(self.rpc.reply(upstream, client) == length, "Short WRITE reply")
            written += length

        request, operation, length = self.rpc.request(client)
        require((operation, length) == (self.rpc.sync, 0), "Expected final SYNC request")
        print(f"  RPC SYNC requested after {written} acknowledged WRITE bytes", flush=True)
        (self.work / "armed").touch(exist_ok=False)
        upstream.sendall(request)
        if self.boundary == "after-sync":
            self.rpc.reply(upstream, client)
            require(not client.recv(1), "Expected uploader EOF immediately after SYNC")
            require(uploader.wait(timeout=TIMEOUT) == 0, self.upload_log.read_text())
            print("  RPC SYNC acknowledged, put exited 0, upstream session held open", flush=True)
        else:
            pattern = rf"^CACHE cut={self.boundary} leaf=([1-4]) bytes=([1-9][0-9]*)$"
            match = wait_for_log(service, self.service_log, pattern)
            require(not select.select([upstream], [], [], 0)[0],
                    "Service replied to SYNC before the cache cut")
            print(f"  {match[0]}", flush=True)
        self.cut(service, uploader)
        return written

    def perform_cut(self, service):
        env = {**self.env, "ZFS_FSKIT_SOCKET": str(self.proxy)}
        command = self.files_command("put", self.candidate, CANDIDATE)
        with socket.socket(socket.AF_UNIX) as listener:
            listener.settimeout(TIMEOUT)
            listener.bind(str(self.proxy))
            listener.listen(1)
            with start_process(command, env, self.upload_log) as uploader:
                with self.connect(listener) as (client, upstream):
                    self.exchange(client, upstream, self.rpc.probe, 0)
                    require(not client.recv(1), "Expected EOF on probe connection")
                with self.connect(listener) as (client, upstream):
                    delivered = self.relay_upload(client, upstream, service, uploader)
                if self.boundary != "after-sync":
                    require(uploader.wait(timeout=TIMEOUT) != 0, self.upload_log.read_text())
        return delivered

    def verify(self, delivered, checksums):
        available = self.files(self.recovery, "ls").splitlines()
        require(len(available) == len(set(available)) and
                set(CONFIRMED) <= set(available) <= set(CONFIRMED) | {CANDIDATE},
                f"Unexpected directory contents: {available}")
        for name, size in CONFIRMED.items():
            self.verify_file(name, size, checksums[name])
        if self.boundary == "after-sync":
            require(CANDIDATE in available, "Acknowledged upload disappeared")
            self.verify_file(CANDIDATE, CANDIDATE_SIZE, checksums[CANDIDATE])
        elif CANDIDATE in available:
            target = self.work / "recovered-partial"
            self.files(self.recovery, "get", CANDIDATE, target)
            size = target.stat().st_size
            require(size <= delivered and sha256(target) == sha256(self.candidate, size),
                    f"Interrupted file differs from its source prefix at size {size}")
            print(f"  Unacknowledged file recovered as correct {size}-byte prefix", flush=True)
        if CANDIDATE not in available:
            print("  Unacknowledged file absent after recovery", flush=True)

    def verify_file(self, name, size, checksum):
        target = self.work / f"recovered-{name}"
        self.files(self.recovery, "get", name, target)
        require(target.stat().st_size == size and sha256(target) == checksum,
                f"Confirmed file {name} has unexpected size or SHA-256")
        print(f"  Verified {name} {size} bytes SHA-256 {checksum}", flush=True)

    def verify_cache_cut(self, cache_log, changed):
        if self.boundary == "write-cache":
            match = re.search(r"^CACHE staged offset=([0-9]+)\n"
                              r"CACHE cut=write-cache leaf=([1-4]) bytes=([1-9][0-9]*)$",
                              cache_log, re.MULTILINE)
            require(match is not None, cache_log)
            offset, leaf, length = map(int, match.groups())
            record = (self.work / "write-range").read_bytes()
            require(len(record) == 2 * length, "Invalid staged write snapshot")
            stable, volatile = record[:length], record[length:]
            with self.members[leaf - 1].open("rb") as image:
                image.seek(offset)
                persisted = image.read(length)
            require(stable != volatile and persisted == stable,
                    f"Expected loss of {length} staged bytes at leaf {leaf} offset {offset}")
            print(f"  Discarded {length} volatile bytes at leaf {leaf} offset {offset}", flush=True)
        elif self.boundary == "first-flush":
            match = re.search(r"^CACHE flush leaf=([1-4]) bytes=([1-9][0-9]*)\n"
                              r"CACHE cut=first-flush leaf=\1 bytes=\2$",
                              cache_log, re.MULTILINE)
            require(match is not None and int(match[1]) in changed and
                    "CACHE flush " not in cache_log[match.end():], cache_log)

    def run(self):
        print(f"{self.boundary} ({self.pool})", flush=True)
        make_payload(self.candidate, CANDIDATE_SIZE, 100)
        for seed, (name, size) in enumerate(CONFIRMED.items()):
            make_payload(self.work / name, size, seed)
        checksums = {name: sha256(self.work / name) for name in (*CONFIRMED, CANDIDATE)}

        regular_pool = self.build / "zfs-fskit-pool"
        baseline = self.endpoint.with_name("b")
        run_tool(self.pool_command(regular_pool, "create-sized", str(MEMBER_MIB)),
                 {**self.env, "ZFS_FSKIT_SOCKET": str(baseline)})
        with self.serving(regular_pool, "serve", baseline, self.work / "baseline.log"):
            for name in CONFIRMED:
                self.files(baseline, "put", self.work / name, name)

        with self.serving(self.lab / "zfs-fskit-pool", "serve", self.endpoint,
                          self.service_log, FSKIT_POWERCUT_IMAGES=str(self.work),
                          FSKIT_POWERCUT_BOUNDARY=self.boundary) as service:
            wait_for_log(service, self.service_log, r"^CACHE ready members=4$")
            before = [sha256(image) for image in self.members]
            log_offset = self.service_log.stat().st_size
            delivered = self.perform_cut(service)
        changed = {slot for slot, path in enumerate(self.members, 1)
                   if sha256(path) != before[slot - 1]}
        with self.service_log.open() as stream:
            stream.seek(log_offset)
            cache_log = stream.read()
        flushed = set(map(int, re.findall(r"^CACHE flush leaf=([1-4]) bytes=[1-9][0-9]*$",
                                         cache_log, re.MULTILINE)))
        print(f"  Durable images changed={sorted(changed)} flushed={sorted(flushed)}", flush=True)
        self.verify_cache_cut(cache_log, changed)
        if self.boundary == "after-sync":
            require(changed == flushed == {1, 2, 3, 4}, cache_log)

        status = run_tool(self.pool_command(regular_pool, "status"),
                          {**self.env, "ZFS_FSKIT_SOCKET": str(self.recovery)})
        leaves = [line.strip() for line in status.splitlines() if line.strip().startswith("file ")]
        expected = [f"file {member} ONLINE read=0 write=0 checksum=0" for member in self.members]
        require(sorted(leaves) == sorted(expected), status)
        print("  Read-only import reports 4 ONLINE leaves with zero recorded errors", flush=True)
        with self.serving(regular_pool, "serve-ro", self.recovery, self.work / "recovery.log"):
            self.verify(delivered, checksums)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--lab", type=Path, default=Path(".local-build/powercut"))
    parser.add_argument("--scratch-dir", type=Path, default=Path(".local-build"))
    parser.add_argument("--boundary", choices=BOUNDARIES, action="append")
    args = parser.parse_args()
    require(os.getuid() != 0 and os.getuid() == os.geteuid(), "Run as an ordinary user")
    build = Path.cwd()
    lab = args.lab.resolve()
    short_root = build / ".local-build"
    for directory in (short_root, args.scratch_dir):
        require(not directory.is_symlink(), f"Invalid scratch directory {directory}")
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    scratch = args.scratch_dir.resolve()
    env = {key: value for key, value in os.environ.items()
           if not key.startswith(("DYLD_", "ZFS_", "FSKIT_"))}
    rpc = RpcLayout(lab / "rpc-layout", env)
    for boundary in args.boundary or BOUNDARIES:
        with ExitStack() as stack:
            work = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="powercut.", dir=scratch)))
            sockets = work
            if len(os.fsencode(work / "s")) > UNIX_PATH_MAX:
                sockets = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="p.", dir=short_root)))
            require(len(os.fsencode(sockets / "s")) <= UNIX_PATH_MAX,
                    f"Private UNIX socket path too long under {short_root}")
            Case(build, lab, work, sockets, boundary, rpc, env).run()
    print("FSKit file-vdev power-cut checks passed.")


if __name__ == "__main__":
    main()
