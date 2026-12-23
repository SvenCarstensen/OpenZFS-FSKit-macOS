/* SPDX-License-Identifier: CDDL-1.0 */

#ifndef FSKIT_TEST_XATTR_ENGINE_H
#define	FSKIT_TEST_XATTR_ENGINE_H

#include <sys/dsl_dataset.h>
#include <sys/sa.h>
#include <sys/zfs_ioctl.h>
#include <sys/zfs_znode.h>
#include <sys/zfs_sa.h>
#include <sys/zio.h>

static const char xattr_test_name[] = "com.example.binary";
static const char xattr_test_empty[] = "com.example.empty";
static const unsigned char xattr_test_bytes[] = { 0x00, 0xff, 0x00, 0x23 };

static void
verify_xattr_engine_persisted(const char *pool, uint64_t object)
{
	unsigned char value[sizeof (xattr_test_bytes)];
	size_t size = sizeof (value);
	CHECK(zfs_fskit_getxattr(pool, object, xattr_test_name, value, &size), 0);
	REQUIRE(size == sizeof (xattr_test_bytes));
	REQUIRE(memcmp(value, xattr_test_bytes, size) == 0);
	CHECK(zfs_fskit_getxattr(pool, object, xattr_test_empty, NULL, &size),
	    ENOATTR);
	char names[sizeof (xattr_test_name)];
	size = sizeof (names);
	CHECK(zfs_fskit_listxattr(pool, object, names, &size), 0);
	REQUIRE(size == sizeof (names) && strcmp(names, xattr_test_name) == 0);
}

static void
verify_xattr_engine(const char *pool, uint64_t object, uint64_t readonly_object)
{
	size_t size = 0;
	CHECK(zfs_fskit_listxattr(pool, object, NULL, &size), 0);
	REQUIRE(size == 0);
	CHECK(zfs_fskit_getxattr(pool, object, xattr_test_name, NULL, &size),
	    ENOATTR);
	CHECK(zfs_fskit_setxattr(pool, readonly_object, xattr_test_name, NULL, 0,
	    0), EACCES);
	CHECK(zfs_fskit_setxattr(pool, object, xattr_test_name, NULL, 1, 0),
	    EINVAL);
	CHECK(zfs_fskit_setxattr(pool, object, "com.apple.system.Security",
	    NULL, 0, 0), EPERM);
	CHECK(zfs_fskit_setxattr(pool, object, xattr_test_name, NULL, 0,
	    ZFS_FSKIT_XATTR_CREATE | ZFS_FSKIT_XATTR_REPLACE), EINVAL);
	CHECK(zfs_fskit_setxattr(pool, object, xattr_test_name, NULL, 0,
	    ZFS_FSKIT_XATTR_REPLACE), ENOATTR);
	CHECK(zfs_fskit_setxattr(pool, object, xattr_test_empty, NULL, 0,
	    ZFS_FSKIT_XATTR_CREATE), 0);
	CHECK(zfs_fskit_setxattr(pool, object, xattr_test_empty, NULL, 0,
	    ZFS_FSKIT_XATTR_CREATE), EEXIST);
	unsigned char short_buffer = 0xae;
	size = 0;
	CHECK(zfs_fskit_getxattr(pool, object, xattr_test_empty, &short_buffer,
	    &size), 0);
	REQUIRE(size == 0 && short_buffer == 0xae);
	CHECK(zfs_fskit_setxattr(pool, object, xattr_test_name, xattr_test_bytes,
	    sizeof (xattr_test_bytes), ZFS_FSKIT_XATTR_CREATE), 0);
	CHECK(zfs_fskit_getxattr(pool, object, xattr_test_name, NULL, &size), 0);
	REQUIRE(size == sizeof (xattr_test_bytes));
	size = sizeof (short_buffer);
	CHECK(zfs_fskit_getxattr(pool, object, xattr_test_name, &short_buffer,
	    &size), ERANGE);
	REQUIRE(size == sizeof (xattr_test_bytes) && short_buffer == 0xae);
	size = sizeof (short_buffer);
	CHECK(zfs_fskit_listxattr(pool, object, &short_buffer, &size), ERANGE);
	REQUIRE(size == sizeof (xattr_test_name) + sizeof (xattr_test_empty));
	REQUIRE(short_buffer == 0xae);

	static unsigned char large[34 * 1024];
	static unsigned char readback[sizeof (large)];
	for (size_t i = 0; i < sizeof (large); i++)
		large[i] = (unsigned char)(i % 251);
	CHECK(zfs_fskit_setxattr(pool, object, xattr_test_name, large,
	    sizeof (large), ZFS_FSKIT_XATTR_REPLACE), 0);
	CHECK(zfs_fskit_setxattr(pool, object, xattr_test_empty, large,
	    sizeof (large), ZFS_FSKIT_XATTR_REPLACE), EFBIG);
	size = sizeof (readback);
	CHECK(zfs_fskit_getxattr(pool, object, xattr_test_name, readback, &size),
	    0);
	REQUIRE(size == sizeof (large) && memcmp(readback, large, size) == 0);
	CHECK(zfs_fskit_getxattr(pool, object, xattr_test_empty, NULL, &size), 0);
	REQUIRE(size == 0);
	CHECK(zfs_fskit_setxattr(pool, object, xattr_test_name, xattr_test_bytes,
	    sizeof (xattr_test_bytes), ZFS_FSKIT_XATTR_REPLACE), 0);
	CHECK(zfs_fskit_removexattr(pool, object, xattr_test_empty), 0);
	CHECK(zfs_fskit_removexattr(pool, object, xattr_test_empty), ENOATTR);
	verify_xattr_engine_persisted(pool, object);
}

