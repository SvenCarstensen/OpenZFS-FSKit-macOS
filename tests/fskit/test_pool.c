/* SPDX-License-Identifier: CDDL-1.0 */

#define	FSKIT_NO_POSIX_WRAPPER
#include <sys/zfs_context.h>
#include <sys/dsl_prop.h>
#include <sys/spa.h>
#include <sys/vdev_impl.h>
#include <sys/wait.h>
#include <sys/zio_compress.h>

#include <spawn.h>

#include "fskit_pool.h"
#include "zfs_fskit.h"

static const char pool[] = "fskit_pool_test";
static const char snapshot[] = "before-replace";
static const char payload_file[] = "parity-payload";
static char images[FSKIT_POOL_VDEVS + 1][MAXPATHLEN];
static unsigned char expected_payload[512 * 1024];

extern char **environ;

#define	REQUIRE(ok) do { \
	if (!(ok)) { \
		fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #ok); \
		exit(1); \
	} \
} while (0)

#define	EXPECT(call, expected) do { \
	int result = (call); \
	if (result != (expected)) { \
		fprintf(stderr, "%s:%d: %s got %d (%s), expected %d\n", \
		    __FILE__, __LINE__, #call, result, strerror(result), \
		    (expected)); \
		exit(1); \
	} \
} while (0)

static void
check_root(void)
{
	zfs_item_attrs_t attr;
	uint64_t root;
	EXPECT(zfs_fskit_root_obj(pool, &root), 0);
	EXPECT(zfs_fskit_getattr(pool, root, &attr), 0);
	REQUIRE(S_ISDIR(attr.mode));
	REQUIRE(attr.nlink == 2);
}

static void
check_status(const char *const paths[FSKIT_POOL_VDEVS],
    pool_scan_func_t expected_scan)
{
	nvlist_t *status, *tree, **children, **leaves;
	uint_t nchildren, nleaves, nstats;
	uint64_t *stats;

	EXPECT(fskit_pool_status(pool, &status), 0);
	REQUIRE(strcmp(fnvlist_lookup_string(status, ZPOOL_CONFIG_COMMENT),
	    "openzfs-fskit-lab-v1") == 0);
	EXPECT(nvlist_lookup_nvlist(status, ZPOOL_CONFIG_VDEV_TREE, &tree), 0);
	EXPECT(nvlist_lookup_nvlist_array(tree, ZPOOL_CONFIG_CHILDREN,
	    &children, &nchildren), 0);
	REQUIRE(nchildren == 1);

	REQUIRE(strcmp(fnvlist_lookup_string(children[0], ZPOOL_CONFIG_TYPE),
	    VDEV_TYPE_RAIDZ) == 0);
	REQUIRE(fnvlist_lookup_uint64(children[0], ZPOOL_CONFIG_NPARITY) == 1);
	EXPECT(nvlist_lookup_nvlist_array(children[0], ZPOOL_CONFIG_CHILDREN,
	    &leaves, &nleaves), 0);
	REQUIRE(nleaves == FSKIT_POOL_VDEVS);

	for (size_t i = 0; i < FSKIT_POOL_VDEVS; i++) {
		const char *path = fnvlist_lookup_string(leaves[i],
		    ZPOOL_CONFIG_PATH);
		boolean_t found = B_FALSE;

		for (size_t j = 0; j < FSKIT_POOL_VDEVS; j++)
			found |= strcmp(path, paths[j]) == 0;
		REQUIRE(found);
		REQUIRE(strcmp(fnvlist_lookup_string(leaves[i],
		    ZPOOL_CONFIG_TYPE), VDEV_TYPE_FILE) == 0);
		EXPECT(nvlist_lookup_uint64_array(leaves[i], ZPOOL_CONFIG_VDEV_STATS,
		    &stats, &nstats), 0);
		REQUIRE(nstats > offsetof(vdev_stat_t, vs_state) /
		    sizeof (uint64_t));
		REQUIRE(((const vdev_stat_t *)stats)->vs_state ==
		    VDEV_STATE_HEALTHY);
	}

	if (expected_scan != POOL_SCAN_NONE) {
		EXPECT(nvlist_lookup_uint64_array(tree, ZPOOL_CONFIG_SCAN_STATS,
		    &stats, &nstats), 0);
		REQUIRE(nstats >= sizeof (pool_scan_stat_t) / sizeof (uint64_t));
		const pool_scan_stat_t *scan = (const pool_scan_stat_t *)stats;
		REQUIRE(scan->pss_func == expected_scan);
		REQUIRE(scan->pss_state == DSS_FINISHED);
		REQUIRE(scan->pss_errors == 0);
	}
	nvlist_free(status);
}

