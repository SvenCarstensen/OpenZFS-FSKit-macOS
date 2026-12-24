/* SPDX-License-Identifier: CDDL-1.0 */

#define	FSKIT_NO_POSIX_WRAPPER
#include <sys/zfs_context.h>
#include <sys/dmu.h>
#include <sys/zap.h>

#include "fskit_pool.h"
#include "zfs_fskit.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define	CHECK(call, expected) do { \
	int actual_error = (call); \
	if (actual_error != (expected)) { \
		fprintf(stderr, "%s:%d %s returned %d (%s), expected %d\n", \
		    __FILE__, __LINE__, #call, actual_error, \
		    strerror(actual_error), (expected)); \
		exit(1); \
	} \
} while (0)

#define	REQUIRE(condition) do { \
	if (!(condition)) { \
		fprintf(stderr, "%s:%d %s\n", __FILE__, __LINE__, #condition); \
		exit(1); \
	} \
} while (0)

#include "test_xattr_engine.h"

extern int zap_shrink_enabled;

static dmu_object_info_t
file_object_info(const char *pool, uint64_t object)
{
	objset_t *os;
	dmu_object_info_t info;
	CHECK(dmu_objset_hold(pool, FTAG, &os), 0);
	CHECK(dmu_object_info(os, object, &info), 0);
	dmu_objset_rele(os, FTAG);
	return (info);
}

static void
verify_entry(const char *pool, uint64_t parent, const char *name,
    uint64_t expected)
{
	uint64_t actual;
	CHECK(zfs_fskit_lookup(pool, parent, name, &actual), 0);
	REQUIRE(actual == expected);
}

enum { LARGE_DIRECTORY_FILES = 384, LARGE_DIRECTORY_SURVIVORS = 4 };

static void
large_directory_name(char name[ZFS_FSKIT_NAME_SIZE], const char *prefix,
    unsigned int index)
{
	/* Long keys force promotion to a Fat ZAP and fill several leaves. */
	int length = snprintf(name, ZFS_FSKIT_NAME_SIZE, "%s-%0180u", prefix,
	    index);
	REQUIRE(length > 0 && (size_t)length < ZFS_FSKIT_NAME_SIZE);
}

static uint64_t
mutate_large_directory(const char *pool, uint64_t root,
    uint64_t files[LARGE_DIRECTORY_FILES])
{
	char from[ZFS_FSKIT_NAME_SIZE], to[ZFS_FSKIT_NAME_SIZE];
	uint64_t dir;
	uid_t uid = getuid();
	gid_t gid = getgid();
	CHECK(zfs_fskit_create(pool, root, "large-directory", S_IFDIR | 0700,
	    uid, gid, &dir), 0);
	for (unsigned int i = 0; i < LARGE_DIRECTORY_FILES; i++) {
		large_directory_name(from, "original", i);
		CHECK(zfs_fskit_create(pool, dir, from, S_IFREG | 0600, uid,
		    gid, &files[i]), 0);
		uint64_t payload[] = { i, files[i] };
		size_t written;
		CHECK(zfs_fskit_write(pool, files[i], 0, sizeof (payload),
		    payload, &written), 0);
		REQUIRE(written == sizeof (payload));
	}
	objset_t *os;
	zap_stats_t stats;
	CHECK(dmu_objset_hold(pool, FTAG, &os), 0);
	CHECK(zap_get_stats(os, dir, &stats), 0);
	dmu_objset_rele(os, FTAG);
	REQUIRE(stats.zs_num_entries == LARGE_DIRECTORY_FILES &&
	    stats.zs_num_leafs > 1);

	for (unsigned int i = 0; i < LARGE_DIRECTORY_FILES; i++) {
		large_directory_name(from, "original", i);
		large_directory_name(to, "renamed", i);
		CHECK(zfs_fskit_rename(pool, dir, from, files[i], dir, to, 0,
		    false), 0);
	}
	for (unsigned int i = 0; i < LARGE_DIRECTORY_SURVIVORS; i++) {
		unsigned int replaced = i + LARGE_DIRECTORY_SURVIVORS;
		large_directory_name(from, "renamed", i);
		large_directory_name(to, "renamed", replaced);
		CHECK(zfs_fskit_rename(pool, dir, from, files[i], dir, to,
		    files[replaced], true), 0);
		CHECK(zfs_fskit_reclaim(pool, files[replaced]), 0);
	}
	for (unsigned int i = 2 * LARGE_DIRECTORY_SURVIVORS;
	    i < LARGE_DIRECTORY_FILES; i++) {
		large_directory_name(from, "renamed", i);
		CHECK(zfs_fskit_unlink(pool, dir, from, files[i], false), 0);
		CHECK(zfs_fskit_reclaim(pool, files[i]), 0);
	}
	return (dir);
}

static void
verify_large_directory(const char *pool, uint64_t root, uint64_t dir,
    const uint64_t files[LARGE_DIRECTORY_FILES])
{
	verify_entry(pool, root, "large-directory", dir);
	zfs_item_attrs_t attrs;
	CHECK(zfs_fskit_getattr(pool, dir, &attrs), 0);
	REQUIRE(attrs.nlink == 2 && attrs.size == LARGE_DIRECTORY_SURVIVORS + 2);
	for (unsigned int i = 0; i < LARGE_DIRECTORY_FILES; i++) {
		char name[ZFS_FSKIT_NAME_SIZE];
		uint64_t actual;
		large_directory_name(name, "original", i);
		CHECK(zfs_fskit_lookup(pool, dir, name, &actual), ENOENT);
		large_directory_name(name, "renamed", i);
		if (i < LARGE_DIRECTORY_SURVIVORS ||
		    i >= 2 * LARGE_DIRECTORY_SURVIVORS) {
			CHECK(zfs_fskit_lookup(pool, dir, name, &actual), ENOENT);
			continue;
		}
		unsigned int source = i - LARGE_DIRECTORY_SURVIVORS;
		verify_entry(pool, dir, name, files[source]);
		uint64_t payload[2];
		size_t received;
		CHECK(zfs_fskit_getattr(pool, files[source], &attrs), 0);
		REQUIRE(attrs.nlink == 1 && attrs.size == sizeof (payload));
		CHECK(zfs_fskit_read(pool, files[source], 0, sizeof (payload),
		    payload, &received), 0);
		REQUIRE(received == sizeof (payload) && payload[0] == source &&
		    payload[1] == files[source]);
	}
}

static const unsigned char metadata_payload[] = { 0x85, 0x00, 0xc3, 0x24 };
static unsigned char metadata_xattr_value[8 * 1024];

static const zfs_fskit_metadata_t metadata_change = {
	.fields = ZFS_FSKIT_META_MODE | ZFS_FSKIT_META_ATIME |
	    ZFS_FSKIT_META_MTIME | ZFS_FSKIT_META_BTIME | ZFS_FSKIT_META_FLAGS,
	.mode = 0644,
	.atime = { .tv_sec = -2, .tv_nsec = 123456789 },
	.mtime = { .tv_sec = 1600000000, .tv_nsec = 987654321 },
	.btime = { .tv_sec = -13579, .tv_nsec = 135792468 },
	.flags = UF_HIDDEN | UF_NODUMP,
};

static bool
same_time(struct timespec a, struct timespec b)
{
	return (a.tv_sec == b.tv_sec && a.tv_nsec == b.tv_nsec);
}

static void
verify_metadata_snapshot(const zfs_item_attrs_t *actual,
    const zfs_item_attrs_t *expected)
{
	REQUIRE(actual->obj_id == expected->obj_id &&
	    actual->parent_id == expected->parent_id &&
	    actual->mode == expected->mode && actual->size == expected->size &&
	    actual->uid == expected->uid && actual->gid == expected->gid &&
	    actual->flags == expected->flags && actual->nlink == expected->nlink);
	REQUIRE(same_time(actual->atime, expected->atime));
	REQUIRE(same_time(actual->mtime, expected->mtime));
	REQUIRE(same_time(actual->ctime, expected->ctime));
	REQUIRE(same_time(actual->btime, expected->btime));
}

static uint64_t
stored_metadata_flags(const char *pool, uint64_t obj)
{
	objset_t *os;
	sa_attr_type_t *table;
	sa_handle_t *hdl;
	uint64_t sa_obj, flags;
	CHECK(dmu_objset_hold(pool, FTAG, &os), 0);
	CHECK(zap_lookup(os, MASTER_NODE_OBJ, ZFS_SA_ATTRS, 8, 1, &sa_obj), 0);
	CHECK(sa_setup(os, sa_obj, zfs_attr_table, ZPL_END, &table), 0);
	CHECK(sa_handle_get(os, obj, NULL, SA_HDL_PRIVATE, &hdl), 0);
	CHECK(sa_lookup(hdl, table[ZPL_FLAGS], &flags, sizeof (flags)), 0);
	sa_handle_destroy(hdl);
	dmu_objset_rele(os, FTAG);
	return (flags);
}

static void
verify_metadata_spill_xattr(const char *pool, uint64_t file)
{
	objset_t *os;
	dmu_buf_t *bonus, *spill;
	CHECK(dmu_objset_hold(pool, FTAG, &os), 0);
	CHECK(dmu_bonus_hold(os, file, FTAG, &bonus), 0);
	CHECK(dmu_spill_hold_existing(bonus, FTAG, &spill), 0);
	REQUIRE(spill->db_size >= sizeof (metadata_xattr_value));
	dmu_buf_rele(spill, FTAG);
	dmu_buf_rele(bonus, FTAG);
	dmu_objset_rele(os, FTAG);

	unsigned char readback[sizeof (metadata_xattr_value)];
	size_t size = sizeof (readback);
	CHECK(zfs_fskit_getxattr(pool, file, xattr_test_name, readback, &size), 0);
	REQUIRE(size == sizeof (readback) &&
	    memcmp(metadata_xattr_value, readback, size) == 0);
}