static void
fixture_update_u64_sa(const char *pool, uint64_t file, zpl_attr_t attr,
    const uint64_t *value, uint64_t keep)
{
	objset_t *os;
	sa_attr_type_t *table;
	sa_handle_t *hdl;
	dmu_tx_t *tx;
	for (unsigned int attempt = 0; ; attempt++) {
		uint64_t sa_obj;
		CHECK(dmu_objset_hold(pool, FTAG, &os), 0);
		CHECK(zap_lookup(os, MASTER_NODE_OBJ, ZFS_SA_ATTRS, 8, 1,
		    &sa_obj), 0);
		CHECK(sa_setup(os, sa_obj, zfs_attr_table, ZPL_END, &table), 0);
		CHECK(sa_handle_get(os, file, NULL, SA_HDL_PRIVATE, &hdl), 0);
		tx = dmu_tx_create(os);
		dmu_tx_hold_sa(tx, hdl, B_TRUE);
		/* dmu_objset_hold() holds the pool configuration lock. */
		int error = dmu_tx_assign(tx, DMU_TX_NOWAIT);
		if (error == 0)
			break;
		dmu_tx_abort(tx);
		sa_handle_destroy(hdl);
		dmu_objset_rele(os, FTAG);
		REQUIRE(error == ERESTART && attempt < 100);
		usleep(10000);
	}
	if (value != NULL) {
		uint64_t updated = *value;
		if (keep != 0) {
			uint64_t old;
			CHECK(sa_lookup(hdl, table[attr], &old, sizeof (old)), 0);
			updated |= old & keep;
		}
		CHECK(sa_update(hdl, table[attr], &updated, sizeof (updated), tx), 0);
	} else {
		CHECK(sa_remove(hdl, table[attr], tx), 0);
	}
	sa_handle_destroy(hdl);
	dmu_tx_commit(tx);
	dmu_objset_rele(os, FTAG);
}

