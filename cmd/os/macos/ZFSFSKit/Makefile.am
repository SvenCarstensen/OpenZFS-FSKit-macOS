if BUILD_FSKIT

#
# ZFSFSKit — OpenZFS FSKit filesystem extension
#
# Builds ZFSFSKit.appex, an ExtensionKit bundle that presents ZFS pools
# as FSKit volumes (probeResource / loadResource / FSVolumeOperations).
#
# The Objective-C sources are compiled with ARC; the C bridge (zfs_fskit.c)
# links against the same ZFS libraries as zfsd.
#
# The fskit-lab target builds the .appex, the service and test programs.
#

noinst_PROGRAMS += ZFSFSKit ZFSFSKitActivator zfs-fskit-pool zfs-fskit-files zfs-fskit-disks
check_PROGRAMS = fskit-mutations-test fskit-pool-test fskit-remote-test \
	fskit-volume-test fskit-frontend-test fskit-activator-test fskit-disk-pool-test \
	fskit-rpc-write-stream-test fskit-taskq-test fskit-endpoint-test

fskit_ui = %D%/ZFSFileSystem.m %D%/ZFSVolume.m %D%/ZFSVolume.h %D%/VolumeLabel.h \
	%D%/DirectoryRemainder.h %D%/NativeXattrs.h %D%/MountURL.h \
	%D%/XattrDiagnostics.h
fskit_volume_test_SOURCES = $(fskit_ui) $(fskit_engine) $(fskit_client) tests/fskit/test_volume.m
fskit_volume_test_CPPFLAGS = $(fskit_flags) -DZFS_FSKIT_NO_EXTENSION_MAIN
fskit_volume_test_OBJCFLAGS = -fobjc-arc
fskit_volume_test_LDADD = $(ZFSFSKit_LDADD)
fskit_volume_test_LDFLAGS = $(ZFSFSKit_LDFLAGS)

fskit_frontend_test_SOURCES = $(fskit_ui) tests/fskit/test_frontend.m
fskit_frontend_test_CPPFLAGS = -DFSKIT -DZFS_FSKIT_NO_EXTENSION_MAIN \
	-idirafter $(srcdir)/lib/libspl/include/os/macos -I$(srcdir)/%D%
fskit_frontend_test_OBJCFLAGS = -fobjc-arc
fskit_frontend_test_LDFLAGS = -framework Foundation -framework FSKit

ZFSFSKitActivator_SOURCES = %D%/ZFSFSKitActivator.m %D%/MountURL.h $(fskit_client)
ZFSFSKitActivator_CPPFLAGS = -I$(srcdir)/%D% -DFSKIT_EXTENSION=1 $(fskit_group)
ZFSFSKitActivator_CFLAGS = -Wall -Wextra -std=gnu99
ZFSFSKitActivator_OBJCFLAGS = -fobjc-arc
ZFSFSKitActivator_LDFLAGS = -framework Foundation -framework FSKit \
	-framework AppKit -framework Security -framework CoreServices

fskit_activator_test_SOURCES = tests/fskit/test_activator.m $(fskit_client)
fskit_activator_test_CFLAGS = $(ZFSFSKitActivator_CFLAGS)
fskit_activator_test_CPPFLAGS = $(ZFSFSKitActivator_CPPFLAGS)
fskit_activator_test_OBJCFLAGS = $(ZFSFSKitActivator_OBJCFLAGS)
fskit_activator_test_LDFLAGS = $(ZFSFSKitActivator_LDFLAGS)

# Application group is an external build parameter. These small translation
# units must agree even if the group changes in an incremental build.
.PHONY: fskit-refresh-group
%D%/ZFSFSKitActivator-ZFSFSKitActivator.$(OBJEXT) \
%D%/ZFSFSKitActivator-fskit_rpc.$(OBJEXT) \
%D%/fskit_activator_test-fskit_rpc.$(OBJEXT) \
tests/fskit/fskit_activator_test-test_activator.$(OBJEXT) \
%D%/ZFSFSKit-ZFSVolume.$(OBJEXT) %D%/ZFSFSKit-ZFSFileSystem.$(OBJEXT) \
%D%/ZFSFSKit-fskit_rpc.$(OBJEXT) \
%D%/zfs_fskit_files-fskit_rpc.$(OBJEXT) \
%D%/zfs_fskit_pool-fskit_rpc.$(OBJEXT): fskit-refresh-group