static void
verify_metadata_file(const char *pool, uint64_t file, uint32_t mode,
    zfs_item_attrs_t *attrs)
{
	CHECK(zfs_fskit_getattr(pool, file, attrs), 0);
	REQUIRE(attrs->mode == (S_IFREG | mode) && attrs->uid == geteuid() &&
	    attrs->gid == getegid() && attrs->size == sizeof (metadata_payload));
	REQUIRE(same_time(attrs->atime, metadata_change.atime));
	REQUIRE(same_time(attrs->mtime, metadata_change.mtime));
	REQUIRE(same_time(attrs->btime, metadata_change.btime));
	REQUIRE(attrs->flags == metadata_change.flags);
	unsigned char readback[sizeof (metadata_payload)];
	size_t actual;
	CHECK(zfs_fskit_read(pool, file, 0, sizeof (readback), readback,
	    &actual), 0);
	REQUIRE(actual == sizeof (readback) &&
	    memcmp(metadata_payload, readback, actual) == 0);
	verify_metadata_spill_xattr(pool, file);
}

static uint64_t
test_metadata(const char *pool, uint64_t root, zfs_item_attrs_t *directory)
{
	uint64_t file, dir, foreign;
	uid_t uid = geteuid();
	gid_t gid = getegid();
	CHECK(zfs_fskit_create(pool, root, "metadata", S_IFREG | 0600, uid,
	    gid, &file), 0);
	size_t written;
	CHECK(zfs_fskit_write(pool, file, 0, sizeof (metadata_payload),
	    metadata_payload, &written), 0);
	REQUIRE(written == sizeof (metadata_payload));
	for (size_t i = 0; i < sizeof (metadata_xattr_value); i++)
		metadata_xattr_value[i] = (unsigned char)(i % 251);
	CHECK(zfs_fskit_setxattr(pool, file, xattr_test_name, metadata_xattr_value,
	    sizeof (metadata_xattr_value), ZFS_FSKIT_XATTR_CREATE), 0);
	zfs_item_attrs_t attrs;
	CHECK(zfs_fskit_getattr(pool, file, &attrs), 0);
	REQUIRE(attrs.mode == (S_IFREG | 0600));
	struct timespec before, after;
	gethrestime(&before);
	CHECK(zfs_fskit_set_metadata(pool, file, &metadata_change, &attrs), 0);
	gethrestime(&after);
	REQUIRE(attrs.ctime.tv_sec >= before.tv_sec &&
	    attrs.ctime.tv_sec <= after.tv_sec);
	REQUIRE(attrs.obj_id == file && attrs.mode == (S_IFREG | 0644) &&
	    attrs.size == sizeof (metadata_payload));
	REQUIRE(same_time(attrs.atime, metadata_change.atime));
	REQUIRE(same_time(attrs.mtime, metadata_change.mtime));
	REQUIRE(same_time(attrs.btime, metadata_change.btime));
	REQUIRE(attrs.flags == metadata_change.flags);

	/* Leave the expanded ACL on disk through export and reimport. */
	zfs_fskit_metadata_t change = { .fields = ZFS_FSKIT_META_MODE,
	    .mode = 0604 };
	CHECK(zfs_fskit_set_metadata(pool, file, &change, &attrs), 0);
	REQUIRE(attrs.mode == (S_IFREG | 0604));
	zfs_item_attrs_t expected = attrs;
	verify_metadata_file(pool, file, 0604, &attrs);
	verify_metadata_snapshot(&attrs, &expected);

	change = metadata_change;
	change.mode = 0600;
	change.mtime.tv_nsec = 1000000000;
	CHECK(zfs_fskit_set_metadata(pool, file, &change, &attrs), EINVAL);
	change = metadata_change;
	change.atime.tv_nsec = -1;
	CHECK(zfs_fskit_set_metadata(pool, file, &change, &attrs), EINVAL);
	change = metadata_change;
	change.mode |= S_ISUID;
	CHECK(zfs_fskit_set_metadata(pool, file, &change, &attrs), EINVAL);
	change = metadata_change;
	change.fields |= 1U << 31;
	CHECK(zfs_fskit_set_metadata(pool, file, &change, &attrs), EINVAL);
	change = metadata_change;
	change.mode = 0600;
	change.flags = 0;
	change.btime.tv_nsec = -1;
	CHECK(zfs_fskit_set_metadata(pool, file, &change, &attrs), EINVAL);
	change.btime.tv_nsec = NANOSEC;
	CHECK(zfs_fskit_set_metadata(pool, file, &change, &attrs), EINVAL);
	change.btime.tv_nsec = 0;
	change.btime.tv_sec++;
	change.flags = UF_IMMUTABLE;
	CHECK(zfs_fskit_set_metadata(pool, file, &change, &attrs), EPERM);
	change.flags = UF_APPEND | UF_NODUMP;
	CHECK(zfs_fskit_set_metadata(pool, file, &change, &attrs), EPERM);
	change.flags = SF_IMMUTABLE;
	CHECK(zfs_fskit_set_metadata(pool, file, &change, &attrs), EINVAL);
	verify_metadata_file(pool, file, 0604, &attrs);
	verify_metadata_snapshot(&attrs, &expected);

	CHECK(zfs_fskit_create(pool, root, "metadata-dir", S_IFDIR | 0700, uid,
	    gid, &dir), 0);
	change = metadata_change;
	change.mode = 0755;
	const uint64_t original_flags = ZFS_ACL_PROTECTED | ZFS_SYSTEM;
	fixture_update_u64_sa(pool, dir, ZPL_FLAGS, &original_flags, UINT64_MAX);
	zfs_item_attrs_t protected_attrs;
	CHECK(zfs_fskit_getattr(pool, dir, &protected_attrs), 0);
	CHECK(zfs_fskit_set_metadata(pool, dir, &change, &attrs), ENOTSUP);
	CHECK(zfs_fskit_getattr(pool, dir, &attrs), 0);
	verify_metadata_snapshot(&attrs, &protected_attrs);
	const uint64_t clear = 0;
	fixture_update_u64_sa(pool, dir, ZPL_FLAGS, &clear, ~ZFS_ACL_PROTECTED);
	uint64_t dir_flags = stored_metadata_flags(pool, dir);
	REQUIRE(dir_flags & ZFS_SYSTEM);
	CHECK(zfs_fskit_set_metadata(pool, dir, &change, directory), 0);
	protected_attrs.mode = S_IFDIR | 0755;
	protected_attrs.atime = change.atime;
	protected_attrs.mtime = change.mtime;
	protected_attrs.btime = change.btime;
	protected_attrs.flags = change.flags;
	protected_attrs.ctime = directory->ctime;
	verify_metadata_snapshot(directory, &protected_attrs);
	REQUIRE(stored_metadata_flags(pool, dir) == (dir_flags | ZFS_HIDDEN |
	    ZFS_NODUMP | ZFS_NO_EXECS_DENIED));

	zfs_fskit_metadata_t flags_only = { .fields = ZFS_FSKIT_META_FLAGS,
	    .flags = UF_HIDDEN };
	CHECK(zfs_fskit_set_metadata(pool, dir, &flags_only, directory), 0);
	protected_attrs.flags = flags_only.flags;
	protected_attrs.ctime = directory->ctime;
	verify_metadata_snapshot(directory, &protected_attrs);
	REQUIRE(stored_metadata_flags(pool, dir) == (dir_flags | ZFS_HIDDEN |
	    ZFS_NO_EXECS_DENIED));
	CHECK(zfs_fskit_create(pool, root, "metadata-foreign", S_IFREG | 0600,
	    uid == 0 ? 1 : 0, gid, &foreign), 0);
	CHECK(zfs_fskit_set_metadata(pool, foreign, &metadata_change, &attrs),
	    EPERM);
	CHECK(zfs_fskit_getattr(pool, foreign, &attrs), 0);
	REQUIRE(attrs.mode == (S_IFREG | 0600));
	CHECK(zfs_fskit_unlink(pool, root, "metadata-foreign", foreign, false), 0);
	CHECK(zfs_fskit_reclaim(pool, foreign), 0);
	return (file);
}

static const char symlink_metadata_target[] = "symlink-target";

