# Read-only recovery with released OpenZFS

On Apple Silicon, released OpenZFS 2.4.5-1 from Alpine Linux 3.23 recovered
two four-member RAIDZ1 pools created by the tools shipped in the notarized
macOS FSKit build 2452. Each pool used four separate 192 MiB GPT disk images
with a dedicated ZFS partition. macOS attached the images without mounting
them. The signed disk and pool tools used the native GPT partition UUIDs
and served the dataset on a private socket for the signed files tool.

The Linux 6.18.71-0-virt guest read the original disk images through
read-only VirtIO attachments and imported each pool by GUID directly from
its GPT partition block devices. Each row represents a separate guest boot.

| State on the producing host | Members attached in Linux | Pool health |
| --- | ---: | --- |
| Clean export | 4 | `ONLINE` |
| Clean export | 3, member 3 absent | `DEGRADED` |
| `SIGKILL` of the private service after confirmed sync | 4 | `ONLINE` |
| `SIGKILL` of the private service after confirmed sync | 3, member 3 absent | `DEGRADED` |

All four boots recovered the live directory and earlier snapshot.
OpenZFS reported zero read, write and checksum errors on every available
member and no known data errors. The verifier checks the exact file list,
type, length, SHA-256 and mode. It also checks the `data` file's nanosecond
mtime and 32-byte `user.macos:com.apple.FinderInfo` extended attribute in
both directory trees. After `SIGKILL`, the 8,389,069-byte file whose write
had returned successfully was present only in the live directory and
matched its expected SHA-256 in both boots. The source images for both pools
retained their SHA-256 hashes. The guest required a write attempt to return
`EROFS` after each import with `readonly=on`.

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
Set `INSTALLER_APP` to the extracted notarized `OpenZFS Installer.app` and
`BUILD_DIR` to the source build directory for the same revision. The writer
is the matching `fskit-remote-test` build artifact. The disk tool locates the
sibling pool tool, so keep both inside their shipped relative layout.

```sh
xcrun stapler validate "$INSTALLER_APP"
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
