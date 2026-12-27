# FSKit verification on Apple Silicon

The development build ran on arm64 macOS 27.2.1 using the macOS 27.3 SDK.
The standard `check-fskit` suite uses disposable regular files on APFS and
runs without a system mount, raw device access, kext, root privileges or
signing identity.

Run `./scripts/fskit-build.sh` and `make check-fskit` at the repository root.
The second command creates fresh data under `.local-build/` on each run.
See [data integrity checks and limits](DATA_INTEGRITY.md) for what these
tests establish and what still requires verification on separate hardware.
The [independent recovery test](UPSTREAM_RECOVERY.md) checks an exported
file-vdev pool and its snapshot with released OpenZFS in a separate Linux guest.

## Full-volume saves on a mounted Lab pool

Run `python3 -B tests/fskit/test_signed_enospc.py "$LAB_APP"` with the signed Lab app. The test fills a separate four-member pool with incompressible data. On build 2452, `fsync` reported `ENOSPC`. A simultaneous rsync update and an application saving through a temporary file both reported the error. Both old files kept their original contents through export and read-only reimport. After freeing space, both retries completed and their SHA-256 digests matched after a second read-only reimport. The test also checks that the final read-only import leaves the four member images byte-identical.

## Build 2452 mount recovery and interrupted replacement

On the separate signed Lab extension, run `python3 -B tests/fskit/test_signed_menu_recovery.py "$LAB_APP" --stage all`. The three cases exercise interruption before the final mount receipt, after the receipt, and publication of a tagged mount after an earlier observation found the mount table empty. Each compares the synchronized payloads after reconnecting and after a read-only import. The menu unit tests exercise delayed publication across retries, conflicting identities and transient status errors.

For a signed build, run `python3 -B tests/fskit/test_rebuild_resume.py --signed-app "$SIGNED_APP"` to test an interrupted replacement with disposable HDI storage. The test records the replacement in a private registry, observes resilver progress, interrupts its own worker, and retries with the same partition identifiers. It checks the completed scrub and the original file hashes after a read-only import. See the [replacement guide](DISKS.md) for the operator workflow.

## Build 2451 menu recovery and copy tests

Use the separately signed and enabled Lab app with its dedicated App Group and
`zfslab` scheme. Run these tests sequentially. They create their own four regular
file vdevs and verify the lab mount identity before filesystem operations.

```sh
python3 -B tests/fskit/test_signed_menu_recovery.py "$LAB_APP"
python3 -B tests/fskit/test_signed_copy_workload.py "$LAB_APP" --large-mib 8192 --small-files 8192
```

The menu test terminates its own pool service after fsync. Recovery uses the
same coordination code as the Connect action. The script checks live service
and identity conflicts, writes after reconnecting, and validates both writes
after a read-only reimport. The copy test uses Finder and macOS rsync, including
an interrupted transfer and an equal-size, equal-timestamp update. The two
trees are verified after a fresh read-only import.
[Independent Linux import](UPSTREAM_RECOVERY.md)

## Build 2450 POSIX durability and mounted scrub tests

Run the test against an enabled, separately signed `zfslab` app and an
idle Lab App Group.

```sh
python3 -B tests/fskit/test_signed_posix_sync.py "$HOME/Applications/OpenZFS FSKit Labor.app"
python3 -B tests/fskit/test_signed_live_scrub.py "$HOME/Applications/OpenZFS FSKit Labor.app"
```

The scrub test checks live counters on all four members, rejects a different
pool GUID and a read-only scrub request, and verifies a concurrent write after
a read-only reimport.

The test uses fresh regular file vdevs for each case. It compares an
ordinary `cp`, then kills its own service immediately after POSIX
`fsync` returns on an open regular file. In a separate pool it
synchronizes a temporary file, renames it over the destination and kills
its service immediately after `fsync` on the parent directory. Read-only
reimport must return the exact bytes and mode and show the final name
without the temporary name. It also checks that the read-only import
leaves the vdev images unchanged. On failure it retains the fixture and
logs. Use `--case file` or `--case rename` to run a single case.

## Build 2443 permission and recovery tests

Use the lab binaries with private file VDEVs. The archive test takes the compiled wrapper executable named `zfs-fskit` and uses new native source and restore directories. These tests run without an installed extension.

```sh
python3 -B tests/fskit/test_mac_restore.py
python3 -B tests/fskit/test_mac_permissions.py
python3 -B tests/fskit/test_mac_archive.py /path/to/compiled/zfs-fskit
make -f Makefile -f tests/fskit/client_crash.mk client-crash-lab
python3 -B tests/fskit/test_client_crash.py
```