static void
check_snapshot(void)
{
	char name[ZFS_MAX_DATASET_NAME_LEN];
	uint64_t object;

	(void) snprintf(name, sizeof (name), "%s@%s", pool, snapshot);
	EXPECT(zfs_fskit_root_obj(name, &object), 0);
	REQUIRE(object != 0);
}

static void
create_image(const char *path)
{
	int fd = open(path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
	    0600);
	REQUIRE(fd >= 0);
	REQUIRE(ftruncate(fd, 128 * 1024 * 1024) == 0);
	REQUIRE(close(fd) == 0);
}

static void
create_images(size_t count)
{
	for (size_t i = 0; i < count; i++)
		create_image(images[i]);
}

static void
check_referenced_compression(void)
{
	uint64_t root, object, uncompressed, compressed;
	size_t written;
	const char *name = "compression-test";

	EXPECT(dsl_prop_set_int(pool, "compression", ZPROP_SRC_LOCAL,
	    ZIO_COMPRESS_LZ4), 0);
	EXPECT(zfs_fskit_root_obj(pool, &root), 0);
	EXPECT(zfs_fskit_create(pool, root, name, S_IFREG | 0600, geteuid(),
	    getegid(), &object), 0);
	memset(expected_payload, 'Z', sizeof (expected_payload));
	EXPECT(zfs_fskit_write(pool, object, 0, sizeof (expected_payload),
	    expected_payload, &written), 0);
	REQUIRE(written == sizeof (expected_payload));
	EXPECT(zfs_fskit_sync(pool), 0);
	EXPECT(zfs_fskit_root_compression(pool, &uncompressed, &compressed), 0);
	REQUIRE(uncompressed >= written && compressed > 0);
	REQUIRE(uncompressed > compressed);

	EXPECT(fskit_pool_snapshot(pool, "compression-test"), 0);
	EXPECT(zfs_fskit_unlink(pool, root, name, object, false), 0);
	EXPECT(zfs_fskit_reclaim(pool, object), 0);
	EXPECT(zfs_fskit_sync(pool), 0);
	uint64_t remaining_uncompressed, remaining_compressed;
	EXPECT(zfs_fskit_root_compression(pool, &remaining_uncompressed,
	    &remaining_compressed), 0);
	REQUIRE(remaining_uncompressed < uncompressed &&
	    remaining_compressed < compressed);
}

static void
create_and_replace(void)
{
	const char *paths[FSKIT_POOL_VDEVS] = {
		images[0], images[1], images[2], images[3]
	};

	create_images(ARRAY_SIZE(images));
	EXPECT(fskit_pool_init(), 0);
	const char *dup[FSKIT_POOL_VDEVS] = {
		images[0], images[1], images[2], images[0]
	};
	EXPECT(fskit_pool_create(pool, dup), EEXIST);

	int dirty = open(images[2], O_WRONLY | O_CLOEXEC | O_NOFOLLOW);
	REQUIRE(dirty >= 0);
	REQUIRE(pwrite(dirty, "x", 1, 8 * 1024 * 1024) == 1);
	EXPECT(fskit_pool_create(pool, paths), EEXIST);
	REQUIRE(pwrite(dirty, "", 1, 8 * 1024 * 1024) == 1);
	REQUIRE(close(dirty) == 0);

	EXPECT(fskit_pool_create(pool, paths), 0);
	check_root();
	check_referenced_compression();
	check_status(paths, POOL_SCAN_NONE);
	EXPECT(fskit_pool_wait(pool, ZPOOL_WAIT_SCRUB), ENOENT);
	EXPECT(fskit_pool_snapshot(pool, snapshot), 0);
	check_snapshot();
	EXPECT(fskit_pool_scrub(pool), 0);
	EXPECT(fskit_pool_wait(pool, ZPOOL_WAIT_SCRUB), 0);
	check_status(paths, POOL_SCAN_SCRUB);
	EXPECT(fskit_pool_replace(pool, images[0], images[1]), EEXIST);
	EXPECT(fskit_pool_replace(pool, images[0], images[FSKIT_POOL_VDEVS]), 0);
	EXPECT(fskit_pool_wait(pool, ZPOOL_WAIT_RESILVER), 0);
	paths[0] = images[FSKIT_POOL_VDEVS];
	check_status(paths, POOL_SCAN_RESILVER);
	EXPECT(fskit_pool_export(pool), 0);
	fskit_pool_fini();
}

static void
fill_payload(void)
{
	uint32_t state = 0x651683bd;

	for (size_t i = 0; i < sizeof (expected_payload); i++) {
		state = state * 1664525U + 1013904223U;
		expected_payload[i] = state >> 24;
	}
}

