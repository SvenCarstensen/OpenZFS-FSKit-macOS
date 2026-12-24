#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Interrupt the FSKit volume callback or its private service during an append.

Build with make -f Makefile -f tests/fskit/client_crash.mk client-crash-lab.
Only newly created files and directly owned children are used. No system
extension, mount point or existing disk is involved.
"""
from contextlib import contextmanager
import hashlib
import os
from pathlib import Path
import signal
import stat
import subprocess
import tempfile
import uuid

from soak_batch import check_status, run_command, serve
from test_powercut import MIB, TIMEOUT, UNIX_PATH_MAX, make_payload, require, sha256, wait_for_log

PREFIX = 65539
CHUNK = 4 * MIB
NAMES = ["candidate.bin", "committed.bin", "empty.bin"]


@contextmanager
def child(args, work, env, log):
    with log.open("xb") as out:
        proc = subprocess.Popen(args, cwd=work, env=env, stdin=subprocess.PIPE,
                                stdout=out, stderr=subprocess.STDOUT)
    try:
        yield proc
    finally:
        if proc.poll() is None:
            proc.kill()
        proc.wait(timeout=TIMEOUT)
        proc.stdin.close()
        if proc.returncode not in (0, -signal.SIGKILL):
            print(log.read_text(errors="replace"), flush=True)


def interrupt(proc):
    require(proc.poll() is None, "Lab child exited before the checkpoint")
    proc.kill()
    require(proc.wait(timeout=TIMEOUT) == -signal.SIGKILL, "Unexpected child exit")


def exercise(build, work, victim):
    pool = "fskit_client_crash_" + uuid.uuid4().hex[:16]
    images = [work / f"{n}.img" for n in range(4)]
    lab = build / ".local-build/client-crash"
    tool, cli = build / "zfs-fskit-pool", build / "zfs-fskit-files"
    service, client = lab / "pool-service", lab / "volume-client"
    for binary in (tool, cli, service, client):
        require(stat.S_ISREG(binary.lstat().st_mode), f"Invalid lab binary {binary}")
    endpoint = work / "s"
    require(len(os.fsencode(endpoint)) <= UNIX_PATH_MAX, "Socket path too long")
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("ZFS_", "ZPOOL_", "FSKIT_", "DYLD_"))}
    env["ZFS_FSKIT_SOCKET"] = str(endpoint)

    def manage(op, *extra):
        return run_command([tool, op, pool, *images, *extra], env, timeout=120)

    source, pending = work / "full", work / "pending"
    make_payload(source, MIB + 73, 91)
    make_payload(pending, PREFIX + 4 * CHUNK + 512, 97)
    expected = {"empty.bin": (0, hashlib.sha256(b"").hexdigest()),
                "committed.bin": (source.stat().st_size, sha256(source))}
    manage("create-sized", "96")
    identity = manage("status").splitlines()[0]
    server_log, client_log = work / "service.log", work / "callback.log"
    print(f"Interrupting {victim} during an FSKit write", flush=True)
    with child([service, "serve", pool, *images], work, env, server_log) as server:
        wait_for_log(server, server_log, rf"^Serving zfs://localhost/{pool}$")
        with child([client, pool, source, pending, str(PREFIX), endpoint],
                   work, env, client_log) as writer:
            wait_for_log(writer, client_log, r"^Committed callback writes and sync acknowledged$")
            wait_for_log(server, server_log, r"^Two append chunks accepted by the engine$")
            if victim == "client":
                interrupt(writer)
                server.stdin.write(b"R")
                server.stdin.flush()
                server.terminate()
                require(server.wait(timeout=TIMEOUT) == 0, server_log.read_text())
            else:
                interrupt(server)
                require(writer.wait(timeout=TIMEOUT) == 0, client_log.read_text())
                require("Disconnected callbacks rejected cached attributes and sync"
                        in client_log.read_text(), "Service loss went undetected")
            print(client_log.read_text(), end="", flush=True)

    def compare(phase):
        # Bytes already in the socket can still reach the service after the
        # client exits. When the service exits, only two chunks reached ZFS.
        if victim == "client":
            minimum, maximum = PREFIX + 2 * CHUNK, pending.stat().st_size
        else:
            minimum, maximum = PREFIX, PREFIX + 2 * CHUNK
        socket = work / phase
        ro = dict(env, ZFS_FSKIT_SOCKET=str(socket))
        before = list(map(sha256, images))
        manifest = {}
        with serve([tool, "serve-ro", pool, *images], ro, socket, work / f"{phase}.log"):
            listing = run_command([cli, "ls", pool], ro).decode("ascii").splitlines()
            require(sorted(listing) == NAMES, f"Unexpected directory {listing}")
            for name in NAMES:
                dest = work / f"{phase}-{name}"
                run_command([cli, "get", pool, name, dest], ro)
                length = dest.stat().st_size
                digest = sha256(dest)
                if name == "candidate.bin":
                    require(minimum <= length <= maximum, f"Invalid append length {length}")
                    require(digest == sha256(pending, length), "Damaged append prefix")
                else:
                    require((length, digest) == expected[name], f"Changed file {name}")
                manifest[name] = (length, digest)
                print(f"{phase} {name} {length} bytes SHA-256={digest}", flush=True)
        require(before == list(map(sha256, images)), "Read-only verification changed an image")
        return manifest

    recovered = compare("a")
    manage("scrub")
    status = manage("status")
    require(status.splitlines()[0] == identity, "Pool identity changed")
    check_status(status, pool, images)
    require(compare("b") == recovered, "Scrub changed previously recovered data")
    print(f"Verified {victim} crash, clean scrub and unchanged second import", flush=True)


def main():
    require(os.getuid() == os.geteuid() != 0, "Use a regular unprivileged user")
    os.umask(0o077)
    build = Path.cwd()
    root = build / ".local-build"
    require(root.is_dir() and not root.is_symlink() and root.stat().st_uid == os.getuid(),
            "Use the build directory with an owned .local-build")
    for victim in ("client", "service"):
        with tempfile.TemporaryDirectory(prefix="cc.", dir=root) as work:
            exercise(build, Path(work), victim)
    print("Both isolated callback crash tests passed")


if __name__ == "__main__":
    main()
