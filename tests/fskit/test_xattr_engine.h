/* SPDX-License-Identifier: CDDL-1.0 */

#ifndef FSKIT_TEST_XATTR_ENGINE_H
#define	FSKIT_TEST_XATTR_ENGINE_H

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

#endif