static void
test_write_protection(const char *pool, uint64_t root, bool reimport)
{
	const uint32_t user_flags[] = { UF_IMMUTABLE, UF_APPEND };
	const char *const files[] = { "immutable-file", "append-file" };
	const char *const dirs[] = { "immutable-dir", "append-dir" };
	const uint32_t uid = geteuid(), gid = getegid();
	const unsigned char data = 42;
	const zfs_fskit_metadata_t unlock = {
		.fields = ZFS_FSKIT_META_FLAGS, .flags = UF_NODUMP,
	};
	for (size_t i = 0; i < ARRAY_SIZE(user_flags); i++) {
		bool append = user_flags[i] == UF_APPEND;
		const zfs_fskit_metadata_t lock = {
			.fields = ZFS_FSKIT_META_FLAGS,
			.flags = user_flags[i] | UF_NODUMP,
		};
		uint64_t file, dir, child, movable;
		size_t actual;
		bool consumed;
		zfs_item_attrs_t attr;
		if (!reimport) {
			CHECK(zfs_fskit_create(pool, root, files[i], S_IFREG | 0600,
			    uid, gid, &file), 0);
			CHECK(zfs_fskit_create(pool, root, dirs[i], S_IFDIR | 0700,
			    uid, gid, &dir), 0);
			CHECK(zfs_fskit_create(pool, dir, "existing", S_IFREG | 0600,
			    uid, gid, &child), 0);
			CHECK(zfs_fskit_write(pool, file, 0, sizeof (data), &data, &actual), 0);
			CHECK(zfs_fskit_setxattr(pool, file, ZFS_FSKIT_RESOURCE_FORK,
			    &data, sizeof (data), 0), 0);
			CHECK(zfs_fskit_set_metadata(pool, file, &lock, &attr), 0);
			CHECK(zfs_fskit_set_metadata(pool, dir, &lock, &attr), 0);
		} else {
			CHECK(zfs_fskit_lookup(pool, root, files[i], &file), 0);
			CHECK(zfs_fskit_lookup(pool, root, dirs[i], &dir), 0);
			CHECK(zfs_fskit_lookup(pool, dir, "existing", &child), 0);
		}
		CHECK(zfs_fskit_getattr(pool, file, &attr), 0);
		REQUIRE(attr.flags == lock.flags && attr.size == (1 + (append && reimport)));
		struct timespec before = attr.ctime;
		CHECK(zfs_fskit_set_metadata(pool, file, &lock, &attr), 0);
		REQUIRE(attr.flags == lock.flags && same_time(attr.ctime, before));
		size_t size = attr.size;
		CHECK(zfs_fskit_write(pool, file, 0, sizeof (data), &data, &actual), EPERM);
		REQUIRE(actual == 0);
		CHECK(zfs_fskit_write(pool, file, size, sizeof (data), &data, &actual),
		    append ? 0 : EPERM);
		CHECK(zfs_fskit_truncate(pool, file, 0), EPERM);
		CHECK(zfs_fskit_truncate_getattr(pool, file, 0, &attr, &consumed), EPERM);
		REQUIRE(!consumed);
		CHECK(zfs_fskit_link(pool, file, root, "alias"), EPERM);
		CHECK(zfs_fskit_unlink(pool, root, files[i], file, false), EPERM);
		CHECK(zfs_fskit_rename(pool, root, files[i], file, root, "renamed",
		    0, false), EPERM);
		CHECK(zfs_fskit_setxattr(pool, file, xattr_test_name, &data,
		    sizeof (data), 0), EPERM);
		CHECK(zfs_fskit_removexattr(pool, file, ZFS_FSKIT_RESOURCE_FORK), EPERM);
		CHECK(zfs_fskit_setxattr(pool, file, ZFS_FSKIT_RESOURCE_FORK, &data,
		    sizeof (data), 0), EPERM);
		zfs_fskit_metadata_t change = unlock;
		change.fields |= ZFS_FSKIT_META_MODE;
		change.mode = 0755;
		CHECK(zfs_fskit_set_metadata(pool, file, &change, &attr), EPERM);
		change = unlock;
		change.flags = 0;
		CHECK(zfs_fskit_set_metadata(pool, file, &change, &attr), EPERM);
		CHECK(zfs_fskit_getattr(pool, file, &attr), 0);
		REQUIRE(attr.flags == lock.flags && (attr.mode & ALLPERMS) == 0600);

		CHECK(zfs_fskit_unlink(pool, dir, "existing", child, false), EPERM);
		CHECK(zfs_fskit_rename(pool, dir, "existing", child, root, "move-out",
		    0, false), EPERM);
		CHECK(zfs_fskit_create(pool, root, "movable", S_IFREG | 0600,
		    uid, gid, &movable), 0);
		CHECK(zfs_fskit_rename(pool, root, "movable", movable, dir, "existing",
		    child, true), EPERM);
		int expected_move = append ? (reimport ? EEXIST : 0) : EPERM;
		CHECK(zfs_fskit_rename(pool, root, "movable", movable, dir, "moved",
		    0, false), expected_move);
		if (reimport || !append) {
			CHECK(zfs_fskit_unlink(pool, root, "movable", movable, false), 0);
			CHECK(zfs_fskit_reclaim(pool, movable), 0);
		}
		if (!reimport) {
			uint64_t link;
			CHECK(zfs_fskit_symlink(pool, dir, "link", "existing",
			    uid, gid, &link), append ? 0 : EPERM);
			continue;
		}

		uint64_t foreign = uid == 0 ? 1 : 0;
		fixture_update_u64_sa(pool, file, ZPL_UID, &foreign, 0);
		CHECK(zfs_fskit_set_metadata(pool, file, &unlock, &attr), EPERM);
		uint64_t owner = uid;
		fixture_update_u64_sa(pool, file, ZPL_UID, &owner, 0);
		CHECK(zfs_fskit_set_metadata(pool, file, &unlock, &attr), 0);
		REQUIRE(attr.flags == UF_NODUMP);
		CHECK(zfs_fskit_set_metadata(pool, dir, &unlock, &attr), 0);
		CHECK(zfs_fskit_write(pool, file, 0, sizeof (data), &data, &actual), 0);
		CHECK(zfs_fskit_truncate(pool, file, 0), 0);
		CHECK(zfs_fskit_removexattr(pool, file, ZFS_FSKIT_RESOURCE_FORK), 0);
		CHECK(zfs_fskit_unlink(pool, dir, "existing", child, false), 0);
		CHECK(zfs_fskit_reclaim(pool, child), 0);

		uint64_t system = append ? ZFS_SAPPENDONLY : ZFS_SIMMUTABLE;
		fixture_update_u64_sa(pool, file, ZPL_FLAGS, &system, UINT64_MAX);
		CHECK(zfs_fskit_getattr(pool, file, &attr), 0);
		REQUIRE(attr.flags == (UF_NODUMP | (append ? SF_APPEND : SF_IMMUTABLE)));
		CHECK(zfs_fskit_set_metadata(pool, file, &unlock, &attr), EPERM);
		CHECK(zfs_fskit_write(pool, file, 1, sizeof (data), &data, &actual), EPERM);
		CHECK(zfs_fskit_unlink(pool, root, files[i], file, false), EPERM);
		CHECK(zfs_fskit_setxattr(pool, file, xattr_test_name, &data,
		    sizeof (data), 0), EPERM);
	}
}

static void
test_permission_metadata(const char *pool, uint64_t root)
{
	uint32_t uid = geteuid(), gid = getegid();
	uint32_t foreign_uid = uid == 0 ? 1 : 0;
	uint32_t foreign_gid = gid == 0 ? 1 : 0;
	uint64_t dir, entry, own, file;
	zfs_item_attrs_t attr;
	zfs_fskit_metadata_t group = { .fields = ZFS_FSKIT_META_GID, .gid = gid };
	CHECK(zfs_fskit_create(pool, root, "permission-file", S_IFREG | 06750,
	    uid, foreign_gid, &file), 0);
	CHECK(zfs_fskit_set_metadata(pool, file, &group, &attr), 0);
	REQUIRE(attr.uid == uid && attr.gid == gid &&
	    (attr.mode & ALLPERMS) == 0750);

	zfs_fskit_metadata_t refused = {
		.fields = ZFS_FSKIT_META_UID | ZFS_FSKIT_META_MODE,
		.uid = foreign_uid, .mode = 0777,
	};
	CHECK(zfs_fskit_set_metadata(pool, file, &refused, &attr), EPERM);
	CHECK(zfs_fskit_getattr(pool, file, &attr), 0);
	REQUIRE(attr.uid == uid && (attr.mode & ALLPERMS) == 0750);

	zfs_fskit_metadata_t sticky = {
		.fields = ZFS_FSKIT_META_MODE, .mode = S_ISVTX | 0777,
	};
	CHECK(zfs_fskit_set_metadata(pool, file, &sticky, &attr), ENOTSUP);
	CHECK(zfs_fskit_create(pool, root, "sticky", S_IFDIR | 0777,
	    uid, gid, &dir), 0);
	CHECK(zfs_fskit_set_metadata(pool, dir, &sticky, &attr), 0);
	REQUIRE((attr.mode & ALLPERMS) == (S_ISVTX | 0777));
	CHECK(zfs_fskit_create(pool, dir, "foreign", S_IFREG | 0600,
	    foreign_uid, gid, &entry), 0);
	/* As directory owner, the service can rename another owner's entry. */
	CHECK(zfs_fskit_rename(pool, dir, "foreign", entry, dir, "moved",
	    0, false), 0);
	uint64_t new_owner = foreign_uid;
	fixture_update_u64_sa(pool, dir, ZPL_UID, &new_owner, 0);
	if (uid != 0) {
		CHECK(zfs_fskit_unlink(pool, dir, "moved", entry, false), EPERM);
		CHECK(zfs_fskit_rename(pool, dir, "moved", entry, root, "escape",
		    0, false), EPERM);
		CHECK(zfs_fskit_rename(pool, root, "permission-file", file, dir,
		    "moved", entry, true), EPERM);
		verify_entry(pool, dir, "moved", entry);
		verify_entry(pool, root, "permission-file", file);
	}
	CHECK(zfs_fskit_create(pool, dir, "own", S_IFREG | 0600, uid, gid,
	    &own), 0);
	CHECK(zfs_fskit_unlink(pool, dir, "own", own, false), 0);
	CHECK(zfs_fskit_reclaim(pool, own), 0);
	new_owner = uid;
	fixture_update_u64_sa(pool, dir, ZPL_UID, &new_owner, 0);
	CHECK(zfs_fskit_unlink(pool, dir, "moved", entry, false), 0);
	CHECK(zfs_fskit_reclaim(pool, entry), 0);
	CHECK(zfs_fskit_unlink(pool, root, "sticky", dir, true), 0);
	CHECK(zfs_fskit_reclaim(pool, dir), 0);
	CHECK(zfs_fskit_unlink(pool, root, "permission-file", file, false), 0);
	CHECK(zfs_fskit_reclaim(pool, file), 0);
}