FSKIT_APP_GROUP = group.org.openzfsonosx.fskit
fskit_group = -DFSKIT_APP_GROUP=\"$(FSKIT_APP_GROUP)\"
fskit_common = %D%/fskit_rpc.h %D%/fskit_rpc.m
fskit_client = $(fskit_common) %D%/fskit_client.c %D%/fskit_client.h
fskit_engine = %D%/zfs_fskit.c %D%/zfs_fskit.h
fskit_pool = $(fskit_engine) cmd/os/macos/zfsd/fskit_pool.c cmd/os/macos/zfsd/fskit_pool.h
fskit_flags = $(AM_CPPFLAGS) $(LIBZPOOL_CPPFLAGS) -I$(srcdir)/%D% -I$(srcdir)/cmd/os/macos/zfsd

fskit_disks = cmd/os/macos/zfsd/fskit_disks.c cmd/os/macos/zfsd/fskit_disks.h \
	cmd/os/macos/zfsd/fskit_security_worker.h
zfs_fskit_disks_SOURCES = $(fskit_disks) cmd/os/macos/zfsd/fskit_broker.c
zfs_fskit_disks_CPPFLAGS = -I$(srcdir)/cmd/os/macos/zfsd
zfs_fskit_disks_CFLAGS = -Wall -Wextra -std=gnu99 -fblocks
zfs_fskit_disks_LDFLAGS = -framework IOKit -framework CoreFoundation -framework DiskArbitration -framework Security

# Only the Swift overlay exposes SecTask validation against live code
# requirements. Use the same architecture and deployment target as the C host.
fskit_swift_sdk = $(shell xcrun --sdk macosx --show-sdk-path)
fskit_swift_arch = $(subst aarch64,arm64,$(host_cpu))
fskit_swift_target = $(if $(MACOSX_DEPLOYMENT_TARGET),-target $(fskit_swift_arch)-apple-macos$(MACOSX_DEPLOYMENT_TARGET))
dist_noinst_DATA += cmd/os/macos/zfsd/FSKitPeerTask.swift
CLEANFILES += FSKitPeerTask.$(OBJEXT)
FSKitPeerTask.$(OBJEXT): cmd/os/macos/zfsd/FSKitPeerTask.swift
	$(AM_V_GEN)xcrun --sdk macosx swiftc -parse-as-library -O -swift-version 6 \
	    $(fskit_swift_target) -emit-object -o $@ "$<"

fskit_endpoint = cmd/os/macos/zfsd/fskit_endpoint.c cmd/os/macos/zfsd/fskit_endpoint.h
zfs_fskit_pool_SOURCES = $(fskit_disks) $(fskit_pool) $(fskit_common) $(fskit_endpoint) cmd/os/macos/zfsd/fskit_service.c \
	cmd/os/macos/zfsd/fskit_extension_peer.h cmd/os/macos/zfsd/fskit_macl_probe.h
zfs_fskit_pool_CPPFLAGS = $(fskit_flags) $(fskit_group)
zfs_fskit_pool_CFLAGS = $(AM_CFLAGS) -fblocks
zfs_fskit_pool_OBJCFLAGS = -fobjc-arc
zfs_fskit_pool_LDADD = FSKitPeerTask.$(OBJEXT) $(ZFSFSKit_LDADD) -lbsm
zfs_fskit_pool_LDFLAGS = -L"$(fskit_swift_sdk)/usr/lib/swift" -framework Foundation $(zfs_fskit_disks_LDFLAGS)

# The receiver fixture includes the service with a synthetic write backend.
fskit_rpc_write_stream_test_SOURCES = $(fskit_disks) $(fskit_pool) $(fskit_common) $(fskit_endpoint) \
	tests/fskit/test_rpc_write_stream.c
fskit_rpc_write_stream_test_CPPFLAGS = $(fskit_flags)
fskit_rpc_write_stream_test_CFLAGS = $(zfs_fskit_pool_CFLAGS)
fskit_rpc_write_stream_test_OBJCFLAGS = -fobjc-arc
fskit_rpc_write_stream_test_LDADD = $(zfs_fskit_pool_LDADD)
fskit_rpc_write_stream_test_LDFLAGS = $(zfs_fskit_pool_LDFLAGS)

