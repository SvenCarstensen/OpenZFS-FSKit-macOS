# Direct GPT partitions for the FSKit test pool

`scripts/fskit-disks.py` selects four prepared, unmounted GPT partitions
for a RAIDZ1 test pool. ZFS writes directly to those partitions. Prepare
the GPT partitions separately and use disposable test data.

## Device selection

- Build `zfs-fskit-disks` and `zfs-fskit-pool` on macOS using the
  [project instructions](../../README.md). Run the script as an ordinary user.
- Use one partition per external physical HDD or SSD. In `diskutil`,
  `VirtualOrPhysical` must be `Physical`, and `Internal` and `OSInternalMedia`
  must both be false. Supported `BusProtocol` values are `USB`, `Thunderbolt`,
  `PCI-Express`, `SATA`, `Serial ATA`, `FireWire`, `SAS`, `USB 4`,
  `Thunderbolt 3` and `Thunderbolt 4`. The drive may omit SMART or report
  `Not Supported`. A reported health result must be `Verified`.
- Use GPT type `6A898CC3-1DD2-11B2-99A6-080020736631`. Each partition must
  be at least 64 MiB with a size that is a multiple of 4 KiB. Each drive may
  also have one unmounted EFI partition. System drives, `Entwicklung`, APFS
  stores and mounted or otherwise occupied partitions are ineligible.
  For write operations, macOS must report both the disk and the selected
  partition as writable.
- Use the four distinct **GPT partition UUIDs** from the `DiskUUID` field
  in `diskutil info -plist`. The script's `plan` checks eligibility for
  writable use and reports each UUID, BSD device and capacity. It only
  queries the inventory. Record the UUIDs and their order outside the pool.
  BSD device names can change when a drive is reconnected.

For the installed application, choose **Set up pool access…** and approve
the system service once. Menu actions and the installed CLI then use the
enrolled account. See the [installer guide](../../cmd/os/macos/ZFSFSKit/installer/README.md)
for normal pool operations. The developer commands below run against a local build.

## Create and use a test pool

Substitute the four validated GPT partition UUIDs for `UUID1` through
`UUID4`. `create --confirm-destroy` authorizes writes to initialize those
partitions. The service first checks that the label and header areas are
zeroed. Those checks cannot establish whether the rest of the partition
contains valuable data. Confirm the identity and contents of each target
independently before creation or replacement.
On physical drives the script starts the device broker through
`/usr/bin/sudo`, which can prompt in Terminal. The broker opens the selected
partitions exclusively and drops elevated privileges before launching the
pool service. The service obtains Disk Arbitration claims and verifies the
open devices against the current inventory.

```sh
set -- UUID1 UUID2 UUID3 UUID4
./scripts/fskit-disks.py plan disk_lab "$@"
./scripts/fskit-disks.py create disk_lab "$@" --confirm-destroy
./scripts/fskit-disks.py status disk_lab "$@"
./scripts/fskit-disks.py snapshot disk_lab "$@" before-test
./scripts/fskit-disks.py scrub disk_lab "$@"
./scripts/fskit-disks.py serve-ro disk_lab "$@"
```

`status` and `serve-ro` open the partitions read-only. `serve` allows
writes and runs in the foreground. Stop the foreground service with
`Ctrl-C` and wait for export before running another pool command.

The installed menu and CLI use the registered pool GUID for writable
connections. The CLI passes the same GUID for snapshots and scrubs.
The broker forwards it to the service, which checks the open devices
before writable import. The development wrapper above uses explicit
partition UUIDs without consulting the installed registration.

If exactly one member of an exported pool is missing, use `status` to
inspect the pool or `serve-ro` to read its data. Supply a single `-` for
the missing partition and keep the three remaining UUIDs in their original
positions. The normal writable import requires all four members.

```sh
./scripts/fskit-disks.py status disk_lab UUID1 - UUID3 UUID4
./scripts/fskit-disks.py serve-ro disk_lab UUID1 - UUID3 UUID4
```

`serve` and `serve-ro` can expose a local Unix socket to `zfs-fskit-files`.
Use a free canonical absolute socket path of at most 103 bytes. The parent
directory must already exist, belong to the current user and have mode `0700`.

```sh
socket_dir=$(mktemp -d /private/tmp/fskit.XXXXXX)
printf '%s\n' "$socket_dir/s"
./scripts/fskit-disks.py serve disk_lab "$@" --socket "$socket_dir/s"
```

Set `ZFS_FSKIT_SOCKET` to the printed path in the second Terminal window
before running `zfs-fskit-files`.

## Rebuild on a replacement drive

Use the installed menu's **Rebuild on replacement drive…** action or the
installed `zfs-fskit` command for a registered, exported disk pool. The
workflow requires one missing member, three healthy survivors and a new
dedicated GPT partition for a four-member RAIDZ1 pool. The original GPT partition UUID must be absent
from the live IORegistry. The replacement needs its own unused GPT UUID
and at least the registered size of the failed partition. Its ZFS label and
filesystem header areas must be zeroed.

Use the original and new GPT partition UUIDs in that order. The first
command performs a read-only preflight. The second explicitly authorizes
writes for the verified replacement.

