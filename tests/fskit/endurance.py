#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Exercise a persistent file RAIDZ1 alongside rotating independent manifests.

Run from the build directory as an ordinary user. No disks, installed FSKit
extension, mount, registration, administrator privileges or system jobs.
"""
import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import uuid

from soak_batch import serve, check_status, run_command


def require(condition, text):
    if not condition:
        raise RuntimeError(text)


def regular(file):
    s = file.lstat()
    return stat.S_ISREG(s.st_mode) and s.st_uid == os.getuid() and s.st_nlink == 1


def run(build, work, hours, seed):
    pool = "fskit_soak_" + uuid.uuid4().hex
    socket = work / "s"
    require(len(os.fsencode(socket)) < 104, "Lab socket path too long")
    env = {**os.environ, "ZFS_FSKIT_SOCKET": str(socket), "PYTHONDONTWRITEBYTECODE": "1"}
    env.pop("FSKIT_TEST_DRAIN", None)
    src = Path(__file__).resolve().parent
    kit = build / "cmd/os/macos/ZFSFSKit"
    (work / ".local-build").mkdir(mode=0o700)
    artifacts = {}
    for tool in ("zfs-fskit-pool", "zfs-fskit-files"):
        binary = build / tool
        require(regular(binary), "Build unbundled lab tools first")
        shutil.copyfile(binary, work / tool)
        (work / tool).chmod(0o500)
        artifacts[tool] = hashlib.sha256((work / tool).read_bytes()).hexdigest()
    shutil.copyfile(src / "soak_batch.py", work / "soak_batch.py")
    subprocess.run(["/usr/bin/xcrun", "clang", "-O2", "-Wall", "-Wextra", "-Werror",
                    "-fobjc-arc", "-I", kit, src / "soak_io.c", kit / "fskit_client.c",
                    kit / "fskit_rpc.m", "-framework", "Foundation", "-o", work / "io"],
                   env=env, check=True, timeout=90)
    artifacts["io"] = hashlib.sha256((work / "io").read_bytes()).hexdigest()
    images = [work / f"drive-{i}.img" for i in range(4)]
    identity = work.stat().st_dev, work.stat().st_ino
    start = time.monotonic()
    generations = 0

    def event(kind, **extra):
        data = {"event": kind, "utc": datetime.now(timezone.utc).isoformat(),
                "elapsed": round(time.monotonic() - start, 3), "generations": generations, **extra}
        with (work / "progress.jsonl").open("a") as out:
            out.write(json.dumps(data, sort_keys=True) + "\n")
            out.flush()
            os.fsync(out.fileno())
        print(json.dumps(data, sort_keys=True), flush=True)

    def verify_workspace():
        require(work.resolve() == work and
                (work.stat().st_dev, work.stat().st_ino) == identity, "Workspace changed")
        require(shutil.disk_usage(work).free >= 8 * 1024**3, "Less than 8 GiB free")
        for file in images:
            require(regular(file) and file.stat().st_size == 96 * 1024**2, "Fixture changed")

    def cmd(op, *extra):
        return [work / "zfs-fskit-pool", op, pool, *images, *extra]

    def io(first, end, ms):
        mode = "serve" if first < end else "serve-ro"
        verify_workspace()
        with serve(cmd(mode), env, socket, work / (mode + ".log")):
            result = run_command([work / "io", pool, str(first), str(end), str(ms)], env,
                                 timeout=120 + (end-first) * ms / 1000)
        lines = result.decode("ascii").splitlines()
        reads = 3 * (end - max(first, 64))
        require(lines and lines.pop() == f"parallel_reads {reads}",
                "Missing parallel read results")
        checkpoints = ([first] if first else []) + [
            n for n in range(max(first + 1, 64), end + 1) if n % 8 == 0 or n == end]
        require(len(lines) == len(checkpoints) and all(
            re.fullmatch(fr"{n} 64 \d+ [a-f0-9]{{64}}", line)
            for n, line in zip(checkpoints, lines)), "Missing full manifest")
        return lines[-1], len(lines), reads

    event("start", hours=hours, seed=seed, binaries=artifacts)
    run_command(cmd("create-sized", "96"), env, timeout=90)
    verify_workspace()
    initial = run_command(cmd("status"), env).splitlines()[0]
    cycle = 0
    while True:
        verify_workspace()
        # First cycle is unpaced. Later cycles replace one file every five
        # seconds and check every byte and both attributes every eight files.
        end = generations + (128 if not cycle else 112)
        before, passes, reads = io(generations, end, 5000 if cycle else 0)
        verify_workspace()
        run_command(cmd("scrub"), env, timeout=180)
        status = run_command(cmd("status"), env)
        require(initial == status.splitlines()[0], "Pool identity changed")
        check_status(status, pool, images)
        after, _, _ = io(end, end, 0)
        require(before == after, "Manifest changed across scrub and read-only reimport")
        generations = end
        event("verified", cycle=cycle, full_checks=passes+1, parallel_reads=reads, manifest=after)
        verify_workspace()
        # A separate, freshly allocated pool exercises CLI transfer boundaries.
        data = subprocess.run([sys.executable, "-B", "soak_batch.py", "--seed", str(seed+cycle)],
                              cwd=work, env=env, check=True, stdout=subprocess.PIPE, text=True)
        record = json.loads(data.stdout)
        require(record["seed"] == seed+cycle and record["files"] > 32,
                "Unexpected CLI fixture summary")
        event("batch", cycle=cycle, manifest=record)
        cycle += 1
        if time.monotonic() - start >= hours * 3600:
            break
    # Only ever remove the four private images after successful final export.
    for image in images:
        require(regular(image), "Unexpected fixture at cleanup")
        image.unlink()
    event("passed", cycles=cycle)


def interrupted(number, _frame):
    raise KeyboardInterrupt(f"Stopped by signal {number}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--hours", type=int, default=48, choices=range(0, 169), metavar="N",
                        help="minimum elapsed hours, zero for one smoke cycle")
    parser.add_argument("--seed", type=int, default=24380000)
    args = parser.parse_args()
    require(os.getuid() == os.geteuid() != 0, "Use a regular unprivileged user")
    os.umask(0o077)
    build = Path.cwd()
    root = build / ".local-build"
    require(root.is_dir() and not root.is_symlink() and root.stat().st_uid == os.getuid(),
            "Use the build directory with a private .local-build")
    require(shutil.disk_usage(root).free >= 8 * 1024**3, "Insufficient space for data and reserve")
    signal.signal(signal.SIGTERM, interrupted)
    signal.signal(signal.SIGHUP, interrupted)
    work = Path(tempfile.mkdtemp(dir=root, prefix="end-"))
    print(f"Fixture: {work.name}", flush=True)
    try:
        run(build, work, args.hours, args.seed)
    except BaseException as exc:
        print(f"FAILED: {type(exc).__name__}: {exc}", file=sys.stderr, flush=True)
        raise


if __name__ == "__main__":
    main()
