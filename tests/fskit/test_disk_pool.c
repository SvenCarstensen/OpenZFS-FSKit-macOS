/* SPDX-License-Identifier: CDDL-1.0 */

#define	FSKIT_NO_POSIX_WRAPPER
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/zfs_context.h>
#include <sys/spa.h>
#include <sys/stat.h>
#include <sys/vdev_impl.h>
#include <sys/wait.h>
#include <unistd.h>

#include "disk_pool_stubs.h"
#include "fskit_pool.h"
#include "zfs_fskit.h"

#define	REQUIRE(condition) do {						\
	if (!(condition)) {						\
		fprintf(stderr, "%s:%d: %s\n",				\
		    __FILE__, __LINE__, #condition);			\
		exit(1);							\
	}								\
} while (0)

#define	CHECK(call, expected) do {					\
	int error = (call);						\
	if (error != (expected)) {					\
		fprintf(stderr, "%s:%d: %s returned %d (%s), expected %d\n", \
		    __FILE__, __LINE__, #call, error, strerror(error),	\
		    (expected));					\
		exit(1);							\
	}								\
} while (0)

_Static_assert(FSKIT_POOL_VDEVS == FSKIT_TEST_DISKS, "fixture disk count");

extern char **environ;

static const char *pool;
static enum { INTERRUPTED, REGULAR, MIXED } mode;
static const char *const images[FSKIT_TEST_DISKS] = {
	"vdev-0.img", "vdev-1.img", "vdev-2.img", "vdev-3.img"
};
static const char *const file_images[FSKIT_TEST_DISKS] = {
	"file-0.img", "file-1.img", "file-2.img", "file-3.img"
};
static const char replacement_image[] = "vdev-4.img";
static const size_t rebuild_order[] = { FSKIT_TEST_DISKS, 2, 0, 3 };
static const off_t image_size = 128 * 1024 * 1024;
static unsigned char payload[128 * 1024 + 11];

static int
open_test_directory(const char *path)
{
	int dirfd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
	struct stat st;
	REQUIRE(dirfd >= 0);
	REQUIRE(fstat(dirfd, &st) == 0 && st.st_uid == geteuid() &&
	    (st.st_mode & 077) == 0);
	return (dirfd);
}

static void
register_simulated_disk(size_t slot, int fd)
{
	struct stat st;
	CHECK(fskit_test_disk_register(slot, fd), 0);
	/* Fail before using any device path if interposition is absent. */
	REQUIRE(fstat(fd, &st) == 0 && S_ISCHR(st.st_mode));
}

static void
check_status(const char *const paths[FSKIT_TEST_DISKS], size_t missing)
{
	nvlist_t *status, *root, **top, **leaves;
	uint_t count;
	uint64_t val;

	CHECK(fskit_pool_status(pool, &status), 0);
	CHECK(nvlist_lookup_nvlist(status, ZPOOL_CONFIG_VDEV_TREE, &root), 0);
	CHECK(nvlist_lookup_nvlist_array(root, ZPOOL_CONFIG_CHILDREN, &top,
	    &count), 0);
	REQUIRE(count == 1);
	CHECK(nvlist_lookup_uint64(top[0], ZPOOL_CONFIG_ASHIFT, &val), 0);
	REQUIRE(val == ZFS_FSKIT_DISK_ASHIFT);
	CHECK(nvlist_lookup_uint64(top[0], ZPOOL_CONFIG_NPARITY, &val), 0);
	REQUIRE(val == 1);
	CHECK(nvlist_lookup_nvlist_array(top[0], ZPOOL_CONFIG_CHILDREN, &leaves,
	    &count), 0);
	REQUIRE(count == FSKIT_TEST_DISKS);
	for (size_t i = 0; i < count; i++) {
		const char *type, *path;
		uint64_t *stats;
		uint_t nstats;

		CHECK(nvlist_lookup_string(leaves[i], ZPOOL_CONFIG_TYPE, &type), 0);
		REQUIRE(strcmp(type, VDEV_TYPE_DISK) == 0);
		CHECK(nvlist_lookup_string(leaves[i], ZPOOL_CONFIG_PATH, &path), 0);
		CHECK(nvlist_lookup_uint64_array(leaves[i], ZPOOL_CONFIG_VDEV_STATS,
		    &stats, &nstats), 0);
		REQUIRE(nstats > offsetof(vdev_stat_t, vs_checksum_errors) /
		    sizeof (uint64_t));
		const vdev_stat_t *vdev = (const vdev_stat_t *)stats;
		if (i == missing) {
			REQUIRE(strcmp(path, ZFS_FSKIT_DISK_MISSING_PATH) == 0);
			REQUIRE(vdev->vs_state < VDEV_STATE_DEGRADED);
		} else {
			REQUIRE(strcmp(path, paths[i]) == 0);
			REQUIRE(vdev->vs_state == VDEV_STATE_HEALTHY);
			REQUIRE(vdev->vs_read_errors == 0 && vdev->vs_write_errors == 0 &&
			    vdev->vs_checksum_errors == 0);
		}
	}
	nvlist_free(status);
}