fskit_endpoint_test_SOURCES = $(fskit_endpoint) tests/fskit/test_endpoint.c
fskit_endpoint_test_CPPFLAGS = -I$(srcdir)/cmd/os/macos/zfsd
fskit_endpoint_test_CFLAGS = -Wall -Wextra -std=gnu99

fskit_taskq_test_SOURCES = tests/fskit/test_taskq.c
fskit_taskq_test_LDADD = libspl.la

fskit_pool_test_SOURCES = $(fskit_pool) tests/fskit/test_pool.c
fskit_pool_test_CPPFLAGS = $(fskit_flags)
fskit_pool_test_LDADD = $(ZFSFSKit_LDADD)
fskit_pool_test_LDFLAGS = $(zfs_fskit_pool_LDFLAGS)

# Only this test binary links the native macOS device stubs. Compile the
# interposers with the SDK's own stat/open declarations, outside libspl.
disk_pool_stubs = tests/fskit/disk_pool_stubs.c tests/fskit/disk_pool_stubs.h
dist_noinst_DATA += $(disk_pool_stubs)
CLEANFILES += fskit-disk-pool-stubs.dylib
fskit-disk-pool-stubs.dylib: $(disk_pool_stubs)
	$(AM_V_CC)$(CC) -std=gnu11 -Wall -Wextra -dynamiclib \
	    -Wl,-install_name,@rpath/$@ -o $@ $(srcdir)/tests/fskit/disk_pool_stubs.c

fskit_disk_pool_test_SOURCES = $(fskit_pool) tests/fskit/test_disk_pool.c
fskit_disk_pool_test_CPPFLAGS = $(fskit_flags)
fskit_disk_pool_test_LDADD = $(ZFSFSKit_LDADD) fskit-disk-pool-stubs.dylib
fskit_disk_pool_test_LDFLAGS = $(zfs_fskit_pool_LDFLAGS) -Wl,-rpath,@loader_path

fskit_mutations_test_SOURCES = $(fskit_pool) tests/fskit/test_mutations.c
fskit_mutations_test_CPPFLAGS = $(fskit_flags)
fskit_mutations_test_LDADD = $(ZFSFSKit_LDADD)
fskit_mutations_test_LDFLAGS = $(zfs_fskit_pool_LDFLAGS)

zfs_fskit_files_SOURCES = $(fskit_client) %D%/fskit_files.c
zfs_fskit_files_CPPFLAGS = -I$(srcdir)/%D% $(fskit_group)
zfs_fskit_files_CFLAGS = -Wall -Wextra -std=gnu99
zfs_fskit_files_OBJCFLAGS = -fobjc-arc
zfs_fskit_files_LDFLAGS = -framework Foundation

fskit_remote_test_SOURCES = $(fskit_client) tests/fskit/test_remote.c
fskit_remote_test_CPPFLAGS = -I$(srcdir)/%D%
fskit_remote_test_CFLAGS = -Wall -Wextra -std=gnu99
fskit_remote_test_OBJCFLAGS = -fobjc-arc
fskit_remote_test_LDFLAGS = -framework Foundation

# FSKIT is defined globally by AC_DEFINE (config.h) when --enable-fskit is
# configured; that activates the fskit_posix.h shim (open/stat/fstat_blk
# redirects) for all translation units including these.
ZFSFSKit_CPPFLAGS  = $(AM_CPPFLAGS) $(LIBZPOOL_CPPFLAGS) -DFSKIT_EXTENSION=1 $(fskit_group)
ZFSFSKit_CFLAGS    = $(AM_CFLAGS)
ZFSFSKit_OBJCFLAGS = -fobjc-arc $(AM_CPPFLAGS) $(LIBZPOOL_CPPFLAGS)

ZFSFSKit_SOURCES = \
	$(fskit_ui) $(fskit_engine) $(fskit_client)