static void
verify_legacy_xattr_removal_guard(const char *pool, uint64_t root)
{
	const char *name = "legacy-xattr-file";
	const char *alias = "legacy-xattr-hardlink";
	const char *replacement = "legacy-xattr-replacement";
	uint64_t file, source, found;
	uid_t uid = getuid();
	gid_t gid = getgid();
	CHECK(zfs_fskit_create(pool, root, name, S_IFREG | 0600, uid, gid,
	    &file), 0);
	CHECK(zfs_fskit_create(pool, root, replacement, S_IFREG | 0600, uid,
	    gid, &source), 0);
	size_t count;
	CHECK(zfs_fskit_write(pool, file, 0, sizeof (xattr_test_bytes),
	    xattr_test_bytes, &count), 0);
	REQUIRE(count == sizeof (xattr_test_bytes));
	CHECK(zfs_fskit_link(pool, file, root, alias), 0);
	/* The guard uses only the nonzero SA pointer on this test file. */
	fixture_update_u64_sa(pool, file, ZPL_XATTR, &root, 0);

	CHECK(zfs_fskit_unlink(pool, root, alias, file, false), 0);
	CHECK(zfs_fskit_lookup(pool, root, alias, &found), ENOENT);
	CHECK(zfs_fskit_unlink(pool, root, name, file, false), ENOTSUP);
	CHECK(zfs_fskit_rename(pool, root, replacement, source, root, name,
	    file, true), ENOTSUP);
	CHECK(zfs_fskit_lookup(pool, root, name, &found), 0);
	REQUIRE(found == file);
	CHECK(zfs_fskit_lookup(pool, root, replacement, &found), 0);
	REQUIRE(found == source);
	zfs_item_attrs_t attrs;
	CHECK(zfs_fskit_getattr(pool, file, &attrs), 0);
	REQUIRE(attrs.nlink == 1 && attrs.size == sizeof (xattr_test_bytes));
	unsigned char readback[sizeof (xattr_test_bytes)];
	CHECK(zfs_fskit_read(pool, file, 0, sizeof (readback), readback,
	    &count), 0);
	REQUIRE(count == sizeof (readback) &&
	    memcmp(readback, xattr_test_bytes, count) == 0);

	fixture_update_u64_sa(pool, file, ZPL_XATTR, NULL, 0);
	CHECK(zfs_fskit_unlink(pool, root, name, file, false), 0);
	CHECK(zfs_fskit_reclaim(pool, file), 0);
	CHECK(zfs_fskit_lookup(pool, root, name, &found), ENOENT);
	CHECK(zfs_fskit_getattr(pool, file, &attrs), ENOENT);
	CHECK(zfs_fskit_unlink(pool, root, replacement, source, false), 0);
	CHECK(zfs_fskit_reclaim(pool, source), 0);
}

static unsigned char fork_test_value[ZFS_FSKIT_RESOURCE_FORK_MAX];

typedef struct fork_test_objects {
	uint64_t owner;
	uint64_t dir;
	uint64_t stream;
} fork_test_objects_t;

