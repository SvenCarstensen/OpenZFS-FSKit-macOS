#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Exercise the Linux scale runner's watchdog with synthetic guest processes."""

from contextlib import redirect_stdout
import io
import os
from pathlib import Path
import sys
import tempfile
import time
import unittest

from test_upstream_scale_recovery import boot_guest


class ScaleGuestWatchdogTests(unittest.TestCase):
    def run_guest(self, work, source, timeout):
        script = work / "synthetic_guest.py"
        script.write_text(source)
        with redirect_stdout(io.StringIO()):
            boot_guest(sys.executable, script, work, work, work / "guest.log", idle_timeout=timeout)

    def test_silent_guest_is_killed_and_log_preserved(self):
        script = """\
import os, time
print(f'Scale recovery progress: pid {os.getpid()}', flush=True)
time.sleep(30)
"""
        with tempfile.TemporaryDirectory() as temporary:
            work = Path(temporary)
            start = time.monotonic()
            with self.assertRaisesRegex(TimeoutError, "Guest made no progress"):
                self.run_guest(work, script, 0.75)
            self.assertLess(time.monotonic() - start, 8)
            startup, _, failure = (work / "guest.log").read_text().splitlines()
            with self.assertRaises(ProcessLookupError):
                os.kill(int(startup.split()[-1]), 0)
            self.assertIn("Host watchdog: Guest made no progress", failure)

    def test_progress_allows_guest_to_run_past_idle_limit(self):
        script = """\
import json, os, time
for wave in range(12):
    if wave % 2:
        print(json.dumps(dict(phase="verified-wave", wave=wave)), flush=True)
    else:
        print(f'Scale recovery progress: wave {wave}', flush=True)
    time.sleep(0.1)
os.write(1, b'Independent OpenZFS scale readback ')
time.sleep(0.1)
os.write(1, b'passed\\r\\nGuest exit status: 0\\r\\n')
"""
        with tempfile.TemporaryDirectory() as temporary:
            work = Path(temporary)
            self.run_guest(work, script, 0.75)
            log = (work / "guest.log").read_text()
            self.assertEqual(log.count("Scale recovery progress:"), 6)
            self.assertEqual(log.count('"phase": "verified-wave"'), 6)
            self.assertIn("Independent OpenZFS scale readback passed", log)
            self.assertIn("Guest exit status: 0", log)

    def test_unrelated_console_messages_do_not_reset_deadline(self):
        script = """\
import time
print('Scale recovery progress: guest init started', flush=True)
while True:
    print('kernel diagnostics without verification progress', flush=True)
    time.sleep(0.05)
"""
        with tempfile.TemporaryDirectory() as temporary:
            work = Path(temporary)
            with self.assertRaises(TimeoutError):
                self.run_guest(work, script, 0.75)
            self.assertIn("kernel diagnostics without verification progress", (work / "guest.log").read_text())


if __name__ == "__main__":
    unittest.main()
