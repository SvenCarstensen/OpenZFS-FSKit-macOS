#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Exercise the archive CLI on disposable native directories."""
import argparse
from contextlib import ExitStack
import os
from pathlib import Path
import plistlib
import stat
import subprocess
import sys
import tempfile
from urllib.parse import quote
import uuid

from test_mac_metadata import NativeMetadata, chmod_ace, FINDER_INFO, RESOURCE_FORK
from test_mac_metadata_compare import TIME, birth_time_ns, times
from test_mac_permissions import alternate_group


def unlock_fixtures(root):
    for directory, _, files in os.walk(root):
        for path in (Path(directory), *(Path(directory) / name for name in files)):
            attrs = path.lstat()
            if stat.S_ISLNK(attrs.st_mode):
                if attrs.st_flags:
                    os.chflags(path, 0, follow_symlinks=False)
                continue
            if attrs.st_flags:
                os.chflags(path, 0)
            subprocess.run(["/bin/chmod", "-N", path], check=True)


def permissions(path):
    attrs = path.lstat()
    return attrs.st_uid, attrs.st_gid, attrs.st_mode, attrs.st_flags


def assert_private(native, path, mode, kind):
    attrs = path.lstat()
    assert kind(attrs.st_mode), path
    assert attrs.st_uid == os.geteuid(), path
    assert stat.S_IMODE(attrs.st_mode) == mode, path
    assert native.acl(path) is None, f"{path.name} inherited an ACL"


def make_symlink_with_acl(native, symlink, relative_target):
    target = symlink.parent / relative_target
    target_acl = native.acl(target)
    symlink.symlink_to(relative_target)
    assert native.link_acl(symlink) is None
    chmod_ace(symlink, 0, "everyone allow read,readextattr", follow_symlinks=False)
    symlink_acl = native.link_acl(symlink)
    assert symlink_acl is not None and symlink_acl != target_acl
    assert native.acl(target) == target_acl


def verify_tree(native, source, target):
    paths = {f.relative_to(source) for f in source.rglob("*")}
    assert paths == {f.relative_to(target) for f in target.rglob("*")}
    for rel in {Path("."), *paths}:
        left, right = source / rel, target / rel
        assert permissions(left) == permissions(right), rel
        if left.is_symlink():
            assert left.readlink() == right.readlink(), rel
            source_acl = native.link_acl(left)
            restored_acl = native.link_acl(right)
            assert source_acl == restored_acl, (
                f"{rel}: symlink ACL mismatch (source {len(source_acl or b'')} bytes, "
                f"restored {len(restored_acl or b'')} bytes)")
            continue
        assert native.acl(left) == native.acl(right), f"{rel}: ACL mismatch"
        if left.is_file():
            assert left.read_bytes() == right.read_bytes(), rel
            for key in (FINDER_INFO, RESOURCE_FORK):
                assert native.xattr(left, key) == native.xattr(right, key), (rel, key)


def assert_hardlink_group(root, paths, flags):
    members = [(root / rel).lstat() for rel in paths]
    inode = members[0].st_dev, members[0].st_ino
    for rel, info in zip(paths, members):
        assert stat.S_ISREG(info.st_mode), rel
        assert (info.st_dev, info.st_ino) == inode, rel
        assert info.st_nlink == len(paths), (rel, info.st_nlink)
        assert info.st_flags == flags, (rel, info.st_flags, flags)
    return inode


