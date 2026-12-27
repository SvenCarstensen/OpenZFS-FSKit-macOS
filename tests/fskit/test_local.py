# SPDX-License-Identifier: CDDL-1.0
"""Exercise the local wrapper with stub executables and synthetic inputs."""

from contextlib import ExitStack, redirect_stderr
import io
import json
import os
from pathlib import Path
import runpy
import shutil
import socket
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


REPO = Path(__file__).resolve().parents[2]
WRAPPER = REPO / "scripts/fskit-local.py"
SOCKET_ENV = "ZFS_FSKIT_SOCKET"
MEMBERS = [f"00000000-0000-0000-0000-{i:012d}:"
           f"00000000-0000-0000-0000-{10 + i:012d}:000000000001" for i in (3, 1, 4, 2)]
CONFIG = {"pool": "fixture", "members": MEMBERS}
STUB = """#!/usr/bin/env python3
import json
import os
import sys

print(json.dumps({"argv": sys.argv, "cwd": os.getcwd(),
                  "socket": os.environ.get("ZFS_FSKIT_SOCKET")}))
sys.exit(int(os.environ.get("FSKIT_LOCAL_TEST_EXIT", "0")))
"""


@unittest.skipIf(os.geteuid() == 0, "The local wrapper requires a non-root user")
class LocalDispatchTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="fskit-local-", dir=Path("/tmp").resolve())
        self.addCleanup(temporary.cleanup)
        self.base = Path(temporary.name)
        self.build = self.base / "build"
        self.build.mkdir(mode=0o700)
        self.config = self.build / "pool.json"
        self.config.write_text(json.dumps(CONFIG), encoding="utf-8")
        self.config.chmod(0o600)
        self.endpoint = self.build / "s"
        self.cwd = self.base / "other cwd"
        self.cwd.mkdir()
        self.wrapper = self.base / "scripts" / WRAPPER.name
        self.wrapper.parent.mkdir()
        shutil.copy2(WRAPPER, self.wrapper)
        self.selector = self.wrapper.with_name("fskit-ssds.py")
        self.file_client = self.base / "zfs-fskit-files"
        for executable in (self.selector, self.file_client):
            executable.write_text(STUB, encoding="utf-8")
            executable.chmod(0o700)

    def invoke(self, *args, **extra_env):
        env = os.environ.copy()
        env.pop(SOCKET_ENV, None)
        env.pop("FSKIT_LOCAL_TEST_EXIT", None)
        env.update(extra_env)
        return subprocess.run([sys.executable, self.wrapper, *args], cwd=self.cwd, env=env,
                              capture_output=True, text=True, timeout=5)

    def assert_rejected(self, result, diagnostic):
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertIn(diagnostic, result.stderr)

    def assert_dispatch(self, result, expected, endpoint=None, exit_code=0):
        self.assertEqual(result.returncode, exit_code, result.stderr)
        self.assertEqual(result.stderr, "")
        self.assertEqual(json.loads(result.stdout), {
            "argv": list(map(str, expected)), "cwd": str(self.cwd),
            "socket": None if endpoint is None else str(endpoint),
        })

    def bind_socket(self, path):
        listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.addCleanup(listener.close)
        listener.bind(str(path))
        listener.listen()

    def test_pool_commands_preserve_reference_order_and_exit_status(self):
        for operation, status in (("status", 0), ("scrub", 17)):
            with self.subTest(operation=operation):
                result = self.invoke(operation, FSKIT_LOCAL_TEST_EXIT=str(status))
                self.assert_dispatch(result, (self.selector, operation, "fixture", *MEMBERS),
                                     exit_code=status)

    def test_both_serve_modes_pass_only_the_fixed_socket_argument(self):
        for operation in ("serve-ro", "serve"):
            with self.subTest(operation=operation):
                result = self.invoke(operation)
                self.assert_dispatch(result, (self.selector, operation, "fixture", *MEMBERS,
                                              "--socket", self.endpoint))
        self.assertFalse(self.endpoint.exists())

    def test_file_commands_keep_original_working_directory(self):
        self.bind_socket(self.endpoint)
        for args, forwarded in ((["ls"], []),
                                (["put", "./source with spaces", "new"],
                                 ["./source with spaces", "new"]),
                                (["get", "--", "-name", "../local destination"],
                                 ["-name", "../local destination"])):
            with self.subTest(args=args):
                self.assert_dispatch(self.invoke(*args),
                                     (self.file_client, args[0], "fixture", *forwarded),
                                     self.endpoint)

    def test_socket_override_is_rejected_even_when_empty(self):
        for value in ("", str(self.endpoint)):
            with self.subTest(value=value):
                self.assert_rejected(self.invoke("status", **{SOCKET_ENV: value}), "Unset")

    def test_file_client_requires_a_socket_and_refuses_symlinks(self):
        self.assert_rejected(self.invoke("ls"), "No local service socket")
        alternate = self.build / "t"
        self.bind_socket(alternate)
        self.endpoint.symlink_to(alternate)
        self.assert_rejected(self.invoke("ls"), "must be a socket")

    def test_serve_leaves_preexisting_socket_path_untouched(self):
        with self.endpoint.open("x", encoding="utf-8") as file:
            file.write("fixture")
        self.assert_rejected(self.invoke("serve"), "already exists")
        self.assertEqual(self.endpoint.read_text(encoding="utf-8"), "fixture")

    def test_config_and_directory_require_exact_modes(self):
        self.config.chmod(0o640)
        self.assert_rejected(self.invoke("status"), "0600")
        self.config.chmod(0o600)
        self.build.chmod(0o750)
        self.assert_rejected(self.invoke("status"), "0700")

    def test_config_and_directory_refuse_symlinks(self):
        alternate = self.build / "other.json"
        self.config.rename(alternate)
        self.config.symlink_to(alternate)
        self.assert_rejected(self.invoke("status"), "pool.json")
        self.config.unlink()
        alternate.rename(self.config)
        other_build = self.base / "other build"
        self.build.rename(other_build)
        self.build.symlink_to(other_build)
        self.assert_rejected(self.invoke("status"), "build")

    def test_nonregular_config_is_rejected_without_blocking(self):
        self.config.unlink()
        os.mkfifo(self.config, 0o600)
        self.assert_rejected(self.invoke("status"), "file type")

    def test_invalid_config_does_not_dispatch(self):
        cases = (
            ("{", "valid JSON"),
            ('{"pool":"first",' + json.dumps(CONFIG)[1:], "unique keys"),
            (json.dumps({**CONFIG, "other": 1}), "exactly pool and members"),
            (json.dumps({**CONFIG, "pool": "--dry-run"}), "pool name"),
            (json.dumps({**CONFIG, "members": MEMBERS[:3]}), "four member references"),
            (json.dumps({**CONFIG, "members": [*MEMBERS[:3], "--socket"]}), "member references"),
        )
        for content, diagnostic in cases:
            with self.subTest(diagnostic=diagnostic):
                self.config.write_text(content, encoding="utf-8")
                self.assert_rejected(self.invoke("status"), diagnostic)

    def test_destructive_command_and_socket_override_option_are_unknown(self):
        self.assert_rejected(self.invoke("create"), "invalid choice")
        self.assert_rejected(self.invoke("serve", "--socket", "other"), "unrecognized arguments")

    @unittest.skipUnless(sys.platform == "darwin", "macOS extended ACLs")
    def test_config_extended_acl_is_rejected(self):
        subprocess.run(["/bin/chmod", "+a", "everyone allow read", self.config], check=True)
        self.assert_rejected(self.invoke("status"), "extended ACL")


class LocalIdentityTest(unittest.TestCase):
    def test_uid_checks_stop_before_opening_config(self):
        main = runpy.run_path(str(WRAPPER))["main"]
        for real_uid, effective_uid in ((0, 0), (501, 502)):
            with self.subTest(real_uid=real_uid, effective_uid=effective_uid), ExitStack() as stack:
                stack.enter_context(patch("os.getuid", return_value=real_uid))
                stack.enter_context(patch("os.geteuid", return_value=effective_uid))
                open_file = stack.enter_context(patch("os.open"))
                stderr = stack.enter_context(redirect_stderr(io.StringIO()))
                self.assertEqual(main(["status"]), 1)
                open_file.assert_not_called()
                self.assertIn("ordinary user", stderr.getvalue())


if __name__ == "__main__":
    unittest.main()
