# Data integrity in the FSKit development build

## Before relying on a copy

Keep the originals and an independent backup on separate storage. A healthy
pool can contain an incomplete copy, and a snapshot on the same pool can
be lost with the enclosure.

1. Wait for writers to finish. Check the copy program's exit status and
   errors. A failed transfer can leave a partial file.
2. Compare a stable source tree with the destination. Check missing and
   extra paths, file types, file contents by checksum, link targets, hard
   links, permissions and timestamps. Include the ACLs, extended attributes
   and resource forks your applications need. Verify the copy tool actually
   transferred them. A size or timestamp comparison alone can miss changes.
3. Eject normally, wait for a successful export and reconnect. Restore a
   representative set to separate storage and open it with the original
   applications. Investigate every discrepancy before deleting originals.
4. If the pool reports errors, becomes unavailable or fails to export, stop
   new writes and preserve the original media. Keep the member UUIDs, order,
   pool GUID and logs. Avoid forced ejection, reinitialization and repeated
   replacement attempts. Use read-only recovery where available.

## Development build 2453

On build 2452 Finder created destination files with mode 0644. The FSKit
handler rejected its subsequent permission update because the macOS copy
service ran as root on behalf of the mounting user. Copying APFS files
with modes 0600 and 0640 reproduced the problem both in normal Finder
copies and with Finder's exact-copy option. On APFS and with rsync's
permission-preservation option, the same files retained their modes.

The handler now accepts the copy service's ordinary POSIX mode request.
The pool worker checks the inode owner and existing protection flags in
the same mutation that sets the mode. The test compares normal Finder
copies, exact Finder copies and rsync on APFS and the mounted Lab volume,
then repeats the Lab comparisons after read-only reimport. It checks both
modes, timestamps, data, FinderInfo and resource forks.
[Finder mode regression](test_signed_finder_modes.py)

## Development build 2452

On a signed, separately mounted four-member RAIDZ1 laboratory pool, the
out-of-space test ran an atomic application save and rsync against existing
files. Both clients reported the write failure. After clean export, a
read-only reimport recovered both original file contents. A writable
remount freed space and both clients retried. A second read-only reimport
verified both replacement files by SHA-256. [Out-of-space test](test_signed_enospc.py)

Released Linux OpenZFS 2.4.5 recovered a dataset and a snapshot from
the GPT partitions of separate pools created by the notarized macOS
tools. All four combinations of clean export or service crash after
confirmed sync, with all four members or one absent, passed. Data, mode,
FinderInfo and modification time checks are documented in the
[Linux recovery matrix](UPSTREAM_RECOVERY.md).

## Development build 2451

A signed arm64 lab build exercised the menu's Connect recovery on a separate
four-file RAIDZ1 pool. The test stopped the writer immediately after a file
sync and left its socket and mount in place. The normal recovery path checked
the saved pool and mount identities, held the endpoint lease, detached the
old mount, and checked the pool read-only before starting the new writer.
It rejected a live endpoint, a held pool lock and a mismatched mount ID.
The reconnected volume accepted another file write. After clean export and
read-only reimport both confirmed files matched. Mounted volumes created
by earlier builds lack the identity receipt required for automatic stale
mount cleanup. [Signed menu recovery](test_signed_menu_recovery.py)

The signed Finder and rsync test uses ordinary files on private vdevs.
Finder's system copy helper can request file creation for the mounting UID
and GID. Established volume RPCs have a five-minute socket inactivity timeout
to accommodate slow I/O and commits. New connections and administrative
queries retain their 30-second timeout. A transport failure never replays
a mutation. The test pauses only its writer for 35 seconds while a write
and sync are pending. It checks the Finder copy, a restarted rsync, a
checksum-based incremental update and a read-only reimport. The generated
data manifest accounts separately for Finder's desktop metadata and
AppleDouble companions. [Signed copy workload](test_signed_copy_workload.py)

On this Mac the signed Lab Finder run copied one 8 GiB file and 8,192
small files in 472.8 seconds. The interrupted rsync transfer completed on
its next run. A subsequent checksum-based update detected a change halfway
through the large file with its original size and modification time. The
original Finder tree and updated rsync tree both matched their SHA-256
manifests after read-only reimport. This run used file vdevs on the external
development volume. The 1.48 TB, 2.4-million-object workload on physical
pool members has separate capacity and validation requirements.