static void
check_admission(const char *const paths[FSKIT_TEST_DISKS],
    const int fds[FSKIT_TEST_DISKS], int dirfd)
{
	int mismatched[] = { fds[0], fds[0], fds[2], fds[3] };
	int unregistered[] = { fds[0], dirfd, fds[2], fds[3] };
	const char *omission[] = { paths[0], NULL, paths[2], paths[3] };
	int three[] = { fds[0], -1, fds[2], fds[3] };

	CHECK(fskit_pool_create(pool, paths), EINVAL);
	CHECK(fskit_pool_open_disks(pool, paths, NULL, 1, 0), EINVAL);
	CHECK(fskit_pool_open_disks(pool, paths, fds, 1, 1), EINVAL);
	CHECK(fskit_pool_open_disks(pool, paths, mismatched, 1, 0), EPERM);
	CHECK(fskit_pool_open_disks(pool, paths, unregistered, 1, 0), EPERM);
	CHECK(fskit_pool_open_disks(pool, omission, three, 1, 0), EINVAL);
	CHECK(fskit_pool_open_disks(pool, omission, three, 0, 0), EINVAL);
	CHECK(fskit_pool_open_disks(pool, omission, fds, 0, 1), EINVAL);
	CHECK(fskit_pool_open_disks(pool, paths, three, 0, 1), EINVAL);
	const char *two_omissions[] = { NULL, NULL, paths[2], paths[3] };
	int two[] = { -1, -1, fds[2], fds[3] };
	CHECK(fskit_pool_open_disks(pool, two_omissions, two, 0, 1), EINVAL);
	REQUIRE(fskit_test_disk_write_requests() == 0);

	unsigned char sector[FSKIT_TEST_SECTOR_BYTES] = { 1 };
	const off_t offsets[] = { 0, image_size - sizeof (sector) };
	for (size_t i = 0; i < sizeof (offsets) / sizeof (offsets[0]); i++) {
		sector[0] = 1;
		REQUIRE(pwrite(fds[3], sector, sizeof (sector), offsets[i]) ==
		    sizeof (sector));
		uint64_t writes = fskit_test_disk_write_requests();
		CHECK(fskit_pool_open_disks(pool, paths, fds, 1, 0), EEXIST);
		REQUIRE(fskit_test_disk_write_requests() == writes);
		sector[0] = 0;
		REQUIRE(pwrite(fds[3], sector, sizeof (sector), offsets[i]) ==
		    sizeof (sector));
	}
}

static void
verify_payload(void)
{
	static unsigned char found[sizeof (payload)];
	uint64_t root, obj;
	size_t count;

	CHECK(zfs_fskit_root_obj(pool, &root), 0);
	CHECK(zfs_fskit_lookup(pool, root, "payload", &obj), 0);
	CHECK(zfs_fskit_read(pool, obj, 11, sizeof (found), found, &count), 0);
	REQUIRE(count == sizeof (found));
	REQUIRE(memcmp(found, payload, sizeof (payload)) == 0);
}

static void
write_payload(void)
{
	uint64_t root, obj;
	size_t count;

	CHECK(zfs_fskit_root_obj(pool, &root), 0);
	CHECK(zfs_fskit_create(pool, root, "payload", S_IFREG | 0600,
	    getuid(), getgid(), &obj), 0);
	CHECK(zfs_fskit_write(pool, obj, 11, sizeof (payload), payload, &count), 0);
	REQUIRE(count == sizeof (payload));
	CHECK(zfs_fskit_sync(pool), 0);
}

static void
verify_readonly(void)
{
	uint64_t root, obj;
	size_t count;

	verify_payload();
	CHECK(fskit_pool_snapshot(pool, "reject"), EROFS);
	CHECK(fskit_pool_scrub(pool), EROFS);
	CHECK(zfs_fskit_root_obj(pool, &root), 0);
	CHECK(zfs_fskit_lookup(pool, root, "payload", &obj), 0);
	CHECK(zfs_fskit_write(pool, obj, 0, sizeof (payload), payload, &count),
	    EROFS);
	CHECK(zfs_fskit_create(pool, root, "reject", S_IFREG | 0600,
	    getuid(), getgid(), &obj), EROFS);
}

static int
suspend_export(const char *directory, bool file_backed)
{
	int dirfd = open_test_directory(directory);
	const char *paths[FSKIT_TEST_DISKS];
	char absolute[FSKIT_TEST_DISKS][MAXPATHLEN];
	int fds[FSKIT_TEST_DISKS];
	for (size_t i = 0; i < FSKIT_TEST_DISKS; i++) {
		const char *image = file_backed ? file_images[i] : images[i];
		fds[i] = openat(dirfd, image, O_RDWR | O_NOFOLLOW | O_CLOEXEC);
		REQUIRE(fds[i] >= 0);
		if (file_backed) {
			REQUIRE(fcntl(fds[i], F_GETPATH, absolute[i]) == 0);
			paths[i] = absolute[i];
		} else {
			register_simulated_disk(i, fds[i]);
			paths[i] = fskit_test_disk_path(i);
		}
	}
	REQUIRE(close(dirfd) == 0);
	CHECK(fskit_pool_init(), 0);
	if (file_backed) {
		CHECK(fskit_pool_import(pool, paths), 0);
		CHECK(fskit_test_file_fail_flush(fds[0]), 0);
	} else {
		CHECK(fskit_pool_open_disks(pool, paths, fds, 0, 0), 0);
		fskit_test_disk_fail_flush(0);
	}
	verify_payload();
	uint64_t root, obj;
	CHECK(zfs_fskit_root_obj(pool, &root), 0);
	CHECK(zfs_fskit_create(pool, root, "unsynced", S_IFREG | 0600,
	    getuid(), getgid(), &obj), 0);
	int error = zfs_fskit_sync(pool);
	REQUIRE(error == ESHUTDOWN || error == EIO);
	CHECK(fskit_pool_export(pool), ESHUTDOWN);
	/* An unexported worker terminates without unloading the suspended SPA. */
	_exit(EXIT_SUCCESS);
}