def test_protected_hardlinks(native, root, output, run):
    source = root / "Geschützte Dateien"
    first_dir = Path("Geräte") / "Prüfung"
    second_dir = Path("Ablage") / "Entwürfe"
    for parent in (first_dir, second_dir):
        (source / parent).mkdir(parents=True, mode=0o750)
    chmod_ace(source / first_dir, 0,
              "everyone allow read,readattr,readextattr,search,file_inherit,directory_inherit")

    groups = (
        (stat.UF_IMMUTABLE | stat.UF_NODUMP,
         (first_dir / "Mäßig", second_dir / "Fixierter Verweis", Path("Alias für Prüfung"))),
        (stat.UF_APPEND | stat.UF_NODUMP,
         (second_dir / "Änderungen", first_dir / "Angehängter Verweis", Path("Alias für Änderungen"))),
    )
    # Both groups have identical data forks and distinct metadata and inodes.
    data = bytes(range(251)) * 150 + b"\x00same data fork\n"
    locators = []
    for index, (flags, paths) in enumerate(groups):
        primary = source / paths[0]
        primary.write_bytes(data)
        primary.chmod(0o640)
        for alias in paths[1:]:
            os.link(primary, source / alias)
        chmod_ace(primary, 0, "everyone deny delete")
        chmod_ace(primary, 1, "everyone allow read,readattr,readextattr")
        assert native.acl(primary) is not None, primary
        finder_info = (b"TEXTttxt" if index == 0 else b"BINAtxtt") + bytes(24)
        resource_fork = bytes(range(index, 251)) * 4300 + b"resource fork"
        native.set_xattr(primary, FINDER_INFO, finder_info)
        native.set_xattr(primary, RESOURCE_FORK, resource_fork)
        assert native.xattr(primary, FINDER_INFO) == finder_info
        assert native.xattr(primary, RESOURCE_FORK) == resource_fork
        locators.append((primary, flags))

    symlink = source / "Symbolischer Verweis"
    make_symlink_with_acl(native, symlink, str(groups[0][1][1]))
    os.chflags(symlink, stat.UF_IMMUTABLE, follow_symlinks=False)
    assert symlink.lstat().st_flags == stat.UF_IMMUTABLE
    for primary, flags in locators:
        os.chflags(primary, flags)
    os.chflags(source / first_dir, stat.UF_IMMUTABLE)
    os.chflags(source / second_dir, stat.UF_APPEND)
    assert len({assert_hardlink_group(source, paths, flags) for flags, paths in groups}) == len(groups)

    archive = output / "ProtectedHardlinks.aar"
    target = output / "ProtectedHardlinksRestore"
    run("create", source, archive)
    assert_private(native, archive, 0o600, stat.S_ISREG)
    run("restore", archive, target)
    assert_private(native, target, 0o700, stat.S_ISDIR)
    assert {path.name for path in target.iterdir()} == {source.name}
    restored = target / source.name
    verify_tree(native, source, restored)
    assert len({assert_hardlink_group(restored, paths, flags) for flags, paths in groups}) == len(groups)
    print("Restored every immutable and append-only hard link, its exact flags and macOS metadata")


def test_immutable_hardlink_attribute_denial(native, root, output, run):
    source = root / "Attribute Denial"
    members = (Path("Nested/Original"), Path("First Alias"), Path("Nested/Second Alias"))
    original = source / members[0]
    original.parent.mkdir(parents=True)
    original.write_bytes(b"immutable hard-link fixture with a writeattr-denying ACL")
    for rel in members[1:]:
        os.link(original, source / rel)
    chmod_ace(original, 0, "everyone deny writeattr")
    chmod_ace(original, 1, "everyone allow read,readattr,readextattr")
    saved_acl = native.acl(original)
    assert saved_acl is not None, original
    os.chflags(original, stat.UF_IMMUTABLE)
    assert_hardlink_group(source, members, stat.UF_IMMUTABLE)

    archive = output / "AttributeDenial.aar"
    target = output / "AttributeDenialRestore"
    run("create", source, archive)
    run("restore", archive, target)
    restored = target / source.name
    assert_hardlink_group(restored, members, stat.UF_IMMUTABLE)
    for rel in members:
        assert native.acl(restored / rel) == saved_acl, (rel, "writeattr-denying ACL differs")
    verify_tree(native, source, restored)
    print("Restored immutable hard links with an exact ordered ACL denying attribute writes")


def test_volume_root(cli, root):
    source = root / "image-contents"
    source.mkdir()
    payload = b"Volume-root archive check"
    (source / "sample").write_bytes(payload)
    label = "FSKitLab" + uuid.uuid4().hex[:12]
    image = root / "source.dmg"
    subprocess.run(["/usr/bin/hdiutil", "create", "-srcfolder", source, "-fs", "APFS",
                    "-volname", label, "-format", "UDZO", image], check=True, stdout=subprocess.DEVNULL)
    response = subprocess.check_output(["/usr/sbin/diskutil", "image", "attach", "--nobrowse",
                                        "--readOnly", "--mountOptions", "owners", "--plist", image])
    mounts = [Path(row["mount-point"]) for row in plistlib.loads(response)["system-entities"]
              if row.get("mount-point")]
    try:
        assert mounts == [Path("/Volumes") / label], mounts
        mount = mounts[0]
        archive, restored = root / "volume.aar", root / "volume-restore"
        subprocess.run([cli, "archive", "create", mount, archive], check=True)
        subprocess.run([cli, "archive", "restore", archive, restored], check=True)
        assert (restored / label / "sample").read_bytes() == payload
        print("Verified archive and restore of a complete read-only APFS test volume")
    finally:
        for mount in mounts:
            subprocess.run(["/usr/bin/hdiutil", "detach", mount], check=True, stdout=subprocess.DEVNULL)