static void
verify_symlink_metadata(const char *pool, uint64_t root,
    const zfs_item_attrs_t *link, const zfs_item_attrs_t *target)
{
	verify_entry(pool, root, "symlink-metadata", link->obj_id);
	verify_entry(pool, root, "symlink-metadata-alias", link->obj_id);
	verify_entry(pool, root, symlink_metadata_target, target->obj_id);
	zfs_item_attrs_t attrs;
	CHECK(zfs_fskit_getattr(pool, link->obj_id, &attrs), 0);
	verify_metadata_snapshot(&attrs, link);
	char path[sizeof (symlink_metadata_target)];
	CHECK(zfs_fskit_readlink(pool, link->obj_id, path, sizeof (path)), 0);
	REQUIRE(strcmp(path, symlink_metadata_target) == 0);
	CHECK(zfs_fskit_getattr(pool, target->obj_id, &attrs), 0);
	verify_metadata_snapshot(&attrs, target);
	unsigned char readback[sizeof (metadata_payload)];
	size_t actual;
	CHECK(zfs_fskit_read(pool, target->obj_id, 0, sizeof (readback),
	    readback, &actual), 0);
	REQUIRE(actual == sizeof (readback) &&
	    memcmp(metadata_payload, readback, actual) == 0);
}

static void
test_symlink_metadata(const char *pool, uint64_t root,
    zfs_item_attrs_t *link, zfs_item_attrs_t *target)
{
	uint64_t file, symbolic, foreign;
	uid_t uid = geteuid();
	gid_t gid = getegid();
	CHECK(zfs_fskit_create(pool, root, symlink_metadata_target, S_IFREG | 0600,
	    uid, gid, &file), 0);
	size_t written;
	CHECK(zfs_fskit_write(pool, file, 0, sizeof (metadata_payload),
	    metadata_payload, &written), 0);
	REQUIRE(written == sizeof (metadata_payload));
	CHECK(zfs_fskit_set_metadata(pool, file, &metadata_change, target), 0);

	CHECK(zfs_fskit_symlink(pool, root, "symlink-metadata",
	    symlink_metadata_target, uid, gid, &symbolic), 0);
	CHECK(zfs_fskit_link(pool, symbolic, root, "symlink-metadata-alias"), 0);
	CHECK(zfs_fskit_getattr(pool, symbolic, link), 0);
	REQUIRE(link->mode == (S_IFLNK | 0777) && link->nlink == 2 &&
	    link->size == sizeof (symlink_metadata_target) - 1);

	const zfs_fskit_metadata_t changes[] = {
		{ .fields = ZFS_FSKIT_META_MODE, .mode = 0755 },
		{ .fields = ZFS_FSKIT_META_ATIME,
		    .atime = { .tv_sec = -3, .tv_nsec = 234567890 } },
		{ .fields = ZFS_FSKIT_META_MTIME,
		    .mtime = { .tv_sec = 1500000000, .tv_nsec = 345678901 } },
		{ .fields = ZFS_FSKIT_META_BTIME,
		    .btime = { .tv_sec = 0, .tv_nsec = NANOSEC - 1 } },
		{ .fields = ZFS_FSKIT_META_FLAGS, .flags = UF_HIDDEN | UF_NODUMP },
		{ .fields = ZFS_FSKIT_META_FLAGS, .flags = UF_NODUMP },
		{ .fields = ZFS_FSKIT_META_FLAGS, .flags = 0 },
		{ .fields = ZFS_FSKIT_META_MODE | ZFS_FSKIT_META_ATIME |
		    ZFS_FSKIT_META_MTIME | ZFS_FSKIT_META_BTIME |
		    ZFS_FSKIT_META_FLAGS, .mode = 0705,
		    .atime = { .tv_sec = -4, .tv_nsec = 456789012 },
		    .mtime = { .tv_sec = 1500000001, .tv_nsec = 567890123 },
		    .btime = { .tv_sec = 5000000000, .tv_nsec = 0 },
		    .flags = UF_HIDDEN },
	};
	zfs_item_attrs_t attrs;
	for (size_t i = 0; i < sizeof (changes) / sizeof (changes[0]); i++) {
		const zfs_fskit_metadata_t *change = &changes[i];
		struct timespec before, after;
		gethrestime(&before);
		CHECK(zfs_fskit_set_metadata(pool, symbolic, change, &attrs), 0);
		gethrestime(&after);
		REQUIRE(attrs.ctime.tv_sec >= before.tv_sec &&
		    attrs.ctime.tv_sec <= after.tv_sec);
		if (change->fields & ZFS_FSKIT_META_MODE)
			link->mode = S_IFLNK | change->mode;
		if (change->fields & ZFS_FSKIT_META_ATIME)
			link->atime = change->atime;
		if (change->fields & ZFS_FSKIT_META_MTIME)
			link->mtime = change->mtime;
		if (change->fields & ZFS_FSKIT_META_BTIME)
			link->btime = change->btime;
		if (change->fields & ZFS_FSKIT_META_FLAGS)
			link->flags = change->flags;
		link->ctime = attrs.ctime;
		verify_metadata_snapshot(&attrs, link);
		verify_symlink_metadata(pool, root, link, target);
	}

	zfs_fskit_metadata_t invalid = metadata_change;
	invalid.mode |= S_ISUID;
	CHECK(zfs_fskit_set_metadata(pool, symbolic, &invalid, &attrs), EINVAL);
	invalid = metadata_change;
	invalid.mtime.tv_nsec = NANOSEC;
	CHECK(zfs_fskit_set_metadata(pool, symbolic, &invalid, &attrs), EINVAL);
	const struct {
		uint64_t flag;
		int error;
	} guards[] = {
		{ ZFS_IMMUTABLE, EPERM },
		{ ZFS_APPENDONLY, EPERM },
		{ ZFS_READONLY, EPERM },
		{ ZFS_ACL_PROTECTED, ENOTSUP },
	};
	const zfs_fskit_metadata_t birth_only = {
		.fields = ZFS_FSKIT_META_BTIME, .btime = metadata_change.btime,
	};
	const zfs_fskit_metadata_t flags_only = {
		.fields = ZFS_FSKIT_META_FLAGS, .flags = UF_NODUMP,
	};
	const uint64_t clear = 0;
	for (size_t i = 0; i < sizeof (guards) / sizeof (guards[0]); i++) {
		fixture_update_u64_sa(pool, symbolic, ZPL_FLAGS, &guards[i].flag,
		    UINT64_MAX);
		CHECK(zfs_fskit_set_metadata(pool, symbolic, &metadata_change,
		    &attrs), guards[i].error);
		CHECK(zfs_fskit_set_metadata(pool, symbolic, &birth_only, &attrs),
		    guards[i].error);
		CHECK(zfs_fskit_set_metadata(pool, symbolic, &flags_only, &attrs),
		    guards[i].error);
		fixture_update_u64_sa(pool, symbolic, ZPL_FLAGS, &clear,
		    ~guards[i].flag);
		CHECK(zfs_fskit_getattr(pool, symbolic, &attrs), 0);
		verify_metadata_snapshot(&attrs, link);
	}

	CHECK(zfs_fskit_symlink(pool, root, "symlink-foreign",
	    symlink_metadata_target, uid == 0 ? 1 : 0, gid, &foreign), 0);
	zfs_item_attrs_t foreign_attrs;
	CHECK(zfs_fskit_getattr(pool, foreign, &foreign_attrs), 0);
	CHECK(zfs_fskit_set_metadata(pool, foreign, &metadata_change, &attrs),
	    EPERM);
	CHECK(zfs_fskit_getattr(pool, foreign, &attrs), 0);
	verify_metadata_snapshot(&attrs, &foreign_attrs);
	CHECK(zfs_fskit_unlink(pool, root, "symlink-foreign", foreign, false), 0);
	CHECK(zfs_fskit_reclaim(pool, foreign), 0);

	CHECK(zfs_fskit_truncate(pool, symbolic, 0), EINVAL);
	bool consumed = true;
	CHECK(zfs_fskit_truncate_getattr(pool, symbolic, 0, &attrs, &consumed), 0);
	REQUIRE(!consumed);
	verify_metadata_snapshot(&attrs, link);
	verify_symlink_metadata(pool, root, link, target);
}

static const char *const created_metadata_names[] = {
	"created-metadata-file", "created-metadata-dir", "created-metadata-link",
};

static void
verify_created_metadata(const char *pool, uint64_t root,
    const zfs_item_attrs_t *snapshots)
{
	for (size_t i = 0; i < ARRAY_SIZE(created_metadata_names); i++) {
		zfs_item_attrs_t attrs;
		verify_entry(pool, root, created_metadata_names[i],
		    snapshots[i].obj_id);
		CHECK(zfs_fskit_getattr(pool, snapshots[i].obj_id, &attrs), 0);
		verify_metadata_snapshot(&attrs, &snapshots[i]);
	}
	char target[sizeof (symlink_metadata_target)];
	CHECK(zfs_fskit_readlink(pool, snapshots[2].obj_id, target,
	    sizeof (target)), 0);
	REQUIRE(strcmp(target, symlink_metadata_target) == 0);
}

