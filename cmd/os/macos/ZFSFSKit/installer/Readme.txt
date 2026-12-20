OpenZFS FSKit for Apple Silicon · macOS 27 or later

Install

Open “OpenZFS Installer.app” from the disk image or the extracted archive. The app
includes the menu bar icon. The command-line tools are optional.

Enable “OpenZFS Filesystem Extension” in System Settings → General → Login Items
& Extensions → By Category → File System Extensions. If the menu bar icon is
missing, eject any active ZFS volumes, wait for export, and then open the installed
“OpenZFS FSKit” app.

Move and mount an existing pool

1. Fully export the pool on the original Mac, then connect all its drives to the
   target Mac. If macOS prompts you to initialize them, choose “Ignore”.
2. Copy your private pool.json to the target Mac. On the original Mac it is in
   ~/Library/Application Support/OpenZFS-FSKit/POOL/pool.json, where POOL is the pool name.
   From the OpenZFS menu bar icon, choose “Register existing pool…”, select the file,
   and click “Register”.
3. Wait for registration to complete successfully. Select your pool in the menu and
   choose “Mount…”. The volume appears under Locations in Finder. You can also choose
   “Open in Finder” from the pool menu.

Terminal may open for registration and maintenance. If prompted, authorize the
action as a local Mac administrator and keep the window open until the operation
completes successfully.

Close open files and eject the volume in Finder or choose “Eject…” in the pool menu.
Wait for the pool to finish exporting before disconnecting the drives. Eject any
other active ZFS volume before mounting.

Connect at startup

On the installer’s last page, you can select a registered pool and enable automatic
startup. If no pool is registered yet, register it from the OpenZFS menu and then
choose “Connect at startup…” in the pool menu. Automatic startup supports one pool
per Mac. macOS may ask for administrator approval during setup.

At startup, macOS connects the pool in the background under your user account when
all its authorized drives and the file system extension are ready. If startup cannot
connect, macOS tries again at login. The background session runs without an open
Terminal window. If FSKit still needs approval, enable the extension in System
Settings and choose “Mount…” in the pool menu.

Ejecting manually ends the session until you restart or choose “Mount…” again.
After ejecting, wait for export before choosing “Disable automatic startup…” from
the pool menu. Disable automatic startup before updating OpenZFS FSKit, replacing
a drive, or destroying the pool.

Create or rename a pool

Choose “Create pool…” in the OpenZFS menu, then select a layout for the new pool.
MIRROR and RAIDZ1 support 2 to 4 drives, RAIDZ2 supports 3 to 4 drives, and RAIDZ3
requires 4 drives. A pool uses a single native ZFS vdev. Choose unassigned drives
with a prepared GPT partition of type ZFS. Drives already assigned to a pool are
unavailable. The drives and all their partitions must be unmounted. OpenZFS FSKit
does not format drives automatically.

Renaming in Finder changes only the display name on this Mac. After you eject the
volume and the pool exports successfully, the OpenZFS menu offers to change the ZFS
pool name as well. You can also choose “Rename pool…” from the pool menu. Changing
the ZFS pool name requires an ejected volume, a successful export, and disabled
automatic startup.

Maintenance and drive replacement

A red dot on the menu bar icon means a pool needs attention. Check “Details and drives…”
in the pool menu. Before maintenance, eject the volume and wait for export. The menu
can check status, run a scrub, and create snapshots of the root dataset.

Have a current, independent backup. If the failed drive is in an enclosure, power
off the enclosure before swapping. Replace only the failed drive and leave the old drive
disconnected. The replacement needs a blank GPT partition of type ZFS at least as
large as the old one. Choose “Rebuild on replacement drive…” and select the replacement
partition. “Check only” reads the drives. To begin the rebuild and subsequent scrub,
choose “Rebuild…” and type the pool name to confirm. Keep the drives connected, the
Mac powered on, and Terminal open until success is reported.

If a completed rebuild still shows “Replacement pending”, choose “Finalize replacement…”.
This checks the pool in read-only mode and updates the registration only after confirming
a healthy pool and a completed, error-free scrub. A rebuild does not resume automatically
after a power or process failure. If the check fails, keep the drives connected and resolve
the problem before attempting any further writes.

“Destroy pool…” requires that all members are healthy, the pool is unmounted and
exported, and automatic startup is disabled. It deletes all pool data and snapshots.
Type the pool name to confirm.

Optional Terminal commands

If you installed the command-line tools, these full paths work without a PATH change.
Replace POOL and the UUIDs with your own values. The “register” and “create” examples
use a two-drive mirror.

    ~/.local/bin/zfs-fskit --help
    ~/.local/bin/zfs-fskit register-config "$HOME/Downloads/pool.json"
    ~/.local/bin/zfs-fskit register POOL mirror UUID1 UUID2
    ~/.local/bin/zfs-fskit mount-instructions POOL

If you have no pool.json, use “register” with the layout and all GPT partition UUIDs
in slot order.
For a manual session, run “~/.local/bin/zfs-fskit zpool status POOL” and the printed
“serve” command in the first Terminal window. Wait for “Serving zfs://localhost/POOL” and run the printed mount command in a
second window as a regular user. For read-only access, use “serve-ro” and append “ro” to
the mount command. Eject in Finder, then press Ctrl-C in the first window and wait for
the export. Run “echo $?” immediately and disconnect the drives only after status 0.

    ~/.local/bin/zfs-fskit zpool replace POOL OLD_UUID NEW_UUID
    ~/.local/bin/zfs-fskit zpool replace POOL OLD_UUID NEW_UUID --confirm-replace
    ~/.local/bin/zfs-fskit zpool replace POOL OLD_UUID NEW_UUID --finalize
    ~/.local/bin/zfs-fskit zpool create POOL mirror UUID1 UUID2 --confirm-create
    ~/.local/bin/zfs-fskit inspect POOL
    ~/.local/bin/zfs-fskit zpool destroy POOL --confirm-destroy-pool EXPECTED_GUID

The first “replace” command checks in read-only mode. The confirmation starts the rebuild,
and “--finalize” checks completion of a pending replacement. “inspect” shows the local
registration and its “guid” field is the value for EXPECTED_GUID.

Limits

This experimental release supports external physical HDDs and SSDs from any
manufacturer. Supported connections are USB, external PCIe such as Thunderbolt,
SATA, SAS, and FireWire. macOS must see a separate physical drive for each pool member.
Rebuild supports one missing member. Keep an independent backup. For a mounted pool,
“zpool status” shows the mount without checking pool health. The CLI supports the
commands listed in its help.

Development build (Development)
All three embedded Apple Development provisioning profiles must authorize the target Mac.
These are the profiles for the app, file system extension, and pool service.

Licenses are in Contents/Resources/Licenses inside the app bundle.
