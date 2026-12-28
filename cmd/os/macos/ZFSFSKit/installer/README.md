# OpenZFS FSKit installer

OpenZFS FSKit 2.4.1 (development build 2454) targets Apple silicon with macOS 27 or later.
The experimental installer uses FSKit and a user-space pool service. Keep independent
backups and use disposable data for testing.

## Install and connect

1. Open **OpenZFS Installer.app**. The app and menu bar icon install per user in
   `~/Applications/ZFSFSKit.app`. Installing the CLI and adding it to your zsh
   PATH are optional. Before updating, eject any mounted pool, wait for export,
   disable automatic startup and quit the installed app and its menu.
2. Enable **OpenZFS Filesystem Extension** in System Settings. The menu starts
   automatically after installation. You can reopen it from **OpenZFS FSKit**.
3. Choose **Set up pool access…**. One administrator approval allows this
   account to manage eligible external drives with dedicated ZFS partitions,
   including drives connected later. To move a pool, export it on its original Mac. Connect the drives and choose
   **Register existing pool…** in the OpenZFS menu. Select the private
   `~/Library/Application Support/OpenZFS-FSKit/POOL/pool.json` from the original Mac.
   To create a new pool instead, choose **Create pool…** and review the available
   drives and estimated capacity.
4. Choose **Mount…** for the current session, or **Connect at startup…** to
   connect automatically after a restart. The volume appears in Finder under **Locations**. Eject
   and wait for export before disconnecting any drive.

During an update, the installer holds the same App Group lease the writable
pool service uses. It retires idle extension processes only when the running
code matches the signed bundle being replaced. Eject active volumes and wait
for a clean export first. If macOS starts another instance during replacement
or there is an unfinished export, the installer stops and keeps the previous
installation or its backup available. Disable automatic startup and quit the
old menu before updating to keep older workers from attempting to reconnect.

The normal **Mount…** and automatic startup paths compare the running kernel
code signature of the FSKit extension and the protected pool service with
the installed bundle before opening a pool for writes. When macOS has yet to
start the extension, OpenZFS asks FSKit to open a transient resource. The pool
helper verifies the audit token and code signature of the FSKit process while
it answers that request. The transient resource never mounts a volume or
opens pool media. A missing or mismatched response stops the connection before
import. Once the extension is running, a separate request is unnecessary.

## Startup and recovery

The last installer page can configure one registered pool per Mac for automatic
startup. You can also enable the feature later from the pool menu. The enrolled user selects a pool for startup. The selection records the
pool name, GUID, layout, member sizes and ordered partition UUIDs. The pool service runs under the user account. A system launch daemon
starts a worker in that account’s Background session, which can run before
the graphical login. The worker queries FSKit while looking for the registered
partitions in IOKit. Once all expected partitions are present and free, it can start checking
the pool through read-only descriptors while the FSKit query is still running.
The protected helper independently checks the selected devices. Writable import
requires the enabled extension and a healthy pool with the registered identity
and layout. If a drive disappears or becomes busy during that check, the
worker looks for it again within the startup window.

If the early worker is waiting for FSKit or missing drives at sign-in, the
login agent can take over. Both workers share the same pool lock. Once a
worker reserves the writable import, the other worker cannot automatically
retry it in the same boot. After an interrupted import, check the pool and
use **Mount…** to retry explicitly when it is safe. A deliberate eject lasts
until the next restart or an explicit mount. No Terminal window is required
for the automatic session.

