# Read-only recovery with released OpenZFS

On Apple Silicon, released OpenZFS 2.4.5-1 from Alpine Linux 3.23 recovered
four-member RAIDZ1 pools created by the tools from the notarized macOS
FSKit build 2452 and the canonical Apple Development-signed build 2453
installer archive. The build 2453 archive and fixture writer were built
from source commit `321e7b92cf946f507d45bd404fac981470cb29d2`.
Each pool used four separate 192 MiB GPT disk images with a dedicated ZFS
partition. macOS attached the images without mounting them. The disk and
pool tools used native GPT partition UUIDs and served the dataset on a
private socket for the signed files tool.

The Linux 6.18.71-0-virt guest read the original disk images through
read-only VirtIO attachments and imported each pool by GUID directly from
its GPT partition block devices. Each result represents a separate boot.

| State on the producing host | Members attached in Linux | Build 2452 | Build 2453 |
| --- | ---: | --- | --- |
| Clean export | 4 | `ONLINE` | `ONLINE` |
| Clean export | 3, member 3 absent | `DEGRADED` | `DEGRADED` |
| `SIGKILL` of the private service after confirmed sync | 4 | `ONLINE` | `ONLINE` |
| `SIGKILL` of the private service after confirmed sync | 3, member 3 absent | `DEGRADED` | `DEGRADED` |

All eight boots recovered the live directory and earlier snapshot.
OpenZFS reported zero read, write and checksum errors on every available
member and no known data errors. The verifier checks the exact file list,
type, length, SHA-256 and mode. It also checks the `data` file's nanosecond
mtime and 32-byte `user.macos:com.apple.FinderInfo` extended attribute in
both directory trees. After `SIGKILL`, the 8,389,069-byte file whose write
had returned successfully was present only in the live directory and
matched its expected SHA-256 with both member counts for each build. All
source images retained their SHA-256 hashes. The guest required a write
attempt to return `EROFS` after each import with `readonly=on`.