static fork_test_objects_t
inspect_resource_fork(const char *pool, uint64_t owner, size_t expected_size)
{
	objset_t *os;
	sa_attr_type_t *table;
	sa_handle_t *hdl;
	uint64_t sa_obj, dirent;
	fork_test_objects_t objects = { .owner = owner };
	CHECK(dmu_objset_hold(pool, FTAG, &os), 0);
	CHECK(zap_lookup(os, MASTER_NODE_OBJ, ZFS_SA_ATTRS, 8, 1, &sa_obj), 0);
	CHECK(sa_setup(os, sa_obj, zfs_attr_table, ZPL_END, &table), 0);
	CHECK(sa_handle_get(os, owner, NULL, SA_HDL_PRIVATE, &hdl), 0);
	CHECK(sa_lookup(hdl, table[ZPL_XATTR], &objects.dir, 8), 0);
	sa_handle_destroy(hdl);
	CHECK(zap_lookup(os, objects.dir, "macos:" ZFS_FSKIT_RESOURCE_FORK,
	    8, 1, &dirent), 0);
	REQUIRE(ZFS_DIRENT_TYPE(dirent) == DT_REG);
	objects.stream = ZFS_DIRENT_OBJ(dirent);
	CHECK(sa_handle_get(os, objects.dir, NULL, SA_HDL_PRIVATE, &hdl), 0);
	uint64_t flags, parent, size;
	CHECK(sa_lookup(hdl, table[ZPL_FLAGS], &flags, 8), 0);
	CHECK(sa_lookup(hdl, table[ZPL_PARENT], &parent, 8), 0);
	CHECK(sa_lookup(hdl, table[ZPL_SIZE], &size, 8), 0);
	REQUIRE((flags & ZFS_XATTR) && parent == owner && size == 3);
	sa_handle_destroy(hdl);
	CHECK(sa_handle_get(os, objects.stream, NULL, SA_HDL_PRIVATE, &hdl), 0);
	CHECK(sa_lookup(hdl, table[ZPL_FLAGS], &flags, 8), 0);
	CHECK(sa_lookup(hdl, table[ZPL_PARENT], &parent, 8), 0);
	CHECK(sa_lookup(hdl, table[ZPL_SIZE], &size, 8), 0);
	REQUIRE((flags & ZFS_XATTR) && parent == objects.dir &&
	    size == expected_size);
	sa_handle_destroy(hdl);
	dmu_objset_rele(os, FTAG);
	return (objects);
}

static void
verify_resource_fork_value(const char *pool, uint64_t owner, size_t expected)
{
	size_t size = 0;
	CHECK(zfs_fskit_getxattr(pool, owner, ZFS_FSKIT_RESOURCE_FORK, NULL,
	    &size), 0);
	REQUIRE(size == expected);
	unsigned char short_buffer = 0xae;
	size = 0;
	CHECK(zfs_fskit_getxattr(pool, owner, ZFS_FSKIT_RESOURCE_FORK,
	    &short_buffer, &size), expected == 0 ? 0 : ERANGE);
	REQUIRE(size == expected && short_buffer == 0xae);
	static unsigned char readback[sizeof (fork_test_value)];
	size = sizeof (readback);
	CHECK(zfs_fskit_getxattr(pool, owner, ZFS_FSKIT_RESOURCE_FORK, readback,
	    &size), 0);
	REQUIRE(size == expected && memcmp(fork_test_value, readback, size) == 0);
}

static void
verify_resource_fork_freed(const char *pool, fork_test_objects_t fork,
    bool owner_freed)
{
	objset_t *os;
	CHECK(dmu_objset_hold(pool, FTAG, &os), 0);
	CHECK(dmu_object_info(os, fork.dir, NULL), ENOENT);
	CHECK(dmu_object_info(os, fork.stream, NULL), ENOENT);
	CHECK(dmu_object_info(os, fork.owner, NULL), owner_freed ? ENOENT : 0);
	dmu_objset_rele(os, FTAG);
}

static void
verify_resource_fork_io_failure(const char *pool, fork_test_objects_t fork)
{
	CHECK(zfs_fskit_sync(pool), 0);
	objset_t *os;
	CHECK(dmu_objset_hold(pool, FTAG, &os), 0);
	zinject_record_t record = {
		.zi_objset = dmu_objset_id(os), .zi_object = fork.stream,
		.zi_start = 0, .zi_end = 0, .zi_level = 0, .zi_error = EIO,
		.zi_cmd = ZINJECT_DATA_FAULT,
	};
	dmu_objset_rele(os, FTAG);
	char name[ZFS_MAX_DATASET_NAME_LEN];
	(void) strlcpy(name, pool, sizeof (name));
	int injection;
	CHECK(zio_inject_fault(name, ZINJECT_FLUSH_ARC, &injection, &record), 0);
	int error = zfs_fskit_setxattr(pool, fork.owner, ZFS_FSKIT_RESOURCE_FORK,
	    fork_test_value, 473, ZFS_FSKIT_XATTR_REPLACE);
	CHECK(zio_clear_fault(injection), 0);
	CHECK(error, EIO);
	verify_resource_fork_value(pool, fork.owner, sizeof (fork_test_value));
}