static void
test_created_metadata(const char *pool, uint64_t root,
    zfs_item_attrs_t *snapshots)
{
	uid_t uid = geteuid();
	gid_t gid = getegid();
	const char *invalid_name = "created-metadata-invalid";
	uint64_t obj = UINT64_MAX;
	zfs_item_attrs_t parent, attrs;
	CHECK(zfs_fskit_getattr(pool, root, &parent), 0);

	/* Invalid initial metadata must not create even an empty entry. */
	zfs_fskit_metadata_t initial = metadata_change;
	CHECK(zfs_fskit_create_attrs(pool, root, invalid_name, S_IFREG | 0644,
	    uid, gid, &initial, &obj, &attrs), EINVAL);
	REQUIRE(obj == 0);
	initial.fields &= ~ZFS_FSKIT_META_MODE;
	initial.btime.tv_nsec = NANOSEC;
	CHECK(zfs_fskit_create_attrs(pool, root, invalid_name, S_IFDIR | 0755,
	    uid, gid, &initial, &obj, &attrs), EINVAL);
	REQUIRE(obj == 0);
	initial = metadata_change;
	initial.flags |= UF_IMMUTABLE;
	CHECK(zfs_fskit_symlink_attrs(pool, root, invalid_name,
	    symlink_metadata_target, uid, gid, &initial, &obj, &attrs), ENOTSUP);
	REQUIRE(obj == 0);
	initial = metadata_change;
	initial.mode |= S_ISGID;
	CHECK(zfs_fskit_symlink_attrs(pool, root, invalid_name,
	    symlink_metadata_target, uid, gid, &initial, &obj, &attrs), EINVAL);
	REQUIRE(obj == 0);
	CHECK(zfs_fskit_lookup(pool, root, invalid_name, &obj), ENOENT);
	CHECK(zfs_fskit_getattr(pool, root, &attrs), 0);
	verify_metadata_snapshot(&attrs, &parent);

	initial = metadata_change;
	initial.fields &= ~ZFS_FSKIT_META_MODE;
	CHECK(zfs_fskit_create_attrs(pool, root, created_metadata_names[0],
	    S_IFREG | 0640, uid, gid, &initial, &obj, &snapshots[0]), 0);
	REQUIRE(snapshots[0].obj_id == obj && snapshots[0].size == 0 &&
	    snapshots[0].mode == (S_IFREG | 0640) && snapshots[0].nlink == 1);
	initial.flags = UF_NODUMP;
	CHECK(zfs_fskit_create_attrs(pool, root, created_metadata_names[1],
	    S_IFDIR | 0750, uid, gid, &initial, &obj, &snapshots[1]), 0);
	REQUIRE(snapshots[1].obj_id == obj && snapshots[1].size == 2 &&
	    snapshots[1].mode == (S_IFDIR | 0750) && snapshots[1].nlink == 2);
	initial = metadata_change;
	initial.mode = 0705;
	initial.flags = UF_HIDDEN;
	struct timespec before, after;
	gethrestime(&before);
	CHECK(zfs_fskit_symlink_attrs(pool, root, created_metadata_names[2],
	    symlink_metadata_target, uid, gid, &initial, &obj, &snapshots[2]), 0);
	gethrestime(&after);
	REQUIRE(snapshots[2].obj_id == obj && snapshots[2].nlink == 1 &&
	    snapshots[2].mode == (S_IFLNK | 0705) &&
	    snapshots[2].size == sizeof (symlink_metadata_target) - 1);
	REQUIRE(snapshots[0].flags == (UF_HIDDEN | UF_NODUMP));
	REQUIRE(snapshots[1].flags == UF_NODUMP);
	REQUIRE(snapshots[2].flags == UF_HIDDEN);
	for (size_t i = 0; i < ARRAY_SIZE(created_metadata_names); i++) {
		REQUIRE(snapshots[i].parent_id == root &&
		    snapshots[i].uid == uid && snapshots[i].gid == gid);
		REQUIRE(same_time(snapshots[i].atime, initial.atime));
		REQUIRE(same_time(snapshots[i].mtime, initial.mtime));
		REQUIRE(same_time(snapshots[i].btime, initial.btime));
	}
	CHECK(zfs_fskit_getattr(pool, root, &attrs), 0);
	REQUIRE(attrs.mtime.tv_sec >= before.tv_sec &&
	    attrs.mtime.tv_sec <= after.tv_sec);
	REQUIRE(same_time(attrs.mtime, attrs.ctime));
	REQUIRE(same_time(attrs.atime, parent.atime));
	REQUIRE(same_time(attrs.btime, parent.btime));

	CHECK(zfs_fskit_symlink_attrs(pool, root, created_metadata_names[2],
	    symlink_metadata_target, uid, gid, &initial, &obj, &attrs), EEXIST);
	REQUIRE(obj == 0);
	verify_created_metadata(pool, root, snapshots);
}

/* Seed a name an older or foreign writer could have stored.
 * Only change the key of a regular fixture file in the same directory. */
static void
fixture_move_key(const char *pool, uint64_t dir, const char *from, const char *to)
{
	objset_t *os;
	uint64_t entry;
	dmu_tx_t *tx;
	for (unsigned attempt = 0; ; attempt++) {
		CHECK(dmu_objset_hold(pool, FTAG, &os), 0);
		CHECK(zap_lookup(os, dir, from, 8, 1, &entry), 0);
		tx = dmu_tx_create(os);
		dmu_tx_hold_zap(tx, dir, B_FALSE, from);
		dmu_tx_hold_zap(tx, dir, B_TRUE, to);
		/* The object-set hold takes the pool configuration lock. */
		int rc = dmu_tx_assign(tx, DMU_TX_NOWAIT);
		if (rc == 0)
			break;
		dmu_tx_abort(tx);
		dmu_objset_rele(os, FTAG);
		REQUIRE(rc == ERESTART && attempt < 100);
		usleep(10000);
	}
	CHECK(zap_add(os, dir, to, 8, 1, &entry, tx), 0);
	CHECK(zap_remove(os, dir, from, tx), 0);
	dmu_tx_commit(tx);
	dmu_objset_rele(os, FTAG);
}

static void
verify_legacy_xattr_long_name(const char *pool, uint64_t root)
{
	const char file_name[] = "legacy-xattr-owner";
	const char dir_name[] = "legacy-xattr-dir";
	const char short_key[] = "macos:com.apple.FinderInfo";
	const char visible_name[] = "com.apple.FinderInfo";
	const char staged_key[] = "unsupported";
	const unsigned char finder_info[32] = { 'T', 'E', 'X', 'T' };
	const uint64_t xattr_flag = ZFS_XATTR;
	uid_t uid = geteuid();
	gid_t gid = getegid();
	uint64_t file, dir, visible, unsupported;
	CHECK(zfs_fskit_create(pool, root, file_name, S_IFREG | 0600, uid, gid,
	    &file), 0);
	CHECK(zfs_fskit_create(pool, root, dir_name, S_IFDIR | 0700, uid, gid,
	    &dir), 0);
	CHECK(zfs_fskit_create(pool, dir, short_key, S_IFREG | 0600, uid, gid,
	    &visible), 0);
	CHECK(zfs_fskit_create(pool, dir, staged_key, S_IFREG | 0600, uid, gid,
	    &unsupported), 0);
	size_t size;
	CHECK(zfs_fskit_write(pool, visible, 0, sizeof (finder_info),
	    finder_info, &size), 0);
	REQUIRE(size == sizeof (finder_info));

	char long_key[ZAP_MAXNAMELEN + 2];
	memset(long_key, 'x', sizeof (long_key) - 1);
	long_key[sizeof (long_key) - 1] = '\0';
	/* Seed a legacy directory, including a key beyond the FSKit limit. */
	fixture_move_key(pool, dir, staged_key, long_key);
	fixture_update_u64_sa(pool, visible, ZPL_FLAGS, &xattr_flag, UINT64_MAX);
	fixture_update_u64_sa(pool, unsupported, ZPL_FLAGS, &xattr_flag,
	    UINT64_MAX);
	fixture_update_u64_sa(pool, dir, ZPL_FLAGS, &xattr_flag, UINT64_MAX);
	fixture_update_u64_sa(pool, dir, ZPL_PARENT, &file, 0);
	fixture_update_u64_sa(pool, file, ZPL_XATTR, &dir, 0);

	unsigned char value[sizeof (finder_info)];
	size = sizeof (value);
	CHECK(zfs_fskit_getxattr(pool, file, visible_name, value, &size), 0);
	REQUIRE(size == sizeof (value) &&
	    memcmp(finder_info, value, size) == 0);
	size = 0;
	CHECK(zfs_fskit_listxattr(pool, file, NULL, &size), 0);
	REQUIRE(size == sizeof (visible_name));
	char names[sizeof (visible_name)];
	CHECK(zfs_fskit_listxattr(pool, file, names, &size), 0);
	REQUIRE(size == sizeof (names) &&
	    memcmp(visible_name, names, size) == 0);
	CHECK(zfs_fskit_setxattr(pool, file, ZFS_FSKIT_RESOURCE_FORK,
	    finder_info, sizeof (finder_info), 0), 0);
	fixture_move_key(pool, dir, "macos:" ZFS_FSKIT_RESOURCE_FORK,
	    ZFS_FSKIT_RESOURCE_FORK);
	CHECK(zfs_fskit_setxattr(pool, file, ZFS_FSKIT_RESOURCE_FORK,
	    finder_info, sizeof (finder_info), ZFS_FSKIT_XATTR_REPLACE), 0);
	size = sizeof (value);
	CHECK(zfs_fskit_getxattr(pool, file, ZFS_FSKIT_RESOURCE_FORK, value,
	    &size), 0);
	REQUIRE(size == sizeof (value) && memcmp(finder_info, value, size) == 0);
	CHECK(zfs_fskit_unlink(pool, root, file_name, file, false), ENOTSUP);
	CHECK(zfs_fskit_removexattr(pool, file, ZFS_FSKIT_RESOURCE_FORK), 0);
	CHECK(zfs_fskit_unlink(pool, root, file_name, file, false), ENOTSUP);
	size = sizeof (value);
	CHECK(zfs_fskit_getxattr(pool, file, visible_name, value, &size), 0);
	REQUIRE(size == sizeof (value) && memcmp(finder_info, value, size) == 0);

	/* Restore the staged directory for ordinary namespace cleanup. */
	fixture_update_u64_sa(pool, file, ZPL_XATTR, NULL, 0);
	fixture_update_u64_sa(pool, dir, ZPL_PARENT, &root, 0);
	const uint64_t clear = 0;
	fixture_update_u64_sa(pool, dir, ZPL_FLAGS, &clear, ~ZFS_XATTR);
	fixture_update_u64_sa(pool, visible, ZPL_FLAGS, &clear, ~ZFS_XATTR);
	fixture_update_u64_sa(pool, unsupported, ZPL_FLAGS, &clear, ~ZFS_XATTR);
	fixture_move_key(pool, dir, long_key, staged_key);
	CHECK(zfs_fskit_unlink(pool, dir, short_key, visible, false), 0);
	CHECK(zfs_fskit_unlink(pool, dir, staged_key, unsupported, false), 0);
	CHECK(zfs_fskit_unlink(pool, root, dir_name, dir, true), 0);
	CHECK(zfs_fskit_unlink(pool, root, file_name, file, false), 0);
	CHECK(zfs_fskit_drain_unlinked(pool), 0);
}

