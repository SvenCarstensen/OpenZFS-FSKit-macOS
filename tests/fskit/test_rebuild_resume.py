#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Exercise the CLI replacement journal against real, disposable disk vdevs."""

from __future__ import annotations

import argparse
import ctypes
from contextlib import suppress
import errno
import json
import os
from pathlib import Path
import plistlib
import re
import shlex
import shutil
import signal
import subprocess as sp
import sys
import tempfile
import time
from uuid import uuid4

from block_fixture import fixture
from test_virtual_disks import DISKUTIL, ROOT, REBUILD_TIMEOUT, Image, VirtualDiskTests, digest


SLOT = 1  # Zero-based; exercise replacement of a member away from either end.
LAYOUT = 'RAIDZ1'
IMAGE_MIB = 512
PAYLOAD_MIB = 96
PAYLOAD_FILES = 3
HELPERS = Path('Contents/Helpers')
POOL_APP = HELPERS / 'zfs-fskit-pool.app/Contents'
CLI_PATH = HELPERS / 'FSKitCLI/zfs-fskit'
SCRIPT = Path(__file__).resolve()


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def write_launcher(path, *args):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text('#!/bin/sh\nexec ' + shlex.join(map(str, args)) + ' "$@"\n')
    path.chmod(0o700)


def resolve_tools(args):
    if not args.signed_app:
        return (ROOT / 'zfs-fskit-disks', ROOT / 'zfs-fskit-pool', ROOT / 'zfs-fskit-files')
    app = args.signed_app.resolve(strict=True)
    sp.run(['/usr/bin/codesign', '--verify', '--strict', '--deep', app], check=True)
    return (app / POOL_APP / 'MacOS/zfs-fskit-disks', app / POOL_APP / 'MacOS/zfs-fskit-pool',
            app / CLI_PATH.with_name('zfs-fskit-files'))


def broker_adapter(config_path, argv):
    """Route TESTING CLI calls without using the installed protected helper."""
    config = json.loads(config_path.read_text())
    require(argv and argv.pop(0) == '--access', 'Expected the test access invocation')
    flag = argv.pop(0) if argv[0].startswith('--confirm-') else None
    op, pool, *fields = argv
    members, extra = fields[:4], fields[4:]
    require(pool == config['pool'] and len(members) == 4, 'Unexpected fixture pool or member count')
    original, target = config['original'], config['target']
    degraded = list(original)
    degraded[SLOT] = '-'
    expected = {
        'status': (None, (original, degraded, target), None),
        'plan-rebuild': (None, (target,), 4),
        'rebuild': ('--confirm-replace', (target,), 4),
        'scrub-checked': (None, (target,), 1),
    }
    require(op in expected, 'Unexpected fixture broker operation')
    confirmation, selections, count = expected[op]
    require(flag == confirmation and members in selections and
            (len(extra) == count if count is not None else len(extra) <= 1),
            'Unexpected fixture confirmation, member selection, or arguments')
    if op in ('rebuild', 'plan-rebuild'):
        require(extra[0] == str(SLOT + 1) and extra[1] == original[SLOT],
                'Unexpected fixture replacement slot or old UUID')
    # The standalone broker has an unqualified status operation. The CLI still
    # compares its returned GUID with the registration before using the status.
    if op == 'status':
        extra = []
    if op == 'rebuild':
        config_path.with_name('rebuild.pid').write_text(str(os.getpid()))
    args = [config['broker'], '--virtual',
            *([flag] if flag else []), op, pool, *members, *extra]
    os.execv(args[0], args)


def process_executable(pid):
    proc_pidpath = ctypes.CDLL('/usr/lib/libproc.dylib', use_errno=True).proc_pidpath
    proc_pidpath.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
    name = ctypes.create_string_buffer(4096)
    if proc_pidpath(pid, name, len(name)) <= 0:
        raise ProcessLookupError(pid)
    return Path(os.fsdecode(name.value)).resolve(strict=True)


def wait_stopped(pid):
    deadline = time.monotonic() + 2
    while time.monotonic() < deadline:
        state = sp.check_output(['/bin/ps', '-p', str(pid), '-o', 'state='], text=True, timeout=2).strip()
        if state.startswith('T'):
            return
        time.sleep(0.01)
    raise RuntimeError('The test rebuild service did not stop')