The source metadata check identifies native ACLs, ownership and mode
limitations, BSD flags requiring special handling, oversize extended
attributes, and incomplete scans before a direct copy. The signed
archive test recovered an archive from a read-only checkpoint and verified
its restoration on ownership-enabled APFS. The independent recovery
test used a released Linux OpenZFS kernel and userspace in an isolated VM.
[Signed archive test](test_signed_archive.py) and
[Linux recovery results](UPSTREAM_RECOVERY.md)

## Development build 2450

A signed, separate FSKit extension ran on arm64 macOS 27.2.1 using fresh
four-member RAIDZ1 pools backed by regular files. In two cases the test
stopped its own pool service immediately after POSIX `fsync` returned.
A read-only reimport recovered the exact 8 MiB + 383 bytes and file mode
in each case. The first case synchronized an open file. The second
synchronized a temporary file, replaced an existing file by rename and
synchronized the parent directory. Only the replacement name remained.
The four backing images kept the same hashes during recovery.
[Signed POSIX regression](test_signed_posix_sync.py)

A signed CLI started an online scrub on a mounted pool, read the live scan
and per-drive counters, and reported completion with zero scan errors.
A separate read-only import recovered the test write and the completed scan.
Requests with a different pool GUID and requests to start a scrub on a
read-only mount were rejected. [Signed online scrub test](test_signed_live_scrub.py)

The graphical archive commands stored a protected, hard-linked file with
an ordered ACL, FinderInfo and a resource fork larger than 1 MiB. A separate
read-only checkpoint yielded the same SHA-256 digest for the archive. The
restored tree on ownership-enabled APFS matched the original. Source and
restore target must report real ownership. A volume mounted with
`noowners` can still store the archive file. [Signed archive regression](test_signed_archive.py)

The pool worker refuses to export a suspended pool. If it detects suspension
during the final export writes and the export cannot return, the worker exits
with an error and releases its claims on exit. A slow export keeps running
and the menu reports that confirmation is pending. The menu records a pending
export for the pool GUID before launching a writable service and clears the
record after a confirmed export. If the record remains, automatic startup
waits for an explicit connection. That connection checks the registered
pool read-only before enabling writes.

The [disk fixture](test_disk_pool.c) injects a returned flush failure on
simulated raw devices and a separate `fsync` failure on an ordinary file
vdev. Both operations fail synchronization and export. A fresh read-only
import verifies the previously synchronized data. The [service fixture](test_rpc_write_stream.c)
checks that a slow export can finish and that a stalled, suspended export
exits with an error.

## Development build 2445

In each of three runs of the signed build on macOS 27.2.1, six concurrent
appenders wrote 216 distinct records through two hard links to an append-only file. A subsequent
single write appended over 22 MiB. The live mount and a read-only reimport
both contained the original prefix, every record exactly once, and the final
payload. A positioned overwrite, truncation, removal of the descriptor's
append mode and shared writable mapping requests were rejected.
[Signed filesystem tests](test_signed_mount.py)

If FSKit delivers a later page first, the driver waits for the missing bytes
before acknowledging that page. It returns an I/O error if the gap persists
for five seconds without progress, lasts thirty seconds in total, or exceeds
the volume's limit of 16 pending writes or 64 MiB of pending data. The
[frontend regression](test_frontend.m) checks a delayed predecessor, an
unfilled gap and a synchronization request while appends continue.

A signed 2445 CLI restored a 2444 archive containing two protected hard-link
groups on separate APFS storage. The comparison covered twelve paths and
reported zero differences. The restore recreated the shared inodes and their
immutable and append-only flags. A separate recovery test restored a shared
immutable inode with an ACL that denied attribute changes. Both names had
the original ACL, and the data fork, FinderInfo and resource fork matched.
[Archive regression](test_mac_archive.py) and [signed recovery test](test_signed_archive.py)

## Development build 2444

On the signed 2443 mount, a write through an existing descriptor reported
success after the file became immutable. Closing the descriptor reported
`EPERM`. An early signed 2444 build negotiated no data cache and returned
`EPERM` directly from the write. Existing and freshly opened readers still
saw the rejected byte while that mount was active. A clean read-only
reimport returned the original bytes with the immutable flag intact.