static void
test_unicode_conflicts(const char *pool, uint64_t dir)
{
	const char *nfc = "\u00e4-\u00e9";
	const char *nfd = "a\u0308-e\u0301";
	const char *mixed = "\u00e4-e\u0301";
	uint64_t a, b, obj;
	char stored[ZFS_FSKIT_NAME_SIZE];
	bool absent;
	CHECK(zfs_fskit_create(pool, dir, nfc, S_IFREG | 0600, getuid(),
	    getgid(), &a), 0);
	CHECK(zfs_fskit_create(pool, dir, "other", S_IFREG | 0600, getuid(),
	    getgid(), &b), 0);
	verify_entry(pool, dir, mixed, a);
	CHECK(zfs_fskit_link(pool, b, dir, nfd), EEXIST);
	CHECK(zfs_fskit_unlink(pool, dir, nfd, b, false), ESTALE);
	CHECK(zfs_fskit_rename_resolved(pool, dir, nfd, a, dir, nfc, 0,
	    false, stored), 0);
	REQUIRE(strcmp(stored, nfc) == 0);
	fixture_move_key(pool, dir, "other", nfd);
	verify_entry(pool, dir, nfc, a);
	verify_entry(pool, dir, nfd, b);
	CHECK(zfs_fskit_lookup_checked(pool, dir, mixed, &obj, &absent), EEXIST);
	REQUIRE(!absent);
	CHECK(zfs_fskit_unlink(pool, dir, mixed, a, false), EEXIST);
	CHECK(zfs_fskit_unlink(pool, dir, nfc, b, false), ESTALE);
	CHECK(zfs_fskit_rename(pool, dir, nfc, a, dir, mixed, 0, false), EEXIST);
	verify_entry(pool, dir, nfc, a);
	verify_entry(pool, dir, nfd, b);
	CHECK(zfs_fskit_unlink(pool, dir, nfd, b, false), 0);
	CHECK(zfs_fskit_reclaim(pool, b), 0);
	verify_entry(pool, dir, nfd, a);
	CHECK(zfs_fskit_create(pool, dir, "replacement", S_IFREG | 0600,
	    getuid(), getgid(), &b), 0);
	CHECK(zfs_fskit_rename_resolved(pool, dir, "replacement", b, dir,
	    nfd, a, true, stored), 0);
	REQUIRE(strcmp(stored, nfc) == 0);
	CHECK(zfs_fskit_reclaim(pool, a), 0);
	verify_entry(pool, dir, nfc, b);
	CHECK(zfs_fskit_unlink(pool, dir, mixed, b, false), 0);
	CHECK(zfs_fskit_reclaim(pool, b), 0);

	/* NFC is 255 bytes. NFD expansion must not probe a truncated key. */
	char limit[ZFS_FSKIT_NAME_SIZE];
	memset(limit, 'q', sizeof (limit) - 3);
	memcpy(limit + sizeof (limit) - 3, "\u00e9", 3);
	const char *distinct[] = {
		"\u00e9", "\u00c9", "e", "\u2460", "1", "\xff", limit
	};
	uint64_t ids[sizeof (distinct) / sizeof (distinct[0])];
	for (size_t i = 0; i < sizeof (ids) / sizeof (ids[0]); i++) {
		CHECK(zfs_fskit_create(pool, dir, distinct[i], S_IFREG | 0600,
		    getuid(), getgid(), &ids[i]), 0);
	}
	verify_entry(pool, dir, "e\u0301", ids[0]);
	verify_entry(pool, dir, "E\u0301", ids[1]);
	for (size_t i = 0; i < sizeof (ids) / sizeof (ids[0]); i++) {
		verify_entry(pool, dir, distinct[i], ids[i]);
		CHECK(zfs_fskit_unlink(pool, dir, distinct[i], ids[i], false), 0);
		CHECK(zfs_fskit_reclaim(pool, ids[i]), 0);
	}
}

static void
verify_directory(const char *pool, uint64_t dir, uint64_t child,
    uint64_t file)
{
	unsigned int seen = 0;
	uint64_t cookie = 0;
	zfs_dirent_t dirent;
	int error;
	while ((error = zfs_fskit_readdir_next(pool, dir, cookie, &dirent,
	    NULL)) == 0) {
		REQUIRE(dirent.next_cookie != cookie);
		cookie = dirent.next_cookie;
		if (strcmp(dirent.name, "moved") == 0) {
			REQUIRE(!(seen & 1) && dirent.is_dir && dirent.obj_id == child);
			seen |= 1;
		} else if (strcmp(dirent.name, "target") == 0) {
			REQUIRE(!(seen & 2) && !dirent.is_dir && dirent.obj_id == file);
			seen |= 2;
		} else {
			REQUIRE(0);
		}
	}
	REQUIRE(error == ENOENT && seen == 3);
}