static void
create_parity_fixture(boolean_t foreign)
{
	const char *paths[FSKIT_POOL_VDEVS] = {
		images[0], images[1], images[2], images[3]
	};
	uint64_t root, object;
	size_t written;

	create_images(FSKIT_POOL_VDEVS);
	fill_payload();
	EXPECT(fskit_pool_init(), 0);
	EXPECT(fskit_pool_create(pool, paths), 0);
	EXPECT(zfs_fskit_root_obj(pool, &root), 0);
	EXPECT(zfs_fskit_create(pool, root, payload_file, S_IFREG | 0600,
	    geteuid(), getegid(), &object), 0);
	EXPECT(zfs_fskit_write(pool, object, 0, sizeof (expected_payload),
	    expected_payload, &written), 0);
	REQUIRE(written == sizeof (expected_payload));
	if (foreign) {
		spa_t *spa;
		nvlist_t *props = fnvlist_alloc();
		fnvlist_add_string(props, zpool_prop_to_name(ZPOOL_PROP_COMMENT),
		    "test-fixture-outside-fskit-lab");
		EXPECT(spa_open(pool, &spa, FTAG), 0);
		EXPECT(spa_prop_set(spa, props), 0);
		spa_close(spa, FTAG);
		nvlist_free(props);
	}
	EXPECT(fskit_pool_export(pool), 0);
	fskit_pool_fini();
}

static void
discard_one_leaf_data(void)
{
	static const unsigned char zeros[64 * 1024];
	unsigned char before[sizeof (zeros)];
	struct stat st;
	boolean_t erased_data = B_FALSE;
	int fd = open(images[0], O_RDWR | O_CLOEXEC | O_NOFOLLOW);

	REQUIRE(fd >= 0);
	REQUIRE(fstat(fd, &st) == 0);
	REQUIRE(S_ISREG(st.st_mode) && st.st_uid == geteuid() &&
	    st.st_nlink == 1 && (st.st_mode & 077) == 0 &&
	    st.st_size == 128 * 1024 * 1024);
	REQUIRE(flock(fd, LOCK_EX | LOCK_NB) == 0);

	const off_t end = st.st_size - VDEV_LABEL_END_SIZE;
	for (off_t pos = VDEV_LABEL_START_SIZE; pos < end; ) {
		size_t len = MIN(sizeof (zeros), (size_t)(end - pos));
		REQUIRE(pread(fd, before, len, pos) == (ssize_t)len);
		if (memcmp(before, zeros, len) != 0) {
			REQUIRE(pwrite(fd, zeros, len, pos) == (ssize_t)len);
			erased_data = B_TRUE;
		}
		pos += len;
	}
	REQUIRE(erased_data);
	REQUIRE(fsync(fd) == 0);
	REQUIRE(close(fd) == 0);
}

static void
check_payload(void)
{
	static unsigned char payload[sizeof (expected_payload)];
	uint64_t root, object;
	size_t actual;

	fill_payload();
	EXPECT(zfs_fskit_root_obj(pool, &root), 0);
	EXPECT(zfs_fskit_lookup(pool, root, payload_file, &object), 0);
	EXPECT(zfs_fskit_read(pool, object, 0, sizeof (payload), payload,
	    &actual), 0);
	REQUIRE(actual == sizeof (payload));
	REQUIRE(memcmp(payload, expected_payload, sizeof (payload)) == 0);
}

static void
check_parity_fixture(void)
{
	const char *paths[FSKIT_POOL_VDEVS] = {
		images[0], images[1], images[2], images[3]
	};
	discard_one_leaf_data();
	EXPECT(fskit_pool_init(), 0);
	EXPECT(fskit_pool_import(pool, paths), 0);
	check_payload();
	EXPECT(fskit_pool_scrub(pool), 0);
	EXPECT(fskit_pool_wait(pool, ZPOOL_WAIT_SCRUB), 0);
	check_status(paths, POOL_SCAN_SCRUB);
	EXPECT(fskit_pool_export(pool), 0);
	fskit_pool_fini();
}

static void
check_offline_recovery(boolean_t missing)
{
	const char *paths[FSKIT_POOL_VDEVS] = {
		NULL, images[1], images[2], images[3]
	};
	const char *invalid[FSKIT_POOL_VDEVS] = {
		NULL, images[1], NULL, images[3]
	};
	nvlist_t *status;
	struct stat before, after;

	REQUIRE(lstat(images[0], &before) == 0);
	if (missing)
		REQUIRE(unlink(images[0]) == 0);
	create_image(images[4]);
	EXPECT(fskit_pool_init(), 0);
	EXPECT(fskit_pool_recover(pool, invalid, images[4]), EINVAL);
	EXPECT(fskit_pool_recover(pool, paths, images[1]), EEXIST);
	EXPECT(fskit_pool_recover(pool, paths, images[4]), 0);
	EXPECT(fskit_pool_status(pool, &status), ENOENT);
	if (missing) {
		REQUIRE(lstat(images[0], &after) == -1 && errno == ENOENT);
	} else {
		REQUIRE(lstat(images[0], &after) == 0);
		REQUIRE(before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec);
		REQUIRE(before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec);
	}

	paths[0] = images[4];
	EXPECT(fskit_pool_import(pool, paths), 0);
	check_payload();
	check_status(paths, POOL_SCAN_RESILVER);
	EXPECT(fskit_pool_export(pool), 0);
	fskit_pool_fini();
}

