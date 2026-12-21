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

/* Reproduce two distinct keys from an older, byte-sensitive writer.
 * Only change the spelling of a regular fixture file in the same directory. */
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
	CHECK(fskit_pool_create(pool, paths), 0);
	uint64_t root, a, b, file, old_target, other;
	CHECK(zfs_fskit_root_obj(pool, &root), 0);
	uint64_t bytes_free, bytes_used, objects_free, objects_used;
	CHECK(zfs_fskit_statfs(pool, &bytes_free, &bytes_used,
	    &objects_free, &objects_used), 0);
	REQUIRE(bytes_free > 0 && bytes_used > 0 && objects_free > 0);
	verify_entry(pool, root, "..", root);
	test_unicode_conflicts(pool, root);

	uint32_t uid = getuid(), gid = getgid();
	/* A cached snapshot must reflect inheritance, not the caller's GID. */
	uint64_t group, nested;
	zfs_item_attrs_t initial, fresh;
	CHECK(zfs_fskit_create(pool, root, "group", S_IFDIR | S_ISGID | 0750,
	    uid, gid, &group), 0);
	CHECK(zfs_fskit_create_attrs(pool, group, "nested", S_IFDIR | 0750,
	    uid, gid + 1, &nested, &initial), 0);
	CHECK(zfs_fskit_getattr(pool, nested, &fresh), 0);
	REQUIRE(initial.obj_id == nested && initial.parent_id == group &&
	    initial.gid == gid && initial.gid == fresh.gid &&
	    initial.mode == fresh.mode && (initial.mode & S_ISGID) &&
	    initial.nlink == 2 && initial.size == 2);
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
	memset(long_target, 'x', sizeof (long_target) - 1);
	long_target[sizeof (long_target) - 1] = '\0';
	uint64_t symlink;
	CHECK(zfs_fskit_symlink(pool, a, "symbolic", long_target, uid, gid,
	    &symlink), 0);
	CHECK(zfs_fskit_readlink(pool, symlink, target, sizeof (target) - 1),
	    ERANGE);
	CHECK(zfs_fskit_readlink(pool, symlink, target, sizeof (target)), 0);
	REQUIRE(strcmp(target, long_target) == 0);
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

	uint64_t guid;
	CHECK(fskit_pool_guid(pool, &guid), 0);
	zfs_fskit_disable_test_writes(pool);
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
	REQUIRE(S_ISLNK(attrs.mode) && attrs.size == sizeof (long_target) - 1);
	CHECK(zfs_fskit_readlink(pool, symlink, target, sizeof (target)), 0);
	REQUIRE(strcmp(target, long_target) == 0);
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
