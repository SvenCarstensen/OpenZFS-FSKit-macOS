#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Write and verify one disposable FSKit RAIDZ1 pool from a build directory."""

import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import random
import re
import signal
import stat
import subprocess
import tempfile
import time
import uuid


MIB = 1024 * 1024
IMAGE_MIB = 64


class BatchError(Exception):
    pass


def run_command(args, env, timeout=30):
    result = subprocess.run(args, env=env, capture_output=True, timeout=timeout)
    if result.returncode:
        detail = (result.stdout + result.stderr).decode("utf-8", errors="replace")
        raise BatchError(f"{args!r} exited {result.returncode}\n{detail}")
    return result.stdout


@contextmanager
def serve(args, env, socket, log, *, files_tool=None):
    socket = Path(socket)
    log = Path(log)
    if env.get("ZFS_FSKIT_SOCKET") != str(socket):
        raise BatchError("the service environment must name the private socket")
    parent = socket.parent.lstat()
    if (not stat.S_ISDIR(parent.st_mode) or parent.st_uid != os.geteuid()
            or parent.st_mode & 0o077):
        raise BatchError(f"the service socket directory must be private: {socket.parent}")
    if os.path.lexists(socket):
        raise BatchError(f"the service socket path must be fresh: {socket}")

    with log.open("wb") as output:
        server = subprocess.Popen(args, env=env, stdout=output, stderr=output)
        try:
            deadline = time.monotonic() + 30
            ready = {f"Serving {scheme}://localhost/{args[2]}".encode("ascii")
                     for scheme in ("zfs", "zfslab")}
            while True:
                if server.poll() is not None:
                    raise BatchError(f"{args[1]} exited before opening its socket")
                try:
                    endpoint = socket.lstat()
                except FileNotFoundError:
                    endpoint = None
                if endpoint is not None:
                    if not stat.S_ISSOCK(endpoint.st_mode) or endpoint.st_uid != os.geteuid():
                        raise BatchError(f"unexpected file at the service socket: {socket}")
                    if ready.intersection(log.read_bytes().splitlines()):
                        break
                if time.monotonic() >= deadline:
                    raise BatchError(f"{args[1]} timed out opening its socket")
                time.sleep(0.05)
            # The native client validates peer credentials, protocol version,
            # pool name, and matching GUID across its probe/open handshake.
            if files_tool is None:
                files_tool = Path(args[0]).with_name("zfs-fskit-files")
            run_command([files_tool.resolve(), "ls", args[2]], env)
            yield
        finally:
            if server.poll() is None:
                server.terminate()
            try:
                code = server.wait(timeout=30)
            except subprocess.TimeoutExpired as error:
                server.kill()
                server.wait()
                raise BatchError(f"{args[1]} timed out exporting the pool") from error
            if code:
                detail = log.read_text(encoding="utf-8", errors="replace")
                raise BatchError(f"{args[1]} exited {code}\n{detail}")