The revised 2444 mount on macOS 27 permits regular-file immutability after
FSKit confirms that writable access has ended. It returns `EBUSY` while a
writable descriptor or mapping may remain. New append-only flags on mounted
regular files return `ENOTSUP`. Existing flags remain visible and prevent
writable opens, including append opens. An authorized owner can clear user
flags. Both directory protection flags can still be set and cleared. The
[signed test](test_signed_mount.py) checks a duplicate hard-link writer, a
retained writable mapping, a concurrent write-open race, atomic replacement
after unlocking, imported flags and byte-exact read-only reimport.
On macOS 27.2.1 the signed disposable pool passed the writable mount and
the read-only reimport. A separate 120-attempt race through a hard link
admitted one operation per attempt. It granted 80 immutable flag changes
and 40 writable opens.

The archive CLI synchronizes the staged archive or extracted inodes and
directories, publishes the result exclusively, then synchronizes both
directories affected by the rename. A failure after publication reports
the visible destination. Read the reported status before retrying.
The CLI reports when the destination accepts fsync but lacks a full
device flush. The native tests also inject errors before and after the
rename. [Archive tests](test_mac_archive.py)

On macOS 27.2.1 the signed module passed 120 concurrent attempts to open
a writer through a hard link and set the immutable flag through its other
name. Each attempt granted one of the two operations. The bytes and flags
survived read-only reimport.

In the original archive test, killing the pool service immediately after
the CLI returned success left the archive name absent on read-only recovery.
The revised CLI waits for the mounted service to confirm its ZFS transaction
before and after publication. Two independent service termination tests then
recovered the archive from all four file-backed RAIDZ1 members. Restoring to
APFS reproduced the data fork, resource fork, FinderInfo, POSIX permissions,
ACL, hard links and symbolic link. The [signed checkpoint test](test_signed_archive.py)
checks the same publication boundary without terminating the service.