Pass `--volume-root` to `test_mac_archive.py` to also archive and restore a complete mounted filesystem. This optional case attaches a new read-only APFS image and detaches it after verification.

Archive creation synchronizes the staged archive before publication. Restore
synchronizes files, symlinks and directories with their restored metadata in
place. The process needs enough access to open those items for synchronization.
Both operations synchronize the staging and destination directories after
adding the final name. On an OpenZFS FSKit mount the command waits for the
live pool service to acknowledge a ZFS transaction sync before and after
publication. On native destinations it requests a full device flush and
reports when the filesystem only supports ordinary synchronization. If an
error follows publication, the destination may already exist. Inspect that
path and the retained stage before retrying.

The native archive test restores separate immutable and append-only hard-link
groups across nested directories with Unicode names. It checks the shared
inode, exact link count, BSD flags, ordered ACL, data, FinderInfo and resource
fork for each group. It also verifies protected parent directories and a
symbolic link with its own immutable flag and ACL. A separate case requires
an exact ordered ACL that denies attribute writes on an immutable hard link.
Restore reapplies protection flags after Apple Archive has created the links
and directories.

`tests/fskit/test_installer_cli.sh` injects synchronization failures in its
private archive fixtures. It checks refusal before publication, error reporting
after publication, retry after an interrupted synchronization call and rejection
of a reused pool synchronization receipt after publication.

The callback crash test stops its own client or service after two append chunks reach the engine, checks the entire recovered tree, then scrubs and repeats the read-only verification. The endurance client aligns three independent reader threads with each replacement write and verifies each reader's bytes, FinderInfo and resource fork. Previous protocol clients require a matching service.

## Build 2442 startup checks

Run `tests/fskit/test_menu.sh` to check the boot job definitions, startup
inventory, wait intervals, eligibility checks and per-boot marker handling
with synthetic inputs. Two worker processes contend for a private test lock.
The first reserves the import and is terminated. A new process must acquire
the released lock but reject a second reservation. The test never imports a
pool or starts a system service.

