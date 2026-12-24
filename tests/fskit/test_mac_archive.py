#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Exercise the archive CLI on disposable native directories."""
from contextlib import ExitStack
import os
from pathlib import Path
import plistlib
import stat
import subprocess
import sys
import tempfile
import uuid

from test_mac_metadata import NativeMetadata, chmod_ace, FINDER_INFO, RESOURCE_FORK


def unlock_fixtures(root):
    for directory, _, files in os.walk(root):
        for path in (Path(directory), *(Path(directory) / name for name in files)):
            attrs = path.lstat()
            if stat.S_ISLNK(attrs.st_mode):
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
                                        "--readOnly", "--plist", image])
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


def main():
    if sys.argv[2:] not in ([], ["--volume-root"]) or len(sys.argv) < 2 or sys.flags.optimize or os.getuid() == 0:
        raise RuntimeError("Usage: test_mac_archive.py /path/to/zfs-fskit [--volume-root] (as ordinary user)")
    cli = Path(sys.argv[1]).resolve(strict=True)
    assert cli.name == "zfs-fskit" and cli.is_file()
    native = NativeMetadata()
    os.umask(0o077)
    with tempfile.TemporaryDirectory(dir=Path.cwd() / ".local-build",
                                     prefix="native-tree-") as work, ExitStack() as cleanup:
        root = Path(work)
        cleanup.callback(unlock_fixtures, root)
        subprocess.run(["/bin/chmod", "-N", root], check=True)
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
        chmod_ace(document, 0, "everyone deny delete")
        native.set_xattr(document, FINDER_INFO, b"TEXTttxt"+bytes(24))
        # Cover the archive path for a fork larger than the file RPC limit.
        native.set_xattr(document, RESOURCE_FORK, bytes(range(251)) * 4300)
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

        def run(*args, fail=False):
            proc = subprocess.run([cli, "archive", *args], capture_output=True, timeout=60)
            assert (proc.returncode != 0) == fail, (
                args, proc.returncode, proc.stdout.decode(errors="replace"),
                proc.stderr.decode(errors="replace"))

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

        print("Native tree contents, permissions and ACLs matched for files, directories and symlinks")
        print("Archive, wrapper and retained staging directory were private under an ACL-inheriting parent")
        print("Truncated archive refused before publication")
        if sys.argv[2:]:
            test_volume_root(cli, root)


if __name__ == "__main__":
    main()