With FileVault enabled, unlock the startup disk first. By default macOS can
sign you in with that same password. A login can finish before external
storage or the FSKit extension is ready. This installer leaves FileVault and
login settings unchanged and never blocks sign-in. If the Mac already has
separate unlock and login prompts, stay at the second prompt to give the
worker time to mount. See [Apple's FileVault login guidance](https://support.apple.com/102001).

To check the order after a restart, run
`log show --last boot --predicate 'subsystem == "org.openzfsonosx.fskit.boot"'`
in Terminal. Match `early=true` to `FSKit volume present in mount table` and
the GUI domain check from the same process. Compare the times with the first
console login. Starting a background worker by itself does not establish a
pre-login mount.

The menu runs manual sessions and maintenance in the background. It shows the
result in the app. The management service authenticates requests and checks the
external disks before opening them. Mount, eject, scrub, snapshot, creation,
rename, replacement and deletion run without per-operation administrator
passwords. The menu and CLI retain their destructive-action confirmations.

**Details and drives…** shows live status and capacity. A red dot signals that a
check is needed. The menu also supports scrub, root dataset snapshots, renaming,
destruction and replacement of a failed drive. Disable automatic startup before
changing the registered drives or name, destroying a pool or updating. Keep an
independent backup. Rebuilding requires an empty GPT ZFS partition at least as
large as the old one. After an interruption keep the same drives and partition
UUIDs. Preview the original replacement command again before confirming it.
The retry can continue a recorded replacement or perform the outstanding
verification scrub. Use **Finalize replacement…** or `--finalize` only to
register a healthy completed replacement with a successful scrub. If the
identity checks fail, preserve the media and recovery journal for inspection.

## Drive selection and pool names

The physical drive selector accepts independently visible external HDDs and SSDs
regardless of brand. Each needs a dedicated unmounted GPT ZFS partition. Use a
supported external bus such as USB or PCIe over Thunderbolt. The broker repeats
the identity and safety checks before opening the devices. The installer does
not format or repartition media. See [supported layouts](../../../../../README.md#external-drives).

Choose **Change Finder display name…** in the menu to change the label of a
writable volume for this user. The mount path stays in use. On the next import,
macOS uses the pool name to create the mount point and Finder shows the saved
label, including when you mount the volume read-only. After export, a separate
offer lets you also change the pool name on its drives. **Rename pool…** in the
menu opens a native dialog.
If
automatic startup was configured, the menu offers to set it up for the new
name. After an interrupted rename, **Complete rename…** verifies the name on
the drives before completing registration.

[Deutsch](Hinweise.txt) · [English](Readme.txt) · [Français](Lisez-moi.txt) · [Español](Leeme.txt)

## Terminal

From the directory containing the installer, run as the receiving user. `--check`
performs read-only preflight checks. Use `--check --language de` for German, or
choose `en`, `fr` or `es`. `--install` installs the default app and CLI links without
editing PATH, then opens the menu. `--enable-access` starts pool access setup for
the current user.

The executable opens the installer window when run without arguments. `--help`
or `-h` prints help in the preferred language and exits with status 0. Unknown
commands and invalid arguments print usage to standard error and exit with status 2.

```sh
installer='./OpenZFS Installer.app/Contents/MacOS/OpenZFSInstaller'
"$installer" --help
"$installer" --check
"$installer" --install
"$installer" --verify-extension
```

`--verify-extension` checks the running module against this installer's signed
payload. It exits with status 4 if FSKit has not started the installed module
and status 1 if identity verification fails.

Optional links live in `~/.local/bin`. Use explicit `zfs-fskit` forms when an existing
`zfs` or `zpool` command takes precedence. [Direct-device guide](../../../../../tests/fskit/DISKS.md)

```sh
~/.local/bin/zfs-fskit --help
~/.local/bin/zfs-fskit register-config "$HOME/Downloads/pool.json"
~/.local/bin/zfs-fskit register POOL raidz1 UUID1 UUID2 UUID3 UUID4
~/.local/bin/zfs-fskit inspect POOL
~/.local/bin/zfs-fskit access check
~/.local/bin/zfs-fskit mount POOL
~/.local/bin/zfs-fskit unmount POOL
~/.local/bin/zfs-fskit mount-instructions POOL
~/.local/bin/zfs-fskit zpool replace POOL OLD_UUID NEW_UUID
~/.local/bin/zfs-fskit zpool replace POOL OLD_UUID NEW_UUID --confirm-replace
~/.local/bin/zfs-fskit zpool replace POOL OLD_UUID NEW_UUID --finalize
~/.local/bin/zfs-fskit zpool create POOL mirror UUID1 UUID2 --confirm-create
~/.local/bin/zfs-fskit zpool rename OLD NEW
~/.local/bin/zfs-fskit zpool rename OLD NEW --confirm-rename EXPECTED_GUID
~/.local/bin/zfs-fskit zpool rename OLD NEW --finalize EXPECTED_GUID
~/.local/bin/zfs-fskit zpool destroy POOL --confirm-destroy-pool EXPECTED_GUID
```

The CLI also supports `zpool status`, `zpool list`, `zpool scrub`, `zfs list` and
`zfs snapshot POOL@NAME`. For a mounted, registered pool, `zpool status POOL`
asks the service that already owns the pool for its health, each member's
read, write and checksum error counts, and the most recent scan. `zpool scrub POOL`
starts an online scrub on a writable mount. Check progress or completion with
`zpool status POOL`, or open **Details and drives** in the menu. The control request
checks the registered GUID. A failed request on a mounted pool cannot start a second import.
For an exported pool, scrub still waits for completion. Snapshot requires an exported pool.
Use `mirror`, `raidz1`, `raidz2` or `raidz3` with the matching number of partitions.
For rename, run the preview first. Use `--finalize` only to check a previously
interrupted rename and complete the local registration. For destroy, use the
GUID from `inspect` and ensure all members are healthy and offline. Destroy deletes the pool’s data and snapshots.
For a manual `serve` session, eject first, then press Ctrl-C in the serving Terminal
and wait for export.

### Compression and space savings

Open **Details and drives…** in the menu bar or run any of the following
commands with your pool name.

```sh
~/.local/bin/zfs list POOL
~/.local/bin/zpool list POOL
~/.local/bin/zpool status POOL
```

All three commands report the compression ratio, bytes saved and percentage
saved for the current root dataset. Both list commands append `COMPRESSRATIO`,
`SAVED_BYTES` and `SAVED_PERCENT`. The two additional columns in `zfs list`
are the raw ZFS counters `UNCOMPRESSED_BYTES` and `COMPRESSED_BYTES`.
The ratio is the first counter divided by the second. Savings are their
difference, expressed in bytes and as a percentage of the first counter.
Two zero counters give 1.00x and zero savings.

These counters cover currently referenced blocks, including metadata, as
in ZFS `refcompressratio`. They exclude blocks held only by snapshots, RAIDZ
parity and mirror copies. File lengths, sparse regions and the space allocated
on the devices can therefore give different totals.

For a mounted pool, the commands read the current session's sample without
importing the pool again. The service normally samples every ten seconds.
A dash or a message in the overview indicates unavailable or stale data.
For an exported pool, the CLI obtains both counters during its existing
read-only status check.

### Compare a copied directory

```sh
~/.local/bin/zfs-fskit compare "$HOME/Documents/Original" "/Volumes/POOL/Original"
```

Choose the two corresponding directory roots, with no symlinks in the root paths.
Run the comparison while both trees are stable. The report uses paths relative to
the selected roots. It checks names, entry types, regular file data, symbolic link
targets, hard-link counts and relationships, numeric owners and groups, POSIX
modes, BSD flags, creation and modification times, ACLs, visible extended
attributes, FinderInfo and resource forks. It reads data and resource forks in
blocks. The command returns 0 when the checked fields match, 1 for differences or
anything it could not verify, and 2 for invalid usage.

The report includes unreadable entries, unsupported files and nested mounts.
A missing or unreadable directory also covers its descendants. Reading a tree
can update access times. Change times are specific to each filesystem, so the
comparison excludes both access and change times. Ordinary extended attributes
and name lists over 16 MiB are reported as unsupported. Enable ownership on both
volumes to verify numeric owners and groups.

OpenZFS FSKit's mounted path cannot store or expose native ACLs. If a source
entry has an ACL, the report identifies that entry as unsupported on the
destination. For a copy that must retain native permissions, create an archive
from the original and restore it on an ACL-capable volume.

### Restore macOS permissions

Open **macOS archives** in the menu bar and choose **Archive a folder…** or
**Restore an archive…**. Select the original directory or a trusted `.aar`
archive and choose a new output path. The app uses the same verified archive
workflow as the CLI. **Finder metadata and permissions…** lists the mounted
volume’s ACL and resource-fork limits.

Choose **macOS archives → Check source before copying** to inspect the original folder. The CLI equivalent is `zfs-fskit archive check-source SOURCE_DIR`. It reports native ACLs, ownership and mode restrictions, BSD flags requiring special handling, special files, and entries it could not inspect. It also checks for extended attributes outside the mount's native list, incompatible values, and known size limits. The menu shows example paths and the command reports all detected paths. macOS manages provenance separately. Run `zfs-fskit compare SOURCE_DIR DESTINATION_DIR` after copying to verify the result.

Use `zfs-fskit archive create SOURCE_DIR NEW_ARCHIVE` to capture the original directory into a new archive. Use `zfs-fskit archive restore TRUSTED_ARCHIVE NEW_DIR` to restore the source directory under its original name inside `NEW_DIR` on a native volume. The enclosing directory is private. Both operations verify the Apple Archive manifest and require a new destination. Keep the original until the restored permissions and file data have been verified. See the [permission and identity requirements](../../../../../README.md#restore-a-macos-directory-tree-with-its-permissions).

The original directory and the filesystem receiving the restored tree must
have ownership enabled. Use the original on an ACL-capable filesystem such
as APFS, which also supports restoring native macOS ACLs. A mounted OpenZFS
pool can store the `.aar` file. Capture from the original because FSKit cannot
expose native macOS ACLs from a directory on the pool.
Archive creation supports directories, regular files, hard links and symbolic
links. It refuses special files and nested mounts. Archive each nested volume
from its own root if its contents are needed.

Build 2444 synchronizes the staged data and the final directory entry. On a
mounted OpenZFS destination it requires an acknowledgment from the active pool
service before and after publication. Use a matching CLI and extension. On a
native destination it reports when a full device flush is unavailable.
If a failure occurs after the final name becomes visible, the CLI reports its
path and whether synchronization succeeded. Inspect that path before retrying.
The restore command creates all hard-link names before setting the archived immutable and
append-only flags. It verifies the restored tree before publishing the private
enclosing directory.

A compatible standalone pool service also supports `zfs-fskit-files put-mac-full POOL LOCAL_SOURCE NAME` and `zfs-fskit-files get-mac-full POOL NAME LOCAL_TARGET` for single regular files. The full command fails if the source lacks a complete supported record or the target cannot reproduce it. Legacy `get-mac` uses mode 0600 and the stored ACL. The mounted FSKit volume does not implement native macOS ACL enforcement.

## Build and distribute

Build from a fresh checkout with Xcode’s macOS 27 SDK, Homebrew and Python 3.
Use the seven local `FSKIT_*` variables in the [signing guide](../packaging/README.md).

```sh
export MACOSX_DEPLOYMENT_TARGET=27.0
./scripts/fskit-build.sh
make check-fskit check-fskit-installer
make clean
make fskit-lab FSKIT_APP_GROUP="$FSKIT_SIGNING_GROUP"
python3 -B scripts/fskit-installer.py --channel development --xcode-archive \
    --build-dir . --output-dir .local-build/installer
```

The development image requires the target Mac in all three signing profiles. The
optional private `Xcode` directory contains the archive and export options for
Xcode’s Developer ID workflow. For direct Developer ID distribution, use matching
Developer ID credentials and `--channel developer-id --notary-profile "$NOTARY_PROFILE"`
with a fresh output directory. This option submits the DMG and staples it after acceptance.
With no notary profile the packager produces an unstapled local build.

For ZIP distribution, staple and verify the submitted installer and its nested
`ZFSFSKit.app` before archiving. Verify the extracted apps again. Distribute the four
localized guides and license notices, and provide the exact matching source revision
or source archive with the release. [Source tree](../../../../../README.md)