static void
check_foreign_pool(void)
{
	const char *paths[FSKIT_POOL_VDEVS] = {
		images[0], images[1], images[2], images[3]
	};
	const char *survivors[FSKIT_POOL_VDEVS] = {
		NULL, images[1], images[2], images[3]
	};
	struct stat before[ARRAY_SIZE(images)], after;
	nvlist_t *status;

	create_image(images[4]);
	for (size_t i = 0; i < ARRAY_SIZE(images); i++)
		REQUIRE(lstat(images[i], &before[i]) == 0);

	EXPECT(fskit_pool_init(), 0);
	EXPECT(fskit_pool_import(pool, paths), EPERM);
	EXPECT(fskit_pool_recover(pool, survivors, images[4]), EPERM);
	EXPECT(fskit_pool_status(pool, &status), ENOENT);
	fskit_pool_fini();

	for (size_t i = 0; i < ARRAY_SIZE(images); i++) {
		REQUIRE(lstat(images[i], &after) == 0);
		REQUIRE(before[i].st_mtimespec.tv_sec == after.st_mtimespec.tv_sec);
		REQUIRE(before[i].st_mtimespec.tv_nsec ==
		    after.st_mtimespec.tv_nsec);
		REQUIRE(before[i].st_blocks == after.st_blocks);
	}
}

static void
run_phase(char *program, char *directory, char *phase)
{
	char *args[] = { program, directory, phase, NULL };
	pid_t child;
	int status;

	EXPECT(posix_spawnp(&child, program, NULL, NULL, args, environ), 0);
	REQUIRE(waitpid(child, &status, 0) == child);
	REQUIRE(WIFEXITED(status) && WEXITSTATUS(status) == 0);
}

static void
set_image_paths(const char *directory)
{
	for (size_t i = 0; i < ARRAY_SIZE(images); i++)
		REQUIRE(snprintf(images[i], sizeof (images[i]),
		    "%s/vdev%zu.img", directory, i) < (int)sizeof (images[i]));
}

static void
prepare_payload_fixture(char *program, const char *directory, const char *name,
    boolean_t foreign)
{
	char fixture[MAXPATHLEN];
	char lab_phase[] = "parity-source";
	char foreign_phase[] = "foreign-source";

	REQUIRE(snprintf(fixture, sizeof (fixture), "%s/%s.XXXXXXXX",
	    directory, name) < (int)sizeof (fixture));
	REQUIRE(mkdtemp(fixture) != NULL);
	run_phase(program, fixture, foreign ? foreign_phase : lab_phase);
	set_image_paths(fixture);
}

int
main(int argc, char **argv)
{
	char directory[MAXPATHLEN];
	const char *paths[FSKIT_POOL_VDEVS] = {
		images[3], images[4], images[2], images[1]
	};
	REQUIRE(argc == 2 || argc == 3);
	REQUIRE(realpath(argv[1], directory) != NULL);
	set_image_paths(directory);

	if (argc == 3) {
		if (strcmp(argv[2], "create") == 0) {
			create_and_replace();
		} else {
			boolean_t foreign = strcmp(argv[2], "foreign-source") == 0;
			REQUIRE(foreign || strcmp(argv[2], "parity-source") == 0);
			create_parity_fixture(foreign);
		}
		return (0);
	}

	char create[] = "create";
	run_phase(argv[0], directory, create);

	EXPECT(fskit_pool_init(), 0);
	EXPECT(fskit_pool_import("another_pool", paths), EINVAL);
	EXPECT(fskit_pool_import(pool, paths), 0);
	check_root();
	check_snapshot();
	check_status(paths, POOL_SCAN_RESILVER);
	EXPECT(fskit_pool_export(pool), 0);
	fskit_pool_fini();

	prepare_payload_fixture(argv[0], directory, "parity", B_FALSE);
	check_parity_fixture();
	prepare_payload_fixture(argv[0], directory, "offline-recovery", B_FALSE);
	check_offline_recovery(B_TRUE);
	prepare_payload_fixture(argv[0], directory, "excluded-leaf", B_FALSE);
	check_offline_recovery(B_FALSE);
	prepare_payload_fixture(argv[0], directory, "foreign-pool", B_TRUE);
	check_foreign_pool();

	(void) puts("PASS: file-backed RAIDZ1, ZPL root, snapshot, scrub, "
	    "replacement, fresh-process import, single-leaf data recovery and "
	    "offline replacement, foreign-pool rejection");
	return (0);
}