# libzpool before libzfs: ensures spa_import / fstat64_blk in libzpool resolve
# fskit_register_device and fskit_fstat_blk to libspl (which libzpool links
# against), not to any shadowed copy in libzfs.
ZFSFSKit_LDADD = \
	libzpool.la \
	libzfs.la \
	libzfs_core.la \
	libzutil.la \
	libnvpair.la \
	libspl.la

ZFSFSKit_LDFLAGS = \
	-framework FSKit \
	-framework Foundation \
	-framework IOKit \
	-framework CoreFoundation

#
# Bundle assembly
# ---------------
# ZFSFSKit.appex — ExtensionKit FSKit extension (probe / check / activate / mount
#   via FSKit UserFS callbacks).  Installed to /Library/ExtensionKit/Extensions/
#   by scripts/fskit.sh.
#
# zfs.fs — legacy .fs bundle that diskarbitrationd / fskitd require to route
#   block devices through the ZFS FSKit extension.  Must live at
#   /Library/Filesystems/zfs.fs/ (the well-known third-party .fs location).
#   FSMountExecutable (mount_zfs) is resolved from zfs.fs/Contents/Resources/;
#   the binary itself is built and installed by cmd/os/macos/mount_zfs/Makefile.am
#   (as macos_mount_zfs → mount_zfs) via mount_zfs-install-exec-hook.
#   The plist is installed via fskit-fs-bundle-install-hook below.
#

APPEX_DIR   = ZFSFSKit.appex/Contents/MacOS
APPEX_PLIST = ZFSFSKit.appex/Contents/Info.plist

all-local: $(APPEX_PLIST)

$(APPEX_PLIST): ZFSFSKit $(srcdir)/%D%/Info.plist
	$(MKDIR_P) $(APPEX_DIR)
	$(INSTALL_PROGRAM) ZFSFSKit $(APPEX_DIR)/ZFSFSKit
	$(INSTALL_DATA) $(srcdir)/%D%/Info.plist $(APPEX_PLIST)

# Install the zfs.fs bundle Info.plist alongside the mount_zfs binary that
# mount_zfs-install-exec-hook (in mount_zfs/Makefile.am) already places at
# $(FS_BUNDLEDIR)/Contents/Resources/mount_zfs.
INSTALL_DATA_HOOKS += fskit-fs-bundle-install-hook
fskit-fs-bundle-install-hook:
	$(MKDIR_P) $(FS_BUNDLEDIR)/Contents
	$(INSTALL_DATA) $(srcdir)/%D%/zfs_fs.plist \
	    $(FS_BUNDLEDIR)/Contents/Info.plist

clean-local:
	rm -rf ZFSFSKit.appex