class RebuildTest(VirtualDiskTests):
    def __init__(self, args):
        super().__init__('runTest')
        self.args = args
        self.broker_tool, self.service_tool, self.files_tool = resolve_tools(args)
        for path in (self.broker_tool, self.service_tool, self.files_tool):
            require(path.is_file() and os.access(path, os.X_OK), f'Build or supply {path.name} first')

    def prepare(self):
        require(sys.platform == 'darwin' and os.getuid() and os.getuid() == os.geteuid(),
                'Run as an ordinary macOS user')
        work_root = ROOT / '.local-build'
        require(not work_root.is_symlink(), 'The fixture directory must not be a symlink')
        work_root.mkdir(mode=0o700, exist_ok=True)
        self.work = Path(tempfile.mkdtemp(prefix='rebuild-resume-', dir=work_root))
        self.fixtures = []
        self.pool = 'fskit_rebuild_' + uuid4().hex
        self.env = {'PATH': '/usr/bin:/bin:/usr/sbin:/sbin'}

    def prepare_virtual(self):
        for i in range(5):
            path = self.work / f'{i + 1}.img'
            uuid = fixture(path, size_mib=IMAGE_MIB)
            info = path.lstat()
            self.fixtures.append(Image(path, uuid, (info.st_dev, info.st_ino)))
        for image in self.fixtures:
            self.attach(image)
        return [image.partition_uuid for image in self.fixtures]

    def prepare_cli(self, uuids):
        source = self.args.source_dir.resolve(strict=True) / 'cmd/os/macos/ZFSFSKit/installer'
        home = self.work / 'home'
        home.mkdir(mode=0o700)
        app = self.work / 'Fixture.app'
        contents = app / POOL_APP
        contents.mkdir(parents=True)
        protected = home / 'broker/Contents/MacOS/zfs-fskit-disks'
        protected.parent.mkdir(parents=True)
        if self.args.signed_app:
            info = (self.args.signed_app / POOL_APP / 'Info.plist').read_bytes()
        else:
            info = plistlib.dumps(dict(CFBundleIdentifier='org.openzfsonosx.fskit.pool',
                                        CFBundleVersion='fixture'))
        (contents / 'Info.plist').write_bytes(info)
        (protected.parent.parent / 'Info.plist').write_bytes(info)
        self.cli = app / CLI_PATH
        self.cli.parent.mkdir(parents=True)
        sp.run(['/usr/bin/xcrun', 'swiftc', '-swift-version', '6', '-target', 'arm64-apple-macos27.0',
                '-warnings-as-errors', '-DTESTING', '-I', source / 'cli/MacArchiveACL',
                source / 'cli/TerraCLI.swift', source / 'cli/MacArchive.swift',
                source / 'cli/MacLinkPermissions.swift', source / 'cli/MacMetadataCompare.swift',
                source / 'Foreground.swift', source / 'Compression.swift',
                source / 'PoolServiceBuild.swift', source / 'ExtensionRuntime.swift', source / 'EngineStrings.swift', '-o', self.cli], check=True, timeout=180)
        diskutil = self.work / 'diskutil'
        write_launcher(diskutil, DISKUTIL)
        self.env.update(TERRACLI_TEST_HOME=str(home), TERRACLI_TEST_ACCESS_BROKER=str(protected),
                        TERRACLI_TEST_DISKUTIL=str(diskutil), TERRACLI_TEST_MOUNTS='[]')
        self.original = uuids[:4]
        self.target = list(self.original)
        self.target[SLOT] = uuids[-1]
        self.config = dict(pool=self.pool, original=self.original, target=self.target,
                           broker=str(self.broker_tool))
        self.config_path = self.work / 'broker.json'
        self.config_path.write_text(json.dumps(self.config))
        write_launcher(protected, sys.executable, '-B', SCRIPT, '--broker', self.config_path)
        registration = home / 'Library/Application Support/OpenZFS-FSKit' / self.pool
        self.record = registration / 'pool.json'
        self.journal = registration / 'replace-pending.json'

    def cli_args(self, command, *args):
        return [self.cli, command, *args]

    def zpool(self, operation, *args, expected=0, timeout=REBUILD_TIMEOUT):
        return self.run_tool(self.cli_args('zpool', operation, self.pool, *args), expected,
                             timeout=timeout)

    def serve_args(self, members, *, read_only=False):
        return [self.broker_tool, '--virtual',
                '--socket', self.endpoint, 'serve-ro' if read_only else 'serve-checked',
                self.pool, *members, *([] if read_only else [self.guid])]

    def file_tool(self, op, *args, expected=0):
        return self.run_tool([self.files_tool, op, self.pool, *args], expected, timeout=REBUILD_TIMEOUT)

    def seed(self):
        manifest = {}
        with self.serving(self.serve_args(self.original)):
            for i in range(PAYLOAD_FILES):
                name = f'payload-{i + 1}.bin'
                source = self.work / name
                with source.open('xb') as output:
                    for _ in range(PAYLOAD_MIB):
                        output.write(os.urandom(1024 * 1024))
                manifest[name] = digest(source).hex()
                self.file_tool('put', source, name)
                source.unlink()
        (self.work / 'manifest.json').write_text(json.dumps(manifest))
        return manifest

    def check_recovered(self, manifest):
        with self.serving(self.serve_args(self.target, read_only=True)):
            names = set(self.file_tool('ls').splitlines())
            require(names == set(manifest), 'The recovered file list differs from the manifest')
            for name, checksum in manifest.items():
                output = self.work / 'recovered.bin'
                self.file_tool('get', name, output)
                require(digest(output).hex() == checksum, 'A recovered payload differed from the manifest')
                output.unlink()
            denial = self.file_tool('put', self.work / 'manifest.json', 'unexpected.bin', expected=1)
            require(os.strerror(errno.EROFS) in denial, 'Read-only recovery did not reject a write with EROFS')

    def rebuild_child(self, cli, pid_file):
        if cli.poll() is not None or not pid_file.exists():
            return None
        pid = int(pid_file.read_text())
        try:
            attributes = sp.check_output(['/bin/ps', '-p', str(pid), '-o', 'uid=', '-o', 'ppid='],
                                         stderr=sp.DEVNULL, text=True, timeout=2).split()
            if attributes == [str(os.getuid()), str(cli.pid)] and process_executable(pid) == self.service_tool:
                return pid
        except (ProcessLookupError, sp.CalledProcessError):
            pass
        return None

    def interrupt(self, replace, saved_record):
        log = self.work / 'interrupted.log'
        pid_file = self.work / 'rebuild.pid'
        with log.open('wb') as output:
            cli = sp.Popen(self.cli_args('zpool', 'replace', self.pool, *replace, '--confirm-replace'),
                           env=self.env, stdout=output, stderr=output, stdin=sp.DEVNULL,
                           start_new_session=True)
            try:
                pattern = re.compile(r'^' + re.escape(self.pool) +
                                     r': resilver: ([0-9]+) of ([0-9]+) bytes examined,', re.M)
                deadline = time.monotonic() + REBUILD_TIMEOUT
                while True:
                    trace = log.read_text()
                    samples = pattern.findall(trace)
                    pid = self.rebuild_child(cli, pid_file) if samples else None
                    # The expected scan size is an estimate. A running scan may
                    # exceed it while the replacement is still receiving writes.
                    if pid is not None and int(samples[-1][0]) > 0:
                        os.kill(pid, signal.SIGSTOP)
                        killed = False
                        try:
                            wait_stopped(pid)
                            trace = log.read_text()
                            examined, total = map(int, pattern.findall(trace)[-1])
                            require('starting verification scrub' not in trace and
                                    'exporting' not in trace,
                                    'Rebuild passed the interruption point before the worker stopped')
                            journal = self.journal.read_bytes()
                            require(self.record.read_bytes() == saved_record,
                                    'Registration changed before the replacement was verified')
                            os.kill(pid, signal.SIGKILL)
                            killed = True
                        finally:
                            if not killed:
                                with suppress(ProcessLookupError):
                                    os.kill(pid, signal.SIGCONT)
                        break
                    require(cli.poll() is None and time.monotonic() < deadline,
                            f'Did not observe a running resilver before completion. See {log.name}.')
                    time.sleep(0.01)
                require(cli.wait(timeout=30) == 128 + signal.SIGKILL,
                        'The CLI did not report termination of its rebuild service')
            finally:
                pid = self.rebuild_child(cli, pid_file)
                if pid is not None:
                    with suppress(ProcessLookupError):
                        os.kill(pid, signal.SIGKILL)
                    with suppress(sp.TimeoutExpired):
                        cli.wait(timeout=10)
                self.stop(cli)
        return journal, examined, total

    def runTest(self):
        self.prepare()
        finished = False
        try:
            uuids = self.prepare_virtual()
            self.prepare_cli(uuids)
            with tempfile.TemporaryDirectory(prefix='fskit-rr-', dir='/private/tmp') as directory:
                self.endpoint = Path(directory) / 's'
                self.env['ZFS_FSKIT_SOCKET'] = str(self.endpoint)
                self.exercise()
            finished = True
        finally:
            errors = []
            for image in reversed(self.fixtures):
                try:
                    self.detach(image, optional=True)
                except Exception as error:
                    errors.append(str(error))
            if errors:
                raise RuntimeError(f'Could not detach every test fixture in {self.work}\n' + '\n'.join(errors))
            if finished:
                shutil.rmtree(self.work)
            else:
                print(f'Fixture retained at {self.work}', file=sys.stderr)

    def exercise(self):
        self.run_tool([self.broker_tool, '--virtual', '--confirm-destroy', 'create-raidz1',
                       self.pool, *self.original], 0)
        self.run_tool(self.cli_args('register', self.pool, 'raidz1', *self.original), 0)
        saved_record = self.record.read_bytes()
        self.guid = json.loads(saved_record)['guid']
        manifest = self.seed()
        self.detach(self.fixtures[SLOT])
        replace = [self.original[SLOT], self.target[SLOT]]
        self.zpool('replace', *replace)
        require(not self.journal.exists() and self.record.read_bytes() == saved_record,
                'Preview changed the original registration')
        journal, examined, total = self.interrupt(replace, saved_record)
        saved = json.loads(journal)
        require(saved['original'] == json.loads(saved_record) and saved['target']['members'] == self.target and
                saved['target']['guid'] == self.guid and saved['slot'] == SLOT,
                'The journal does not bind the exact source registration and replacement')
        require(self.journal.read_bytes() == journal and self.record.read_bytes() == saved_record,
                'The interrupted CLI changed its journal or the registration')
        self.zpool('replace', replace[0], str(uuid4()).upper(), expected=1)
        self.zpool('replace', *replace, '--finalize', expected=1)
        self.zpool('replace', *replace)
        require(self.journal.read_bytes() == journal and self.record.read_bytes() == saved_record,
                'Read-only retry or refused finalization changed the registration or journal')
        started = time.monotonic()
        recovery = self.zpool('replace', *replace, '--confirm-replace')
        retry_seconds = time.monotonic() - started
        require('resuming interrupted resilver' in recovery and 'starting verification scrub' in recovery and
                'by read-only reimport' in recovery and 'attaching the replacement' not in recovery,
                'Retry did not resume the existing resilver and verify it after scrub')
        require(json.loads(self.record.read_bytes()) == saved['target'] and not self.journal.exists(),
                'Successful verification did not publish exactly the journaled registration')
        status = self.zpool('status')
        require(f'{self.pool} guid={self.guid} {LAYOUT}' in status and
                'root  ONLINE read=0 write=0 checksum=0' in status and
                len(re.findall(r'^\s*disk /dev/rdisk[0-9]+s[0-9]+ ONLINE read=0 write=0 checksum=0$',
                               status, re.M)) == 4 and 'scan scrub finished errors=0' in status,
                'The verified pool is not healthy with a completed scrub')
        self.check_recovered(manifest)
        print(f'Stopped the native resilver after it reported {examined} of {total} bytes examined.')
        print(f'Retried the same replacement and completed the verification scrub in {retry_seconds:.1f} s.')
        print(f'Verified the registration, pool GUID and SHA-256 manifest for {PAYLOAD_FILES} '
              f'files of {PAYLOAD_MIB} MiB in a separate read-only import.')


def main():
    if sys.argv[1:2] == ['--broker']:
        broker_adapter(Path(sys.argv[2]), sys.argv[3:])
        return
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--signed-app', type=Path, help='Use the verified packaged broker, service and file CLI')
    parser.add_argument('--source-dir', type=Path, default=ROOT,
                        help='Source tree matching the tools under test (default is this checkout)')
    args = parser.parse_args()
    RebuildTest(args).runTest()


if __name__ == '__main__':
    main()