static void
start_suspended_export(char *executable, char *directory, bool file_backed)
{
	char raw_option[] = "--suspend-export";
	char file_option[] = "--suspend-file-export";
	char *option = file_backed ? file_option : raw_option;
	char *args[] = { executable, option, directory, (char *)pool, NULL };
	pid_t child, waited;
	int status;
	CHECK(posix_spawnp(&child, executable, NULL, NULL, args, environ), 0);
	do {
		waited = waitpid(child, &status, 0);
	} while (waited == -1 && errno == EINTR);
	REQUIRE(waited == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);
}

static void
check_suspended_export(char *executable, char *directory,
    const char *const paths[FSKIT_TEST_DISKS], uint64_t guid)
{
	start_suspended_export(executable, directory, false);
	int dirfd = open_test_directory(directory);
	int fds[FSKIT_TEST_DISKS];
	for (size_t i = 0; i < FSKIT_TEST_DISKS; i++) {
		fds[i] = openat(dirfd, images[i], O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
		REQUIRE(fds[i] >= 0);
	}
	REQUIRE(close(dirfd) == 0);
	uint64_t writes = fskit_test_disk_write_requests();
	CHECK(fskit_pool_open_disks_readonly_checked(pool, paths, fds, guid), 0);
	verify_readonly();
	CHECK(fskit_pool_export(pool), 0);
	REQUIRE(fskit_test_disk_write_requests() == writes);
	for (size_t i = 0; i < FSKIT_TEST_DISKS; i++)
		REQUIRE(close(fds[i]) == 0);
	puts("Suspended export refused. A read-only recovery preserved the synced payload.");
}

static void
check_file_flush_failure(char *executable, char *directory, int dirfd)
{
	char absolute[FSKIT_TEST_DISKS][MAXPATHLEN];
	const char *paths[FSKIT_TEST_DISKS];
	for (size_t i = 0; i < FSKIT_TEST_DISKS; i++) {
		int fd = openat(dirfd, file_images[i], O_CREAT | O_EXCL | O_RDWR |
		    O_NOFOLLOW | O_CLOEXEC, 0600);
		REQUIRE(fd >= 0);
		REQUIRE(ftruncate(fd, image_size) == 0);
		REQUIRE(fcntl(fd, F_GETPATH, absolute[i]) == 0);
		REQUIRE(close(fd) == 0);
		paths[i] = absolute[i];
	}
	CHECK(fskit_pool_create(pool, paths), 0);
	write_payload();
	CHECK(fskit_pool_export(pool), 0);
	start_suspended_export(executable, directory, true);
	CHECK(fskit_pool_import_readonly(pool, paths), 0);
	verify_readonly();
	CHECK(fskit_pool_export(pool), 0);
	for (size_t i = 0; i < FSKIT_TEST_DISKS; i++)
		REQUIRE(unlinkat(dirfd, file_images[i], 0) == 0);
	puts("File leaf fsync EIO failed sync and export. The synced payload survived.");
}

static void
check_degraded(const char *const paths[FSKIT_TEST_DISKS],
    const int fds[FSKIT_TEST_DISKS], uint64_t guid, uint64_t wrong_guid)
{
	const size_t order[] = { 2, 0, 3, 1 };
	uint64_t writes = fskit_test_disk_write_requests();

	for (size_t missing = 0; missing < FSKIT_TEST_DISKS; missing++) {
		const char *partial[FSKIT_TEST_DISKS];
		int partial_fds[FSKIT_TEST_DISKS];
		for (size_t i = 0; i < FSKIT_TEST_DISKS; i++) {
			size_t slot = order[i];
			partial[i] = slot == missing ? NULL : paths[slot];
			partial_fds[i] = slot == missing ? -1 : fds[slot];
		}

		uint64_t reads = fskit_test_disk_read_requests(missing);
		CHECK(fskit_pool_open_disks_readonly_checked(pool, partial,
		    partial_fds, wrong_guid), EPERM);
		CHECK(fskit_pool_open_disks_readonly_checked(pool, partial,
		    partial_fds, guid), 0);
		check_status(paths, missing);
		verify_readonly();
		CHECK(fskit_pool_export(pool), 0);
		REQUIRE(fskit_test_disk_read_requests(missing) == reads);
		REQUIRE(fskit_test_disk_write_requests() == writes);
	}
}

static nvlist_t *
read_label_config(int fd, off_t offset, vdev_phys_t *phys, uint64_t expected_state)
{
	REQUIRE(pread(fd, phys, sizeof (*phys), offset) == sizeof (*phys));
	nvlist_t *label;
	CHECK(nvlist_unpack(phys->vp_nvlist, sizeof (phys->vp_nvlist), &label, 0), 0);
	uint64_t state, txg;
	CHECK(nvlist_lookup_uint64(label, ZPOOL_CONFIG_POOL_STATE, &state), 0);
	CHECK(nvlist_lookup_uint64(label, ZPOOL_CONFIG_POOL_TXG, &txg), 0);
	REQUIRE(state == expected_state && txg != 0);
	return (label);
}

static void
read_label(int fd, off_t offset, vdev_phys_t *phys, uint64_t expected_state)
{
	nvlist_free(read_label_config(fd, offset, phys, expected_state));
}

static void
check_renamed_labels(const char *name, const int fds[FSKIT_TEST_DISKS],
    uint64_t guid, off_t first_member_size)
{
	vdev_phys_t phys;
	for (size_t member = 0; member < FSKIT_TEST_DISKS; member++) {
		uint64_t size = P2ALIGN_TYPED(member == 0 ? first_member_size :
		    image_size, sizeof (vdev_label_t), uint64_t);
		for (int slot = 0; slot < VDEV_LABELS; slot++) {
			off_t offset = vdev_label_offset(size, slot,
			    offsetof(vdev_label_t, vl_vdev_phys));
			nvlist_t *label = read_label_config(fds[member], offset,
			    &phys, POOL_STATE_EXPORTED);
			const char *found_name;
			uint64_t found_guid;
			CHECK(nvlist_lookup_string(label, ZPOOL_CONFIG_POOL_NAME,
			    &found_name), 0);
			CHECK(nvlist_lookup_uint64(label, ZPOOL_CONFIG_POOL_GUID,
			    &found_guid), 0);
			REQUIRE(strcmp(found_name, name) == 0 && found_guid == guid);
			nvlist_free(label);
		}
	}
}

static void
check_destroy_requires_export(const char *const paths[FSKIT_TEST_DISKS],
    const int fds[FSKIT_TEST_DISKS], uint64_t guid)
{
	/* The first descriptor is the replacement fixture. Restore a real
	 * ACTIVE label at its original offset after exporting the pool. */
	const off_t offset = offsetof(vdev_label_t, vl_vdev_phys);
	vdev_phys_t active, exported;
	read_label(fds[0], offset, &active, POOL_STATE_ACTIVE);
	CHECK(fskit_pool_export(pool), 0);
	read_label(fds[0], offset, &exported, POOL_STATE_EXPORTED);

	REQUIRE(pwrite(fds[0], &active, sizeof (active), offset) == sizeof (active));
	uint64_t writes = fskit_test_disk_write_requests();
	CHECK(fskit_pool_destroy_disks(pool, paths, fds, guid), EBUSY);
	REQUIRE(fskit_test_disk_write_requests() == writes);
	REQUIRE(pwrite(fds[0], &exported, sizeof (exported), offset) ==
	    sizeof (exported));

	/* Simulate a label change after the initial read-only verification. */
	fskit_test_disk_write_at_flush(FSKIT_TEST_DISKS, &active, sizeof (active),
	    offset);
	writes = fskit_test_disk_write_requests();
	CHECK(fskit_pool_destroy_disks(pool, paths, fds, guid), EBUSY);
	REQUIRE(fskit_test_disk_write_requests() == writes);
	read_label(fds[0], offset, &active, POOL_STATE_ACTIVE);
	REQUIRE(pwrite(fds[0], &exported, sizeof (exported), offset) ==
	    sizeof (exported));
}

static void
read_replacing_label(int fd, off_t offset, vdev_phys_t *phys, uint64_t guid,
    size_t missing)
{
	nvlist_t *label = read_label_config(fd, offset, phys, POOL_STATE_ACTIVE);
	nvlist_t *top, **leaves, **children;
	uint64_t found_guid;
	uint_t count;
	const char *type, *path;

	CHECK(nvlist_lookup_uint64(label, ZPOOL_CONFIG_POOL_GUID, &found_guid), 0);
	REQUIRE(found_guid == guid);
	CHECK(nvlist_lookup_nvlist(label, ZPOOL_CONFIG_VDEV_TREE, &top), 0);
	CHECK(nvlist_lookup_nvlist_array(top, ZPOOL_CONFIG_CHILDREN, &leaves,
	    &count), 0);
	REQUIRE(count == FSKIT_TEST_DISKS);
	CHECK(nvlist_lookup_string(leaves[missing], ZPOOL_CONFIG_TYPE, &type), 0);
	REQUIRE(strcmp(type, VDEV_TYPE_REPLACING) == 0);
	CHECK(nvlist_lookup_nvlist_array(leaves[missing], ZPOOL_CONFIG_CHILDREN,
	    &children, &count), 0);
	REQUIRE(count == 2);
	CHECK(nvlist_lookup_string(children[1], ZPOOL_CONFIG_PATH, &path), 0);
	REQUIRE(strcmp(path, fskit_test_disk_path(FSKIT_TEST_DISKS)) == 0);
	nvlist_free(label);
}

static uint64_t
completed_scrub_txg(void)
{
	spa_t *spa;
	pool_scan_stat_t scan;
	CHECK(spa_open(pool, &spa, FTAG), 0);
	CHECK(spa_scan_get_stats(spa, &scan), 0);
	uint64_t txg = spa_get_last_scrubbed_txg(spa);
	spa_close(spa, FTAG);
	REQUIRE(scan.pss_func == POOL_SCAN_SCRUB && scan.pss_state == DSS_FINISHED &&
	    scan.pss_errors == 0 && txg != 0);
	return (txg);
}

static int
interrupt_rebuild(const char *directory, const char *guid_arg)
{
	char *end;
	errno = 0;
	uint64_t guid = strtoull(guid_arg, &end, 10);
	REQUIRE(errno == 0 && *end == '\0' && guid != 0);
	int dirfd = open_test_directory(directory);
	const char *paths[FSKIT_TEST_DISKS];
	int fds[FSKIT_TEST_DISKS];
	fskit_test_disk_renumber();
	for (size_t i = 0; i < FSKIT_TEST_DISKS; i++) {
		size_t slot = rebuild_order[i];
		const char *image = slot == FSKIT_TEST_DISKS ? replacement_image :
		    images[slot];
		fds[i] = openat(dirfd, image, O_RDWR | O_NOFOLLOW | O_CLOEXEC);
		REQUIRE(fds[i] >= 0);
		register_simulated_disk(slot, fds[i]);
		paths[i] = fskit_test_disk_path(slot);
	}
	REQUIRE(close(dirfd) == 0);
	CHECK(fskit_pool_init(), 0);
	/* The rebuild is the only writer of these already synced payload bytes. */
	fskit_test_disk_interrupt_on_write(FSKIT_TEST_DISKS, payload, 32);
	CHECK(fskit_pool_rebuild_disks(pool, paths, fds, 0, guid, image_size), 0);
	fputs("Rebuild completed without reaching the interruption point.\n", stderr);
	return (1);
}

static void
start_interrupted_rebuild(char *executable, char *directory, uint64_t guid)
{
	char guid_arg[32];
	int length = snprintf(guid_arg, sizeof (guid_arg), "%" PRIu64, guid);
	REQUIRE(length > 0 && (size_t)length < sizeof (guid_arg));
	char mode[] = "--interrupt-rebuild";
	char *args[] = { executable, mode, directory,
	    (char *)pool, guid_arg, NULL };
	pid_t child, waited;
	int status;
	CHECK(posix_spawnp(&child, executable, NULL, NULL, args, environ), 0);
	do {
		waited = waitpid(child, &status, 0);
	} while (waited == -1 && errno == EINTR);
	REQUIRE(waited == child && WIFEXITED(status) &&
	    WEXITSTATUS(status) == FSKIT_TEST_REBUILD_INTERRUPTED);
}

static void
check_maintenance(const char *const paths[FSKIT_TEST_DISKS],
    const int fds[FSKIT_TEST_DISKS], int dirfd, uint64_t guid, char *executable,
    char *directory)
{
	const unsigned int target = 0;
	const size_t missing = 1;
	const char *candidate = fskit_test_disk_path(FSKIT_TEST_DISKS);
	const char *reordered[] = { candidate, paths[2], paths[0], paths[3] };
	const char *rebuilt[] = { paths[0], candidate, paths[2], paths[3] };
	const char *gap[] = { NULL, paths[2], paths[0], paths[3] };
	/* A larger partition with a partial ZFS label alignment unit at its end. */
	const off_t replacement_size = image_size + (1024 * 1024) + FSKIT_TEST_SECTOR_BYTES;
	int replacement = openat(dirfd, replacement_image, O_CREAT | O_EXCL | O_RDWR |
	    O_NOFOLLOW | O_CLOEXEC, 0600);
	REQUIRE(replacement >= 0);
	REQUIRE(ftruncate(replacement, replacement_size) == 0);
	CHECK(fskit_test_disk_register(FSKIT_TEST_DISKS, replacement), 0);
	int plan_fd = openat(dirfd, replacement_image, O_RDONLY | O_NOFOLLOW |
	    O_CLOEXEC);
	REQUIRE(plan_fd >= 0);
	int plan[] = { plan_fd, fds[2], fds[0], fds[3] };
	uint64_t reads = fskit_test_disk_read_requests(missing);
	uint64_t writes = fskit_test_disk_write_requests();
	uint64_t wrong_guid = guid == 1 ? 2 : 1;

	CHECK(fskit_pool_check_rebuild_disks(pool, reordered, plan, target,
	    guid, image_size), 0);
	CHECK(fskit_pool_check_rebuild_disks(pool, reordered, plan, FSKIT_TEST_DISKS,
	    guid, image_size), EINVAL);
	CHECK(fskit_pool_check_rebuild_disks(pool, reordered, plan, target,
	    wrong_guid, image_size), EPERM);
	CHECK(fskit_pool_rebuild_disks(pool, reordered, plan, target,
	    guid, image_size), EACCES);
	REQUIRE(fskit_test_disk_write_requests() == writes);

	int pinned[] = { replacement, -1, -1, -1 };
	for (size_t i = 1; i < FSKIT_TEST_DISKS; i++) {
		pinned[i] = openat(dirfd, images[rebuild_order[i]], O_RDWR |
		    O_NOFOLLOW | O_CLOEXEC);
		REQUIRE(pinned[i] >= 0);
	}
	int mismatched[] = { pinned[1], pinned[1], pinned[2], pinned[3] };
	CHECK(fskit_pool_rebuild_disks(pool, reordered, pinned, target,
	    wrong_guid, image_size), EPERM);
	CHECK(fskit_pool_rebuild_disks(pool, reordered, mismatched, target,
	    guid, image_size), EPERM);
	CHECK(fskit_pool_rebuild_disks(pool, reordered, pinned, target,
	    guid, replacement_size + FSKIT_TEST_SECTOR_BYTES), EOVERFLOW);
	CHECK(fskit_pool_destroy_disks(pool, gap, pinned, guid), EINVAL);
	CHECK(fskit_pool_destroy_disks(pool, reordered, mismatched, guid), EPERM);
	CHECK(fskit_pool_destroy_disks(pool, reordered, pinned, guid), ENOENT);
	REQUIRE(fskit_test_disk_write_requests() == writes);

	unsigned char sector[FSKIT_TEST_SECTOR_BYTES] = { 1 };
	const off_t offset = replacement_size - sizeof (sector);
	REQUIRE(pwrite(replacement, sector, sizeof (sector), offset) == sizeof (sector));
	writes = fskit_test_disk_write_requests();
	CHECK(fskit_pool_rebuild_disks(pool, reordered, pinned, target,
	    guid, image_size), EEXIST);
	REQUIRE(fskit_test_disk_write_requests() == writes);
	sector[0] = 0;
	REQUIRE(pwrite(replacement, sector, sizeof (sector), offset) == sizeof (sector));

	/* Change the candidate after the read-only export and before native attach. */
	fskit_test_disk_dirty_at_flush(FSKIT_TEST_DISKS);
	CHECK(fskit_pool_rebuild_disks(pool, reordered, pinned, target,
	    guid, image_size), EEXIST);
	uint64_t open_guid;
	CHECK(fskit_pool_guid(pool, &open_guid), ENOENT);
	REQUIRE(pwrite(replacement, sector, sizeof (sector), 0) == sizeof (sector));

	static struct {
		off_t offset;
		vdev_phys_t phys;
	} replacing_labels[FSKIT_TEST_DISKS][VDEV_LABELS / 2];
	if (mode != REGULAR) {
		static vdev_phys_t prior[VDEV_LABELS], current[VDEV_LABELS];
		off_t offsets[VDEV_LABELS];
		for (int i = 0; i < VDEV_LABELS; i++) {
			offsets[i] = vdev_label_offset(image_size, i,
			    offsetof(vdev_label_t, vl_vdev_phys));
			REQUIRE(pread(pinned[1], &prior[i], sizeof (prior[i]),
			    offsets[i]) == sizeof (prior[i]));
		}
		start_interrupted_rebuild(executable, directory, guid);
		read_replacing_label(fds[0], offsets[0], &current[0], guid, missing);
		read_replacing_label(replacement, offsets[0], &current[0], guid,
		    missing);
		fputs("Interrupted RAIDZ1 resilver after writing reconstructed payload.\n",
		    stderr);
		if (mode == MIXED) {
			for (size_t member = 0; member < FSKIT_TEST_DISKS; member++) {
				uint64_t size = P2ALIGN_TYPED(member == target ?
				    replacement_size : image_size, sizeof (vdev_label_t),
				    uint64_t);
				for (int slot = 1; slot < VDEV_LABELS; slot += 2) {
					int index = slot / 2;
					off_t label_offset = vdev_label_offset(size, slot,
					    offsetof(vdev_label_t, vl_vdev_phys));
					replacing_labels[member][index].offset = label_offset;
					read_replacing_label(pinned[member], label_offset,
					    &replacing_labels[member][index].phys, guid, missing);
				}
			}
			/* Without any matching transition on a survivor, stop before writes. */
			for (int i = 0; i < VDEV_LABELS; i++) {
				REQUIRE(pread(pinned[1], &current[i], sizeof (current[i]),
				    offsets[i]) == sizeof (current[i]));
				REQUIRE(pwrite(pinned[1], &prior[i], sizeof (prior[i]),
				    offsets[i]) == sizeof (prior[i]));
			}
			writes = fskit_test_disk_write_requests();
			CHECK(fskit_pool_rebuild_disks(pool, reordered, pinned, target,
			    guid, image_size), EINVAL);
			REQUIRE(fskit_test_disk_write_requests() == writes);
			/* Restore the even labels, as after the attach uberblock commit. */
			for (int i = 0; i < VDEV_LABELS; i += 2)
				REQUIRE(pwrite(pinned[1], &current[i], sizeof (current[i]),
				    offsets[i]) == sizeof (current[i]));
		}
		writes = fskit_test_disk_write_requests();
		CHECK(fskit_pool_check_rebuild_disks(pool, reordered, plan, target,
		    guid, image_size), 0);
		CHECK(fskit_pool_check_rebuild_disks(pool, reordered, plan, target,
		    wrong_guid, image_size), EPERM);
		CHECK(fskit_pool_check_rebuild_disks(pool, reordered, plan, 1,
		    guid, image_size), EPERM);
		CHECK(fskit_pool_rebuild_disks(pool, reordered, pinned, 1,
		    guid, image_size), EPERM);
		CHECK(fskit_pool_rebuild_disks(pool, reordered, pinned, target,
		    wrong_guid, image_size), EPERM);
		CHECK(fskit_pool_rebuild_disks(pool, reordered, pinned, target,
		    guid, replacement_size + FSKIT_TEST_SECTOR_BYTES), EOVERFLOW);
		CHECK(fskit_pool_open_disks(pool, reordered, plan, 0, 1), EINVAL);
		REQUIRE(fskit_test_disk_write_requests() == writes);
	}
	writes = fskit_test_disk_write_requests();
	CHECK(fskit_pool_rebuild_disks(pool, reordered, pinned, target,
	    guid, image_size), 0);
	REQUIRE(fskit_test_disk_write_requests() > writes);
	REQUIRE(fskit_test_disk_read_requests(missing) == reads);
	CHECK(fskit_pool_open_disks(pool, reordered, plan, 0, 1), 0);
	CHECK(fskit_pool_guid(pool, &open_guid), 0);
	REQUIRE(open_guid == guid);
	check_status(rebuilt, FSKIT_TEST_DISKS);
	verify_payload();
	uint64_t scrub_txg = mode == MIXED ? completed_scrub_txg() : 0;
	CHECK(fskit_pool_export(pool), 0);
	if (mode == MIXED) {
		/* Keep the final even labels and uberblocks, as after detach commits. */
		for (size_t member = 0; member < FSKIT_TEST_DISKS; member++) {
			for (size_t label = 0; label < VDEV_LABELS / 2; label++) {
				const vdev_phys_t *phys = &replacing_labels[member][label].phys;
				REQUIRE(pwrite(pinned[member], phys, sizeof (*phys),
				    replacing_labels[member][label].offset) == sizeof (*phys));
			}
		}

		writes = fskit_test_disk_write_requests();
		CHECK(fskit_pool_check_rebuild_disks(pool, reordered, plan, target,
		    guid, image_size), 0);
		CHECK(fskit_pool_check_rebuild_disks(pool, reordered, plan, target,
		    wrong_guid, image_size), EPERM);
		CHECK(fskit_pool_check_rebuild_disks(pool, reordered, plan, 1,
		    guid, image_size), EPERM);
		CHECK(fskit_pool_rebuild_disks(pool, reordered, pinned, target,
		    wrong_guid, image_size), EPERM);
		CHECK(fskit_pool_rebuild_disks(pool, reordered, pinned, 1,
		    guid, image_size), EPERM);
		REQUIRE(fskit_test_disk_write_requests() == writes);
		CHECK(fskit_pool_rebuild_disks(pool, reordered, pinned, target,
		    guid, image_size), 0);
		REQUIRE(fskit_test_disk_write_requests() > writes);
		REQUIRE(fskit_test_disk_read_requests(missing) == reads);
		CHECK(fskit_pool_open_disks(pool, reordered, plan, 0, 1), 0);
		check_status(rebuilt, FSKIT_TEST_DISKS);
		REQUIRE(completed_scrub_txg() > scrub_txg);
		verify_payload();
		CHECK(fskit_pool_export(pool), 0);
	}
	REQUIRE(close(plan_fd) == 0);
	CHECK(fskit_pool_open_disks(pool, reordered, pinned, 0, 0), 0);
	check_status(rebuilt, FSKIT_TEST_DISKS);
	verify_payload();
	const char *old_name = pool;
	const char *new_name = "fskit_renamed";
	writes = fskit_test_disk_write_requests();
	CHECK(fskit_pool_rename_disks(old_name, reordered, pinned, guid,
	    new_name), EBUSY);
	REQUIRE(fskit_test_disk_write_requests() == writes);
	check_destroy_requires_export(reordered, pinned, guid);

	writes = fskit_test_disk_write_requests();
	CHECK(fskit_pool_rename_disks(old_name, reordered, pinned, wrong_guid,
	    new_name), EPERM);
	check_renamed_labels(old_name, pinned, guid, replacement_size);
	REQUIRE(fskit_test_disk_write_requests() == writes);
	CHECK(fskit_pool_rename_disks(old_name, reordered, pinned, guid,
	    new_name), 0);
	REQUIRE(fskit_test_disk_write_requests() > writes);
	writes = fskit_test_disk_write_requests();
	check_renamed_labels(new_name, pinned, guid, replacement_size);
	CHECK(fskit_pool_rename_disks(old_name, reordered, pinned, guid,
	    new_name), EPERM);
	int read_only[FSKIT_TEST_DISKS];
	for (size_t i = 0; i < FSKIT_TEST_DISKS; i++) {
		const char *image = i == target ? replacement_image :
		    images[rebuild_order[i]];
		read_only[i] = openat(dirfd, image, O_RDONLY | O_NOFOLLOW |
		    O_CLOEXEC);
		REQUIRE(read_only[i] >= 0);
	}
	CHECK(fskit_pool_open_disks(old_name, reordered, read_only, 0, 1), EPERM);
	pool = new_name;
	CHECK(fskit_pool_open_disks(pool, reordered, read_only, 0, 1), 0);
	CHECK(fskit_pool_guid(pool, &open_guid), 0);
	REQUIRE(open_guid == guid);
	check_status(rebuilt, FSKIT_TEST_DISKS);
	verify_readonly();
	CHECK(fskit_pool_export(pool), 0);
	for (size_t i = 0; i < FSKIT_TEST_DISKS; i++)
		REQUIRE(close(read_only[i]) == 0);
	REQUIRE(fskit_test_disk_write_requests() == writes);
	puts("FSKit offline rename preserved the GUID and payload on private file-backed disks.");

	CHECK(fskit_pool_destroy_disks(pool, reordered, pinned, wrong_guid), EPERM);
	REQUIRE(fskit_test_disk_write_requests() == writes);
	CHECK(fskit_pool_destroy_disks(pool, reordered, pinned, guid), 0);
	REQUIRE(fskit_test_disk_write_requests() > writes);
	CHECK(fskit_pool_open_disks(pool, reordered, pinned, 0, 0), EINVAL);
	for (size_t i = 0; i < FSKIT_TEST_DISKS; i++)
		REQUIRE(close(pinned[i]) == 0);
}

int
main(int argc, char **argv)
{
	/* Include the same marker in every data sector. The rest must not
	 * collapse to a tiny compressed block that skips the missing column. */
	uint32_t n = 0x31c15aff;
	for (size_t i = 0; i < sizeof (payload); i++) {
		n ^= n << 13;
		n ^= n >> 17;
		n ^= n << 5;
		payload[i] = (i % 1024 < 32) ? (i % 1024 + 1) : (unsigned char)n;
	}
	if (argc == 5 && strcmp(argv[1], "--interrupt-rebuild") == 0) {
		pool = argv[3];
		return (interrupt_rebuild(argv[2], argv[4]));
	}
	if (argc == 4 && (strcmp(argv[1], "--suspend-export") == 0 ||
	    strcmp(argv[1], "--suspend-file-export") == 0)) {
		pool = argv[3];
		alarm(15);
		return (suspend_export(argv[2], strcmp(argv[1], "--suspend-file-export") == 0));
	}
	if (argc == 3 && strcmp(argv[2], "regular") == 0) {
		mode = REGULAR;
	} else if (argc == 3 && strcmp(argv[2], "mixed") == 0) {
		mode = MIXED;
	} else if (argc != 2) {
		fprintf(stderr, "usage: %s EMPTY_PRIVATE_TEST_DIRECTORY [regular|mixed]\n",
		    argv[0]);
		return (2);
	}

	int dirfd = open_test_directory(argv[1]);
	char pool_name[64];
	int length = snprintf(pool_name, sizeof (pool_name), "fskit_disk_test_%ld",
	    (long)getpid());
	REQUIRE(length > 0 && (size_t)length < sizeof (pool_name));
	pool = pool_name;

	const char *paths[FSKIT_TEST_DISKS];
	int fds[FSKIT_TEST_DISKS];
	for (size_t i = 0; i < FSKIT_TEST_DISKS; i++) {
		fds[i] = openat(dirfd, images[i], O_CREAT | O_EXCL | O_RDWR |
		    O_NOFOLLOW | O_CLOEXEC, 0600);
		REQUIRE(fds[i] >= 0);
		REQUIRE(ftruncate(fds[i], image_size) == 0);
		register_simulated_disk(i, fds[i]);
		paths[i] = fskit_test_disk_path(i);
	}

	CHECK(fskit_pool_init(), 0);
	check_admission(paths, fds, dirfd);
	CHECK(fskit_pool_open_disks(pool, paths, fds, 1, 0), 0);
	uint64_t guid;
	CHECK(fskit_pool_guid(pool, &guid), 0);
	check_status(paths, FSKIT_TEST_DISKS);
	write_payload();
	CHECK(fskit_pool_snapshot(pool, "ready"), 0);
	CHECK(fskit_pool_scrub(pool), 0);
	/* A retry must be able to join an active verification scrub. */
	CHECK(fskit_pool_scrub(pool), 0);
	CHECK(fskit_pool_wait(pool, ZPOOL_WAIT_SCRUB), 0);
	CHECK(fskit_pool_replace(pool, paths[0], paths[1]), ENOTSUP);
	CHECK(fskit_pool_export(pool), 0);
	if (mode == REGULAR) {
		check_suspended_export(argv[0], argv[1], paths, guid);
		check_file_flush_failure(argv[0], argv[1], dirfd);
	}
	CHECK(fskit_pool_open_disks(pool, paths, fds, 1, 0), EEXIST);

	fskit_test_disk_renumber();
	CHECK(fskit_pool_open_disks(pool, paths, fds, 0, 0), ENOENT);
	for (size_t i = 0; i < FSKIT_TEST_DISKS; i++)
		paths[i] = fskit_test_disk_path(i);
	const char *reordered[] = { paths[2], paths[1], paths[3], paths[0] };
	int reordered_fds[] = { fds[2], fds[1], fds[3], fds[0] };
	uint64_t wrong_guid = guid == 1 ? 2 : 1;
	uint64_t before_wrong_guid = fskit_test_disk_write_requests();
	CHECK(fskit_pool_open_disks_checked(pool, reordered, reordered_fds,
	    wrong_guid, 0), EPERM);
	CHECK(fskit_pool_open_disks_checked(pool, reordered, reordered_fds,
	    wrong_guid, 1), EPERM);
	REQUIRE(fskit_test_disk_write_requests() == before_wrong_guid);
	CHECK(fskit_pool_open_disks_checked(pool, reordered, reordered_fds,
	    guid, 1), 0);
	check_status(paths, FSKIT_TEST_DISKS);
	verify_payload();
	CHECK(fskit_pool_export(pool), 0);
	CHECK(fskit_pool_open_disks(pool, paths, fds, 0, 1), EACCES);

	for (size_t i = 0; i < FSKIT_TEST_DISKS; i++) {
		REQUIRE(close(fds[i]) == 0);
		fds[i] = openat(dirfd, images[i], O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
		REQUIRE(fds[i] >= 0);
	}
	CHECK(fskit_pool_open_disks(pool, paths, fds, 0, 0), EACCES);
	uint64_t writes = fskit_test_disk_write_requests();
	CHECK(fskit_pool_open_disks_readonly_checked(pool, paths, fds,
	    wrong_guid), EPERM);
	CHECK(fskit_pool_open_disks(pool, paths, fds, 0, 1), 0);
	check_status(paths, FSKIT_TEST_DISKS);
	verify_readonly();
	CHECK(fskit_pool_export(pool), 0);
	REQUIRE(fskit_test_disk_write_requests() == writes);
	check_degraded(paths, fds, guid, wrong_guid);
	check_maintenance(paths, fds, dirfd, guid, argv[0], argv[1]);
	fskit_pool_fini();

	for (size_t i = 0; i < FSKIT_TEST_DISKS; i++)
		REQUIRE(close(fds[i]) == 0);
	REQUIRE(close(dirfd) == 0);
	puts("FSKit pinned raw RAIDZ1 pool passed on simulated 4 KiB devices.");
	return (0);
}