int
main(int argc, char **argv)
{
	if (argc != 2) {
		fprintf(stderr, "usage: %s EMPTY_PRIVATE_TEST_DIRECTORY\n", argv[0]);
		return (2);
	}

	char base[PATH_MAX];
	REQUIRE(realpath(argv[1], base) != NULL);
	char files[FSKIT_POOL_VDEVS][PATH_MAX];
	const char *paths[FSKIT_POOL_VDEVS];
	for (int i = 0; i < FSKIT_POOL_VDEVS; i++) {
		int length = snprintf(files[i], sizeof (files[i]),
		    "%s/vdev-%d.img", base, i);
		REQUIRE(length > 0 && (size_t)length < sizeof (files[i]));
		int fd = open(files[i], O_CREAT | O_EXCL | O_RDWR, 0600);
		REQUIRE(fd >= 0);
		REQUIRE(ftruncate(fd, 128 * 1024 * 1024) == 0);
		REQUIRE(close(fd) == 0);
		paths[i] = files[i];
	}

	const char *pool = "fskit_mutations";
	CHECK(fskit_pool_init(), 0);
	REQUIRE(zap_shrink_enabled == B_FALSE);
	CHECK(fskit_pool_create(pool, paths), 0);
	uint64_t root, a, b, file, old_target, other;
	CHECK(zfs_fskit_root_obj(pool, &root), 0);
	uint64_t bytes_free, bytes_used, objects_free, objects_used;
	CHECK(zfs_fskit_statfs(pool, &bytes_free, &bytes_used,
	    &objects_free, &objects_used), 0);
	REQUIRE(bytes_free > 0 && bytes_used > 0 && objects_free > 0);
	verify_entry(pool, root, "..", root);
	test_unicode_conflicts(pool, root);
	test_permission_metadata(pool, root);
	verify_legacy_xattr_removal_guard(pool, root);
	verify_legacy_xattr_long_name(pool, root);

	uint32_t uid = getuid(), gid = getgid();
	/* A cached snapshot must reflect inheritance, not the caller's GID. */
	uint64_t group, nested;
	zfs_item_attrs_t initial, fresh;
	CHECK(zfs_fskit_create(pool, root, "group", S_IFDIR | S_ISGID | 0750,
	    uid, gid, &group), 0);
	CHECK(zfs_fskit_set_metadata(pool, group, &metadata_change, &fresh),
	    EPERM);
	CHECK(zfs_fskit_getattr(pool, group, &fresh), 0);
	REQUIRE(fresh.mode == (S_IFDIR | S_ISGID | 0750));
	const zfs_fskit_metadata_t group_metadata = {
		.fields = ZFS_FSKIT_META_BTIME | ZFS_FSKIT_META_FLAGS,
		.btime = metadata_change.btime, .flags = UF_NODUMP,
	};
	CHECK(zfs_fskit_set_metadata(pool, group, &group_metadata, &fresh), 0);
	REQUIRE(fresh.mode == (S_IFDIR | S_ISGID | 0750) &&
	    fresh.flags == UF_NODUMP &&
	    same_time(fresh.btime, group_metadata.btime));
	const zfs_fskit_metadata_t empty_initial = {0};
	CHECK(zfs_fskit_create_attrs(pool, group, "nested", S_IFDIR | 0750,
	    uid, gid + 1, &empty_initial, &nested, &initial), 0);
	CHECK(zfs_fskit_getattr(pool, nested, &fresh), 0);
	REQUIRE(initial.obj_id == nested && initial.parent_id == group &&
	    initial.gid == gid && initial.gid == fresh.gid &&
	    initial.mode == fresh.mode && (initial.mode & S_ISGID) &&
	    initial.nlink == 2 && initial.size == 2);
	REQUIRE(initial.flags == 0 && same_time(initial.btime, initial.ctime));
	verify_metadata_snapshot(&fresh, &initial);
	CHECK(zfs_fskit_unlink(pool, group, "nested", nested, true), 0);
	CHECK(zfs_fskit_reclaim(pool, nested), 0);
	CHECK(zfs_fskit_unlink(pool, root, "group", group, true), 0);
	CHECK(zfs_fskit_reclaim(pool, group), 0);

	CHECK(zfs_fskit_create(pool, root, "a", S_IFDIR | 0750, uid, gid, &a), 0);
	CHECK(zfs_fskit_create(pool, root, "b", S_IFDIR | 0755, uid, gid, &b), 0);
	CHECK(zfs_fskit_create(pool, a, "file", S_IFREG | 0640, uid, gid, &file), 0);
	CHECK(zfs_fskit_create(pool, a, "file", S_IFREG | 0644, uid, gid, &other),
	    EEXIST);
	CHECK(zfs_fskit_create(pool, a, "..", S_IFREG | 0644, uid, gid, &other),
	    EINVAL);
	CHECK(zfs_fskit_create(pool, file, "child", S_IFREG | 0644, uid, gid,
	    &other), ENOTDIR);
	bool absent;
	CHECK(zfs_fskit_lookup_checked(pool, a, "missing", &other, &absent),
	    ENOENT);
	REQUIRE(absent);
	CHECK(zfs_fskit_lookup_checked(pool, file, "missing", &other, &absent),
	    ENOTDIR);
	REQUIRE(!absent);
	CHECK(zfs_fskit_lookup_checked(pool, a, "..", &other, &absent), 0);
	REQUIRE(!absent && other == root);

	static unsigned char payload[256 * 1024 + 11], readback[sizeof (payload)];
	for (size_t i = 0; i < sizeof (payload); i++)
		payload[i] = (unsigned char)(i % 251 + 1);
	size_t actual;
	CHECK(zfs_fskit_write(pool, file, 11, sizeof (payload), payload, &actual), 0);
	REQUIRE(actual == sizeof (payload));
	REQUIRE(file_object_info(pool, file).doi_data_block_size ==
	    SPA_OLD_MAXBLOCKSIZE);
	CHECK(zfs_fskit_read(pool, file, 11, sizeof (readback), readback, &actual), 0);
	REQUIRE(actual == sizeof (readback));
	REQUIRE(memcmp(readback, payload, actual) == 0);
	CHECK(zfs_fskit_read(pool, file, 0, 11, readback, &actual), 0);
	REQUIRE(actual == 11);
	for (size_t i = 0; i < actual; i++)
		REQUIRE(readback[i] == 0);
	zfs_item_attrs_t attrs;
	bool consumed;
	CHECK(zfs_fskit_truncate_getattr(pool, file, 130, &attrs, &consumed), 0);
	REQUIRE(consumed && attrs.obj_id == file && attrs.size == 130);
	CHECK(zfs_fskit_truncate_getattr(pool, file, UINT64_MAX, &attrs,
	    &consumed), EFBIG);
	REQUIRE(!consumed);
	CHECK(zfs_fskit_truncate_getattr(pool, a, UINT64_MAX, &attrs,
	    &consumed), 0);
	REQUIRE(!consumed && attrs.obj_id == a && S_ISDIR(attrs.mode));
	CHECK(zfs_fskit_truncate(pool, file, 150), 0);
	CHECK(zfs_fskit_read(pool, file, 129, 40, readback, &actual), 0);
	REQUIRE(actual == 21 && readback[0] == payload[118]);
	for (size_t i = 1; i < actual; i++)
		REQUIRE(readback[i] == 0);

	CHECK(zfs_fskit_unlink(pool, root, "a", a, true), ENOTEMPTY);
	CHECK(zfs_fskit_rename(pool, root, "a", a, a, "cycle", 0, false), EINVAL);
	CHECK(zfs_fskit_create(pool, b, "target", S_IFREG | 0600, uid, gid,
	    &old_target), 0);
	unsigned char marker = 0xae;
	CHECK(zfs_fskit_write(pool, old_target, 0, 1, &marker, &actual), 0);
	CHECK(zfs_fskit_rename(pool, a, "file", file, b, "target", 0, true), EEXIST);
	CHECK(zfs_fskit_rename(pool, a, "file", file, b, "target", old_target, false),
	    EEXIST);
	CHECK(zfs_fskit_rename(pool, a, "file", file, b, "target", old_target, true), 0);
	CHECK(zfs_fskit_lookup(pool, a, "file", &other), ENOENT);
	verify_entry(pool, b, "target", file);
	CHECK(zfs_fskit_read(pool, old_target, 0, 1, readback, &actual), 0);
	REQUIRE(actual == 1 && readback[0] == marker);

	CHECK(zfs_fskit_getattr(pool, old_target, &attrs), 0);
	REQUIRE(attrs.nlink == 0);
	CHECK(zfs_fskit_reclaim(pool, old_target), 0);
	REQUIRE(zfs_fskit_getattr(pool, old_target, &attrs) != 0);
	absent = true;
	REQUIRE(zfs_fskit_lookup_checked(pool, old_target, ".", &other,
	    &absent) != 0 && !absent);
	CHECK(zfs_fskit_rename(pool, root, "a", a, b, "moved", 0, false), 0);
	verify_entry(pool, b, "moved", a);
	verify_entry(pool, a, "..", b);
	CHECK(zfs_fskit_getattr(pool, root, &attrs), 0);
	REQUIRE(attrs.nlink == 3 && attrs.size == 3);
	CHECK(zfs_fskit_getattr(pool, b, &attrs), 0);
	REQUIRE(attrs.nlink == 3 && attrs.size == 4);
	verify_directory(pool, b, a, file);

	uint64_t source_dir, target_dir;
	CHECK(zfs_fskit_create(pool, root, "source", S_IFDIR | 0755, uid, gid,
	    &source_dir), 0);
	CHECK(zfs_fskit_create(pool, root, "destination", S_IFDIR | 0755, uid, gid,
	    &target_dir), 0);
	CHECK(zfs_fskit_rename(pool, root, "source", source_dir,
	    root, "destination", target_dir, true), 0);
	verify_entry(pool, root, "destination", source_dir);
	CHECK(zfs_fskit_reclaim(pool, target_dir), 0);
	CHECK(zfs_fskit_getattr(pool, root, &attrs), 0);
	REQUIRE(attrs.nlink == 4 && attrs.size == 4);
	CHECK(zfs_fskit_unlink(pool, root, "destination", source_dir, true), 0);
	CHECK(zfs_fskit_reclaim(pool, source_dir), 0);

	CHECK(zfs_fskit_link(pool, file, a, "alias"), 0);
	CHECK(zfs_fskit_link(pool, file, a, "alias"), EEXIST);
	CHECK(zfs_fskit_link(pool, a, b, "dir-alias"), EPERM);
	CHECK(zfs_fskit_getattr(pool, file, &attrs), 0);
	REQUIRE(attrs.nlink == 2);
	CHECK(zfs_fskit_rename(pool, a, "alias", file, b, "target", file, true), 0);
	verify_entry(pool, a, "alias", file);

	char long_target[1024], target[sizeof (long_target)];
	for (size_t i = 0; i < sizeof (long_target) - 1; i++)
		long_target[i] = (char)('a' + i % 23);
	long_target[sizeof (long_target) - 1] = '\0';
	uint64_t symlink;
	CHECK(zfs_fskit_symlink(pool, a, "symbolic", long_target, uid, gid,
	    &symlink), 0);
	REQUIRE(file_object_info(pool, symlink).doi_bonus_size <
	    sizeof (long_target) - 1);
	zfs_fskit_metadata_t symlink_change = metadata_change;
	symlink_change.mode = 0755;
	zfs_item_attrs_t symlink_attrs;
	CHECK(zfs_fskit_set_metadata(pool, symlink, &symlink_change,
	    &symlink_attrs), 0);
	REQUIRE(symlink_attrs.mode == (S_IFLNK | 0755) &&
	    symlink_attrs.size == sizeof (long_target) - 1);
	REQUIRE(same_time(symlink_attrs.atime, symlink_change.atime));
	REQUIRE(same_time(symlink_attrs.mtime, symlink_change.mtime));
	REQUIRE(same_time(symlink_attrs.btime, symlink_change.btime));
	REQUIRE(symlink_attrs.flags == symlink_change.flags);
	CHECK(zfs_fskit_readlink(pool, symlink, target, sizeof (target) - 1),
	    ERANGE);
	CHECK(zfs_fskit_readlink(pool, symlink, target, sizeof (target)), 0);
	REQUIRE(memcmp(target, long_target, sizeof (target)) == 0);
	/* Expanding the ACL must preserve the long target in the SA spill. */
	symlink_change = (zfs_fskit_metadata_t){ .fields = ZFS_FSKIT_META_MODE,
	    .mode = 0604 };
	CHECK(zfs_fskit_set_metadata(pool, symlink, &symlink_change, &attrs), 0);
	symlink_attrs.mode = S_IFLNK | 0604;
	symlink_attrs.ctime = attrs.ctime;
	verify_metadata_snapshot(&attrs, &symlink_attrs);
	CHECK(zfs_fskit_readlink(pool, symlink, target, sizeof (target)), 0);
	REQUIRE(memcmp(target, long_target, sizeof (target)) == 0);
	CHECK(zfs_fskit_readlink(pool, file, target, sizeof (target)), EINVAL);
	CHECK(zfs_fskit_symlink(pool, b, "empty", "", uid, gid, &other), EINVAL);

	/* Persist an unlinked file as if the service lost its last reference. */
	uint64_t pending;
	CHECK(zfs_fskit_create(pool, root, "pending", S_IFREG | 0600, uid, gid,
	    &pending), 0);
	CHECK(zfs_fskit_write(pool, pending, 0, 1, &marker, &actual), 0);
	CHECK(zfs_fskit_unlink(pool, root, "pending", pending, false), 0);
	CHECK(zfs_fskit_getattr(pool, pending, &attrs), 0);
	REQUIRE(attrs.nlink == 0);

	uint64_t small, sparse;
	unsigned char small_payload[2501] = {0};
	memcpy(small_payload, payload, 1101);
	CHECK(zfs_fskit_create(pool, root, "small", S_IFREG | 0600, uid, gid,
	    &small), 0);
	REQUIRE(file_object_info(pool, small).doi_data_block_size ==
	    SPA_MINBLOCKSIZE);
	CHECK(zfs_fskit_write(pool, small, 0, 701, small_payload, &actual), 0);
	REQUIRE(actual == 701);
	REQUIRE(file_object_info(pool, small).doi_data_block_size == 1024);
	/* The next write grows an existing block after a TXG has synced. */
	CHECK(zfs_fskit_sync(pool), 0);
	CHECK(zfs_fskit_write(pool, small, 701, 400, small_payload + 701,
	    &actual), 0);
	REQUIRE(actual == 400);
	REQUIRE(file_object_info(pool, small).doi_data_block_size == 1536);
	memset(small_payload + 31, marker, 37);
	CHECK(zfs_fskit_write(pool, small, 31, 37, small_payload + 31,
	    &actual), 0);
	REQUIRE(actual == 37);
	REQUIRE(file_object_info(pool, small).doi_data_block_size == 1536);
	CHECK(zfs_fskit_truncate(pool, small, 1000), 0);
	REQUIRE(file_object_info(pool, small).doi_data_block_size == 1536);
	memset(small_payload + 1000, 0, 101);
	CHECK(zfs_fskit_truncate(pool, small, sizeof (small_payload)), 0);
	REQUIRE(file_object_info(pool, small).doi_data_block_size == 2560);

	off_t sparse_offset = 2 * SPA_OLD_MAXBLOCKSIZE + 5;
	CHECK(zfs_fskit_create(pool, root, "sparse", S_IFREG | 0600, uid, gid,
	    &sparse), 0);
	CHECK(zfs_fskit_write(pool, sparse, sparse_offset, 1, &marker,
	    &actual), 0);
	REQUIRE(actual == 1);

	uint64_t readonly_object;
	CHECK(zfs_fskit_create(pool, root, "readonly", S_IFREG | 0400,
	    uid, gid, &readonly_object), 0);
	verify_xattr_engine(pool, file, readonly_object);
	fork_test_objects_t fork = verify_resource_fork_engine(pool, root,
	    readonly_object);
	CHECK(zfs_fskit_setxattr(pool, pending, ZFS_FSKIT_RESOURCE_FORK,
	    fork_test_value, sizeof (fork_test_value), 0), 0);
	fork_test_objects_t pending_fork = inspect_resource_fork(pool, pending,
	    sizeof (fork_test_value));
	uint64_t large_directory_files[LARGE_DIRECTORY_FILES];
	uint64_t large_directory = mutate_large_directory(pool, root,
	    large_directory_files);
	zfs_item_attrs_t metadata_dir;
	uint64_t metadata_file = test_metadata(pool, root, &metadata_dir);
	zfs_item_attrs_t link_attrs, link_target_attrs;
	test_symlink_metadata(pool, root, &link_attrs, &link_target_attrs);
	zfs_item_attrs_t created_metadata[ARRAY_SIZE(created_metadata_names)];
	test_created_metadata(pool, root, created_metadata);
	test_write_protection(pool, root, false);

	uint64_t guid;
	CHECK(fskit_pool_guid(pool, &guid), 0);
	CHECK(zfs_fskit_sync(""), EINVAL);
	CHECK(zfs_fskit_sync("unregistered"), EROFS);
	zfs_fskit_disable_test_writes(pool);
	CHECK(zfs_fskit_sync(pool), EROFS);
	CHECK(zfs_fskit_set_metadata(pool, metadata_file, &metadata_change,
	    &attrs), EROFS);
	CHECK(zfs_fskit_set_metadata(pool, metadata_dir.obj_id, &metadata_change,
	    &attrs), EROFS);
	CHECK(zfs_fskit_set_metadata(pool, link_attrs.obj_id, &metadata_change,
	    &attrs), EROFS);
	CHECK(zfs_fskit_truncate(pool, file, 0), EROFS);
	CHECK(zfs_fskit_truncate_getattr(pool, file, 0, &attrs, &consumed), EROFS);
	REQUIRE(!consumed);
	CHECK(zfs_fskit_getattr(pool, file, &attrs), 0);
	REQUIRE(attrs.size == 150);
	CHECK(zfs_fskit_read(pool, file, 11, 1, readback, &actual), 0);
	REQUIRE(actual == 1 && readback[0] == payload[0]);
	verify_xattr_engine_persisted(pool, file);
	CHECK(zfs_fskit_enable_test_writes(pool, guid ^ 1, paths,
	    FSKIT_POOL_VDEVS), EPERM);
	CHECK(zfs_fskit_enable_test_writes(pool, guid, paths,
	    FSKIT_POOL_VDEVS - 1), EPERM);
	CHECK(zfs_fskit_enable_test_writes(pool, guid, paths, FSKIT_POOL_VDEVS), 0);
	CHECK(zfs_fskit_sync(pool), 0);
	CHECK(fskit_pool_export(pool), 0);
	CHECK(fskit_pool_import(pool, paths), 0);
	test_write_protection(pool, root, true);
	verify_entry(pool, root, "fork-destination", fork.owner);
	verify_resource_fork_io_failure(pool, fork);
	verify_resource_fork_freed(pool, pending_fork, true);
	CHECK(zfs_fskit_unlink(pool, root, "fork-destination", fork.owner,
	    false), 0);
	verify_resource_fork_value(pool, fork.owner, sizeof (fork_test_value));
	CHECK(zfs_fskit_reclaim(pool, fork.owner), 0);
	CHECK(zfs_fskit_sync(pool), 0);
	verify_resource_fork_freed(pool, fork, true);
	verify_large_directory(pool, root, large_directory, large_directory_files);
	verify_symlink_metadata(pool, root, &link_attrs, &link_target_attrs);
	verify_created_metadata(pool, root, created_metadata);
	verify_entry(pool, root, "metadata", metadata_file);
	verify_metadata_file(pool, metadata_file, 0604, &attrs);
	verify_entry(pool, root, "metadata-dir", metadata_dir.obj_id);
	CHECK(zfs_fskit_getattr(pool, metadata_dir.obj_id, &attrs), 0);
	verify_metadata_snapshot(&attrs, &metadata_dir);
	REQUIRE((stored_metadata_flags(pool, metadata_dir.obj_id) &
	    (ZFS_SYSTEM | ZFS_HIDDEN | ZFS_NODUMP | ZFS_NO_EXECS_DENIED)) ==
	    (ZFS_SYSTEM | ZFS_HIDDEN | ZFS_NO_EXECS_DENIED));
	zfs_fskit_metadata_t restore_mode = { .fields = ZFS_FSKIT_META_MODE,
	    .mode = 0644 };
	CHECK(zfs_fskit_set_metadata(pool, metadata_file, &restore_mode, &attrs), 0);
	verify_metadata_file(pool, metadata_file, 0644, &attrs);
	CHECK(zfs_fskit_lookup(pool, root, "pending", &other), ENOENT);
	REQUIRE(zfs_fskit_getattr(pool, pending, &attrs) != 0);
	verify_entry(pool, root, "small", small);
	REQUIRE(file_object_info(pool, small).doi_data_block_size == 2560);
	CHECK(zfs_fskit_read(pool, small, 0, sizeof (readback), readback,
	    &actual), 0);
	REQUIRE(actual == sizeof (small_payload) &&
	    memcmp(readback, small_payload, actual) == 0);
	verify_entry(pool, root, "sparse", sparse);
	dmu_object_info_t sparse_info = file_object_info(pool, sparse);
	REQUIRE(sparse_info.doi_data_block_size == SPA_OLD_MAXBLOCKSIZE &&
	    sparse_info.doi_fill_count == 1);
	CHECK(zfs_fskit_read(pool, sparse, 0, sizeof (readback), readback,
	    &actual), 0);
	REQUIRE(actual == (size_t)sparse_offset + 1 &&
	    readback[sparse_offset] == marker);
	for (size_t i = 0; i < (size_t)sparse_offset; i++)
		REQUIRE(readback[i] == 0);
	verify_entry(pool, b, "moved", a);
	verify_entry(pool, b, "target", file);
	verify_xattr_engine_persisted(pool, file);
	verify_entry(pool, a, "alias", file);
	verify_entry(pool, a, "symbolic", symlink);
	CHECK(zfs_fskit_getattr(pool, symlink, &attrs), 0);
	verify_metadata_snapshot(&attrs, &symlink_attrs);
	CHECK(zfs_fskit_readlink(pool, symlink, target, sizeof (target)), 0);
	REQUIRE(memcmp(target, long_target, sizeof (target)) == 0);
	CHECK(zfs_fskit_unlink(pool, a, "symbolic", symlink, false), 0);
	CHECK(zfs_fskit_reclaim(pool, symlink), 0);
	CHECK(zfs_fskit_getattr(pool, file, &attrs), 0);
	REQUIRE(attrs.size == 150 && attrs.uid == uid && attrs.gid == gid &&
	    attrs.nlink == 2);
	REQUIRE(S_ISREG(attrs.mode) && (attrs.mode & 0777) == 0640);
	REQUIRE(file_object_info(pool, file).doi_data_block_size ==
	    SPA_OLD_MAXBLOCKSIZE);
	CHECK(zfs_fskit_read(pool, file, 11, sizeof (readback), readback, &actual), 0);
	REQUIRE(actual == 139 && memcmp(readback, payload, 119) == 0);
	CHECK(zfs_fskit_unlink(pool, b, "target", file, false), 0);
	CHECK(zfs_fskit_lookup(pool, b, "target", &other), ENOENT);
	CHECK(zfs_fskit_reclaim(pool, file), 0);
	verify_entry(pool, a, "alias", file);
	CHECK(zfs_fskit_getattr(pool, file, &attrs), 0);
	REQUIRE(attrs.nlink == 1);
	CHECK(zfs_fskit_unlink(pool, a, "alias", file, false), 0);
	CHECK(zfs_fskit_write(pool, file, 0, 1, &marker, &actual), 0);
	CHECK(zfs_fskit_reclaim(pool, file), 0);
	CHECK(zfs_fskit_unlink(pool, b, "moved", a, true), 0);
	CHECK(zfs_fskit_reclaim(pool, a), 0);
	CHECK(zfs_fskit_unlink(pool, root, "b", b, true), 0);
	CHECK(zfs_fskit_reclaim(pool, b), 0);
	CHECK(zfs_fskit_sync(pool), 0);
	CHECK(fskit_pool_export(pool), 0);
	fskit_pool_fini();
	puts("FSKit DMU mutations and export/import persistence passed");
	return (0);
}