def test_temporary_paths(cli):
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="fskit-archive-") as work:
        physical = Path(work)
        alias = Path("/tmp") / physical.name
        os.chown(physical, -1, os.getgid())
        source = physical / "Original"
        source.mkdir()
        (source / "file").write_bytes(b"synthetic temporary path fixture\n")
        (source / "link").symlink_to("file")
        bundle = alias / "Archive.aar"
        restored = physical / "Restore"
        subprocess.run([cli, "archive", "create", source, bundle], check=True, timeout=60)
        subprocess.run([cli, "archive", "restore", bundle, restored], check=True, timeout=60)
        original = restored / source.name
        assert (original / "link").readlink() == Path("file")
        assert (original / "file").read_bytes() == (source / "file").read_bytes()
        print("Verified archive paths through both /private/tmp and /tmp")


def test_sync_failures(cli, fault_library, native, root, source, bundle):
    def environment(directory, fault=None, interrupt=False, pool=None, noowners=False):
        env = {key: value for key, value in os.environ.items()
               if not key.startswith(("DYLD_", "FSKIT_TEST_ARCHIVE_SYNC_"))}
        if fault is not None or pool is not None or noowners:
            env.update(DYLD_INSERT_LIBRARIES=str(fault_library),
                       FSKIT_TEST_ARCHIVE_SYNC_ROOT=str(directory.resolve()))
        if fault is not None:
            env["FSKIT_TEST_ARCHIVE_SYNC_NAME"] = fault
        if pool is not None:
            mode, mount_type, mount_source = pool
            env.update(FSKIT_TEST_ARCHIVE_SYNC_POOL=mode,
                       FSKIT_TEST_ARCHIVE_SYNC_MOUNT_TYPE=mount_type,
                       FSKIT_TEST_ARCHIVE_SYNC_MOUNT_SOURCE=mount_source)
        if interrupt:
            env["FSKIT_TEST_ARCHIVE_SYNC_INTERRUPT"] = "1"
        if noowners:
            env["FSKIT_TEST_ARCHIVE_SYNC_NOOWNERS"] = "1"
        return env

    def run(operation, original, target, *, fail=False, fault=None, interrupt=False, pool=None):
        env = environment(target.parent, fault, interrupt, pool)
        result = subprocess.run([cli, "archive", operation, original, target],
                                env=env, capture_output=True, text=True, timeout=60)
        assert (result.returncode != 0) == fail, (operation, target, result.stderr)
        if fault is not None:
            code = "EINTR" if interrupt else "EIO"
            assert result.stderr.count(f"Injected fsync {code} at ") == 1, result.stderr
        return result.stderr

    for operation, original, entry in (("create", source, "archive"),
                                       ("restore", bundle, "special")):
        before = root / f"{operation}-before"
        before.mkdir()
        target = before / "result"
        error = run(operation, original, target, fail=True, fault=entry)
        assert "Could not synchronize" in error and "Staging directory:" in error, error
        assert not os.path.lexists(target), target
        stage, = before.iterdir()
        assert_private(native, stage, 0o700, stat.S_ISDIR)
        assert (stage / ("archive" if operation == "create" else "restore")).exists()
        run(operation, original, target)
        assert target.exists(), target

        after = root / f"{operation}-after"
        after.mkdir()
        target = after / "result"
        error = run(operation, original, target, fail=True, fault=after.name)
        assert f"Published at {target}" in error and "Durability could not be confirmed" in error, error
        assert len(list(after.glob(".zfs-fskit-archive-*"))) == 1
        if operation == "create":
            assert_private(native, target, 0o600, stat.S_ISREG)
            run("restore", target, after / "verification")
            verify_tree(native, source, after / "verification" / source.name)
        else:
            verify_tree(native, source, target / source.name)
        error = run(operation, original, target, fail=True)
        assert "Destination already exists" in error, error

    run("create", source, root / "interrupted.aar", fault="archive", interrupt=True)
    long_name = "Archive Lab:" + " fixture" * 10
    pool_url = "zfs://localhost/" + quote(long_name, safe=":")
    for mode, published, failure, receipts in (
            ("offline", False, "Could not synchronize the mounted pool", 1),
            ("stale", True, "Invalid synchronization receipt", 2),
            ("good", True, None, 2)):
        pool = (mode, "zfs", long_name) if mode != "stale" else (mode, "fskit", pool_url)
        isolated = root / f"pool-{mode}"
        isolated.mkdir()
        target = isolated / "archive.aar"
        detail = run("create", source, target, fail=failure is not None, pool=pool)
        assert detail.count("Injected pool receipt ") == receipts, detail
        assert target.exists() == published, target
        if failure is not None:
            assert failure in detail, detail
        if mode == "stale":
            assert "Durability could not be confirmed" in detail, detail

    restored = root / "compare-restore"
    run("restore", bundle, restored)
    compare_target = restored / source.name
    for kind, mount_source in (("zfs", long_name), ("fskit", pool_url)):
        result = subprocess.run([cli, "compare", source, compare_target],
                                env=environment(compare_target, pool=("good", kind, mount_source)),
                                capture_output=True, text=True, timeout=60)
        assert result.returncode == 1, (result.stdout, result.stderr)
        assert "OpenZFS FSKit mount cannot store or expose native ACLs" in result.stdout, result.stdout

    ownership = root / "ownership-preflight"
    ownership.mkdir()
    for operation, original, simulated, message in (
            ("create", source, source, "source volume ignores ownership"),
            ("restore", bundle, ownership, "restore destination volume ignores ownership")):
        target = ownership / "forbidden"
        result = subprocess.run([cli, "--gui", "archive", operation, original, target],
                                env=environment(simulated, noowners=True),
                                capture_output=True, text=True, timeout=60)
        assert result.returncode != 0 and message in result.stderr, result.stderr
        assert not list(ownership.iterdir()), "Ownership preflight left a staged archive or restore"

    pool = ("good", "fskit", pool_url)
    result = subprocess.run([cli, "--gui", "archive", "create", source, ownership / "forbidden.aar"],
                            env=environment(source, pool=pool), capture_output=True, text=True, timeout=60)
    assert result.returncode != 0 and "cannot expose native macOS ACLs" in result.stderr, result.stderr
    assert not list(ownership.iterdir()), "ACL preflight left a staged archive"

    result = subprocess.run([cli, "--gui", "archive", "restore", bundle, ownership / "forbidden"],
                            env=environment(ownership, pool=pool), capture_output=True, text=True, timeout=60)
    assert result.returncode != 0 and "does not support native macOS ACLs" in result.stderr, result.stderr
    assert not list(ownership.iterdir()), "ACL preflight left a staged restore"

    stored = ownership / "On the pool.aar"
    result = subprocess.run([cli, "--gui", "archive", "create", source, stored],
                            env=environment(ownership, pool=pool, noowners=True),
                            capture_output=True, text=True, timeout=60)
    assert result.returncode == 0 and result.stdout.splitlines()[-1] == "OpenZFS-Archive-DeviceFlush", result
    assert result.stderr.count("Injected pool receipt ") == 2, result.stderr
    assert_private(native, stored, 0o600, stat.S_ISREG)

    restored = root / "Restored with spaces"
    result = subprocess.run([cli, "--gui", "archive", "restore", stored, restored],
                            env=environment(stored, noowners=True), capture_output=True, text=True, timeout=60)
    assert result.returncode == 0 and result.stdout.splitlines()[-1] in (
        "OpenZFS-Archive-DeviceFlush", "OpenZFS-Archive-FileSync"), result
    verify_tree(native, source, restored / source.name)

    print("Synchronization failures preserve staging before publication and report published paths after it")
    print("Interrupted synchronization is retried")
    print("Mounts with long pool names require fresh receipts and report unsupported ACLs")
    print("GUI archive commands enforce source and restore ownership while permitting archive storage on FSKit")


