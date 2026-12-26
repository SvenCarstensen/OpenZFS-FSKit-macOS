# Read-only recovery with released OpenZFS

On Apple Silicon, released OpenZFS 2.4.5-1 from Alpine Linux 3.23 recovered a
pool made by the signed macOS FSKit build 2451 file-vdev tools. The Linux
6.18.71-0-virt guest imported the exported four-member RAIDZ1 pool by GUID
with `readonly=on` and
mounted the dataset read-only. With all members attached the pool was
`ONLINE`. In a new boot with member 3 absent, the pool was `DEGRADED` and
OpenZFS reported zero read, write and checksum errors on the three available
members. Both runs recovered the live directory and earlier snapshot.

In a separate pool, the signed files tool returned from synchronizing an
8,389,069-byte file. The test immediately killed its private pool service
with `SIGKILL`. Linux recovered that file byte for byte with `readonly=on`,
both with all four members and with member 3 absent. The snapshot contents
and file metadata matched in both runs. All four original image hashes
remained unchanged.

The fixture checks the exact file list, type, length, SHA-256 and mode. The
`data` file also has a known nanosecond mtime and 32-byte FinderInfo value.
The snapshot contains `data` and `payload.bin`. The file written after the
snapshot is present only in the live directory. The guest requires a write
attempt to return `EROFS`
and checks the member hashes again after export. Check all four original
member hashes on the host as well.

The tested guest used the Apple Virtualization framework with a RAM-only
root filesystem, read-only VirtIO block attachments, and no shared folders
or network device. The Alpine minirootfs release signature and the Alpine
APK index and package signatures were verified. See the [Alpine release
images](https://dl-cdn.alpinelinux.org/alpine/v3.23/releases/aarch64/)
and [OpenZFS package](https://pkgs.alpinelinux.org/package/v3.23/main/aarch64/zfs).

The Linux guest exposes the FinderInfo bytes via the
`user.macos:com.apple.FinderInfo` extended attribute.
The fixture also contains a 1 MiB resource fork. Reading its value via
Linux `getxattr` returned `E2BIG`. Recovery after device power loss,
compatibility with physical partitions, ACLs and complete Mac metadata
require separate tests.

## Repeat the test

Build `zfs-fskit-pool`, `zfs-fskit-files` and `fskit-remote-test` from the
same revision. At the repository root, run the fixture producer as a regular
macOS user. It works through a fresh private socket and prints a new fixture
directory under `.local-build`.

```sh
python3 -B tests/fskit/test_upstream_recovery.py create
```

For a packaged lab build, pass the explicit binaries with `--pool-tool`,
`--files-tool` and `--writer`. Use the protocol test writer from the same
build as the signed tools.

Prepare a disposable Linux guest with the distribution's matching released
OpenZFS userspace and kernel module and Python 3.11 or newer. Copy
`test_upstream_recovery.py` and the generated `manifest.json` into the guest
boot filesystem. Attach the four fixture `member-*.img` files as read-only
VirtIO block disks. The guest needs an empty pool inventory and temporary
storage for four 128 MiB regular files. VirtIO
serves as transport. The verifier checks the transport devices are read-only,
then copies their bytes to temporary regular files because the pool labels
describe file vdevs.

As root inside the guest, load the kernel module and verify the four fixture
devices, adjusting their device names for the VM configuration.

```sh
modprobe zfs
python3 test_upstream_recovery.py verify manifest.json /dev/vda /dev/vdb /dev/vdc /dev/vdd
```

Shut that guest down. Boot a new guest with only fixture members 1, 2 and 4
attached. Run the verifier again with the three device paths. It identifies
each member from its SHA-256 digest and checks the pool health and content
against the same manifest. A successful run ends with `Independent OpenZFS
recovery passed` and the expected pool state. Finally, from the printed
fixture directory on macOS, check the hashes of all four original images.

```sh
shasum -c members.sha256
```

To repeat the interrupted case, add `--interrupt-after-sync` to the producer
command. It records that the signed tool confirmed pool synchronization
before the private service was killed. Start the same two independent guest
boots with the new images and manifest. For this fixture the verifier adds
`-f` to the read-only import because the stopped service left the pool
marked as active on the producing host.