The guest used the Apple Virtualization framework with a RAM-only root
filesystem, read-only VirtIO block attachments, and no shared folders or
network device. The Alpine minirootfs release signature and the Alpine APK
index and package signatures were verified. [Alpine release images](https://dl-cdn.alpinelinux.org/alpine/v3.23/releases/aarch64/), [Alpine OpenZFS package](https://pkgs.alpinelinux.org/package/v3.23/main/aarch64/zfs).

Physical device power loss, other Linux distributions, ACLs and complete
Mac metadata are outside this test. In the previous build 2451 file-vdev
experiment, Linux `getxattr` returned `E2BIG` for the fixture's 1 MiB
resource fork. Its contents were outside the Linux verification.

## Repeat the GPT partition test

Run the fixture producer from the repository root as a regular macOS user.
Set `INSTALLER_APP` to the signed `OpenZFS Installer.app` and `BUILD_DIR`
to the source build directory for the same revision. The writer is the
matching `fskit-remote-test` build artifact. The disk tool locates the
sibling pool tool, so keep both inside their archived relative layout.
For a notarized distribution, also run `xcrun stapler validate "$INSTALLER_APP"`.

```sh
codesign --verify --deep --strict "$INSTALLER_APP"
helpers="$INSTALLER_APP/Contents/Helpers/ZFSFSKit.app/Contents/Helpers"
pool_tools="$helpers/zfs-fskit-pool.app/Contents/MacOS"
python3 -B tests/fskit/test_upstream_recovery.py create \
  --disk-tool "$pool_tools/zfs-fskit-disks" \
  --pool-tool "$pool_tools/zfs-fskit-pool" \
  --files-tool "$helpers/FSKitCLI/zfs-fskit-files" \
  --writer "$BUILD_DIR/fskit-remote-test"
```

The producer creates a fresh fixture directory under `.local-build` and
leaves its images detached. Save its printed directory path. Repeat the
same command with `--interrupt-after-sync` to make a separate fixture with
an active pool that was never exported. Its `checkpoint.log` records that
file synchronization returned before the private pool service was killed.

Prepare a disposable Linux guest with the distribution's matching released
OpenZFS userspace and kernel module and Python 3.11 or newer. Copy
`test_upstream_recovery.py` and the generated `manifest.json` into the guest
boot filesystem. Attach its four `member-*.img` files as read-only VirtIO
disks. Pass the whole disk paths to the verifier so it can match each
image by SHA-256, verify its GPT UUID and partition boundaries, and select
the correct kernel partition device. The verifier checks the pool GUID
and the expected active or exported state in the partition labels with
`zdb -l` before importing. It adds `-f` for the interrupted fixture because
the producing service left the pool marked as active.

```sh
modprobe zfs
python3 test_upstream_recovery.py verify manifest.json /dev/vda /dev/vdb /dev/vdc /dev/vdd
```

Shut that guest down. Boot a new guest with fixture members 1, 2 and 4 and
run the verifier with its three whole disk paths. Repeat both boots with
the interrupted fixture. Each run should report `Independent OpenZFS
recovery passed` with the expected pool health. From each fixture directory
on macOS, check all four source image hashes after its two guest boots.

```sh
shasum -c members.sha256
```

## File-vdev fixture

Omit `--disk-tool` to produce the original file-vdev fixture. The default
tool paths for a local development build are `zfs-fskit-pool`,
`zfs-fskit-files` and `fskit-remote-test` under the build directory. Use
the same guest procedure with enough temporary storage for four 128 MiB
files. The verifier copies the read-only VirtIO devices to regular files
for the Linux kernel because those pool labels describe file vdevs. This
path was exercised with signed FSKit build 2451 after export and after
`SIGKILL` following a confirmed sync, each with four and with three members.

## Large signed file-vdev fixture

The scale producer stores a checkpoint and a binary SHA-256 manifest for
each Finder and rsync branch. The separate Linux verifier imports the
completed pool by GUID, verifies the exact tree, and streams every payload
file and final atomic save against these manifests. Each payload entry must
be a regular file with one link. The verifier checks size, mode and mtime.
Every seeded branch must expose the expected 32-byte FinderInfo and the
733-byte resource fork through Linux's `user.macos:com.apple.*` xattrs.
The report includes the verified counts for both attributes and the number
of branches probed. AppleDouble companions and `.DS_Store` are counted
separately.

The host takes the fixture controller lock and creates APFS copy-on-write
clones with `fclonefileat` from four read-only source descriptors. The
private VirtioFS share contains exactly these four clones. The VM has a
2 GiB RAM-only root, a 512 MiB ZFS ARC limit, no network device and no
block disks. The share and recovered pool each reject writes with `EROFS`.
VirtioFS presents regular files to Linux OpenZFS, and the APFS clone
operation shares the existing file extents. The guest has a fixed memory
budget, and the APFS clones avoid duplicating the image data.

Use the uncompressed arm64 Linux `Image` and a bootable `newc` initramfs
with Python 3.11 or newer, `virtiofs`, `zfs`, `zdb` and the matching released
OpenZFS userspace and kernel modules. The launcher appends its init script,
verifier and manifest files to the initramfs. Set `FIXTURE` to the cleanly
exported scale fixture, and use an existing work directory on the same
APFS volume. From the repository root, run the verifier as a regular
macOS user.

```sh
python3 -u -B tests/fskit/test_upstream_scale_recovery.py run \
  "$FIXTURE" "$KERNEL" "$INITRAMFS" --work-dir "$WORK_DIR"
```

A successful run ends with `Independent OpenZFS scale readback passed`,
`Guest exit status: 0` and a source identity check. The printed evidence
directory contains `guest.log` and `source-images.json`. Use
`--hash-members` to hash the original images before and after the guest
run and verify the cloned bytes before import. This adds three passes over
the image data. The ordinary run verifies the original device, inode,
size, mode, link count, timestamps and block count before and after.
During a long readback the guest reports progress after verified files,
up to once every 30 seconds, and after every completed wave. If the guest
reports no verification progress for 10 minutes, the launcher stops its
VM, records the timeout in `guest.log`, and releases the temporary clones.

Two exported pilot fixtures were verified on Alpine OpenZFS 2.4.5-1. Each
had 1,233,333,333 payload bytes in 1,986 regular files and 14 directories,
one final atomic save, and four readable FinderInfo values and resource
forks. Both were `ONLINE` with zero read, write and checksum errors, and
all source-member SHA-256 values matched after verification. The build 2452
pilot showed 98 mode differences in the Finder branch. To reproduce that
known mode error while validating the older fixture's contents, use
`--allow-metadata-differences`. The repaired build 2453 pilot passed strict
verification with zero mode and mtime differences.