def test_ignored_ownership(cli, noowners_dir, native, native_root, source, bundle):
    with tempfile.TemporaryDirectory(dir=noowners_dir.resolve(strict=True), prefix="fskit-noowners-") as work:
        noowners = Path(work)
        original = noowners / "Unverifiable original"
        original.mkdir()
        (original / "sample").write_bytes(b"synthetic ownership fixture")

        for operation, input_path, output_path, purpose in (
                ("create", original, native_root / "Refused.aar", "source"),
                ("restore", bundle, noowners / "Refused", "restore destination")):
            entries = set(output_path.parent.iterdir())
            result = subprocess.run([cli, "--gui", "archive", operation, input_path, output_path],
                                    capture_output=True, text=True, timeout=60)
            assert result.returncode != 0 and f"{purpose} volume ignores ownership" in result.stderr, result
            assert set(output_path.parent.iterdir()) == entries, "Ownership preflight left a staged result"

        stored = noowners / "Archive storage.aar"
        restored = native_root / "Recovered from noowners storage"
        subprocess.run([cli, "--gui", "archive", "create", source, stored], check=True, timeout=60)
        subprocess.run([cli, "--gui", "archive", "restore", stored, restored], check=True, timeout=60)
        verify_tree(native, source, restored / source.name)
    print("The real noowners mount was rejected for ownership capture and restore, and accepted for archive storage")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli", type=Path)
    parser.add_argument("--volume-root", action="store_true")
    parser.add_argument("--sync-faults", type=Path, help="test-only fsync interposition library")
    parser.add_argument("--noowners-dir", type=Path, help="private scratch directory on an existing noowners mount")
    args = parser.parse_args()
    if sys.flags.optimize or os.getuid() == 0:
        parser.error("Run as an ordinary user with assertions enabled")
    cli = args.cli.resolve(strict=True)
    assert cli.name == "zfs-fskit" and cli.is_file()
    native = NativeMetadata()
    os.umask(0o077)
    native_temp = Path(subprocess.check_output(["/usr/bin/getconf", "DARWIN_USER_TEMP_DIR"],
                                               text=True).strip()).resolve(strict=True)
    with tempfile.TemporaryDirectory(dir=native_temp,
                                     prefix="native-tree-") as work, ExitStack() as cleanup:
        root = Path(work)
        cleanup.callback(unlock_fixtures, root)
        subprocess.run(["/bin/chmod", "-N", root], check=True)
        # macOS children inherit the directory's group. Use a group that
        # allows the ordinary test user to retain the set-group-ID bit.
        os.chown(root, -1, os.getgid())
        source = root / "Original"
        output = root / "InheritedParent"
        output.mkdir(mode=0o700)
        chmod_ace(output, 0, "everyone allow read,write,readextattr,search,"
                  "file_inherit,directory_inherit")
        probe_directory = output / "directory-probe"
        probe_directory.mkdir(mode=0o700)
        probe_file = output / "file-probe"
        probe_file.touch()
        assert native.acl(probe_directory) is not None
        assert native.acl(probe_file) is not None

        bundle = output / "Baum.aar"
        target = output / "Restore"
        source.mkdir(mode=0o700)
        groupdir = source / "Dir"
        groupdir.mkdir()
        groupdir.chmod(0o1770)
        chmod_ace(groupdir, 0, "everyone allow read,readextattr,file_inherit,directory_inherit")
        inherited = groupdir / "Inherited"
        inherited.mkdir(mode=0o700)
        directory_acl = native.acl(inherited)
        assert directory_acl is not None
        chmod_ace(inherited, 0, "everyone deny delete")
        ordered_acl = native.acl(inherited)
        assert ordered_acl is not None and len(ordered_acl) > len(directory_acl)
        (inherited / "child").write_bytes(b"inherited ACL fixture\n")
        plain_directory = source / "Plain"
        plain_directory.mkdir(mode=0o700)
        assert native.acl(plain_directory) is None

        document = groupdir / "Développement"
        document.write_bytes(bytes(range(251))*34)
        document.chmod(0o751)
        if alternate_group(document, os.getgid()):
            print("Testing an archived GID different from the destination directory's GID")
        else:
            print("Alternate GID fixture unavailable to this user")
        chmod_ace(document, 0, "everyone deny delete")
        native.set_xattr(document, FINDER_INFO, b"TEXTttxt"+bytes(24))
        # Cover the archive path for a fork larger than the file RPC limit.
        native.set_xattr(document, RESOURCE_FORK, bytes(range(251)) * 4300)
        custom_attribute = b"org.openzfs.archive.test"
        native.set_xattr(document, custom_attribute, b"small non-native metadata")
        os.link(document, source / "alias")
        make_symlink_with_acl(native, source / "symbolic", "Dir/Développement")
        dangling = source / "dangling"
        dangling.symlink_to("missing-target")
        assert native.link_acl(dangling) is None
        executable = source / "special"
        executable.write_bytes(b"synthetic file\n")
        executable.chmod(0o6640)
        assert stat.S_IMODE(executable.stat().st_mode) == 0o6640
        os.chflags(document, stat.UF_HIDDEN | stat.UF_NODUMP)
        locked = source / "locked"
        locked.write_bytes(b"immutable file fixture\n")
        os.chflags(locked, stat.UF_IMMUTABLE)
        for entry in (document, dangling, groupdir):
            times(entry, birth_time=TIME + 1, modified=TIME + 2)

        def run(*args, fail=False):
            proc = subprocess.run([cli, "archive", *args], capture_output=True, text=True,
                                  errors="replace", timeout=60, env={**os.environ, "LC_ALL": "C"})
            assert (proc.returncode != 0) == fail, (args, proc.returncode, proc.stdout, proc.stderr)
            return proc

        special = root / "Special"
        special.mkdir(mode=0o700)
        os.mkfifo(special / "named pipe")
        rejected_special = output / "Special.aar"
        result = run("create", special, rejected_special, fail=True)
        assert 'special file at "named pipe"' in result.stderr, result.stderr
        assert not rejected_special.exists()

        chmod_ace(source, 0, "everyone deny delete")
        os.chflags(source, stat.UF_IMMUTABLE)
        run("create", source, source / "inside.aar", fail=True)
        oldmask = os.umask(0o022)
        try:
            run("create", source, bundle)
        finally:
            os.umask(oldmask)

        assert_private(native, bundle, 0o600, stat.S_ISREG)
        run("create", source, bundle, fail=True)
        run("restore", bundle, target)
        assert_private(native, target, 0o700, stat.S_ISDIR)
        run("restore", bundle, target, fail=True)
        assert {path.name for path in target.iterdir()} == {source.name}
        contents = target / source.name
        verify_tree(native, source, contents)
        assert native.xattr(contents / "Dir" / document.name, custom_attribute) == b"small non-native metadata"
        for rel in (Path("Dir") / document.name, Path("dangling"), Path("Dir")):
            restored = contents / rel
            actual_times = birth_time_ns(restored), restored.lstat().st_mtime_ns
            assert actual_times == (TIME + 1, TIME + 2), (rel, actual_times)
        assert native.acl(document) is not None
        assert (contents / "alias").stat().st_ino == (contents / "Dir" / document.name).stat().st_ino
        assert (contents / "alias").stat().st_nlink == 2

        collision_source = root / ".openzfs-fskit-links-v1"
        collision_source.mkdir(mode=0o700)
        (collision_source / "file").write_bytes(b"manifest name collision fixture\n")
        make_symlink_with_acl(native, collision_source / "link", "file")
        collision_archive = output / "Collision.aar"
        collision_target = output / "Collision"
        run("create", collision_source, collision_archive)
        assert_private(native, collision_archive, 0o600, stat.S_ISREG)
        run("restore", collision_archive, collision_target)
        assert_private(native, collision_target, 0o700, stat.S_ISDIR)
        assert {path.name for path in collision_target.iterdir()} == {collision_source.name}
        verify_tree(native, collision_source, collision_target / collision_source.name)

        truncated = root / "truncated.aar"
        archive = bundle.read_bytes()
        assert len(archive) > 16
        truncated.write_bytes(archive[:len(archive) // 2])
        rejected = output / "Rejected"
        before = set(output.iterdir())
        run("restore", truncated, rejected, fail=True)
        assert not os.path.lexists(rejected)
        stages = set(output.iterdir()) - before
        assert len(stages) == 1, stages
        stage = stages.pop()
        assert_private(native, stage, 0o700, stat.S_ISDIR)
        assert_private(native, stage / "restore", 0o700, stat.S_ISDIR)

        test_protected_hardlinks(native, root, output, run)
        test_immutable_hardlink_attribute_denial(native, root, output, run)

        print("Native tree contents, permissions and ACLs matched for files, directories and symlinks")
        print("Archive, wrapper and retained staging directory were private under an ACL-inheriting parent")
        print("Truncated archive refused before publication")
        test_temporary_paths(cli)
        if args.volume_root:
            test_volume_root(cli, root)
        if args.sync_faults:
            test_sync_failures(cli, args.sync_faults.resolve(strict=True), native, root, source, bundle)
        if args.noowners_dir:
            test_ignored_ownership(cli, args.noowners_dir, native, root, source, bundle)


if __name__ == "__main__":
    main()