To verify a copy, run `zfs-fskit compare SOURCE_DIR DESTINATION_DIR`
on two stable directory trees. A nonzero result identifies differences
or fields the CLI could not verify. A source ACL on a mounted FSKit
destination and a volume that ignores ownership have separate diagnostics.
[Compared metadata](../../cmd/os/macos/ZFSFSKit/installer/README.md#compare-a-copied-directory)

## Development build 2443

The regular-file RAIDZ1 tests check sticky directories, immutable and
append-only files, protected directories, authorized flag changes and
persistence after a clean export. The recovery test checks file contents,
FinderInfo, resource forks and the saved ACL after losing and replacing a
virtual member. The strict single-file transfer test also exercises a
secondary group on an ownership-enabled APFS destination.

The native directory archive test compares the restored tree with its
source, including hard links, dangling symlinks, independent link and
target ACLs, ordered and inherited directory ACLs, both
set-ID bits, flags and a resource fork larger than 1 MiB. It verifies
that a truncated archive cannot publish a restore. Changing a file to a
different user's UID still needs separate verification. The subsequent
signed 2443 write-protection test failed as described above.
Native ACLs on restored APFS files
can express rules that the mounted FSKit interface cannot enforce.

## Development build 2441

Compression reporting uses paired counters for blocks referenced by the root
dataset. The pool tests check real LZ4 writes and snapshot-only data. Service
tests cover delivery of the pair together with health and continued health
reporting when the counters are busy. CLI and menu tests cover missing,
inconsistent, mismatched and expired readings. An unavailable measurement
does not indicate a failed copy. Verify file contents independently.

## Development build 2440

The menu checks its signed bundle on a worker and binds its CDHash, team
and signing identifier to the live task using Apple's
[Lightweight Code Requirements](https://developer.apple.com/documentation/lightweightcoderequirements).
The running code must have a valid signature and hardened runtime. GUI
actions await the result. Command-line operations retain their original
terminal, signal handling and execution order.

The pool service uses the kernel's socket audit token to locate the
extension and to verify its running task. It checks the Apple signing
chain, identifiers, runtime, entitlements and CDHashes of both endpoints.
A debugged task fails validation. An unverified client cannot opt in
to native provenance handling.

The privileged broker continues to authenticate each XPC request and
reply with the message's audit token, including the path of the running
broker. The status client, listener and serve client can each trigger
a system lookup of `/private/var/db/DetachedSignatures`. A missing database
during that lookup is distinct from a failed signature check. Keep these
events visible and check the actual authentication and mount results.

## Development build 2439

An interruption during a replacement can leave a `replacing` node on
disk. Earlier builds rejected the retry as an invalid topology. During
the initial read-only import RAIDZ can also reconstruct an incomplete
column before it loads the new drive's dirty time log. This can charge
a checksum mismatch to the temporary parent.

The explicit retry verifies the pool, partition identities, sizes and
journal. It requires the same topology on every member, allowing older
copies of that exact transition on either side of the attach or detach
commit. It checks the on-disk configuration and pinned devices before
enabling writes. Only the verified temporary parent can report such
mismatches at preflight, and only while a healthy new leaf has a pending
dirty time log and a known resilver transaction. Device errors, persistent
pool errors and conflicting identities still block recovery. The ordinary
mount path does not accept a replacement tree.

The retry waits for the current resilver and asks OpenZFS to recheck
whether the previous member can be detached. The wait for detachment
after the scan is bounded. An already completed replacement may need
only its final scrub. Recheck all members on a fresh read-only import
before updating the local registry. See the [recovery tests](README.md#build-2439-recovery-checks).

## Development build 2438

The MACL read probe returns ENOATTR only when the native attribute and
AppleDouble companion are both absent. The service validates the live
object, parent, link count and name before probing the companion. For
the root directory the companion is named `._.`. No value is sent to
FSKit. MACL remains outside the native read/write and listing allowlist.
Link, rename and removal invalidate the item's name hint before the
mutation. Uncertain identities and existing entries still use ENOTSUP
so macOS can apply its usual [AppleDouble handling](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/vfs/vfs_xattr.c#L170-L177).
Install the client and service together after a clean export.

On macOS 27.2.1 the first dynamic code identity check in a process can
log a SQLite open failure for `/private/var/db/DetachedSignatures` even
when verification succeeds. Apple's [system signature lookup](https://github.com/apple-oss-distributions/Security/blob/db15acbe6a7f257a859ad9a3bb86097bfe0679d9/OSX/libsecurity_codesigning/lib/StaticCode.cpp#L330-L348)
checks whether the database opened before using it. Check the returned
Security status, host signature and authenticated service connection.
The application must leave the system database to macOS and retain its
dynamic peer checks. Other database errors require separate diagnosis.

## Development build 2437

The boot broker and pool service wait for code-signing checks to finish
before granting access. Checks initiated on the main thread run on a
worker. Each socket and XPC message keeps its own identity checks. If a
worker cannot start, the broker refuses access and the service returns
EAGAIN on open. A failed worker cannot cause a mount to switch metadata
storage. Existing connections and the read/write path are unchanged.

## Development build 2436

The signed URL mount accepts the provenance bytes supplied by macOS.
The service verifies the peer audit token, signing team, bundle identifier,
runtime protections and FSKit entitlements once per open connection. It
rejects changes to this key from ordinary RPC clients. The extension does
not interpret provenance or use it to authorize access.

When a native value is absent, a recognized provenance-only companion
selects the system fallback for that key. FinderInfo and the resource fork
can still use native storage. Other legacy layouts retain the broader
fallback. No existing companion is migrated or removed by the driver.
Unsupported attributes and legacy fallback can still return ENOTSUP.

The extension logs per-volume aggregate counts for reads, writes, deletes,
missing values, fallback and other errors. Progress records use fixed
attribute classes at powers of two. Compare the summary after clean
unmount with the FSKit connector errors for the same time interval.
Do not infer a lost file or a particular attribute from errno alone.

## Development build 2435

The build 2434 limited handler still produced different FinderInfo values
through hard links on a signed mount. The standard handler now keeps its
allowlist internal, recognizes older AppleDouble companions on lookup and
leaves conflicting companions alone. Native values take precedence. An AppleDouble
file containing only the recognized macOS provenance record with empty
FinderInfo and a canonical empty resource map does not select legacy
storage. A change to either slot or to the format retains the fallback. Keep
the companions and the source files until the signed mount test and a
comparison of the files in your own transfer have both succeeded.

The service stores a resource fork in its own ZPL data object, capped at
1 MiB for service clients. In mounted tests 262,143 bytes survived
reimport and 262,144 bytes returned EFBIG. The mounted interface also
returned ENOTSUP for acl_set_fd_np. The service checks parent links,
entry counts, object types and flags before
changing a tree. It refuses final removal when an unfamiliar attribute
tree would be lost. Tests check truncation, removal, handle reclamation,
reimport and contents after replacing a member. Faults during physical
writes or export can still leave the durable outcome uncertain.

The optional single-file CLI stores a private ACL backup. A restore
applies validated grants and denials to a newly created local file. It
can leave a partial destination on failure. No mounted ACL enforcement,
inheritance, Finder ACL copy or automatic repair is provided. Retain the
source on a filesystem that enforces the required rights.

## Development build 2434

A mounted build 2433 test returned `ENOATTR` when reading FinderInfo via
a second hard link. The file contents, flags and timestamps matched. A
single AppleDouble companion existed for the first name. The symptom was
reproducible whether the link was added before or after setting FinderInfo.

That build marked full item attributes on URL volumes with
`supportsLimitedXAttrs`. The supported names are unchanged. Test the
[signed mount](test_signed_mount.py) on a disposable pool before relying
on this change. Check that existing AppleDouble files and their resource
forks remain accessible. The service tests exercise the callbacks directly
and cannot establish how macOS selects its metadata storage.

The legacy directory reader now requests a full-length ZAP key before
applying the 127-byte attribute name limit. A 257-byte key previously
caused an overflow error and an assertion failure in the test service.
Listing now returns the neighboring FinderInfo name and leaves the long
key on disk.

## Changes in build 2433

The service writes supplied access, modification and birth times, ordinary
mode bits and the supported BSD flags in the initial ZFS transaction.
Creating a child still updates its parent using the current time. A later
metadata request replaces only the selected fields. Setting flags to zero
clears `UF_HIDDEN` and `UF_NODUMP` while preserving unrelated ZFS flags.
The client rejects mismatched object identities and metadata replies.
The local protocol changed. Update both peers and the tools together.

The volume leaves APFS compression and document tracking to the source
filesystem. Neither flag is reported as consumed. A matching size on a
regular file can accompany a metadata update without truncation. Directory
and symlink sizes are ignored. A real resize combined with a metadata
change still fails before either operation.

### Interpreting a comparison

- Compare the source and destination modes, especially for temporary
  files created with mode `0600` and then renamed. The final mode and
  modification time must be supplied by the copier after writing the data.
- Check hard links by grouping names by device and inode within each
  volume. A file-by-file checksum cannot detect a split group.
- Distinguish application metadata from OS-managed provenance, access
  controls and storage details. The extension does not synthesize
  `com.apple.provenance`, `com.apple.macl` or `com.apple.decmpfs`.
  Compare resource forks separately and preserve AppleDouble companions.
- An upgrade cannot recover missing fields from file contents. Keep the
  original tree and verify a restore before relying on the copy.

## Changes in build 2432

The metadata transaction accepts symbolic links stored as ZFS System
Attributes (SA). It operates on an authorized object ID and preserves the
file type and link text, including when a mode change resizes the ACL.
The same owner, ACL and protection checks apply to all supported types.
An update to a hard-linked symlink is visible through every name of that
link object. File size changes on symbolic links remain unsupported.

## Changes in build 2431

Build with the macOS 27 SDK and a deployment target of 27.0 or later.
A rename to a previously unoccupied name produced one local attribute
error in build 2430, including for directories and symbolic links. Direct
creation and replacement of a different item did not reproduce it.
The handler returns a single rename result with no overwritten attributes
for an absent destination or a same-inode no-op. The source and directory
objects remain protected by the volume monitor through result construction.
Reads and writes hold the original I/O lease through the metadata read.

A successful mutation is never repeated to obtain its attributes. If
the subsequent metadata read fails, only the confirmed file ID is marked
valid and the extension logs the failure. Size, mode and timestamps remain
unknown until refreshed. Explicit attribute reads still surface errors.
An error during the original mutation, including a lost reply, still
requires checking the actual state before any retry.

## Changes in build 2430

During a long read workload in build 2429 the service aborted on a failed
`pthread_cond_wait` in the idle task queue worker. The crash report identifies
the wait site but does not contain the return code. Build 2430 uses a Dispatch
semaphore for this wait on macOS. The queue lock protects both the number of
sleepers and the number of notifications still in flight. Shutdown wakes
the remaining sleepers and keeps the semaphore alive until all workers have
left the queue. Both ordinary and preallocated tasks use the same wake path.

A service exit can interrupt enumeration as well as file reads. Treat any
comparison across a disconnect as incomplete. Verify the pool identity and
health before reconnecting, enumerate the destination again, and retry every
failed or unstable read. A successful reconnect alone cannot verify a copy.

## Changes in build 2429

When a file is replaced, FSKit can still have attribute requests in flight
for the old file. The extension records the last attributes for waiting
requests before releasing the handle. These replies never reopen an object
by number. New requests using the retired item fail with `ESTALE`.

Freeing an unlinked file can take multiple transactions. A failure may
leave only part of its data. A failed reclaim keeps the item accessible
only when the service explicitly confirms that deletion never started
and it retained the handle. An incomplete reply revokes access. A later
writable import processes any remaining entries in the ZFS unlinked set.
The private protocol changed. Export cleanly before upgrading all components.

## Changes in build 2428

| Area | Behavior and evidence |
| --- | --- |
| Synchronization | A writable session needs a live writable dataset to acknowledge sync. Disconnect attempts a final barrier even if reclaim failed. [Service tests](test_rpc_write_stream.c) check error propagation and read-only sessions. |
| Health | A suspended pool, recorded pool errors or a failed device preclude an online health report. Missing statistics or a mismatched identity yield unknown status. A blocked service may stop reporting entirely. |
| Disk identity | Registered writable mounts, snapshots and scrubs check the expected GUID against the opened members. Destruction requires exported labels on the same members before and after the final device flush. [Simulated disks](test_disk_pool.c) count write requests for rejected operations. |
| Names and deletion | The writable engine skips optional ZAP leaf merging to avoid a late error after removal. Empty leaves may retain space. Final unlink and rename over an object with a legacy xattr directory are refused before changing names. Existing stranded objects require separate recovery. |
| Metadata | [Volume callbacks](test_volume.m) and [storage tests](test_mutations.c) check ordinary permission bits, access and modification times, and file contents. The client rejects inconsistent success replies and invalidates the connection. |
| Interruptions | [File-backed tests](test_sized.py) compare SHA-256 digests after a service crash following sync and after an out-of-space error. [Virtual disk tests](test_virtual_disks.py) check read-only degraded access, replacement, scrub and recovery. |

Upgrade the service, tools and extension together after clean export.
The private protocol changed. The update does not rewrite existing files.

## Limits

- Metadata changes require a regular file, directory or symbolic link owned by
  the service user with the supported trivial ACL. Custom ACLs, ownership changes and
  privileged permission bits are outside this operation. A request to resize
  and set these metadata fields together fails before either change. Native
  resource fork support and arbitrary extended attributes remain incomplete.
- A completed application write can still reside in the macOS buffer cache.
  The signed POSIX tests above cover an explicit file or directory sync. They
  do not measure error delivery through every application or memory mapping.
  The service crash and volatile cache tests exercise specific sync boundaries.
  They keep the host running. Actual power loss, controller firmware,
  disconnects and partial sector writes need separate hardware testing.
  A blocked device can delay a transaction or export.
- Verify target identities independently. Zeroed label areas alone cannot
  establish that the rest of a partition is empty. Creation and replacement
  can overwrite existing data. Recovery tests cover one missing device and specific
  interruptions during and after a replacement. A candidate with only
  initial TXG-zero labels, missing evidence of a published transaction or
  conflicting membership still requires manual inspection. Never clear
  those labels just to retry.
- The [test suite](README.md) runs callbacks and disposable storage. Check
  signed Finder mounts, real copy tools, restart and restore separately on
  expendable media before using a new build for important data.