For a cold start test, keep the approved enclosure connected and use a
disposable pool. Record the boot time and the first console login time. When
there is a separate login window, test both delayed and immediate sign-in.
Check the [startup log](../../cmd/os/macos/ZFSFSKit/installer/README.md#startup-and-recovery)
for the worker that verified the mount, the number of writable service starts
and any failed identity or health checks. Verify that Finder shows the volume
once, the expected service is running, and an intentional eject persists.
Repeat with a late enclosure and check that no writable service starts until
all expected members are available.

## Build 2440 signature checks

Run `tests/fskit/test_menu.sh` as an ordinary user. It runs the login
worker with a private home and rejects its first signature request.
The test requires that request to occur off the main thread and checks
that startup stops before accessing a registry.

Run `sh tests/fskit/test_peer_task.sh` to check the Swift task validator
from C. Set `FSKIT_PEER_TASK_SIGN_IDENTITY` to a local Apple Development
signing identity to include the positive and negative signed cases.
The test uses temporary executables with timestamping disabled.

For a signed menu comparison, invoke each build's `OpenZFSMenu` with
`--list-registered-pools` in a fresh process in its expected home layout.
Require successful exit and valid JSON. Filter the unified log by that
process ID and count Security diagnostics under `com.apple.runtime-issues`
and path-specific `DetachedSignatures` messages separately. A failed
verification or an unsigned fixture cannot establish a clean startup.
Check the broker and pool service separately during a signed test mount.
The serve client and pool service can share a PID across exec.

## Build 2439 recovery checks

The [simulated member test](test_disk_pool.c) runs three times with
independent image sets. It covers a normal replacement, a process exit
during reconstructed payload I/O, and successive mixed generations of
attach and detach labels. The last case also withholds the transition
from one survivor and requires rejection without writes. Every successful
retry must survive a fresh read-only import and a payload comparison.
The [installer tests](test_installer_cli.sh) exercise the local replacement
journal, confirmation and finalization against a synthetic broker.

Run these additional experiments from an in-tree lab build, as the
ordinary owner of the checkout. They allocate new files in `.local-build`
and use private sockets. None of these commands takes a device, mount
point or an existing pool as input.

```sh
make -f Makefile -f tests/fskit/powercut.mk powercut-lab
python3 -B tests/fskit/test_powercut.py
python3 -B tests/fskit/soak_batch.py --seed 24384000
python3 -B tests/fskit/endurance.py --hours 0 --seed 24384000
python3 -B tests/fskit/endurance.py --hours 48 --seed 24384000
```

The [power cut lab](test_powercut.py) links a private libzpool I/O
adapter into a separate test binary. It discards volatile writes at
specified boundaries. Recovery uses the unmodified lab service. Each
case verifies previously synced files and checks whether the upload
must be complete or may have a shorter, byte-exact prefix.

The [endurance test](endurance.py) snapshots the two lab executables and
records their SHA-256 digests. Zero hours runs one full cycle. A longer
run uses four 96 MiB images, checks for 8 GiB of free space between
phases, and replaces one of 64 files roughly every five seconds. It
compares the complete directory, data, FinderInfo and resource forks
against generated expectations, then scrubs and repeats the checks on
read-only reimport. Each cycle also tests a newly seeded CLI transfer
in a separate pool. The log contains one `verified` and one `batch`
record per cycle. Compare matching cycles by manifest and seed, excluding
elapsed time. Only a final `passed` record confirms the entire run.
Keep the host and the build volume available for the requested duration.

## Earlier checks

Build 2438 checks whether a MACL query can return a confirmed miss.
The [storage probe tests](test_macl_probe.c) inject lookup, identity,
access and I/O results without reading real macOS access labels. Remote
tests create and remove empty AppleDouble companions on a disposable
pool. Frontend and protocol tests cover aliases, renamed items, missing
handles, stale hints and malformed replies. Compare the three macl_get
counters after clean unmount. An ambiguous name must still permit macOS
to try its own fallback.

Build 2437 moves code-signing checks off the initial thread of the pool
service and boot broker. The [worker test](test_security_worker.c) checks
thread identity, synchronous completion, concurrent checks, and thread
startup failure. The [RPC test](test_rpc_write_stream.c) verifies that an
unavailable worker rejects the open without changing metadata capabilities.
The [broker test](test_boot_broker.c) checks a retained XPC reply on the
worker after the receive callback finishes.

For a signed comparison, count Security main-thread diagnostics from
`com.apple.runtime-issues` per process on fresh service starts. Correlate
the observations with a successful connection and native xattr handling.
An unsigned test can return early during validation, so an empty log from
that test alone does not establish that the signed path is fixed.

Build 2436 adds capability and companion tests for macOS provenance.
The frontend uses in-memory fixtures, including an empty value and binary
bytes. The RPC test expects ordinary clients to be denied writes and
removals. The signed test combines FinderInfo and a resource fork on one
inode and verifies both names after a rename, independent attribute
removal and recreation, and read-only reimport. It records companion
counts without setting provenance explicitly.

Build 2435 exercises the standard FSKit xattr handler, hard links and a
1 MiB resource fork across recovery and reimport. The [macOS CLI test](test_mac_metadata.py)
runs against the isolated pool at the end of the suite. It compares native
ACL bytes including entry order, tests inherited access, verifies both
forks and FinderInfo, and rejects duplicate destinations and oversized
forks. The [signed test](test_signed_mount.py) additionally requires
matching FinderInfo and resource forks through both aliases before and
after a rename and a read-only remount. It reports whether macOS exposes
the optional named fork path. It must run separately on a signed app.

Build 2434 added a legacy attribute directory with a 257-byte key beside
`com.apple.FinderInfo` to the [storage tests](test_mutations.c). Both the
list size and the returned names must describe just the visible attribute.
The [frontend tests](test_frontend.m) check standard extended attribute
support on writable and read-only URL volumes. The macOS 27 [volume
test](test_volume.m) sets FinderInfo, renames a hard link, deletes the
attribute through the new name and checks both names and the file data.

Build 2433 exercises creation and subsequent changes of timestamps and
BSD flags on files, directories and symlinks. The [storage tests](test_mutations.c)
check persistence, ACL protection and rejection of invalid input before
publication. The [volume tests](test_volume.m) check macOS attribute
consumption, extended attribute discovery and rename over an existing file.
The transport tests reject malformed requests and inconsistent successful
replies. The [remote tests](test_remote.c) verify the stored metadata after
device replacement, recovery and read-only reimport.

Build 2432 adds link-specific metadata tests. The engine fixture checks
permission and timestamp changes on short and long links across export and
reimport. The macOS 27 callback test verifies which attributes the handler
consumes and compares the target's metadata and payload before and after
updates to an existing link and a dangling one.

For the handler tests, export `MACOSX_DEPLOYMENT_TARGET=27.0` before building.
The handler tests cover rename to a free name for regular files, symlinks
and directories, replacement, stale references and follow-up metadata
failures. `./tests/fskit/run.sh copy` also exercises 50 moves to unused names
on a disposable four-image pool, including a dangling symlink and a hard
link. The old and new names, item IDs, bytes and link targets are checked.
These callback tests do not exercise the kernel's FSKit connector. On a
mounted scratch volume compare direct creation, rename to a free name,
replacement and two rsync passes. Check the FSKit log for attribute errors
during each phase and compare the resulting data.

For the large-copy regression, run `./tests/fskit/run.sh handles` after building.
It creates a separate four-image RAIDZ1 pool and keeps 65,793 directory handles
live on a single connection. The old service returned `EMFILE` at 65,536 handles,
which caused Finder to wait for an operating-system file descriptor. The service
now tracks authorized IDs in a per-connection AVL tree. The test verifies lookup,
reclaim, replacement, cleanup of unlinked items and rejection of stale handles
after reconnecting. It runs without a Finder mount.

## Task queue wakeups

The regular suite runs `./fskit-taskq-test`. It checks idle wakeups,
concurrent producers, ordinary and preallocated jobs, and a shutdown with
queued work. Each job must run exactly once.

For a longer check, run `./fskit-taskq-test --stress`. It submits 16,778,240
jobs one at a time and waits for the workers to go idle between jobs. A
separate semaphore reports completion so that the test exercises the worker
wake path independently of the queue's completion condition. The last four
jobs must all start before any of them can finish. This test exercises the
user-space queue without a mounted volume. It cannot verify pool contents
or reproduce every scheduling decision made during a Finder copy.

## Copy performance

Run the following from the build directory after building the unprivileged
test executables. Each run creates fresh regular files and a private socket.
No change to the installed application or an attached pool is required.

    ./tests/fskit/run.sh copy
    ./tests/fskit/run.sh handles
    ./tests/fskit/test_copy_perf.sh

The copy suite exercises FSKit callbacks, metadata, sparse and growing
files, simulated disks, recovery and a read-only reimport. A socket-pair
test checks reply ordering, partial writes, broken connections and invalid
response lengths. The frontend mock blocks two independent writes to check
that a separate attribute read can proceed and sync cannot finish early.
The mock also checks single-use lookup attributes, confirmed negative
lookups, partial failures and metadata invalidation. An eight-entry packer
consumes 1,200 directory rows in 38 requests, plus a separate EOF probe.
Extended attribute reads cover both sides of the old 512-byte threshold.

The [frontend test](test_frontend.m) pauses two attribute requests before
the volume lock, completes a concurrent reclaim and reuses the object ID.
Each waiting request receives a separate copy of the old file's attributes.
Later metadata, read and write requests using the old item must fail locally.
The test forces the reclaim block because direct callbacks lack kernel
lookup receipts.
It also injects a failed release and a failed sync with a surviving hard
link. The [service test](test_rpc_write_stream.c) checks handle retention
after a preflight error and revocation once deletion starts. The
[protocol test](test_rpc_errors.c) rejects malformed replies, truncated
acknowledgments and mismatched object IDs. The [volume test](test_volume.m)
checks both payloads and metadata across a rename over an existing file.
These tests run without a Finder mount. To distinguish races from invalid
requests on a subsequent mount, build 2429 logs counts at powers of two
for queued attribute replies, local stale references and service rejections.
These counters contain no paths or object numbers.

Build 2427 tests Finder's composed/decomposed path sequence with `Geräte`
and `20mmbox-čřšřěá.stl`. The [volume test](test_volume.m) uses the real
callbacks, a private socket and a file-backed pool. It checks a negative
lookup followed by creation, reading back the payload via the other spelling,
then removing both entries. The [mutation test](test_mutations.c) also seeds
two byte-distinct entries as they may occur on an imported dataset. It
checks exact matches, rejects ambiguous aliases and exercises replacement.
The optional [signed mount test](test_signed_mount.py) exercises the same
name forms via POSIX directory descriptors after mount verification. It
also verifies mode, creation and modification times, BSD flags, FinderInfo,
hard-link identity and symlink metadata after reopening the files and
again after read-only remount. A second pair of names covers FinderInfo
set before linking, changed through the alias and read through both names
after a rename. Check the original file identity across the rename within
the writable mount. Across mounts, compare the two names within each mount.

The build 2426 [metadata fixture](test_parallel_metadata.inc) tests local
open/close during a blocked write, concurrent xattr reads, same-object
ordering, mutation barriers and cache lifetime after partial failures.
The remote suite compares creation snapshots against stored attributes,
reads four distinct xattr values concurrently and rejects stale removes.
[Compact directory tests](test_compact.inc) check payload lengths, exact
filename bytes, cursor validation and malformed replies. The service-side
[stream fixture](test_rpc_write_stream.c) uses a gated mock write backend
to verify reception during a blocked write, buffer reuse, truncation,
short writes, ordered replies and failures. The client fixture also crosses
the 64 MiB stream boundary with an injected partial ENOSPC.

The benchmark writes 1,200 small files (512 to 4,096 bytes), eight larger
files using eight threads on one connection and a 32 MiB sequential file
with a 17-byte tail. It verifies the contents and EOF after a read-only
reimport. A single client call supplies all 32 MiB plus 17 bytes. The
sequential timer covers just the write. A second interval includes
creation and the following sync. A separate 1,200-file loop measures
creation, initial attributes, removal and reclaim on new names. It models
the older frontend's explicit type check before removal and the new
frontend's use of the creation snapshot and authorized handle.
Small-file verification consumes the lookup snapshot when
built with the new client. Supply the path of a second, already built
source tree as the optional argument to benchmark its matching client and
service. Run each build several times in alternating order and compare
medians under similar system load.

Rates measure the local client and service on file-backed RAIDZ1. The
large mixed rate counts both reads and writes. Each worker checks the
current file size between transfers while the other workers are active.
Sync is timed separately.
Directory scans in the new build also check a batched listing after the
single-entry scan, which can benefit from warm caches. The batch test
needs 38 requests for 1,200 entries, down from 1,201 individual requests.
These timings do not predict Finder throughput, USB performance, or
durability after a power loss.

## Verification history

| Test | Result | What was verified |
| --- | --- | --- |
| [Pool](test_pool.c) | Passed | RAIDZ1 with four file leaves, snapshots, clean scrub, replacement and reimport in a new process |
| [Recovery](test_pool.c) | Passed | 512 KiB compared byte for byte after clearing the data region of one leaf and separately after losing one whole image |
| [Import restrictions](test_pool.c) | Passed | Duplicate and nonempty images rejected on creation. A pool with the same name and geometry but the wrong marker was rejected on import and recovery |
| [Filesystem](test_mutations.c) | Passed | Sparse writes, shrink and re-extension, cross-directory rename, hard links, a 1023-byte symbolic link, deferred deletion and reimport |
| [Callback unit tests](test_frontend.m) | Passed | Read-only enforcement, invalid URLs, partial I/O, handle lifetime, injected sync failures, forced deactivation |
| [Transport](test_remote.c) | Passed | Peer session, protocol compatibility, stale handles, executable bits, mtime and 2,097,171 bytes verified across replacement and subsequent recovery |
| [Volume integration](test_volume.m) | Passed | Objective-C probe, load, activate, create, write, read, remove and unload against the running pool service |
| [Fixed-size images](test_sized.py) | Passed | Allocation and rollback, unchanged digests across read-only import, service drain, replacement and recovery |
| [File CLI](test_sized.py) | Passed | Multi-chunk transfer across restart, digest check, collision and invalid-path handling, read-only download |
| [Activator](test_activator.m) | Passed | Image selection, external service access, read-only negotiation and simulated mount lifecycle including busy unmount |
| [SSD selection](test_ssds.py) | Passed | Synthetic APFS inventory, volume identity, physical separation, file permissions and explicit private socket |
| [Local wrapper](test_local.py) | Passed | Private configuration, client and service arguments, directory permissions and simulated socket handling |
| [Packaging](test_package.sh) | Passed | Simulated profiles, ad-hoc code signatures, detection of a changed device opener, relocated application and helper I/O |
| [Native disk broker and service](test_virtual_disks.py) | Passed on HDI | Read-only degraded import, replacement resilver, verification scrub, four-member reimport and explicit pool destruction |
| [Menu units](test_menu.sh) | Passed | Synthetic inventory and health attribution, pool status, command arguments, confirmation flags and shell quoting |

The [fixed-size image tests](test_sized.py) disconnect a private test service
abruptly after a successful synchronization. A relay keeps the upstream
socket open until termination so a second sync on disconnect cannot mask a
failure. Another test fills a small pool and requires an explicit `ENOSPC`.
Both compare the original file's digest after a read-only reimport.

An isolated upgrade check created a four-file pool with build 2427 and
exported it. The 2428 service rejected a 2427 client during the handshake.
With a matching client, the test changed the existing file from mode
`0600` to `0755` and set a nanosecond mtime. A scrub and read-only reimport
preserved the payload, FinderInfo, mode and requested timestamp. This check
used a private service socket and did not mount a volume in Finder.

## Direct device tests

The [disk selector](test_disks.py) uses simulated inventories in the
standard suite. The [disk pool test](test_disk_pool.c) links a test-only
macOS library to simulate four 4 KiB members and a replacement backed by new
private files.
It checks descriptor identity, alignment, refusal to overwrite existing
data, and reimport after the simulated devices are reordered and renumbered.
It omits each of the four members in turn, reads back 131,083 bytes,
and counts writes and requests to the missing device during each
read-only session. It also checks the read-only rebuild plan, refusal of
invalid GUIDs and devices, and export when a candidate becomes nonempty
before attach. It then resilvers a larger replacement, verifies the saved
payload on a healthy four-member pool, destroys that pool and checks that
normal import refuses it. The app, service and device opener have no
dependency on that test library.

The optional target below attaches four temporary GPT disk images and a
fifth image for the replacement. It uses macOS raw character devices
under an ordinary user account. Run it from an in-tree build.

```sh
make check-fskit-disks
```

A separate integration run on four raw HDI partitions created a RAIDZ1 pool
with disk vdevs and 4 KiB alignment. It wrote 8,388,670 bytes, exported,
scrubbed, imported read-only, verified all bytes, and then removed the test
file on a writable import. The broker refused duplicate UUIDs, a second
active session, and an attempt to overwrite the pool. Reversing UUID order
preserved the correct topology. SHA-256 digests of all four images were
unchanged across read-only operations and rejected writes.

The latest [automated HDI lifecycle test](test_virtual_disks.py) passed.
The test reattached the images in reverse order, detached one member and
verified the original payload through the three survivors. It verified
read-only enforcement and compared image digests before and after the
rebuild plan and rejected requests. The broker refused a still-present old
GPT UUID, a nonempty target, a target below the recorded minimum size,
an incorrect pool GUID and missing or incorrect confirmation flags.

The test then rebuilt onto the separate blank image. It verified the
same pool GUID, an error-free scrub, four online members and the original
payload after export and reattach. It confirmed that the detached old
image's digest stayed unchanged. Finally, it checked that refused destroy
requests left all image digests intact, then destroyed the test pool with
the correct GUID and confirmation. After another detach and reattach,
`status` and `serve-ro` refused the destroyed pool.

The [direct-device guide](DISKS.md) describes the rebuild and destroy
requirements and the interruption limits.

## Signed development build

In a separate local check, Apple Development profiles for the host, module
and pool service authorized this Mac and the same signing certificate.
The three binaries used a concrete team-prefixed macOS App Group.
Code signature and embedded profile checks passed. After the signed
host launched, FSClient listed the extension. The signed pool service
used its default App Group socket to accept a 524,307-byte test write.
A second read-only session verified the payload and refused mutations.
After a restart, a new signed service test wrote 8,388,665 bytes and a
text file, scrubbed the pool and verified both files after a read-only
reimport. All four image digests stayed unchanged during this read-only
session.

A separate manual test mounted a pool backed by four temporary regular
files through FSKit using the installed Apple Development-signed build.
`FileManager` with `.skipHiddenVolumes` listed one visible test volume.
`open -R` succeeded. The Finder check was limited to the command result.
After export and read-only reimport, all 1,048,591 bytes matched. File
creation returned `EROFS`, and the SHA-256 digests of all four files
were unchanged.
The read-only mount also rejected writes with a writable pool service.

## Physical RAIDZ1 and Finder

A separate signed development run used four physical 2 TB USB SSDs with
one ZFS partition per drive, 4 KiB alignment and a single RAIDZ1 vdev.
It wrote and read 33,554,449 bytes through FSKit. After export and a
read-only reimport the payload matched and a write returned `EROFS`.
A subsequent writable import removed the test file. The scrub completed
without repairs, with all four devices online and zero read, write or
checksum errors. Finder reported one mounted pool with about 5.67 TB
available. Its Locations entry and eject control were verified separately
in the Finder sidebar. This test did not interrupt power, replace a
physical member or exercise reconnection after a reboot.

A subsequent run used the installed build 2451 and four physical USB SSDs.
After a clean export, a read-only import using three members reproduced
the SHA-256 digests of 24 existing files and three test files. The fourth
SSD was repartitioned and prepared as the blank replacement. The rebuild
service was terminated after it reported 12,828,426,240 bytes resilvered.
Retrying the same journaled replacement resumed the resilver. On that
resume the existing incomplete replacement group reported five checksum
mismatches. The required full scrub finished with zero errors and zero
bytes repaired. A fresh read-only import showed all four members online
with zero read, write and checksum errors, and all 27 file digests matched.
They also matched after writable reconnection. The startup selection
contained the replacement UUID, and Finder displayed one pool under
Locations. The test reused the same fourth SSD with a new partition UUID.

The build 2452 regression also exercised interruption and retry on separate
HDI disks using its signed broker and pool service, a private CLI registry,
and a separate replacement image. Three 96 MiB files matched their
original SHA-256 digests after the verification scrub and read-only reimport.

Run `make check-fskit-installer` for the separate Swift and packaging
checks. They use mock inventories and a disposable home directory.
The activator tests mock Finder's volume list, including repeated updates,
hidden and conflicting entries, failed lookups, and a mount change during
registration. They also check the source, path and mount type used by
`refresh-finder`. A successful list update alone does not establish that
Finder rendered a visible row.

On macOS 27 the list API sometimes returned a second item ID for the same
FSKit volume. The regression tests simulate this outcome and changes to
the list or mount while refreshing. On a disposable signed FSKit mount,
the updated host's refresh command was also exercised twice per session.
The Finder sidebar showed a single entry after refresh on both writable
and read-only imports. The mount identity stayed stable across host
activation, and the original payload matched after reimport.
Run `tests/fskit/test_menu.sh` for the menu's inventory, status and request
logic using synthetic inputs. These tests run without launching the menu,
executing its pool commands or accessing real devices or status files.

The menu and installer tests exercise actions with redirected input and
check the compiled apps for a Terminal launcher. GUI command tests cover
canceled device authorization, selection changes, and a background session
that holds its pool lock until its helper finishes exporting. The optional
interactive CLI has its own foreground-terminal tests.

The host action tests cover a running or stopped host with a mounted,
unmounted or unknown volume state and an idle or busy session. Opening a
running host by URL through Launch Services previously caused PlugInKit
to terminate the filesystem extension. The menu now activates that
process directly. It can launch the host by URL only when the host is
absent, the session is idle and the mount table is clear.

Build 2416 runs interactive commands in the invoking terminal's foreground
process group. The menu and CLI tests open private pseudo-terminals and
exercise synthetic prompts, input, inherited and captured output, large
writes and child exit status. These checks do not request administrator
access. The regression covers a stalled password prompt observed when
Foundation started the child in a background process group.

The arm64 installer was also signed with Developer ID through Xcode.
The host, extension and service profiles authorized all devices. The
installer and nested host both passed ticket validation and Gatekeeper
after a ZIP round trip. A separate local harness ran the installation
transaction twice with the signed payload in a temporary home. It verified
all seven command links, a single PATH entry and the installed signatures.
It also upgraded a copy of the build 2412 Development app to the build 2415
Developer ID app in an isolated home and verified all seven command links
after the upgrade.
The harness simulated an idle system. The actual installer preflight on
the active system correctly blocked replacement in all four languages.
These checks do not cover installation and activation on a second Mac.

## Optional signed mount test

Launch only the installed signed app and enable its extension using the
[packaging guide](../../cmd/os/macos/ZFSFSKit/packaging/README.md#signing-and-verification).
Stop any existing service using the same App Group. Run the test as your
normal user and pass the installed app path. The test verifies the Apple
signature and the exact enabled extension path reported by FSClient.

```sh
make fskit-remote-test
python3 -B tests/fskit/test_signed_mount.py "$HOME/Applications/ZFSFSKit.app"
```

This opt-in test creates four temporary 128 MiB regular files beneath
`.local-build`. It mounts the pool through FSKit, writes and syncs a
payload, changes permissions and timestamps on symbolic links without
following them, then unmounts and exports the pool. It reimports the
pool read-only, checks the bytes and link metadata and requires creation to fail
with `EROFS`.

To check a Finder display name across a regular unmount and read-only reimport,
run the following with the same extension idle. The test renames a fresh
file-backed volume, verifies the mount path and filesystem ID, then checks the
persisted display name and the original on-disk pool name and GUID.

```sh
python3 -B tests/fskit/test_signed_volume_label.py "$HOME/Applications/ZFSFSKit.app"
```

The lab remote test seeds immutable and append-only flags through a private
socket before mounting the disposable pool. Pass `--protection-seeder PATH`
when the matching `fskit-remote-test` executable is in a separate build
directory. The signed checks exercise existing flags, directory protection,
ordinary appends and rejected overwrites on regular files, and the lifetime
of writable access before a protection flag can be set.

The test checks the mount identity before a direct unmount. It uses
`diskutil unmount` without `force` only after `EPERM` or `EACCES` and a
second identity check. It confirms that the mount is gone
before exporting. If cleanup is blocked, the test reports the retained
directory and any running helper PID. Close open files and unmount the
test volume normally before stopping the helper. Wait for export before
deleting the test directory.

## Optional signed archive and metadata comparison test

Enable the exact signed host as described above. Use an idle App Group and
supply the signed CLI and standalone files helper from the same build. The
test accepts the canonical `zfs` app or an independently signed `zfslab` app.
It reads the enabled app's scheme and reuses its local pool helper.

```sh
app="$HOME/Applications/ZFSFSKit.app"
cli="$app/Contents/Helpers/FSKitCLI"
python3 -B tests/fskit/test_signed_archive.py "$app" "$cli/zfs-fskit" "$cli/zfs-fskit-files"
```

The test creates four new file vdevs under `.local-build` and verifies the
identity of their writable mount. It stores the source and restore fixtures in
the user's private APFS temporary directory with ownership enabled. It checks that a direct copy reports
missing links, FinderInfo, the resource fork and an ACL on the affected
paths. Immediately after archive creation reports success, the test
suspends its own helper and makes copy-on-write checkpoints of the four
vdevs. It resumes the helper and cleanly exports the original images.

A separate read-only service then opens the saved checkpoints on a
private socket. The test verifies that recovery leaves those images
byte-identical and returns the published archive. After restoring to a
native directory, it checks the data fork, two names for the immutable
inode, the symlink, the ordered ACL denying attribute writes, FinderInfo
and a resource fork larger than 1 MiB. The CLI comparison
must also succeed. The archive commands use the graphical entry point and
check its publication receipts. On success the test removes its fixtures. On
failure it reports the retained fixtures and any helper still running. Use
`--work-dir` to select another private APFS workspace.

## Optional signed Lab copy qualification

Use the enabled `zfslab` app and an existing test directory on a writable
external APFS data volume. Set `app` and `work` to those paths. The test owns
four newly created, reserved image files and uses the private Lab App Group.
It requires 120 GiB of free space beyond the image reservation and staging
budget. Start with the small pilot and check its measured ZFS space use
before choosing the image size for a larger run.

```sh
python3 -B tests/fskit/test_signed_scale_workload.py "$app" --work-dir "$work" \
  --logical-bytes 1233333333 --objects 2000 --waves 1 --member-mib 768 --keep-pool

python3 -B tests/fskit/test_signed_scale_workload.py "$app" --work-dir "$work" \
  --logical-bytes 1480000000000 --objects 2400000 --waves 300 --member-mib 108544 \
  --finder-percent 5 --rsync-jobs 3 --keep-pool
```

The configured object count includes the copied regular files and directories.
Finder and rsync copy ordinary, fully materialized files while a separate
writer saves through `fsync` and atomic rename. Unique deterministic data tiles
and high-entropy blocks keep data reproducible and allow ZFS to compress the
fixture. The report includes logical file bytes, ZFS block accounting and APFS
reservation separately. Sources are staged in waves below 8 GiB. One read-only
reimport reads the entire retained inventory and checks SHA-256, POSIX file mode
and modification time. A file in every branch also has byte-for-byte checks
for FinderInfo and a nonempty resource fork. Metadata mismatches are counted
by copy method and the test returns a failure after reading every data file.

Send the controller `SIGINT` or `SIGTERM` for a controlled pause at a wave
boundary. Its output gives the fixture path for `--resume "$fixture"`. Use the
same app and work directory. `--verify-only --resume "$fixture"` verifies the
committed inventory of an exported fixture. Writable resume requires a completed
checkpoint or a wave interrupted during source preparation. If the checkpoint
shows a pending copy, cancel or wait for Finder, use a normal unmount and
test-service export, then check the committed prefix with `--verify-only`.
`--remove-images --resume "$fixture"` releases the four reserved images after
the retained test pool has been verified and exported. Logs and manifests remain
available for review.

The two-file mode check reproduces Finder's default and exact-copy behavior
and rsync's metadata preservation on APFS and the signed Lab app.

```sh
python3 -B tests/fskit/test_signed_finder_modes.py "$app" --work-dir "$work"
```

## Coverage limits

The callback tests invoke FSKit directly. The in-process volume test
supplies the task options and mutable buffer. The signed mount checks
cover macOS mount and file APIs with disposable files. Released Linux
OpenZFS has also recovered data and a snapshot directly from build 2452 GPT
partitions. The [recovery matrix](UPSTREAM_RECOVERY.md) lists the exact
pool states, metadata and OpenZFS version tested.
Ordinary three-member imports provide read-only access. The explicitly
confirmed rebuild is the dedicated write path for three healthy members
and a blank replacement. Disk replacement and destruction have been
verified on simulated devices and HDI partitions. A service interruption
during a physical resilver and its journaled recovery are covered above.
A swap to a different physical SSD, physical pool destruction, and a
power loss during a physical resilver remain untested.
The SDK reports deprecated FSKit Operations protocols. The build retains
them for the existing block-resource client. This is a development result.
