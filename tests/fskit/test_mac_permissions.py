#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Verify exact macOS permission restoration on a private file-vdev pool.

Run from the configured build directory as an ordinary user. An older
zfs-fskit-files executable can seed a pre-permissions macOS archive.
"""

import argparse
from contextlib import ExitStack
from dataclasses import dataclass, fields, replace
import os
from pathlib import Path
import shutil
import stat
import subprocess
import tempfile
import uuid

from soak_batch import run_command, serve
from test_mac_metadata import (FINDER_INFO, RESOURCE_FORK, NativeMetadata,
                               chmod_ace)
from test_powercut import MIB, TIMEOUT, make_payload, require, sha256


WRITE_PROTECTION = stat.UF_IMMUTABLE | stat.UF_APPEND


@dataclass(frozen=True)
class FileMetadata:
    size: int
    data_digest: str
    uid: int
    gid: int
    mode: int
    flags: int
    acl: bytes | None
    finder_info: bytes | None
    resource_fork: bytes | None

    @classmethod
    def read(cls, native, path):
        attrs = path.lstat()
        require(stat.S_ISREG(attrs.st_mode), f"{path.name}: expected a regular file")
        return cls(attrs.st_size, sha256(path), attrs.st_uid, attrs.st_gid,
                   stat.S_IMODE(attrs.st_mode), attrs.st_flags, native.acl(path),
                   native.xattr(path, FINDER_INFO), native.xattr(path, RESOURCE_FORK))


def clear_write_protection(path):
    try:
        attrs = path.lstat()
    except FileNotFoundError:
        return
    if stat.S_ISREG(attrs.st_mode) and attrs.st_flags & WRITE_PROTECTION:
        os.chflags(path, attrs.st_flags & ~WRITE_PROTECTION)


def require_metadata(native, destination, expected):
    actual = FileMetadata.read(native, destination)
    for field in fields(expected):
        require(getattr(actual, field.name) == getattr(expected, field.name),
                f"{destination.name}: mismatched {field.name}")
    print(f"{destination.name}: {actual.size} bytes SHA-256={actual.data_digest} "
          f"mode={actual.mode:04o} flags={actual.flags:#x} ACL matched "
          f"FinderInfo and resource fork matched", flush=True)


def alternate_group(path, destination_gid):
    for gid in sorted(set(os.getgroups()) - {destination_gid}):
        try:
            os.chown(path, -1, gid)
        except PermissionError:
            continue
        if path.stat().st_gid == gid:
            return True
    return False


def save_fixture(stack, native, path, size, mode, flags, with_metadata=False):
    make_payload(path, size, mode)
    if with_metadata:
        finder_info = b"TEXTttxt" + bytes(24)
        fork = (b"native resource fork\x00\xff" * 256)[:4097]
        native.set_xattr(path, FINDER_INFO, finder_info)
        native.set_xattr(path, RESOURCE_FORK, fork)
        chmod_ace(path, 0, "everyone deny writeextattr")
        chmod_ace(path, 1, "everyone allow read,readextattr")
        try:
            native.set_xattr(path, FINDER_INFO, finder_info)
        except PermissionError:
            pass
        else:
            raise AssertionError("Fixture ACL did not prevent writing an xattr")
    path.chmod(mode)
    stack.callback(clear_write_protection, path)
    os.chflags(path, flags)
    saved = FileMetadata.read(native, path)
    require(saved.mode == mode and saved.flags == flags,
            f"{path.name}: unable to create native fixture with requested mode and flags")
    require((saved.acl is not None) == with_metadata,
            f"{path.name}: unexpected fixture ACL")
    if with_metadata:
        require(saved.finder_info == finder_info and saved.resource_fork == fork,
                f"{path.name}: unexpected fixture xattrs")
    else:
        require(saved.finder_info is None and saved.resource_fork is None,
                f"{path.name}: unexpected fixture xattrs")
    return saved


def snapshot_tool(source, path):
    require(stat.S_ISREG(source.lstat().st_mode),
            f"Expected a regular lab executable at {source}")
    shutil.copyfile(source, path)
    path.chmod(0o500)
    print(f"{path.name} SHA-256={sha256(path)}", flush=True)
    return path


def exercise(work, socket_dir, pool_tool, files_tool, legacy_tool, legacy_pool):
    env = {key: value for key, value in os.environ.items()
           if not key.startswith(("DYLD_", "ZFS_", "ZPOOL_", "FSKIT_"))}
    env["LC_ALL"] = "C"
    pool = "fskit_mac_permissions_" + uuid.uuid4().hex[:16]
    images = [work / f"vdev-{index}.img" for index in range(4)]
    upload_socket, restore_socket = socket_dir / "u", socket_dir / "r"

    def pool_command(operation, *extra):
        return [pool_tool, operation, pool, *images, *extra]

    def files(endpoint, operation, *args, tool=files_tool, error=None):
        command = [tool, operation, pool, *args]
        client_env = {**env, "ZFS_FSKIT_SOCKET": str(endpoint)}
        if error is None:
            return run_command(command, client_env)
        result = subprocess.run(command, env=client_env, text=True,
                                capture_output=True, timeout=TIMEOUT)
        require(result.returncode == 1 and error in result.stderr,
                f"{operation}: expected {error!r}, exit={result.returncode} "
                f"stdout={result.stdout!r} stderr={result.stderr!r}")

    def service(operation, endpoint):
        return serve(pool_command(operation), {**env, "ZFS_FSKIT_SOCKET": str(endpoint)},
                     endpoint, work / f"{operation}.log")

    native = NativeMetadata()
    download = work / "downloads"
    download.mkdir(mode=0o700)
    chmod_ace(download, 0, "everyone allow write,writeextattr,file_inherit,directory_inherit")
    probe = download / "probe"
    probe.touch()
    require(native.acl(probe) is not None, "Destination ACL inheritance is inactive")
    default_gid = probe.stat().st_gid

    with ExitStack() as stack:
        # A build volume may ignore ownership. Exercise a distinct GID on
        # the user's native temporary volume and keep the pool in .local-build.
        native_tmp = Path(subprocess.check_output(
            ["/usr/bin/getconf", "DARWIN_USER_TEMP_DIR"],
            env=env, text=True).strip()).resolve(strict=True)
        group_dir = Path(stack.enter_context(tempfile.TemporaryDirectory(
            prefix="fskit-mac-permissions-", dir=native_tmp)))
        subprocess.run(["/bin/chmod", "-N", group_dir], env=env, check=True)
        executable = work / "executable-source"
        restricted = work / "restrictive-source"
        group = group_dir / "group-source"
        set_id = work / "set-id-source"
        expected = {
            "executable": save_fixture(stack, native, executable, MIB + 137, 0o750,
                                       stat.UF_IMMUTABLE | stat.UF_NODUMP, True),
            "restrictive": save_fixture(stack, native, restricted, 4097, 0o400,
                                        stat.UF_APPEND),
            "group": save_fixture(stack, native, group, 7, 0o640, stat.UF_HIDDEN),
        }
        set_id_metadata = save_fixture(stack, native, set_id, 3, 0o4600, 0)
        if alternate_group(group, expected["group"].gid):
            expected["group"] = FileMetadata.read(native, group)
            print("Testing a GID different from the destination directory's GID", flush=True)
        else:
            print("Alternate GID fixture unavailable to this user", flush=True)

        executable_link = work / "source-link"
        executable_link.symlink_to(executable)
        create = pool_command("create-sized", "64")
        if legacy_pool is not None:
            create[0] = legacy_pool
        run_command(create, env, timeout=90)
        if legacy_tool is not None:
            endpoint = socket_dir / "old"
            command = [legacy_pool, "serve", pool, *images]
            with serve(command, {**env, "ZFS_FSKIT_SOCKET": str(endpoint)},
                       endpoint, work / "legacy.log"):
                files(endpoint, "put-mac", executable, "legacy-mac", tool=legacy_tool)
        with service("serve", upload_socket):
            files(upload_socket, "put-mac-full", executable, "executable")
            files(upload_socket, "put-mac", restricted, "restrictive")
            files(upload_socket, "put-mac-full", group, "group")
            files(upload_socket, "put", executable, "plain")
            files(upload_socket, "put-mac-full", set_id, "unsupported-mode",
                  error="read local macOS permissions")
            files(upload_socket, "put-mac", set_id, "legacy-set-id")
            files(upload_socket, "put-mac-full", executable_link, "source-link",
                  error="open local source")
            files(upload_socket, "put-mac-full", restricted, "executable",
                  error="create pool file")

        with service("serve-ro", restore_socket):
            listing = files(restore_socket, "ls").decode("ascii").splitlines()
            wanted = {*expected, "plain", "legacy-set-id"}
            if legacy_tool is not None:
                wanted.add("legacy-mac")
            require(sorted(listing) == sorted(wanted), f"Unexpected pool listing: {listing}")
            for name, metadata in expected.items():
                target = (group_dir if name == "group" else download) / name
                stack.callback(clear_write_protection, target)
                files(restore_socket, "get-mac-full", name, target)
                require_metadata(native, target, metadata)

            sentinel = work / "existing"
            sentinel.write_bytes(b"existing destination")
            sentinel.chmod(0o640)
            stack.callback(clear_write_protection, sentinel)
            saved_sentinel = FileMetadata.read(native, sentinel)
            inode = sentinel.stat().st_ino
            target_link = work / "target-link"
            target_link.symlink_to(sentinel)
            before_collisions = set(work.iterdir())
            files(restore_socket, "get-mac-full", "executable", sentinel,
                  error="local destination")
            files(restore_socket, "get-mac-full", "executable", target_link,
                  error="local destination")
            require(set(work.iterdir()) == before_collisions,
                    "Failed restore left an entry in the destination directory")
            require(target_link.is_symlink() and target_link.readlink() == sentinel,
                    "Restore changed the destination symlink")
            require(sentinel.stat().st_ino == inode, "Restore replaced the existing file")
            require_metadata(native, sentinel, saved_sentinel)

            for name in ("plain", "legacy-set-id", "legacy-mac"):
                if name not in wanted:
                    continue
                target = download / name
                stack.callback(clear_write_protection, target)
                files(restore_socket, "get-mac-full", name, target,
                      error="read pool macOS permissions")
                require(not os.path.lexists(target),
                        f"{name}: strict restore created a destination without permission data")

            # The existing command still restores its restrictive mode and original ACL.
            legacy = {"executable": expected["executable"], "legacy-set-id": set_id_metadata}
            if legacy_tool is not None:
                legacy["legacy-mac"] = expected["executable"]
            for name, metadata in legacy.items():
                target = download / f"legacy-download-{name}"
                stack.callback(clear_write_protection, target)
                files(restore_socket, "get-mac", name, target)
                require_metadata(native, target, replace(
                    metadata, uid=os.geteuid(), gid=default_gid, mode=0o600, flags=0))
            restored = {"probe", *(expected.keys() - {"group"}),
                        *(f"legacy-download-{name}" for name in legacy)}
            require({path.name for path in download.iterdir()} == restored,
                    "Unexpected entry in the restore directory")
            require({path.name for path in group_dir.iterdir()} == {"group-source", "group"},
                    "Unexpected entry in the group restore directory")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--files-tool", type=Path, default=Path("zfs-fskit-files"))
    parser.add_argument("--pool-tool", type=Path, default=Path("zfs-fskit-pool"))
    parser.add_argument("--legacy-files-tool", type=Path)
    parser.add_argument("--legacy-pool-tool", type=Path)
    args = parser.parse_args()
    require(bool(args.legacy_files_tool) == bool(args.legacy_pool_tool),
            "Supply the matching pool and file tools from the previous release")
    require(os.getuid() == os.geteuid() != 0, "Run as an ordinary user")
    os.umask(0o077)
    root = Path.cwd() / ".local-build"
    root.mkdir(mode=0o700, exist_ok=True)
    require(not root.is_symlink() and root.stat().st_uid == os.getuid(),
            "Run in the build directory with an owned .local-build")
    with ExitStack() as stack:
        work = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="mp.", dir=root)))
        socket_dir = Path(stack.enter_context(tempfile.TemporaryDirectory(
            prefix="fskit-mp-", dir=Path("/tmp").resolve())))
        subprocess.run(["/bin/chmod", "-N", work], check=True)
        pool = snapshot_tool(args.pool_tool, work / "zfs-fskit-pool")
        files = snapshot_tool(args.files_tool, work / "zfs-fskit-files")
        legacy = legacy_pool = None
        if args.legacy_files_tool:
            old = work / "old-tools"
            old.mkdir(mode=0o700)
            legacy = snapshot_tool(args.legacy_files_tool, old / "zfs-fskit-files")
            legacy_pool = snapshot_tool(args.legacy_pool_tool, old / "zfs-fskit-pool")
        exercise(work, socket_dir, pool, files, legacy, legacy_pool)
    print("macOS permission restoration after reimport passed")


if __name__ == "__main__":
    main()