def corpus(seed):
    rng = random.Random(str(seed))
    names = [
        ".hidden", "-leading-dash", " spaces at both ends ", "literal\\xC3",
        "NFC-café", "NFD-cafe\u0301", "日本語-测试", "emoji-👩\ufe0f\u200d💻",
        "يمين-שמאל", "line\u2028separator", "same-prefix-A", "same-prefix-a",
        "a" * 255, "é" * 127 + "b",
    ]
    sizes = [0, 1, 511, 512, 513, 4095, 4096, 4097, 131071, 131072, 131073,
             MIB + rng.choice((-1, 0, 1)), 0, rng.randrange(1, 8193)]
    alphabet = "abcxyz0129_.- +%[]ßΩжmañ漢🙂"
    # More than one page of the CLI's 32-entry listing, with bounded data.
    for index in range(rng.randint(20, 25)):
        suffix = "".join(rng.choices(alphabet, k=rng.randint(3, 32)))
        names.append(f"sample-{index:02d}-{suffix}")
        sizes.append(rng.randrange(0, 16385))
    cases = list(zip(names, sizes))
    rng.shuffle(cases)
    for index, (name, size) in enumerate(cases):
        if index % 4 == 0:
            payload = bytes(size)
        elif index % 4 == 1:
            tile = rng.randbytes(64)
            payload = (tile * ((size + 63) // 64))[:size]
        else:
            payload = rng.randbytes(size)
        yield name, payload


def listing_name(name):
    parts = []
    for byte in name.encode("utf-8"):
        if byte == 92:  # backslash
            parts.append(b"\\\\")
        elif 32 <= byte < 127:
            parts.append(bytes((byte,)))
        else:
            parts.append(f"\\x{byte:02X}".encode("ascii"))
    return b"".join(parts)


def check_status(status, pool, images):
    lines = status.split(b"\n")
    header = re.fullmatch(re.escape(pool.encode("ascii")) + rb" guid=([1-9][0-9]*) RAIDZ1",
                          lines[0])
    if header is None:
        raise BatchError(f"unexpected pool identity or layout\n{status!r}")
    # OpenZFS counts bytes repaired by the scrub in the processed field.
    if b"scan scrub finished errors=0 processed=0" not in lines:
        raise BatchError(f"scrub did not verify pool data successfully\n{status!r}")

    healthy = b" ONLINE read=0 write=0 checksum=0"
    devices = [line.strip() for line in lines if line.lstrip().startswith(b"file ")]
    expected = [b"file " + os.fsencode(image) + healthy for image in images]
    if sorted(devices) != sorted(expected):
        raise BatchError(f"unexpected VDEV status\n{status!r}")
    for kind in (b"root", b"raidz"):
        if not any(line.strip() == kind + b" " + healthy for line in lines):
            raise BatchError(f"unhealthy pool topology\n{status!r}")
    return header.group(1).decode("ascii")


def batch(build, work, endpoint, seed):
    pool_tool = str(build / "zfs-fskit-pool")
    files_tool = str(build / "zfs-fskit-files")
    pool = "fskit_soak_" + uuid.uuid4().hex
    images = [work / f"vdev-{index}.img" for index in range(4)]
    env = {**os.environ, "ZFS_FSKIT_SOCKET": str(endpoint), "LC_ALL": "C"}

    def pool_command(operation, *extra):
        return [pool_tool, operation, pool, *(str(image) for image in images), *extra]

    def files(operation, *extra):
        return run_command([files_tool, operation, pool, *extra], env)

    run_command(pool_command("create-sized", str(IMAGE_MIB)), env, timeout=60)
    for image in images:
        attrs = image.lstat()
        if not stat.S_ISREG(attrs.st_mode) or attrs.st_size != IMAGE_MIB * MIB:
            raise BatchError(f"unexpected VDEV file {image}")

    expected = {}
    source = work / "upload"
    with serve(pool_command("serve"), env, endpoint, work / "serve.log"):
        for name, payload in corpus(seed):
            source.write_bytes(payload)
            expected[name] = len(payload), hashlib.sha256(payload).hexdigest()
            files("put", str(source), name)
    run_command(pool_command("scrub"), env, timeout=60)
    check_status(run_command(pool_command("status"), env), pool, images)

    verified = []
    target = work / "download"
    with serve(pool_command("serve-ro"), env, endpoint, work / "serve-ro.log"):
        probe = subprocess.run([files_tool, "put", pool, str(source), "readonly-probe"],
                               env=env, capture_output=True, timeout=30)
        if probe.returncode != 1 or b"Read-only file system" not in probe.stderr:
            raise BatchError(f"read-only import allowed writing or failed unexpectedly: "
                             f"exit={probe.returncode}, stderr={probe.stderr!r}")
        listing = files("ls")
        wanted = sorted(listing_name(name) for name in expected)
        if not listing.endswith(b"\n") or sorted(listing[:-1].split(b"\n")) != wanted:
            raise BatchError(f"pool listing changed\nexpected {wanted!r}\nreceived {listing!r}")
        for name in sorted(expected):
            # The get command checks the source object is a regular pool file.
            files("get", name, str(target))
            attrs = target.lstat()
            if not stat.S_ISREG(attrs.st_mode):
                raise BatchError(f"unexpected downloaded file type for {name!r}")
            expected_size, expected_hash = expected[name]
            if attrs.st_size != expected_size:
                raise BatchError(f"{name!r} has {attrs.st_size} bytes, expected {expected_size}")
            sha = hashlib.sha256(target.read_bytes()).hexdigest()
            if sha != expected_hash:
                raise BatchError(f"SHA-256 mismatch for {name!r}: {sha} != {expected_hash}")
            target.unlink()
            verified.append(["/" + name, "file", attrs.st_size, sha])

    manifest = json.dumps(verified, ensure_ascii=True, separators=(",", ":")).encode("ascii")
    return {"seed": seed, "files": len(verified), "bytes": sum(item[2] for item in verified),
            "digest": hashlib.sha256(manifest).hexdigest()}


def interrupt(signum, _frame):
    raise KeyboardInterrupt(f"received signal {signum}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--seed", type=int, required=True)
    args = parser.parse_args()
    started = time.monotonic()
    build = Path.cwd().resolve()
    work_root = build / ".local-build"
    if not work_root.is_dir() or work_root.is_symlink():
        parser.exit(1, f"Expected a local build directory at {work_root}\n")
    for name in ("zfs-fskit-pool", "zfs-fskit-files"):
        tool = build / name
        if not tool.is_file() or tool.is_symlink() or not os.access(tool, os.X_OK):
            parser.exit(1, f"Expected an executable lab tool at {tool}\n")

    signal.signal(signal.SIGTERM, interrupt)
    signal.signal(signal.SIGHUP, interrupt)
    try:
        with tempfile.TemporaryDirectory(prefix="soak-", dir=work_root) as work:
            # Darwin limits AF_UNIX paths to 103 bytes. A private /tmp
            # directory keeps the socket short even in a long build path.
            with tempfile.TemporaryDirectory(prefix="fss-", dir="/tmp") as socket_dir:
                result = batch(build, Path(work), Path(socket_dir) / "s", args.seed)
    except (BatchError, OSError, subprocess.TimeoutExpired, KeyboardInterrupt) as error:
        parser.exit(1, f"Soak seed {args.seed}: {error or type(error).__name__}\n")

    result["elapsed_seconds"] = round(time.monotonic() - started, 3)
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    main()
