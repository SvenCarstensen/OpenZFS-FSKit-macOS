#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Exercise the Linux scale verifier's required per-branch Mac metadata."""

from contextlib import redirect_stdout
import errno
import hashlib
import io
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from scale_workload import APP_SIZE, FINDER_INFO, file_metadata, resource_fork, workload
from test_upstream_scale_recovery import verify_tree


class ScaleMetadataTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.metadata = Path(temporary.name)
        self.root = self.metadata / "tree"
        saves = self.root / "app-saves"
        saves.mkdir(parents=True)
        save = bytes(APP_SIZE)
        (saves / "save-00000.bin").write_bytes(save)
        self.plan = list(workload(1024, 8, 1, 50, 1))
        manifests = {}
        self.xattrs = {}
        for branch in self.plan[0]:
            digests = bytearray()
            for group, entries in branch.entries():
                folder = self.root / branch.name / group
                folder.mkdir(parents=True)
                for name, index, size in entries:
                    payload = bytes([index]) * size
                    path = folder / name
                    path.write_bytes(payload)
                    mode, stamp = file_metadata(branch.index, index)
                    path.chmod(mode)
                    os.utime(path, (stamp, stamp))
                    digests.extend(hashlib.sha256(payload).digest())
                    if index == 0:
                        self.xattrs[path, "user.macos:com.apple.FinderInfo"] = FINDER_INFO
                        self.xattrs[path, "user.macos:com.apple.ResourceFork"] = resource_fork(2453, branch.index)
            (self.metadata / f"{branch.name}.sha256").write_bytes(digests)
            manifests[branch.name] = hashlib.sha256(digests).hexdigest()
        self.state = dict(config=dict(seed=2453, logical_bytes=1024, objects=8),
                          waves=[dict(wave=0, app_sha256=hashlib.sha256(save).hexdigest(),
                                      manifests=manifests)])

    def read_xattr(self, path, name, *, follow_symlinks):
        self.assertFalse(follow_symlinks)
        if (path, name) in self.xattrs:
            return self.xattrs[path, name]
        code = errno.ENODATA if name.endswith("FinderInfo") else errno.EOPNOTSUPP
        raise OSError(code, os.strerror(code))

    def report(self, output):
        return json.loads(output.getvalue().splitlines()[-1])

    def test_complete_metadata_passes(self):
        with patch.object(os, "getxattr", self.read_xattr, create=True), redirect_stdout(io.StringIO()) as output:
            self.assertEqual(verify_tree(self.root, self.metadata, self.state, self.plan), (0, 0))
        report = self.report(output)
        self.assertEqual(report["finder_info_verified"], 2)
        self.assertEqual(report["resource_forks_verified"], 2)
        self.assertEqual(report["branches_probed"], 2)

    def test_absent_metadata_fails_with_counts(self):
        for key in list(self.xattrs):
            if "finder-00000" in key[0].parts:
                del self.xattrs[key]
        with patch.object(os, "getxattr", self.read_xattr, create=True), redirect_stdout(io.StringIO()) as output:
            with self.assertRaisesRegex(ValueError, "FinderInfo 1/2, resource forks 1/2"):
                verify_tree(self.root, self.metadata, self.state, self.plan)
        report = self.report(output)
        self.assertEqual(report["finder_info_verified"], 1)
        self.assertEqual(report["resource_forks_verified"], 1)
        self.assertEqual(report["branches_probed"], 2)


if __name__ == "__main__":
    unittest.main()