static fork_test_objects_t
verify_resource_fork_engine(const char *pool, uint64_t root, uint64_t readonly)
{
	const char *name = ZFS_FSKIT_RESOURCE_FORK;
	uint64_t owner, alias, replacement;
	CHECK(zfs_fskit_create(pool, root, "fork-owner", S_IFREG | 0600,
	    geteuid(), getegid(), &owner), 0);
	CHECK(zfs_fskit_setxattr(pool, root, name, NULL, 0, 0), EPERM);
	CHECK(zfs_fskit_setxattr(pool, readonly, name, NULL, 0, 0), EACCES);
	CHECK(zfs_fskit_setxattr(pool, owner, name, NULL, 0,
	    ZFS_FSKIT_XATTR_REPLACE), ENOATTR);
	CHECK(zfs_fskit_removexattr(pool, owner, name), ENOATTR);
	CHECK(zfs_fskit_setxattr(pool, owner, name, NULL, 0,
	    ZFS_FSKIT_XATTR_CREATE), 0);
	CHECK(zfs_fskit_setxattr(pool, owner, name, NULL, 0,
	    ZFS_FSKIT_XATTR_CREATE), EEXIST);
	verify_resource_fork_value(pool, owner, 0);
	fork_test_objects_t empty = inspect_resource_fork(pool, owner, 0);
	CHECK(zfs_fskit_removexattr(pool, owner, name), 0);
	CHECK(zfs_fskit_sync(pool), 0);
	verify_resource_fork_freed(pool, empty, false);
	size_t size = 0;
	CHECK(zfs_fskit_listxattr(pool, owner, NULL, &size), 0);
	REQUIRE(size == 0);
	CHECK(zfs_fskit_getxattr(pool, owner, name, NULL, &size), ENOATTR);

	for (size_t i = 0; i < sizeof (fork_test_value); i++)
		fork_test_value[i] = (unsigned char)((i ^ (i >> 8)) % 251);
	CHECK(zfs_fskit_setxattr(pool, owner, xattr_test_name, xattr_test_bytes,
	    sizeof (xattr_test_bytes), ZFS_FSKIT_XATTR_CREATE), 0);
	CHECK(zfs_fskit_setxattr(pool, owner, name, fork_test_value, 257, 0), 0);
	fork_test_objects_t fork = inspect_resource_fork(pool, owner, 257);
	CHECK(zfs_fskit_sync(pool), 0);
	uint64_t available, used, available_objects, used_objects;
	CHECK(zfs_fskit_statfs(pool, &available, &used, &available_objects,
	    &used_objects), 0);
	CHECK(dsl_dataset_set_refquota(pool, ZPROP_SRC_LOCAL, used), 0);
	CHECK(zfs_fskit_setxattr(pool, owner, name, fork_test_value,
	    sizeof (fork_test_value), ZFS_FSKIT_XATTR_REPLACE), EDQUOT);
	verify_resource_fork_value(pool, owner, 257);
	CHECK(dsl_dataset_set_refquota(pool, ZPROP_SRC_LOCAL, 0), 0);
	CHECK(zfs_fskit_setxattr(pool, owner, name, fork_test_value,
	    sizeof (fork_test_value), ZFS_FSKIT_XATTR_REPLACE), 0);
	CHECK(zfs_fskit_setxattr(pool, owner, name, fork_test_value,
	    sizeof (fork_test_value) + 1, 0), EFBIG);
	verify_resource_fork_value(pool, owner, sizeof (fork_test_value));
	CHECK(zfs_fskit_setxattr(pool, owner, name, fork_test_value, 473, 0), 0);
	verify_resource_fork_value(pool, owner, 473);
	CHECK(zfs_fskit_setxattr(pool, owner, name, NULL, 0,
	    ZFS_FSKIT_XATTR_REPLACE), 0);
	verify_resource_fork_value(pool, owner, 0);
	CHECK(zfs_fskit_setxattr(pool, owner, name, fork_test_value,
	    sizeof (fork_test_value), 0), 0);
	fork_test_objects_t same = inspect_resource_fork(pool, owner,
	    sizeof (fork_test_value));
	REQUIRE(same.dir == fork.dir && same.stream == fork.stream);
	unsigned char inline_value[sizeof (xattr_test_bytes)];
	size = sizeof (inline_value);
	CHECK(zfs_fskit_getxattr(pool, owner, xattr_test_name, inline_value,
	    &size), 0);
	REQUIRE(size == sizeof (inline_value) &&
	    memcmp(inline_value, xattr_test_bytes, size) == 0);
	CHECK(zfs_fskit_removexattr(pool, owner, xattr_test_name), 0);
	char listed[sizeof (ZFS_FSKIT_RESOURCE_FORK)];
	size = sizeof (listed);
	CHECK(zfs_fskit_listxattr(pool, owner, listed, &size), 0);
	REQUIRE(size == sizeof (listed) && strcmp(listed, name) == 0);

	uint64_t immutable = ZFS_IMMUTABLE;
	fixture_update_u64_sa(pool, owner, ZPL_FLAGS, &immutable, UINT64_MAX);
	CHECK(zfs_fskit_setxattr(pool, owner, name, NULL, 0, 0), EPERM);
	CHECK(zfs_fskit_removexattr(pool, owner, name), EPERM);
	verify_resource_fork_value(pool, owner, sizeof (fork_test_value));
	uint64_t clear = 0;
	fixture_update_u64_sa(pool, owner, ZPL_FLAGS, &clear, ~immutable);
	uint64_t trivial = ZFS_ACL_TRIVIAL;
	fixture_update_u64_sa(pool, fork.stream, ZPL_FLAGS, &clear, ~trivial);
	CHECK(zfs_fskit_setxattr(pool, owner, name, NULL, 0, 0), ENOTSUP);
	CHECK(zfs_fskit_removexattr(pool, owner, name), ENOTSUP);
	CHECK(zfs_fskit_unlink(pool, root, "fork-owner", owner, false), ENOTSUP);
	verify_resource_fork_value(pool, owner, sizeof (fork_test_value));
	fixture_update_u64_sa(pool, fork.stream, ZPL_FLAGS, &trivial, UINT64_MAX);

	CHECK(zfs_fskit_link(pool, owner, root, "fork-alias"), 0);
	CHECK(zfs_fskit_lookup(pool, root, "fork-alias", &alias), 0);
	REQUIRE(alias == owner);
	CHECK(zfs_fskit_unlink(pool, root, "fork-owner", owner, false), 0);
	verify_resource_fork_value(pool, alias, sizeof (fork_test_value));
	CHECK(zfs_fskit_create(pool, root, "fork-destination", S_IFREG | 0600,
	    geteuid(), getegid(), &replacement), 0);
	CHECK(zfs_fskit_setxattr(pool, replacement, name, fork_test_value,
	    1234, 0), 0);
	fork_test_objects_t overwritten = inspect_resource_fork(pool,
	    replacement, 1234);
	CHECK(zfs_fskit_rename(pool, root, "fork-alias", owner, root,
	    "fork-destination", replacement, true), 0);
	verify_resource_fork_value(pool, replacement, 1234);
	CHECK(zfs_fskit_reclaim(pool, replacement), 0);
	CHECK(zfs_fskit_sync(pool), 0);
	verify_resource_fork_freed(pool, overwritten, true);
	return (fork);
}

#endif