dist_noinst_DATA += scripts/fskit-build.sh tests/fskit/run.sh \
	tests/fskit/test_remainder.inc tests/fskit/test_parallel_metadata.inc \
	tests/fskit/test_compact.inc \
	tests/fskit/test_xattr_engine.h tests/fskit/test_rpc_errors.c \
	tests/fskit/test_security_worker.c tests/fskit/test_macl_probe.c \
	tests/fskit/test_peer_task.sh tests/fskit/test_peer_task.c \
	tests/fskit/test_copy_perf.c tests/fskit/test_copy_perf.sh \
	tests/fskit/endurance.py tests/fskit/soak_batch.py tests/fskit/soak_io.c \
	tests/fskit/powercut.mk tests/fskit/powercut_cache.c tests/fskit/test_powercut.py \
	scripts/fskit-package.sh scripts/fskit-package.py scripts/fskit-ssds.py \
	scripts/fskit-local.py tests/fskit/test_local.py tests/fskit/LOCAL.md \
	scripts/fskit-disks.py tests/fskit/test_disks.py tests/fskit/DISKS.md \
	tests/fskit/README.md tests/fskit/DATA_INTEGRITY.md \
	tests/fskit/block_fixture.py tests/fskit/test_virtual_disks.py tests/fskit/test_signed_mount.py \
	tests/fskit/test_rebuild_resume.py \
	tests/fskit/test_signed_archive.py tests/fskit/test_signed_volume_label.py \
	tests/fskit/test_upstream_recovery.py tests/fskit/UPSTREAM_RECOVERY.md \
	tests/fskit/test_signed_copy_workload.py tests/fskit/test_signed_enospc.py \
	tests/fskit/test_signed_scale_workload.py tests/fskit/test_signed_finder_modes.py \
	tests/fskit/scale_workload.py \
	tests/fskit/test_upstream_scale_recovery.py tests/fskit/upstream_scale_vm.swift \
	tests/fskit/test_upstream_scale_watchdog.py tests/fskit/test_upstream_scale_metadata.py \
	tests/fskit/test_signed_menu_recovery.py tests/fskit/test_signed_menu_recovery.swift \
	tests/fskit/test_signed_posix_sync.py tests/fskit/test_signed_live_scrub.py \
	tests/fskit/test_mac_metadata.py tests/fskit/test_mac_restore.py \
	tests/fskit/test_mac_archive.py tests/fskit/archive_sync_fault.c tests/fskit/test_mac_permissions.py \
	tests/fskit/test_mac_metadata_compare.py \
	tests/fskit/client_crash.mk tests/fskit/client_crash.m \
	tests/fskit/client_crash_service.c tests/fskit/test_client_crash.py \
	tests/fskit/test_package.sh tests/fskit/test_package_profiles.py \
	tests/fskit/test_ssds.py tests/fskit/test_sized.py tests/fskit/SSDS.md \
	%D%/packaging/README.md scripts/fskit-installer.py \
	%D%/installer/README.md %D%/installer/Installer.swift \
	%D%/installer/InstallEngine.swift %D%/installer/EngineStrings.swift %D%/installer/ExtensionRuntime.swift \
	%D%/installer/Foreground.swift %D%/installer/Compression.swift %D%/installer/PoolServiceBuild.swift \
	%D%/installer/UIStrings.swift %D%/installer/PoolIllustration.swift \
	%D%/installer/artwork/Icons.swift %D%/installer/cli/TerraCLI.swift \
	%D%/installer/cli/MacArchive.swift %D%/installer/cli/MacLinkPermissions.swift \
	%D%/installer/cli/MacMetadataCompare.swift \
	%D%/installer/cli/MacArchiveACL/module.modulemap \
	%D%/installer/cli/MacArchiveACL/MacArchiveACL.h \
	%D%/installer/menu/Menu.swift %D%/installer/menu/Actions.swift \
	%D%/installer/menu/ArchiveAction.swift \
	%D%/installer/menu/PoolState.swift %D%/installer/menu/Sessions.swift \
	%D%/installer/menu/PoolDetails.swift %D%/installer/menu/CreatePool.swift \
	%D%/installer/menu/Boot.swift \
	%D%/installer/menu/BootInstall.swift tests/fskit/test_boot_broker.c \
	tests/fskit/test_disk_transport.c \
	%D%/installer/Hinweise.txt %D%/installer/Readme.txt \
	%D%/installer/Lisez-moi.txt %D%/installer/Leeme.txt \
	tests/fskit/test_installer_cli.sh tests/fskit/test_installer_dispatch.py tests/fskit/test_installer_engine.sh \
	tests/fskit/test_installer_engine.swift tests/fskit/test_installer_process.c tests/fskit/test_installer.sh \
	tests/fskit/test_menu.swift tests/fskit/test_menu.sh \
	%D%/RuntimeProbe.h %D%/Info.plist %D%/ZFSFSKit.entitlements %D%/zfs-fskit-pool.entitlements

.PHONY: fskit-lab check-fskit check-fskit-disks check-fskit-installer
fskit-lab: $(APPEX_PLIST) ZFSFSKitActivator zfs-fskit-pool zfs-fskit-files zfs-fskit-disks $(check_PROGRAMS)

check-fskit: fskit-lab
	$(SHELL) $(srcdir)/tests/fskit/run.sh
	python3 -B $(srcdir)/tests/fskit/test_mac_permissions.py

check-fskit-installer:
	$(SHELL) $(srcdir)/tests/fskit/test_installer.sh

# Separate opt-in because this attaches temporary, unmounted disk images.
check-fskit-disks: fskit-lab
	python3 -B $(srcdir)/tests/fskit/test_virtual_disks.py
	python3 -B $(srcdir)/tests/fskit/test_rebuild_resume.py

endif # BUILD_FSKIT