```sh
zfs-fskit zpool replace POOL OLD_UUID NEW_UUID
zfs-fskit zpool replace POOL OLD_UUID NEW_UUID --confirm-replace
```

The menu offers **Check only** and requires typing the pool name to confirm
a rebuild. The write operation repeats preflight on its own exclusively
opened descriptors. The service checks their identities and geometry and
verifies the pool GUID, RAIDZ1 topology, ZFS labels and the independent
marker in the metadata object set during a read-only import. ZFS finds the
missing leaf by its ZFS vdev GUID. The replacement partition stays outside
the active vdev registry until attach.

Native ZFS resilvering reconstructs the missing member from the three
survivors. The menu and CLI report the bytes examined, the estimated scan
size and the bytes reconstructed. Examined bytes can exceed the estimate
while reconstruction continues. During the verification scrub, the last
counter reports bytes repaired.
It waits for resilvering and detachment of the old leaf, completes a
verification scrub, exports, and verifies a healthy read-only reimport of
all four members. The installed command updates the registered UUID and
partition size only after it verifies all four members online with zero
reported errors and a completed error-free scrub.

Keep the enclosure connected and Terminal open until export finishes. The
broker and pool service ignore normal interrupt, termination and hangup
signals during the confirmed disk operation. A hard process kill, power
failure or media disconnect can still interrupt it. If the pool completed
the rebuild and scrub before registration was updated, the menu's
**Finalize replacement** action or the following command verifies the result
and completes the saved registration change.

```sh
zfs-fskit zpool replace POOL OLD_UUID NEW_UUID --finalize
```

Finalization requires a healthy four-member reimport and a completed,
error-free scrub. If a replacement is still in progress, keep the same
survivors, replacement partition and local recovery journal. Leave the old
partition disconnected. Run the original preview with the same UUIDs, then
repeat it with `--confirm-replace` after a successful preview. The service
uses the recorded replacement and resumes the resilver or runs the remaining
verification scrub. If the read-only preview rejects the member identities
or the pool state, preserve the media and journal for inspection.

## Destroy a pool

The installed menu's **Destroy pool** action shows the pool name, GUID and
four GPT partition UUIDs, then requires typing the pool name. The installed
CLI requires the registered pool GUID and `--confirm-destroy-pool`.

```sh
zfs-fskit zpool destroy POOL --confirm-destroy-pool EXPECTED_GUID
```

Destruction requires an exported pool with four healthy registered
partitions, their expected sizes, and no pending replacement. The broker
claims the four devices exclusively. Before enabling writes, the service
verifies identity, topology, the requested GUID and the on-disk marker in
a read-only import. All labels must show an exported pool, both initially
and on the same members after the final device flush. A single active
label blocks the operation. The operation destroys the ZFS pool and its datasets
and snapshots within the existing GPT partitions. Disk sanitization and
repartitioning are separate operations. The installed CLI archives the
local registration after native destruction succeeds.

## Virtual devices and test coverage

For standalone HDI fixtures, pass `--virtual` before the script's command.
Use separate local regular image files with suitable GPT partitions and
attach them with `hdiutil attach -nomount`. Three images suffice for
read-only access with one explicitly missing member. The selector checks
the GPT and device information from `diskutil` against the `hdiutil`
attachment mapping. The broker normally runs as the current user. If the
virtual device permissions require elevation, pass `--sudo` before the
script's command as well.

```sh
./scripts/fskit-disks.py --virtual plan disk_lab "$@"
./scripts/fskit-disks.py --virtual status disk_lab "$@"
```

The Python wrapper is the development operator for selection, creation,
status, service, snapshot and scrub. The installed menu and CLI coordinate
registered replacement and destruction. The HDI lifecycle test exercises
those native operations directly through the in-tree broker and service.

```sh
python3 -B tests/fskit/test_disks.py -v
make check-fskit-disks
```

The selector tests use simulated inventory and broker responses. The latest
[HDI lifecycle test](test_virtual_disks.py) passed using disposable GPT
images and macOS raw character devices under an ordinary account. It
verified read-only access with a missing member, a read-only replacement
plan, native resilver onto a fifth image, a clean scrub and payload readback
after full reimport. It also checked that rejected operations left image
digests intact and that normal import refused the destroyed test pool.
The separate CLI regression runs a native resilver on five disposable HDI
images, stops its own pool service while resilvering, and retries with the
same UUIDs and the same journal. It requires a completed scrub and read-only
reimport before publishing the replacement registration. A separate
read-only session compares every test file against its SHA-256 manifest.
Run with matching in-tree tools or a signed app bundle.

```sh
python3 -B tests/fskit/test_rebuild_resume.py
python3 -B tests/fskit/test_rebuild_resume.py --signed-app "$CANDIDATE_APP"
```

The runner compiles the CLI with its existing test configuration to use a
private registry and broker adapter. Signed mode uses the packaged broker,
pool service and file CLI. The test uses a private socket and leaves the
installed app and system helper untouched.

Physical drive swaps and destruction were outside the HDI tests. The
[verification summary](README.md) lists the separate physical checks and
coverage limits.
