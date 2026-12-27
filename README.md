# OpenZFS FSKit for Apple Silicon

**No kernel extension required. Optimized for Apple M-series processors.**

OpenZFS FSKit brings a ZFS pool to Finder as a single writable volume. The
storage engine runs in user space. Apple’s FSKit connects it to macOS, so you
can keep the default startup security settings. The native arm64 build includes
ARMv8 and NEON checksum routines.

**Experimental software.** Use disposable data and keep independent backups.
This project currently supports one mounted pool per user and the root dataset
of pools created by this project. A drive enclosure can be a single point of
failure even when the pool has redundant drives.
Before removing originals, [verify the copy and test a restore](tests/fskit/DATA_INTEGRITY.md).

[Install and connect](cmd/os/macos/ZFSFSKit/installer/README.md) ·
[Build from source](#build-and-test) · [Hardware requirements](#external-drives) ·
[Test coverage](tests/fskit/README.md) · [License](#upstream-and-licensing)

## Getting started

1. On an Apple silicon Mac running macOS 27 or later, open the signed
   **OpenZFS Installer**. It includes the menu bar app and optional
   `zfs-fskit`, `zpool` and `zfs` commands. The installer uses your system
   language when available in English, German, French or Spanish. The
   fallback is English.
2. Enable **OpenZFS Filesystem Extension** under **System Settings → General
   → Login Items & Extensions → File System Extensions**.
3. Choose **Set up pool access…** and approve it once as an administrator.
   This account can then use the menu and CLI for eligible external ZFS drives,
   including drives connected later. In the OpenZFS menu, register an exported pool using its private
   `pool.json`, or choose **Create pool…**. The drive list shows which
   members are available and which layouts they support.
4. Choose **Mount…** to connect the exported pool now, or **Connect at startup…**
   to enable automatic mounting. Finder lists the volume
   under **Locations**.
   Startup remembers the selected pool GUID and ordered drive identities.
   A launch daemon starts the pool worker in the account's background
   session. It can attempt a mount before the graphical login once macOS
   has unlocked the startup disk and made FSKit and all drives available.
   A login agent takes over if needed. No Terminal window is required.
5. Check **Details and drives…** for capacity, health and individual members.
   The [compression panel and CLI](cmd/os/macos/ZFSFSKit/installer/README.md#compression-and-space-savings)
   show the compression ratio and space saved for the root dataset.
   A red dot on the menu icon flags problems. Eject in Finder and wait for
   export before disconnecting any drive. A manual eject is respected until
   the next restart or an explicit mount.

## External drives

The drive checks are independent of enclosure brand, model and SSD or HDD
technology. macOS must expose each member as a distinct external physical disk
over a supported connection such as USB or external PCIe through Thunderbolt.
A hardware RAID enclosure that presents one logical disk cannot supply
multiple independent members. Use individual-drive mode. Internal drives,
virtual disks and ambiguous device identities are excluded from physical mode.

Prepare one dedicated, unmounted GPT ZFS partition per drive. An unmounted
EFI partition is optional. The installer never partitions disks. Creation
and replacement require blank ZFS label areas. The device broker rechecks
partition UUIDs, physical separation and availability before use.

| Layout | Drives per pool | Redundancy in a healthy vdev |
| --- | --- | --- |
| Mirror | 2–4 | One complete copy per drive |
| RAIDZ1 | 2–4 | Single parity |
| RAIDZ2 | 3–4 | Double parity |
| RAIDZ3 | 4 | Triple parity |

Each direct-device pool contains one vdev. Writable imports require all
members. The current recovery workflow handles one missing member at a time.
The separate [APFS test workflow](tests/fskit/SSDS.md) uses four files,
one per drive. Files on the same physical disk share a failure domain.

## Naming and maintenance

To change the name under Finder **Locations**, choose **Change Finder display
name…** in the OpenZFS menu. This keeps the current mount path available to
open apps. You can change the label of a writable volume with your ordinary
user account.

After export, **Rename pool…** changes the name recorded on the drives. The
menu handles the operation and any recovery in a native window. In
the CLI, preview with `zpool rename OLD NEW` and confirm with
`--confirm-rename EXPECTED_GUID`.

The menu also supports scrubs, root dataset snapshots, drive replacement
and pool destruction. Disable automatic startup before changing pool identity
or membership, destroying the pool or updating the software. Pool actions run in the background. The menu displays their status. The enrolled account can perform these operations
without another administrator password. Destructive operations still require confirmation. The bundled
commands implement a [subset of OpenZFS operations](cmd/os/macos/ZFSFSKit/installer/README.md#terminal).

## Build and test

Use an Apple Silicon Mac, Xcode with the macOS 27 SDK, Homebrew, Python 3.9 or later and a short,
writable source path. The local test socket path must fit in 103 bytes.
Run these commands from the repository root as an ordinary user.

```sh
brew install autoconf automake libtool gawk coreutils gnu-sed gettext openssl@3 pkgconf
export MACOSX_DEPLOYMENT_TARGET=27.0
./scripts/fskit-build.sh
make check-fskit check-fskit-installer
```

The build selects `--with-config=user --enable-fskit`. It builds the local
service, clients, tests and an extension bundle for development.
It does not install a driver, register the extension, mount a volume or
change boot security. Autotools may refresh tracked files under `config/`.
Use a fresh checkout for reproducible builds.

See [test results and coverage limits](tests/fskit/README.md).
The [test runner](tests/fskit/run.sh) creates its own images under
`.local-build/`. It verifies the pool topology, root dataset, snapshots,
scrub results, replacement, recovery, and file operations across independent
processes. One test destroys the data region of a single generated member
while preserving its labels. Another removes an entire member from the
fixture. The tests compare the recovered data with synthetic payloads.

Two tests exercise the Objective-C callbacks. One uses a simulated backend
to inject errors. [The other](tests/fskit/test_volume.m) calls the URL and
volume entry points with a live service, real OpenZFS and stand-ins for
the options and mutable buffer supplied by FSKit. A Finder mount requires a signed installation and separate hardware tests.

## Direct block devices

Run the optional integration tests on a Mac where attaching disposable HDI
images is appropriate. This target uses the ordinary account and creates
four GPT member images and a replacement image.

```sh
make check-fskit-disks
```

For physical media, read the [device guide](tests/fskit/DISKS.md).
For writable access, select distinct, eligible external drives by partition UUID.
The installed app and CLI use the enrolled system service. The low-level developer workflow invokes a small opener through sudo. It links only system frameworks, opens the selected character
devices with exclusive locks and permanently drops privileges before
executing the pool service. Keep the executable and its build directory
under trusted control. Avoid running the pool service itself as root.

The service obtains Disk Arbitration claims and verifies the open devices
against the live IORegistry. Creation requires explicit confirmation
and zeroed label areas. Writable import checks the pool read-only first,
including its topology and the marker in the metadata object set.
Device cache flush must succeed under the service account.

If one member of an exported pool is missing, substitute a single
`-` for its UUID in `status` or `serve-ro`. The remaining members must
be readable and distinct. The service validates their labels, locates
the missing member by GUID and opens the pool read-only. Copy the data
out before attempting repairs. Normal writable sessions require all
members to be healthy. With the volume ejected and the pool exported, use
the menu or `zpool replace POOL OLD_UUID NEW_UUID` to check a single
replacement without writing. The new ZFS partition must be empty and
at least as large as the missing member. A separately confirmed rebuild
waits for resilvering and a scrub, then verifies a fresh read-only import.
A persistent storage error can suspend I/O. Recovery after a crash during
replacement may require manual intervention.

## Try a disposable pool

The CLI creates images exclusively. Supply absolute paths to new files.
Keep these paths and their directory private. A failed operation may leave
new files behind for inspection. Use a fresh directory for another run.

```sh
umask 077
mkdir -p .local-build
lab=$(mktemp -d "$PWD/.local-build/demo.XXXXXX")
set -- "$lab/1" "$lab/2" "$lab/3" "$lab/4"
./zfs-fskit-pool create fskit_lab "$@"
./zfs-fskit-pool status fskit_lab "$@"
./zfs-fskit-pool snapshot fskit_lab "$@" before
./zfs-fskit-pool scrub fskit_lab "$@"
./zfs-fskit-pool replace fskit_lab "$@" 2 "$lab/5"
set -- "$1" "$lab/5" "$3" "$4"
./zfs-fskit-pool status fskit_lab "$@"
```

Each maintenance command imports and exports the pool. Status opens the
images read-only and reports RAIDZ alignment, scan results and dataset space
in bytes. Stop the foreground service before maintenance.
`replace` takes a one-based slot and a new filename. It waits for the
resilver and verifies the final topology. The old file is left in place.
To recover an exported pool with exactly one missing member, pass a dash
for that member and supply a new replacement path.

```sh
# For the example above, only if member 3 has actually been lost
./zfs-fskit-pool recover fskit_lab "$1" "$2" - "$4" "$lab/6"
set -- "$1" "$2" "$lab/6" "$4"
./zfs-fskit-pool scrub fskit_lab "$@"
```

To run the local protocol tests manually on a fresh, empty test pool, start
the service with an explicit test endpoint. The fixture name must be
`fskit_lab`. Stop it with Ctrl-C after the test client exits.

```sh
export ZFS_FSKIT_SOCKET="$lab/s"
./zfs-fskit-pool serve fskit_lab "$@"
```

From another shell in the build directory, set `ZFS_FSKIT_SOCKET` to the
same absolute socket path. Run `./fskit-remote-test write` once, then
`./fskit-remote-test verify`. The client creates test data and expects a
specific directory layout.

## Reserved images and local file transfer

The basic create command makes four sparse 128 MiB fixtures. For larger
files, append `-sized` to `create`, `replace` or `recover` and add a final
size in MiB per new image. These operations require persistent preallocation
and check allocated blocks. A new sized pool uses 4 KiB alignment (ashift 12).
Leave free space on the backing volumes for APFS and copy-on-write metadata.
The low-level CLI allows all four files on one volume for local testing.
Use the [drive selector](tests/fskit/SSDS.md) to enforce physical separation.
The [local wrapper](tests/fskit/LOCAL.md) can reuse private member references.

For a service running on a private socket, a second terminal can use the
same absolute `ZFS_FSKIT_SOCKET` path to access regular files directly in
the root dataset without a Finder mount. For example, with a writable
service started as above, use a separate disposable fixture for these commands.

```sh
./zfs-fskit-files put fskit_lab ./README.md sample.md
./zfs-fskit-files ls fskit_lab
./zfs-fskit-files get fskit_lab sample.md ./sample-copy.md
cmp ./README.md ./sample-copy.md
```

Only file contents are copied. Use paths without symlinks. Existing names
are never overwritten. Inspect partial destinations after an error.
Listings escape control characters, non-ASCII bytes and backslashes.
For read-only sessions use `serve-ro` in place of `serve`. The client and
service negotiate read-only mode, the service refuses mutations, and the
pool and descriptors are opened read-only. On SIGTERM or Ctrl-C the service
stops accepting connections, waits for the current client to disconnect
and exports the pool.

## Finder visibility

The macOS host offers two ways to mount an existing pool. Both require
a [signed installation](cmd/os/macos/ZFSFSKit/packaging/README.md).

- **Running pool service** connects to a service you started separately.
  For direct disks, run the bundled device opener with the default App Group
  socket. Enter the pool name in the app. A successful FSKit mount presents
  one volume in Finder while the underlying GPT partitions stay unmounted.
  The app defaults to read-only and respects the service's read-only mode.
  Unmounting the volume leaves that service running. Stop it separately
  and wait for export before disconnecting any device.
- **Image files** starts the bundled helper with the four selected images.
  The app stops its own helper after unmounting the pool.

A mounted file pool and its four underlying APFS volumes are distinct mounts.
To show only the pool in Finder, first verify the signed host works, unmount
the pool and wait for export. The underlying volumes can then be individually
remounted using `diskutil mount nobrowse` with each APFS volume UUID.
A normal remount restores visibility. Never eject a backing volume from an
active pool. The scripts do not change global Finder preferences, automatic
mount rules or the visibility of any drive.

## Architecture and safety boundaries

- [Pool code](cmd/os/macos/zfsd/fskit_pool.c) validates labels and the
  registered single-vdev topology. File and disk pools have different
  markers that guard against accidental imports. A marker does not
  authenticate untrusted media.
  The service keeps an exclusive lock on each
  image, rejects symlinks, aliases, and non-private files, and supplies
  duplicated descriptors to libzpool through an FSKit-only hook. A path
  found in pool metadata cannot grant access to another file.
- [The service](cmd/os/macos/zfsd/fskit_service.c) runs in the foreground
  without root privileges. It serves one root dataset to one client at a
  time. The Unix socket requires a private parent directory and peers with
  the same effective user ID. Any process of that user with access to the
  socket is trusted. The protocol exposes file operations on known handles.
  A second connection from the owning account can read live error counts and scan progress or start a scrub on the imported pool. Device selection and membership changes require separate management operations. A broken
  connection invalidates its handles. Normal unmount can report a sync error
  until forced deactivation. Operations are never replayed on another pool.
- [The ZPL bridge](cmd/os/macos/ZFSFSKit/zfs_fskit.c) implements create,
  lookup, enumeration, read, write, truncate, rename, links, unlink, reclaim
  and sync. It checks pool identity and file membership before mutation.
  The service uses its own credentials for new files. It supports the
  case-sensitive, unencrypted root dataset created by this tool.
- [The extension](cmd/os/macos/ZFSFSKit/ZFSFileSystem.m) routes an explicit
  `zfs://localhost/<pool>` resource to the local client. The URL cannot
  select a network host, port or filesystem path. A block resource continues
  to use an embedded read-only engine. The legacy `zfsd` ioctl bridge is
  outside this workflow.

## Finder copies

Build 2436 lets a verified FSKit extension store the opaque
`com.apple.provenance` value supplied by macOS on the ZFS object. Older
AppleDouble values still use the system fallback when no native value
exists. The service checks the extension's signing identity when opening
the connection. Other clients cannot write or remove this key through
the service. Install the matching extension, service and CLI together.

On signed mounts of builds 2433 and 2434, FinderInfo could differ between
two hard links even before a rename. macOS stored metadata in AppleDouble
companions by filename. Build 2435 uses the standard FSKit xattr handler
and stores supported metadata on the underlying ZFS object. Keep existing
`._` companions and verify metadata through each name before discarding
the source. Older aliases may already contain conflicting values. There is
no automatic merge or migration.

Build 2433 accepts creation times with nanosecond precision and the
`UF_HIDDEN` and `UF_NODUMP` flags for files, directories and symbolic
links. The service stores requested times and flags in the same transaction
that creates the item. Later updates can change these fields together with
ordinary permissions. The URL volume now advertises hidden-file support.
Update the extension, service and command-line tools together after a clean
export. Existing files retain their stored metadata.

Copy programs determine which metadata reaches the volume. In an APFS
control on macOS 27.2.1, the system `rsync -a` rounded modification times
to seconds and omitted the original creation times, FinderInfo and BSD
flags. Adding `-H` preserved hard-link identity. Check the metadata that
matters for your files on a small test copy before a large transfer.

Build 2432 lets rsync set ordinary permission bits and access and
modification times on supported symbolic links, including dangling links.
The service updates the link by object ID without resolving its target.
Upgrading leaves existing links unchanged. Check their metadata separately
if an earlier copy reported `utimensat` or `fchmodat` errors.

Build 2431 uses the [macOS 27 FSKit handlers](https://developer.apple.com/documentation/fskit/fsvolume/handler)
to return the attributes of the items involved in a rename. When rsync
moves a temporary file to a previously unused name there is no displaced
item. The reply now explicitly omits its attributes. Earlier builds could
log one local `ESTALE` for every such rename. A genuinely retired handle
still fails.

Build 2430 changes how macOS wakes workers during sustained I/O. A pool
service stopped during a large file verification while a worker waited
for its next task. Each user-space task queue now uses a Dispatch
semaphore to wake idle workers. The service drains queued work and
waits for all workers to exit before releasing the semaphore. Keep the
original data until a fresh comparison confirms the copy.

Build 2429 protects attribute requests that are already waiting when FSKit
reclaims a file. For example, when a copy replaces an existing destination,
these requests receive the original item's final metadata. New requests
through the retired reference still fail with `ESTALE`. A failed release can
be retried when the service confirms that it kept the handle intact. A
failed initial sync during unmount preserves live handles. Upgrade the
service, tools and extension together after a clean pool export.

Build 2428 supports changes to ordinary POSIX permissions and access and
modification times on eligible files and directories. Each metadata request
updates the mode, its matching trivial ACL and the requested times together.
It leaves ownership and custom ACLs untouched. Combined resize and metadata
requests fail before truncation. Updating the software does not repair
metadata on existing copies. See [data integrity checks and limits](tests/fskit/DATA_INTEGRITY.md).

Build 2427 handles a Finder path whose components alternate between composed
and decomposed UTF-8. For example, macOS can create the directory `Geräte`
using NFC and look for it in NFD to create a child. An exact byte match
wins. On a miss, the service tries the NFC and NFD spellings and returns
the stored name to FSKit. A lookup that would match two different keys
without an exact hit fails instead of selecting one. Existing entries and
dataset properties are left in place. Names are case-sensitive, raw
non-UTF-8 names remain byte-exact and components are limited to 255 bytes.

The menu app runs the pool service with user-initiated QoS. The extension
and service share one authenticated connection. Up to four reads, writes,
attribute queries or extended attribute reads can run concurrently on
independent objects. Each xattr read has its own bounded buffer. Opening
and closing an item only checks its live handle and applicable write mode.
Namespace changes, xattr updates, sync, reclaim and disconnect still wait
for outstanding operations. Replies stay in request order.

Reads use frames of up to 1 MiB. Writes up to 4 MiB use a single direct
frame. Larger calls use streams of at most 64 MiB with two alternating
4 MiB buffers per active slot. The service can receive the next chunk
while writing the current one. It stops applying data at the first error
or short write, consumes the remaining frame and reports only confirmed
bytes. If the connection fails, the client retains earlier complete replies
and never replays an uncertain write.

The first lookup of a new handle, file or directory creation and symlink
creation can supply the next attribute request. Only confirmed missing
names enter the negative cache. Each cache holds up to 64 entries for at
most one second. Directory scans fetch up to 32 entries at a time, sending
the actual name bytes and including attributes only when requested. A scan
can reuse its remaining entries for the same directory, verifier, cookie
and attribute request. Data and xattr changes invalidate snapshots for the
affected object, including hard-link aliases. Namespace changes discard
all cached results. Removal uses the type from the service handle and
verifies the parent, name and object identity in the storage layer.

The pool service reuses the active writable dataset and its system
attribute table under the existing lifetime lock. File size changes
and the resulting attributes share one handle. The service still checks
pool and device identity before mutation.

New regular files start with a small first block. It grows towards the
dataset record size on writes or extensions. The change does not rewrite
existing files or modify dataset properties.

With `xattr=sa`, the URL service can store FinderInfo, tags, comments,
download origins and dates, text encoding and language, keywords, screenshot
metadata, last-used dates and quarantine data in ZFS system attributes.
The packed attribute set must fit the ZFS SA limit.
The service can read legacy directory attributes. In build 2434 a long key
in such a directory no longer interrupts the listing of supported names.
With extended attributes enabled, build 2435 stores `com.apple.ResourceFork`
in the file's ZPL attribute directory. It supports whole values on regular
files up to 1 MiB via the standalone service. On the tested macOS 27.2.1
mount, fsetxattr accepted 262,143 bytes and rejected 262,144 with EFBIG.
Other individual values and lists are bounded at 64 KiB.
Larger forks and ambiguous layouts can prevent changes or deletion. Keep
the original file if a copy program reports any error. The endpoint for
named streams (`..namedfork/rsrc`) depends on the macOS mount.

### Monitor a mounted pool

Use `zfs-fskit zpool status POOL` to see per-member read, write and checksum
errors and the scan's examined bytes, total and error count. Start an online
scrub with `zfs-fskit zpool scrub POOL` on a writable mount. The menu exposes
the same operation and updates **Details and drives** while the pool is in use.

### Compare a copied macOS directory tree

```sh
zfs-fskit compare "/path/to/original" "/Volumes/POOL/original"
```

Compare the two roots after copying, with both trees stable. The read-only
command reports differences and inaccessible or unsupported fields by relative
path. It checks data, the resource fork, FinderInfo and visible extended
attributes, links, ownership, permissions, flags, and creation and modification
times. It returns 0 for a match, 1 for differences or incomplete verification,
and 2 for invalid usage. Source ACLs are reported as unsupported when the target
is an OpenZFS FSKit mount. Use the archive workflow when native permissions
need to survive a copy. [Comparison details](cmd/os/macos/ZFSFSKit/installer/README.md#compare-a-copied-directory)

### Restore a macOS directory tree with its permissions

Before a direct Finder or rsync copy, select **macOS archives → Check source before copying** in the menu bar, or inspect the original from the command line.

```sh
zfs-fskit archive check-source "/path/to/original"
```

The check reports native ACLs, owners or groups different from the mounting user, special mode bits, BSD flags requiring special handling, special files, and resource forks of 256 KiB or more. It checks extended-attribute names against the mount's native list even for small values, and reports incompatible values and known size limits. macOS can store some non-native attributes using `._` AppleDouble companions. Use `zfs-fskit compare` to verify the transfer and the attributes visible at the destination. The scan reports macOS-managed provenance separately and exits with status 1 for a detected copy limit or incomplete inspection. It stays on the source filesystem and inspects symbolic links themselves. Unreadable entries, nested mounts and ignored ownership are reported.

Build 2443 can store a directory from a native macOS source as an Apple Archive on a mounted pool. Select a new archive outside the source tree. Use a new destination directory on an ACL-capable filesystem for restore. The CLI returns success after comparing the archive manifest with the restored tree.

```sh
zfs-fskit archive create "/path/to/original" "/Volumes/POOL/Documents.aar"
zfs-fskit archive restore "/Volumes/POOL/Documents.aar" "/path/to/new-restore"
```

The example restores the original directory as `/path/to/new-restore/original`. Its enclosing directory is private so the original root can carry an immutable flag or an ACL that denies deletion. The archive carries numeric owners and groups, POSIX modes, ACLs, BSD flags, creation and modification times, xattrs, data forks, hard links and symbolic links. Archive creation refuses special files and nested mounts. Archive a nested volume separately from its own root.

Build 2445 restores all hard-link names before it reapplies immutable or append-only flags. It verifies the staged tree against the archive before publication. This also applies to archives created with build 2444.

Use the FSKit CLI to restore the supplementary symlink permission record. It stores each link's permissions independently of its target. An archive can hold up to 256 MiB of these records. A larger inventory fails during capture.

Use a stable original and a trusted archive. macOS must permit each ownership and permission change. Use volumes with ownership enabled to preserve distinctions between users. A restore failure reports the staging directory for inspection. ACL identities on the destination Mac must represent the intended principals.

### Explicit transfer of a single regular file

The standalone file CLI can use a matching service on an exported pool. The service accepts one client at a time. Never start a second service for an imported pool.

```sh
zfs-fskit-files put-mac-full POOL /absolute/path/source sample
zfs-fskit-files get-mac-full POOL sample /absolute/path/new-file
```

The strict commands verify data transfer metadata, numeric UID/GID, mode, exact ordered ACL (including absence), FinderInfo, a resource fork up to 1 MiB and the supported user flags (hidden, nodump, immutable and append-only). A set-ID source, missing permission record, unsupported flag or refused change causes a failure. Existing destinations are protected. The legacy `get-mac` still restores mode 0600 and the backed-up ACL. `put-mac` saves exact permissions when supported. Plain `put` and `get` transfer the data fork.

### Permissions while editing mounted files

Ordinary writes preserve the file's POSIX access mode and clear set-user-ID and set-group-ID bits. An application that saves by renaming a new file over the original publishes the replacement's permissions. Applications must copy any required mode or ownership to their replacement file.

Explicit ownership requests must match the caller and service identities. Directories support the sticky bit. An owner can set or clear `uchg` and `uappnd` on an existing directory in a separate flag change. An immutable directory refuses entry changes. An append-only directory allows new entries and prevents removal or replacement.

On macOS 27, an owner can set `uchg` (immutable) or `uappnd` (append-only) on a regular file once its writable descriptors and shared writable mappings have closed. The change returns `EBUSY` while a writer may remain, including through a hard link. Open an append-only file with `O_APPEND`, for example with shell redirection `>>`. Existing bytes remain protected. An owner can clear either user flag. Builds using the earlier FSKit interface refuse to add these flags to regular files.

The public FSKit SDK has no native macOS ACL read/write interface. Finder and rsync therefore cannot install or enforce a custom macOS ACL through the mounted path. The archive and single-file backup commands capture permissions at backup time. A previously omitted ACL requires the original or another backup. See the [Apple developer discussion](https://developer.apple.com/forums/thread/841771).

The local protocol has changed. Update the service, client tools and
extension together after copying finishes and the pool exports cleanly.
[Reproduce the isolated copy tests](tests/fskit/README.md#copy-performance).

## Signing and remaining work

The [packager](cmd/os/macos/ZFSFSKit/packaging/README.md) bundles the
host, FSKit module, service, device opener and required Homebrew dylibs. Ad-hoc signing
supports local integrity checks and testing the packaged helper.
A system mount requires Apple-issued profiles for the three targets,
a common App Group and the host mount and extension module entitlements.
The signed extension ignores `ZFS_FSKIT_SOCKET` and uses its App Group.

Linux OpenZFS 2.4.5 recovered the live data and snapshot from build 2452
RAIDZ1 GPT partitions after a clean export and a synchronized write followed
by a service crash, with either three or four members.
[Recovery results and limits](tests/fskit/UPSTREAM_RECOVERY.md)

Production use still needs broader interoperability and hardware
failure testing, power-loss tests, full attribute and ACL
semantics, broader extended attribute support, multi-user access checks, multiple datasets,
and deployment tests. The prototype has no zvol publication, background
fault-monitoring service or general-purpose `zpool`/`zfs` compatibility.
Use only trusted images generated by this build. A malformed filesystem
may still trigger libzpool assertions.

## Upstream and licensing

This independent repository builds on the [OpenZFS for macOS FSKit prototype](https://github.com/openzfsonosx/openzfs-fork/tree/820288f3131f5aeb4782063f6324fb77db827b03).
The [original branch notes](https://github.com/openzfsonosx/openzfs-fork/blob/820288f3131f5aeb4782063f6324fb77db827b03/README.md)
document the initial FSKit read-only prototype and its integration findings.
OpenZFS is released under the CDDL. See [NOTICE](NOTICE), [LICENSE](LICENSE)
and [COPYRIGHT](COPYRIGHT). UCRL-CODE-235197.
