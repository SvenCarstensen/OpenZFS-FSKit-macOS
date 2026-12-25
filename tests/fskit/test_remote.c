// SPDX-License-Identifier: CDDL-1.0
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include "fskit_client.h"
#include "fskit_rpc.h"

#define REQUIRE(x) do { if (!(x)) { \
	fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); \
	exit(1); \
} } while (0)
#define EXPECT(x, e) do { int rc = (x); if (rc != (e)) { \
	fprintf(stderr, "%s:%d: %s returned %d (%s), expected %d\n", \
	    __FILE__, __LINE__, #x, rc, strerror(rc), (e)); \
	exit(1); \
} } while (0)

static const char pool[] = "fskit_lab";
static unsigned char expected[2 * FSR_MAX_IO + 19], got[sizeof (expected)];

#define SMOKE_NAME_PREFIX ".fskit-smoke-"
#define SMOKE_SUFFIX_LENGTH 32
#define SMOKE_HEADER_PREFIX "OpenZFS FSKit RPC smoke test\n"
#define SMOKE_HEADER_LENGTH (sizeof (SMOKE_HEADER_PREFIX) + SMOKE_SUFFIX_LENGTH)
#define SMOKE_BODY_LENGTH (8u * 1024 * 1024)
#define SMOKE_CHUNK_LENGTH (64u * 1024)
#define SMOKE_LENGTH (SMOKE_HEADER_LENGTH + SMOKE_BODY_LENGTH)

static void
transfer_smoke_chunk(zfs_fskit_remote_t *r, uint64_t obj, off_t offset,
    const void *payload, size_t length, bool write)
{
	size_t actual;
	if (write) {
		EXPECT(zfs_fskit_remote_write(r, obj, offset, length, payload,
		    &actual), 0);
		REQUIRE(actual == length);
	} else {
		unsigned char contents[SMOKE_CHUNK_LENGTH];
		EXPECT(zfs_fskit_remote_read(r, obj, offset, length, contents,
		    &actual), 0);
		REQUIRE(actual == length && !memcmp(contents, payload, length));
	}
}

static void
transfer_smoke_file(zfs_fskit_remote_t *r, uint64_t obj, const char *suffix,
    bool write)
{
	char header[SMOKE_HEADER_LENGTH + 1];
	(void) snprintf(header, sizeof (header), "%s%s\n",
	    SMOKE_HEADER_PREFIX, suffix);
	transfer_smoke_chunk(r, obj, 0, header, SMOKE_HEADER_LENGTH, write);

	/* Seed a fixed 64-bit linear congruential generator from the suffix. */
	uint64_t state = 0;
	for (const char *p = suffix; *p; p++)
		state = state * 31 + (unsigned char)*p;

	unsigned char chunk[SMOKE_CHUNK_LENGTH];
	for (size_t offset = SMOKE_HEADER_LENGTH; offset < SMOKE_LENGTH;
	    offset += sizeof (chunk)) {
		for (size_t i = 0; i < sizeof (chunk); i++) {
			state = state * UINT64_C(6364136223846793005) +
			    UINT64_C(1442695040888963407);
			chunk[i] = (unsigned char)(state >> 56);
		}
		transfer_smoke_chunk(r, obj, offset, chunk, sizeof (chunk), write);
	}

	if (!write) {
		unsigned char extra;
		size_t actual;
		EXPECT(zfs_fskit_remote_read(r, obj, SMOKE_LENGTH, sizeof (extra),
		    &extra, &actual), 0);
		REQUIRE(actual == 0);
	}
}

static int
test_smoke(const char *mode, const char *target_pool, const char *suffix)
{
	if (strlen(suffix) != SMOKE_SUFFIX_LENGTH ||
	    strspn(suffix, "0123456789abcdef") != SMOKE_SUFFIX_LENGTH) {
		fprintf(stderr, "UNIQUE_SUFFIX must be 32 lowercase hexadecimal "
		    "characters\n");
		return (2);
	}

	char name[sizeof (SMOKE_NAME_PREFIX) + SMOKE_SUFFIX_LENGTH];
	(void) snprintf(name, sizeof (name), "%s%s", SMOKE_NAME_PREFIX, suffix);
	uint64_t guid, root, obj;
	zfs_fskit_remote_t *r;
	EXPECT(zfs_fskit_remote_probe(target_pool, &guid), 0);
	EXPECT(zfs_fskit_remote_open(target_pool, guid, &r), 0);
	EXPECT(zfs_fskit_remote_root_obj(r, &root), 0);

	bool write = !strcmp(mode, "--smoke-write");
	if (write) {
		/* FSR_CREATE atomically rejects an existing name with EEXIST. */
		EXPECT(zfs_fskit_remote_create(r, root, name, S_IFREG | 0600,
		    getuid(), getgid(), &obj), 0);
	} else {
		zfs_item_attrs_t attr;
		EXPECT(zfs_fskit_remote_lookup(r, root, name, &obj), 0);
		EXPECT(zfs_fskit_remote_getattr(r, obj, &attr), 0);
		REQUIRE(S_ISREG(attr.mode) && attr.size == SMOKE_LENGTH);
	}
	transfer_smoke_file(r, obj, suffix, write);

	if (write) {
		EXPECT(zfs_fskit_remote_sync(r), 0);
	} else if (!strcmp(mode, "--smoke-remove")) {
		EXPECT(zfs_fskit_remote_unlink(r, root, name, obj, false), 0);
		EXPECT(zfs_fskit_remote_reclaim(r, obj), 0);
		EXPECT(zfs_fskit_remote_sync(r), 0);
		EXPECT(zfs_fskit_remote_lookup(r, root, name, &obj), ENOENT);
	}
	zfs_fskit_remote_close(r);
	printf("remote %s OK (%s/%s, %zu bytes)\n", mode + 2, target_pool,
	    name, SMOKE_LENGTH);
	return (0);
}

static int
seed_protection_fixture(const char *target_pool)
{
	const char prefix[] = "fskit_smoke_";
	const char data[] = "original protected data\n";
	static const struct {
		const char *name;
		uint32_t flag;
	} files[] = {
		{ "protection-imported-immutable.bin", UF_IMMUTABLE },
		{ "protection-imported-append-only.bin", UF_APPEND },
		{ "protection-imported-append-to-clear.bin", UF_APPEND },
	};
	if (strncmp(target_pool, prefix, sizeof (prefix) - 1) != 0 ||
	    strlen(target_pool) != sizeof (prefix) - 1 + 24 ||
	    strspn(target_pool + sizeof (prefix) - 1, "0123456789abcdef") != 24 ||
	    getenv("ZFS_FSKIT_SOCKET") == NULL) {
		fprintf(stderr, "Expected the disposable signed test pool and private socket.\n");
		return (2);
	}
	uint64_t guid, root;
	zfs_fskit_remote_t *r;
	EXPECT(zfs_fskit_remote_probe(target_pool, &guid), 0);
	EXPECT(zfs_fskit_remote_open(target_pool, guid, &r), 0);
	EXPECT(zfs_fskit_remote_root_obj(r, &root), 0);
	for (size_t i = 0; i < sizeof (files) / sizeof (files[0]); i++) {
		uint64_t obj;
		zfs_item_attrs_t attr;
		EXPECT(zfs_fskit_remote_create(r, root, files[i].name, S_IFREG | 0600,
		    getuid(), getgid(), &obj), 0);
		transfer_smoke_chunk(r, obj, 0, data, sizeof (data) - 1, true);
		zfs_fskit_metadata_t change = {
		    .fields = ZFS_FSKIT_META_FLAGS, .flags = files[i].flag };
		EXPECT(zfs_fskit_remote_set_metadata(r, obj, &change, &attr), 0);
		REQUIRE(attr.flags == files[i].flag);
	}
	EXPECT(zfs_fskit_remote_sync(r), 0);
	zfs_fskit_remote_close(r);
	return (0);
}

/* Distinguish invalid versions, handshake framing, and overlong I/O on
 * a valid, authenticated connection. No payload follows the oversized write. */
static void
test_handshake(uint64_t guid)
{
	struct sockaddr_un un;
	EXPECT(fsr_address(&un), 0);
	for (int i = 0; i < 4; i++) {
		int fd = socket(AF_UNIX, SOCK_STREAM, 0);
		REQUIRE(fd >= 0);
		REQUIRE(!connect(fd, (struct sockaddr *)&un, sizeof (un)));
		EXPECT(fsr_check_peer(fd), 0);
		fsr_request_t q = { .op = FSR_OPEN, .value = guid,
		    .version = i == 0 ? 0 : i == 3 ? FSR_VERSION - 1 : FSR_VERSION,
		    .length = i == 1 ? 1 : 0 };
		strlcpy(q.name, pool, sizeof (q.name));
		fsr_reply_t p;
		EXPECT(fsr_send(fd, &q, sizeof (q)), 0);
		EXPECT(fsr_recv(fd, &p, sizeof (p)), 0);
		REQUIRE(p.error == (i == 2 ? 0 : EPROTO));
		if (i == 2) {
			q.op = FSR_WRITE;
			q.length = FSR_MAX_WRITE + 1;
			EXPECT(fsr_send(fd, &q, sizeof (q)), 0);
			EXPECT(fsr_recv(fd, &p, sizeof (p)), ECONNRESET);
		}
		close(fd);
	}
}

static uint64_t
create_directory(zfs_fskit_remote_t *r, uint64_t parent, const char *name)
{
	uint64_t object;
	int rc = zfs_fskit_remote_create(r, parent, name, S_IFDIR | 0700,
	    getuid(), getgid(), &object);
	if (rc != 0) {
		fprintf(stderr, "mkdir %llu/%s returned %d (%s)\n",
		    (unsigned long long)parent, name, rc, strerror(rc));
		exit(1);
	}
	REQUIRE(object != 0);
	return (object);
}

static void
expect_resolved_name(zfs_fskit_remote_t *r, uint64_t dir, const char *name,
    uint64_t expected_obj, const char *expected_name)
{
	char resolved[sizeof (((zfs_dirent_t *)0)->name)];
	zfs_item_attrs_t attr;
	uint64_t found;
	bool absent;
	EXPECT(zfs_fskit_remote_lookup_resolved(r, dir, name, &found, &attr,
	    &absent, resolved, NULL), 0);
	REQUIRE(!absent && found == expected_obj &&
	    !strncmp(resolved, expected_name, sizeof (resolved)));
}

/* Existence checks must not create handles for or read any AppleDouble
 * contents. A new companion after the first lookup changes the result. */
static void
test_macl_companion(zfs_fskit_remote_t *r, uint64_t parent, uint64_t object,
    const char *name, const char *companion)
{
	uint64_t file;
	uint64_t dir = parent ? parent : object;
	EXPECT(zfs_fskit_remote_macl_probe(r, object, parent, name), ENOATTR);
	EXPECT(zfs_fskit_remote_create(r, dir, companion, S_IFREG | 0600,
	    getuid(), getgid(), &file), 0);
	EXPECT(zfs_fskit_remote_macl_probe(r, object, parent, name), ENOTSUP);
	EXPECT(zfs_fskit_remote_remove(r, dir, companion, file), 0);
	EXPECT(zfs_fskit_remote_reclaim(r, file), 0);
	EXPECT(zfs_fskit_remote_macl_probe(r, object, parent, name), ENOATTR);
}

/* A stock 4 KiB macOS AppleDouble with only a system provenance
 * entry. Use big-endian fields and dummy values for its private data. */
static void
test_provenance_companion(zfs_fskit_remote_t *r, uint64_t dir,
    const char *name, uint64_t sidecar, uint64_t owner)
{
	unsigned char bytes[4096] = {0, 5, 0x16, 7, 0, 2};
#define PUT16(at, n) do { bytes[at] = (n) >> 8; bytes[(at) + 1] = (n) & 255; } while (0)
	PUT16(24, 2);
	PUT16(28, 9);
	PUT16(32, 50);
	PUT16(36, 3760);
	PUT16(40, 2);
	PUT16(44, 3810);
	PUT16(48, 286);
	memcpy(bytes + 84, "ATTR", 4);
	PUT16(94, 3810);
	PUT16(98, 152);
	PUT16(102, 11);
	PUT16(118, 1);
	PUT16(122, 152);
	PUT16(126, 11);
	bytes[130] = 21;
	memcpy(bytes + 131, "com.apple.provenance", 21);
	memset(bytes + 152, 0x5e, 11);
	PUT16(3812, 256);
	PUT16(3816, 256);
	PUT16(3824, 30);
	memcpy(bytes + 3826, "This resource fork intentionally left blank   ", 46);
	memcpy(bytes + 4066, bytes + 3810, 16);
	PUT16(4090, 28);
	PUT16(4092, 30);
	PUT16(4094, 65535);
#undef PUT16
	const size_t mutation[] = {0, 50, 81, 102, 132, 3811, 3960, 4095,
	    0, 103, 127, 152, 162};
	for (size_t i = 0; i < sizeof (mutation) / sizeof (mutation[0]); i++) {
		uint64_t found;
		zfs_item_attrs_t attr;
		char stored[ZFS_FSKIT_NAME_SIZE];
		bool absent;
		zfs_fskit_companion_t fallback = ZFS_FSKIT_COMPANION_NONE;
		size_t actual;
		if (i && !mutation[i]) {
			bytes[103] = bytes[127] = 0;
			memset(bytes + 152, 0, 11);
		}
		if (mutation[i])
			bytes[mutation[i]] ^= 1;
		EXPECT(zfs_fskit_remote_write(r, sidecar, 0, sizeof (bytes),
		    bytes, &actual), 0);
		REQUIRE(actual == sizeof (bytes));
		EXPECT(zfs_fskit_remote_lookup_resolved(r, dir, name, &found,
		    &attr, &absent, stored, &fallback), 0);
		REQUIRE(found == owner && !absent && fallback == (mutation[i] ?
		    ZFS_FSKIT_COMPANION_LEGACY : ZFS_FSKIT_COMPANION_PROVENANCE));
		if (mutation[i])
			bytes[mutation[i]] ^= 1;
	}
}

static void
test_unicode_names(zfs_fskit_remote_t *r, uint64_t parent)
{
	static const char nfd[] =
	    "20mmbox-c\u030Cr\u030Cs\u030Cr\u030Ce\u030Ca\u0301.stl";
	static const char nfc[] = "20mmbox-\u010D\u0159\u0161\u0159\u011B\u00E1.stl";
	static const char other[] = "\u6A21\u578B-\U0001F9EA #%.stl";
	static const struct {
		const char *name;
		const char *alternate;
	} names[] = {
		{ nfd, nfc },
		{ nfc, nfd },
		{ other, other },
	};
	const char directory[] = "Ger\u00E4te";
	const char alternate_directory[] = "Gera\u0308te";
	const unsigned char payload[] = { 0x00, 0x7f, 0x80, 0xff };
	uint64_t dir = create_directory(r, parent, directory);
	uint64_t found;
	expect_resolved_name(r, parent, alternate_directory, dir, directory);
	EXPECT(zfs_fskit_remote_create(r, parent, alternate_directory,
	    S_IFDIR | 0700, getuid(), getgid(), &found), EEXIST);

	for (size_t i = 0; i < sizeof (names) / sizeof (names[0]); i++) {
		const char *name = names[i].name;
		const char *alternate = names[i].alternate;
		char renamed[64], renamed_alternate[64];
		int length = snprintf(renamed, sizeof (renamed), "copy-%s", name);
		REQUIRE(length > 0 && (size_t)length < sizeof (renamed));
		length = snprintf(renamed_alternate, sizeof (renamed_alternate),
		    "copy-%s", alternate);
		REQUIRE(length > 0 && (size_t)length < sizeof (renamed_alternate));

		uint64_t obj;
		size_t actual, count;
		zfs_readdir_entry_t entries[2];
		EXPECT(zfs_fskit_remote_create(r, dir, name, S_IFREG | 0600,
		    getuid(), getgid(), &obj), 0);
		EXPECT(zfs_fskit_remote_write(r, obj, 0, sizeof (payload), payload,
		    &actual), 0);
		REQUIRE(actual == sizeof (payload));
		expect_resolved_name(r, dir, name, obj, name);
		expect_resolved_name(r, dir, alternate, obj, name);
		char sibling[ZFS_FSKIT_NAME_SIZE] = "._", resolved[ZFS_FSKIT_NAME_SIZE];
		REQUIRE(strlcpy(sibling + 2, name, sizeof (sibling) - 2) <
		    sizeof (sibling) - 2);
		uint64_t sidecar;
		zfs_item_attrs_t attr;
		bool missing;
		zfs_fskit_companion_t companion = ZFS_FSKIT_COMPANION_NONE;
		EXPECT(zfs_fskit_remote_create(r, dir, sibling, S_IFREG | 0600,
		    getuid(), getgid(), &sidecar), 0);
		EXPECT(zfs_fskit_remote_lookup_resolved(r, dir, alternate,
		    &found, &attr, &missing, resolved, &companion), 0);
		REQUIRE(!missing && companion == ZFS_FSKIT_COMPANION_LEGACY && found == obj);
		test_provenance_companion(r, dir, alternate, sidecar, obj);
		EXPECT(zfs_fskit_remote_remove(r, dir, sibling, sidecar), 0);
		EXPECT(zfs_fskit_remote_reclaim(r, sidecar), 0);
		EXPECT(zfs_fskit_remote_lookup_resolved(r, dir, alternate,
		    &found, &attr, &missing, resolved, &companion), 0);
		REQUIRE(!missing && !companion && found == obj);
		EXPECT(zfs_fskit_remote_create(r, dir, alternate, S_IFREG | 0600,
		    getuid(), getgid(), &found), EEXIST);
		EXPECT(zfs_fskit_remote_readdir_batch(r, dir, 0, false, entries,
		    2, &count), 0);
		REQUIRE(count == 1 && entries[0].dirent.obj_id == obj &&
		    !strcmp(entries[0].dirent.name, name));

		EXPECT(zfs_fskit_remote_rename(r, dir, alternate, obj, dir, renamed,
		    0, false), 0);
		EXPECT(zfs_fskit_remote_lookup(r, dir, alternate, &found), ENOENT);
		expect_resolved_name(r, dir, renamed_alternate, obj, renamed);
		EXPECT(zfs_fskit_remote_readdir_batch(r, dir, 0, true, entries,
		    2, &count), 0);
		REQUIRE(count == 1 && entries[0].dirent.obj_id == obj &&
		    !strcmp(entries[0].dirent.name, renamed));
		REQUIRE(entries[0].attrs.obj_id == obj &&
		    entries[0].attrs.size == sizeof (payload));
		unsigned char contents[sizeof (payload)];
		EXPECT(zfs_fskit_remote_read(r, obj, 0, sizeof (contents),
		    contents, &actual), 0);
		REQUIRE(actual == sizeof (payload) &&
		    !memcmp(contents, payload, sizeof (payload)));

		EXPECT(zfs_fskit_remote_remove(r, dir, renamed_alternate, obj), 0);
		EXPECT(zfs_fskit_remote_reclaim(r, obj), 0);
		EXPECT(zfs_fskit_remote_lookup(r, dir, renamed, &found), ENOENT);
	}
	EXPECT(zfs_fskit_remote_unlink(r, parent, alternate_directory, dir,
	    true), 0);
	EXPECT(zfs_fskit_remote_reclaim(r, dir), 0);
}

static void
test_readdir_pages(zfs_fskit_remote_t *r, uint64_t dir, uint64_t file,
    uint64_t subdirectory, uint64_t symlink)
{
	zfs_readdir_entry_t names[2], entries[2];
	size_t count;
	EXPECT(zfs_fskit_remote_readdir_batch(r, file, 0, false, names, 2,
	    &count), ENOTDIR);
	EXPECT(zfs_fskit_remote_readdir_batch(r, dir, 0, false, names, 2,
	    &count), 0);
	REQUIRE(count == 2 && names[0].dirent.next_cookie != 0 &&
	    names[1].dirent.next_cookie != names[0].dirent.next_cookie);
	REQUIRE(names[0].attrs.obj_id == 0 && names[1].attrs.obj_id == 0);

	/* A partially filled FSKit packer resumes inside the previous batch. */
	EXPECT(zfs_fskit_remote_readdir_batch(r, dir,
	    names[0].dirent.next_cookie, true, entries, 2, &count), 0);
	REQUIRE(count == 2 && entries[0].dirent.obj_id == names[1].dirent.obj_id);
	REQUIRE(entries[0].dirent.next_cookie == names[1].dirent.next_cookie);
	REQUIRE((entries[0].attrs.mode & S_IFMT) == names[1].attrs.mode);
	REQUIRE(entries[0].attrs.obj_id == entries[0].dirent.obj_id &&
	    entries[1].attrs.obj_id == entries[1].dirent.obj_id);
	const zfs_readdir_entry_t *items[] = { &names[0], &entries[0], &entries[1] };
	unsigned seen = 0;
	for (size_t i = 0; i < sizeof (items) / sizeof (items[0]); i++) {
		const zfs_readdir_entry_t *entry = items[i];
		uint32_t type = entry->attrs.mode & S_IFMT;
		if (!strcmp(entry->dirent.name, "part")) {
			REQUIRE(entry->dirent.obj_id == file && type == S_IFREG);
			seen |= 1;
		} else if (!strcmp(entry->dirent.name, "nested")) {
			REQUIRE(entry->dirent.obj_id == subdirectory && type == S_IFDIR);
			seen |= 2;
		} else {
			REQUIRE(!strcmp(entry->dirent.name, "soft") &&
			    entry->dirent.obj_id == symlink && type == S_IFLNK);
			seen |= 4;
		}
	}
	REQUIRE(seen == 7);
	EXPECT(zfs_fskit_remote_readdir_batch(r, dir,
	    names[1].dirent.next_cookie, true, entries, 2, &count), 0);
	REQUIRE(count == 1);
	EXPECT(zfs_fskit_remote_readdir_batch(r, dir,
	    entries[0].dirent.next_cookie, false, entries, 2, &count), 0);
	REQUIRE(count == 0);
}

static void
test_readdir_without_handles(zfs_fskit_remote_t *r, uint64_t root)
{
	zfs_readdir_entry_t entries[2];
	size_t count;
	EXPECT(zfs_fskit_remote_readdir_batch(r, root, 0, true, entries, 2,
	    &count), 0);
	REQUIRE(count == 1 && !strcmp(entries[0].dirent.name, "data"));
	zfs_item_attrs_t attr = entries[0].attrs;
	REQUIRE(attr.obj_id == entries[0].dirent.obj_id && S_ISREG(attr.mode));
	REQUIRE(attr.size == sizeof (expected) && attr.uid == getuid());
	EXPECT(zfs_fskit_remote_getattr(r, attr.obj_id, &attr), ESTALE);
}

static void
test_truncate_getattr(zfs_fskit_remote_t *r, uint64_t file, uint64_t dir)
{
	zfs_item_attrs_t attr, current;
	bool consumed = true;
	EXPECT(zfs_fskit_remote_truncate_getattr(r, file, UINT64_MAX, &attr,
	    &consumed), EFBIG);
	REQUIRE(!consumed);
	EXPECT(zfs_fskit_remote_truncate_getattr(r, dir, UINT64_MAX, &attr,
	    &consumed), 0);
	REQUIRE(!consumed && attr.obj_id == dir && S_ISDIR(attr.mode));
	EXPECT(zfs_fskit_remote_truncate_getattr(r, file, sizeof (expected),
	    &attr, &consumed), 0);
	REQUIRE(consumed && attr.obj_id == file && S_ISREG(attr.mode));
	REQUIRE(attr.size == sizeof (expected) && attr.uid == getuid());
	EXPECT(zfs_fskit_remote_getattr(r, file, &current), 0);
	REQUIRE(attr.mode == current.mode && attr.nlink == current.nlink &&
	    attr.mtime.tv_sec == current.mtime.tv_sec &&
	    attr.mtime.tv_nsec == current.mtime.tv_nsec &&
	    attr.ctime.tv_sec == current.ctime.tv_sec &&
	    attr.ctime.tv_nsec == current.ctime.tv_nsec);
}

static int
test_handles(void)
{
	const unsigned groups = 256, directories = 256;
	const char *socket_path = getenv("ZFS_FSKIT_SOCKET");
	REQUIRE(socket_path != NULL && *socket_path != '\0');

	zfs_fskit_remote_t *r;
	uint64_t guid, root, first_group = 0, first = 0, last = 0, object;
	zfs_item_attrs_t attr;
	EXPECT(zfs_fskit_remote_probe(pool, &guid), 0);
	EXPECT(zfs_fskit_remote_open(pool, guid, &r), 0);
	EXPECT(zfs_fskit_remote_root_obj(r, &root), 0);

	/* Keep each issued handle live, as it can be during a large copy.
	 * The 65,536 leaves alone fill the former per-connection table. */
	for (unsigned i = 0; i < groups; i++) {
		char group_name[32];
		(void) snprintf(group_name, sizeof (group_name), "group-%u", i);
		uint64_t group = create_directory(r, root, group_name);
		if (i == 0)
			first_group = group;
		for (unsigned j = 0; j < directories; j++) {
			char name[32];
			(void) snprintf(name, sizeof (name), "dir-%u", j);
			last = create_directory(r, group, name);
			if (i == 0 && j == 0)
				first = last;
		}
	}

	EXPECT(zfs_fskit_remote_getattr(r, first, &attr), 0);
	REQUIRE(S_ISDIR(attr.mode) && attr.obj_id == first);
	EXPECT(zfs_fskit_remote_getattr(r, last, &attr), 0);
	REQUIRE(S_ISDIR(attr.mode) && attr.obj_id == last);
	EXPECT(zfs_fskit_remote_root_obj(r, &object), 0);
	REQUIRE(object == root);
	EXPECT(zfs_fskit_remote_lookup(r, first_group, "dir-0", &object), 0);
	REQUIRE(object == first);
	EXPECT(zfs_fskit_remote_lookup(r, first_group, "absent", &object), ENOENT);
	EXPECT(zfs_fskit_remote_getattr(r, UINT64_MAX, &attr), ESTALE);

	/* Reclaim drops authorization while leaving the linked directory intact. */
	EXPECT(zfs_fskit_remote_reclaim(r, first), 0);
	EXPECT(zfs_fskit_remote_getattr(r, first, &attr), ESTALE);
	EXPECT(zfs_fskit_remote_reclaim(r, first), ESTALE);
	EXPECT(zfs_fskit_remote_lookup(r, first_group, "dir-0", &object), 0);
	REQUIRE(object == first);
	EXPECT(zfs_fskit_remote_getattr(r, object, &attr), 0);
	REQUIRE(S_ISDIR(attr.mode) && attr.nlink != 0);
	(void) create_directory(r, object, "after-reclaim");

	/* Leave an unlinked directory and a replaced directory open until close. */
	uint64_t removed = create_directory(r, first, "removed");
	uint64_t source = create_directory(r, first, "source");
	uint64_t replaced = create_directory(r, first, "replaced");
	EXPECT(zfs_fskit_remote_unlink(r, first, "removed", removed, true), 0);
	EXPECT(zfs_fskit_remote_rename(r, first, "source", source, first,
	    "replaced", replaced, true), 0);
	EXPECT(zfs_fskit_remote_getattr(r, removed, &attr), 0);
	REQUIRE(attr.nlink == 0);
	EXPECT(zfs_fskit_remote_getattr(r, replaced, &attr), 0);
	REQUIRE(attr.nlink == 0);
	uint64_t available, used, available_objects, before, after;
	EXPECT(zfs_fskit_remote_sync(r), 0);
	EXPECT(zfs_fskit_remote_statfs(r, &available, &used, &available_objects,
	    &before), 0);
	zfs_fskit_remote_close(r);

	/* A fresh connection must acquire handles for persistent objects again. */
	EXPECT(zfs_fskit_remote_open(pool, guid, &r), 0);
	EXPECT(zfs_fskit_remote_statfs(r, &available, &used, &available_objects,
	    &after), 0);
	REQUIRE(before == after + 2);
	EXPECT(zfs_fskit_remote_getattr(r, root, &attr), ESTALE);
	EXPECT(zfs_fskit_remote_root_obj(r, &object), 0);
	REQUIRE(object == root);
	EXPECT(zfs_fskit_remote_getattr(r, first_group, &attr), ESTALE);
	EXPECT(zfs_fskit_remote_lookup(r, root, "group-0", &object), 0);
	REQUIRE(object == first_group);
	EXPECT(zfs_fskit_remote_lookup(r, first_group, "dir-0", &object), 0);
	REQUIRE(object == first);
	EXPECT(zfs_fskit_remote_lookup(r, first, "after-reclaim", &object), 0);
	zfs_fskit_remote_close(r);
	printf("remote handles OK (%u live directories before reclaim)\n",
	    1 + groups * (1 + directories));
	return (0);
}

/* Compare the CREATE reply with a fresh read of the committed ZPL SA. */
static void
check_created(zfs_fskit_remote_t *r, uint64_t obj, const zfs_item_attrs_t *snap)
{
	zfs_item_attrs_t a;
	EXPECT(zfs_fskit_remote_getattr(r, obj, &a), 0);
	REQUIRE(a.obj_id == obj && snap->obj_id == obj &&
	    snap->parent_id == a.parent_id && snap->mode == a.mode &&
	    snap->uid == a.uid && snap->gid == a.gid && snap->size == a.size &&
	    snap->flags == a.flags && snap->nlink == a.nlink);
#define	CHECK_TIME(x) REQUIRE(snap->x.tv_sec == a.x.tv_sec && \
	    snap->x.tv_nsec == a.x.tv_nsec)
	CHECK_TIME(atime);
	CHECK_TIME(mtime);
	CHECK_TIME(ctime);
	CHECK_TIME(btime);
#undef CHECK_TIME
}

struct metadata_reader {
	zfs_fskit_remote_t *remote;
	uint64_t object;
	unsigned char marker;
};

static void *
read_metadata(void *arg)
{
	const struct metadata_reader *job = arg;
	const char key[] = "com.apple.FinderInfo";
	unsigned char value[32];
	char names[128];
	for (int i = 0; i < 48; i++) {
		size_t len = sizeof (value);
		EXPECT(zfs_fskit_remote_getxattr(job->remote, job->object,
		    key, value, &len), 0);
		REQUIRE(len == sizeof (value) && value[0] == job->marker &&
		    value[len - 1] == job->marker);
		len = sizeof (names);
		EXPECT(zfs_fskit_remote_listxattr(job->remote, job->object,
		    names, &len), 0);
		REQUIRE(len == sizeof (key) && !memcmp(names, key, len));
	}
	return (NULL);
}

static void
test_metadata_readers(zfs_fskit_remote_t *r, uint64_t parent)
{
	struct metadata_reader jobs[4];
	pthread_t threads[4];
	const char *names[] = { "tag-a", "tag-b", "tag-c", "tag-d" };
	for (unsigned i = 0; i < 4; i++) {
		unsigned char payload[32];
		jobs[i].remote = r;
		jobs[i].marker = i + 1;
		memset(payload, jobs[i].marker, sizeof (payload));
		EXPECT(zfs_fskit_remote_create(r, parent, names[i],
		    S_IFREG | 0600, getuid(), getgid(), &jobs[i].object), 0);
		EXPECT(zfs_fskit_remote_setxattr(r, jobs[i].object,
		    "com.apple.FinderInfo", payload, sizeof (payload), 0), 0);
	}
	for (unsigned i = 0; i < 4; i++)
		REQUIRE(pthread_create(&threads[i], NULL, read_metadata, &jobs[i]) == 0);
	for (unsigned i = 0; i < 4; i++)
		REQUIRE(pthread_join(threads[i], NULL) == 0);
	for (unsigned i = 0; i < 4; i++) {
		EXPECT(zfs_fskit_remote_remove(r, parent, names[i], jobs[i].object), 0);
		EXPECT(zfs_fskit_remote_reclaim(r, jobs[i].object), 0);
		EXPECT(zfs_fskit_remote_remove(r, parent, names[i], jobs[i].object), ESTALE);
	}
}

int
main(int argc, char **argv)
{
	if (argc == 4 && (!strcmp(argv[1], "--smoke-write") ||
	    !strcmp(argv[1], "--smoke-verify") ||
	    !strcmp(argv[1], "--smoke-remove")))
		return (test_smoke(argv[1], argv[2], argv[3]));
	if (argc == 2 && !strcmp(argv[1], "handles"))
		return (test_handles());
	if (argc == 3 && !strcmp(argv[1], "--seed-protection"))
		return (seed_protection_fixture(argv[2]));
	if (argc != 2 || (strcmp(argv[1], "write") &&
	    strcmp(argv[1], "verify") && strcmp(argv[1], "readonly"))) {
		fprintf(stderr, "usage: %s <write|verify|readonly|handles>\n"
		    "       %s <--smoke-write|--smoke-verify|--smoke-remove> "
		    "POOL UNIQUE_SUFFIX\n       %s --seed-protection POOL\n",
		    argv[0], argv[0], argv[0]);
		return (2);
	}
	bool read_only = !strcmp(argv[1], "readonly");
	/* A private staging file must keep its final metadata through rename,
	 * reimport, replacement and recovery. */
	zfs_fskit_metadata_t metadata = {
	    .fields = ZFS_FSKIT_META_MODE | ZFS_FSKIT_META_MTIME |
	    ZFS_FSKIT_META_BTIME | ZFS_FSKIT_META_FLAGS,
	    .flags = UF_HIDDEN | UF_NODUMP, .btime = { 1600000000, 987654321 },
	    .mode = 0755, .mtime = { 1700000000, 123456789 } };
	uint64_t guid, root, obj, dir, a, b, c, d;
	size_t actual;
	zfs_fskit_remote_t *r, *other;
	zfs_item_attrs_t attr;
	zfs_dirent_t ent;
	EXPECT(zfs_fskit_remote_probe("unknown", &guid), ENOENT);
	bool advertised;
	EXPECT(zfs_fskit_remote_probe_access(pool, &guid, &advertised), 0);
	REQUIRE(advertised == read_only);
	REQUIRE(guid);
	test_handshake(guid);
	EXPECT(zfs_fskit_remote_open(pool, guid ^ 1, &r), ESTALE);
	EXPECT(zfs_fskit_remote_open(pool, guid, &r), 0);
	EXPECT(zfs_fskit_remote_open(pool, guid, &other), EBUSY);
	REQUIRE(zfs_fskit_remote_readonly(r) == read_only);
	REQUIRE(!zfs_fskit_remote_provenance(r));
	EXPECT(zfs_fskit_remote_statfs(r, &a, &b, &c, &d), 0);
	REQUIRE(a && b && c && d);
	EXPECT(zfs_fskit_remote_getattr(r, 1, &attr), ESTALE);
	EXPECT(zfs_fskit_remote_root_obj(r, &root), 0);
	EXPECT(zfs_fskit_remote_getattr(r, root, &attr), 0);
	REQUIRE(S_ISDIR(attr.mode));
	EXPECT(zfs_fskit_remote_macl_probe(r, root, 0, NULL), ENOATTR);
	EXPECT(zfs_fskit_remote_macl_probe(r, root, 0, "bad"), EINVAL);
	EXPECT(zfs_fskit_remote_macl_probe(r, 1, 0, NULL), ESTALE);
	EXPECT(zfs_fskit_remote_setxattr(r, root, ZFS_FSKIT_PROVENANCE,
	    "fixture", 7, 0), read_only ? EROFS : EPERM);
	EXPECT(zfs_fskit_remote_removexattr(r, root, ZFS_FSKIT_PROVENANCE),
	    read_only ? EROFS : EPERM);
	EXPECT(zfs_fskit_remote_lookup(r, root, "../bad", &obj), EINVAL);
	for (size_t i = 0; i < sizeof (expected); i++)
		expected[i] = (unsigned char)(i * 13 + i / 123);
	if (!strcmp(argv[1], "write")) {
		zfs_fskit_metadata_t initial = {
		    .fields = ZFS_FSKIT_META_BTIME | ZFS_FSKIT_META_FLAGS |
		    ZFS_FSKIT_META_UID | ZFS_FSKIT_META_GID,
		    .uid = geteuid(), .gid = getegid(),
		    .flags = UF_HIDDEN, .btime = { 1234567890, 123456789 } };
		zfs_fskit_metadata_t wrong_identity = initial;
		wrong_identity.uid++;
		EXPECT(zfs_fskit_remote_create_attrs(r, root, "refused", S_IFREG | 0600,
		    getuid(), getgid(), &wrong_identity, &obj, &attr), EPERM);
		wrong_identity = initial;
		wrong_identity.gid++;
		EXPECT(zfs_fskit_remote_create_attrs(r, root, "refused", S_IFREG | 0600,
		    getuid(), getgid(), &wrong_identity, &obj, &attr), EPERM);
		EXPECT(zfs_fskit_remote_create_attrs(r, root, "refused", S_IFREG | 04700,
		    getuid(), getgid(), &initial, &obj, &attr), ENOTSUP);
		EXPECT(zfs_fskit_remote_lookup(r, root, "refused", &obj), ENOENT);
		EXPECT(zfs_fskit_remote_create_attrs(r, root, "folder", S_IFDIR | 0700,
		    getuid(), getgid(), &initial, &dir, &attr), 0);
		REQUIRE(attr.btime.tv_nsec == initial.btime.tv_nsec &&
		    attr.flags == initial.flags && attr.uid == initial.uid &&
		    attr.gid == initial.gid);
		check_created(r, dir, &attr);
		test_macl_companion(r, 0, root, NULL, "._.");
		test_macl_companion(r, root, dir, "folder", "._folder");
		test_unicode_names(r, dir);
		test_metadata_readers(r, dir);
		EXPECT(zfs_fskit_remote_create_attrs(r, dir, "part", S_IFREG | 0600,
		    getuid(), getgid(), NULL, &obj, &attr), 0);
		check_created(r, obj, &attr);
		test_macl_companion(r, dir, obj, "part", "._part");
		EXPECT(zfs_fskit_remote_macl_probe(r, obj, 0, NULL), ENOTSUP);
		EXPECT(zfs_fskit_remote_macl_probe(r, obj, dir, "gone"), ENOTSUP);
		EXPECT(zfs_fskit_remote_macl_probe(r, obj, dir, "../bad"), EINVAL);
		EXPECT(zfs_fskit_remote_macl_probe(r, obj, root, "part"), ENOTSUP);
		EXPECT(zfs_fskit_remote_remove(r, root, "folder", dir), ENOTEMPTY);
		EXPECT(zfs_fskit_remote_lookup(r, dir, "..", &a), 0);
		REQUIRE(a == root);
		EXPECT(zfs_fskit_remote_link(r, obj, dir, "hard"), 0);
		EXPECT(zfs_fskit_remote_macl_probe(r, obj, dir, "hard"), ENOTSUP);
		EXPECT(zfs_fskit_remote_macl_probe(r, obj, dir, "part"), ENOTSUP);
		EXPECT(zfs_fskit_remote_lookup(r, dir, "hard", &a), 0);
		REQUIRE(a == obj);
		EXPECT(zfs_fskit_remote_remove(r, dir, "hard", obj), 0);
		char target[FSR_MAX_LINK];
		initial.fields |= ZFS_FSKIT_META_MODE;
		initial.mode = 0750;
		EXPECT(zfs_fskit_remote_symlink_attrs(r, dir, "soft", "../data",
		    getuid(), getgid(), &initial, &a, &attr), 0);
		REQUIRE(attr.mode == (S_IFLNK | 0750) && attr.flags == UF_HIDDEN);
		check_created(r, a, &attr);
		EXPECT(zfs_fskit_remote_remove(r, dir, "soft", obj), ESTALE);
		uint64_t nested = create_directory(r, dir, "nested");
		test_readdir_pages(r, dir, obj, nested, a);
		EXPECT(zfs_fskit_remote_remove(r, dir, "nested", nested), 0);
		EXPECT(zfs_fskit_remote_reclaim(r, nested), 0);
		EXPECT(zfs_fskit_remote_readlink(r, a, target, 4), ERANGE);
		EXPECT(zfs_fskit_remote_readlink(r, a, target, sizeof (target)), 0);
		REQUIRE(!strcmp(target, "../data"));
		EXPECT(zfs_fskit_remote_remove(r, dir, "soft", a), 0);
		EXPECT(zfs_fskit_remote_reclaim(r, a), 0);
		EXPECT(zfs_fskit_remote_write(r, obj, -1, 1, expected, &actual),
		    EINVAL);
		EXPECT(zfs_fskit_remote_write(r, obj, 0, sizeof (expected),
		    expected, &actual), 0);
		REQUIRE(actual == sizeof (expected));
		EXPECT(zfs_fskit_remote_truncate(r, obj, sizeof (expected) + 32), 0);
		EXPECT(zfs_fskit_remote_read(r, obj, sizeof (expected), 33, got,
		    &actual), 0);
		REQUIRE(actual == 32 && !memcmp(got, (char[32]){0}, 32));
		test_truncate_getattr(r, obj, dir);
		EXPECT(zfs_fskit_remote_setxattr(r, obj, "com.apple.FinderInfo",
		    expected, 31, 0), ERANGE);
		EXPECT(zfs_fskit_remote_setxattr(r, obj, "com.apple.FinderInfo",
		    expected, 32, ZFS_FSKIT_XATTR_CREATE), 0);
		EXPECT(zfs_fskit_remote_setxattr(r, obj, "com.apple.FinderInfo",
		    expected, 32, ZFS_FSKIT_XATTR_CREATE), EEXIST);
		EXPECT(zfs_fskit_remote_setxattr(r, obj, ZFS_FSKIT_RESOURCE_FORK,
		    expected, ZFS_FSKIT_RESOURCE_FORK_MAX + 1, 0), E2BIG);
		EXPECT(zfs_fskit_remote_setxattr(r, obj, ZFS_FSKIT_RESOURCE_FORK,
		    expected, ZFS_FSKIT_RESOURCE_FORK_MAX, ZFS_FSKIT_XATTR_CREATE), 0);
		EXPECT(zfs_fskit_remote_set_metadata(r, obj, &metadata, &attr), 0);
		REQUIRE(attr.size == sizeof (expected));
		EXPECT(zfs_fskit_remote_rename(r, dir, "part", obj, root, "data",
		    0, false), 0);
		EXPECT(zfs_fskit_remote_unlink(r, root, "folder", dir, true), 0);
		EXPECT(zfs_fskit_remote_reclaim(r, dir), 0);
		EXPECT(zfs_fskit_remote_getattr(r, dir, &attr), ESTALE);
		EXPECT(zfs_fskit_remote_reclaim(r, obj), 0);
		EXPECT(zfs_fskit_remote_getattr(r, obj, &attr), ESTALE);
		EXPECT(zfs_fskit_remote_set_metadata(r, obj, &metadata, &attr),
		    ESTALE);
	}
	test_readdir_without_handles(r, root);
	size_t attr_len = 0;
	EXPECT(zfs_fskit_remote_getxattr(r, 1, "com.apple.FinderInfo", NULL,
	    &attr_len), ESTALE);
	bool absent = true;
	EXPECT(zfs_fskit_remote_lookup_attrs(r, root, "../bad", &obj, &attr,
	    &absent), EINVAL);
	REQUIRE(!absent && !attr.obj_id);
	EXPECT(zfs_fskit_remote_lookup_attrs(r, root, "not-present", &obj,
	    &attr, &absent), ENOENT);
	REQUIRE(absent && !attr.obj_id);
	EXPECT(zfs_fskit_remote_lookup_attrs(r, root, "data", &obj, &attr,
	    &absent), 0);
	REQUIRE(!absent && attr.obj_id == obj && attr.size == sizeof (expected)
	    && S_ISREG(attr.mode));
	REQUIRE((attr.mode & 07777) == metadata.mode &&
	    attr.flags == metadata.flags &&
	    attr.btime.tv_sec == metadata.btime.tv_sec &&
	    attr.btime.tv_nsec == metadata.btime.tv_nsec &&
	    attr.mtime.tv_sec == metadata.mtime.tv_sec &&
	    attr.mtime.tv_nsec == metadata.mtime.tv_nsec);
	/* Existing handles never return a second, possibly stale snapshot. */
	EXPECT(zfs_fskit_remote_lookup_attrs(r, root, "data", &a, &attr,
	    &absent), 0);
	REQUIRE(!absent && a == obj && !attr.obj_id);
	EXPECT(zfs_fskit_remote_getxattr(r, obj, "com.apple.FinderInfo", NULL,
	    &attr_len), 0);
	REQUIRE(attr_len == 32);
	attr_len = 1;
	EXPECT(zfs_fskit_remote_getxattr(r, obj, "com.apple.FinderInfo", got,
	    &attr_len), ERANGE);
	REQUIRE(attr_len == 32);
	EXPECT(zfs_fskit_remote_getxattr(r, obj, "com.apple.FinderInfo", got,
	    &attr_len), 0);
	REQUIRE(attr_len == 32 && !memcmp(got, expected, attr_len));
	EXPECT(zfs_fskit_remote_listxattr(r, obj, NULL, &attr_len), 0);
	REQUIRE(attr_len == sizeof ("com.apple.FinderInfo") +
	    sizeof (ZFS_FSKIT_RESOURCE_FORK));
	EXPECT(zfs_fskit_remote_getxattr(r, obj, ZFS_FSKIT_RESOURCE_FORK,
	    NULL, &attr_len), 0);
	REQUIRE(attr_len == ZFS_FSKIT_RESOURCE_FORK_MAX);
	attr_len = ZFS_FSKIT_XATTR_MAX;
	EXPECT(zfs_fskit_remote_getxattr(r, obj, ZFS_FSKIT_RESOURCE_FORK,
	    got, &attr_len), ERANGE);
	REQUIRE(attr_len == ZFS_FSKIT_RESOURCE_FORK_MAX);
	memset(got, 0, sizeof (got));
	EXPECT(zfs_fskit_remote_getxattr(r, obj, ZFS_FSKIT_RESOURCE_FORK,
	    got, &attr_len), 0);
	REQUIRE(attr_len == ZFS_FSKIT_RESOURCE_FORK_MAX &&
	    !memcmp(got, expected, attr_len));
	if (read_only) {
		EXPECT(zfs_fskit_remote_set_metadata(r, obj, &metadata, &attr),
		    EROFS);
		EXPECT(zfs_fskit_remote_setxattr(r, obj, "com.apple.FinderInfo",
		    expected, 32, 0), EROFS);
		EXPECT(zfs_fskit_remote_removexattr(r, obj,
		    "com.apple.FinderInfo"), EROFS);
		EXPECT(zfs_fskit_remote_create(r, root, "denied", S_IFREG | 0600,
		    getuid(), getgid(), &a), EROFS);
		EXPECT(zfs_fskit_remote_write(r, obj, 0, 1, expected, &actual),
		    EROFS);
		EXPECT(zfs_fskit_remote_truncate(r, obj, 0), EROFS);
		bool consumed = true;
		EXPECT(zfs_fskit_remote_truncate_getattr(r, obj, 0, &attr,
		    &consumed), EROFS);
		REQUIRE(!consumed);
		EXPECT(zfs_fskit_remote_unlink(r, root, "data", obj, false), EROFS);
		EXPECT(zfs_fskit_remote_link(r, obj, root, "denied"), EROFS);
		EXPECT(zfs_fskit_remote_symlink(r, root, "denied", "data",
		    getuid(), getgid(), &a), EROFS);
		EXPECT(zfs_fskit_remote_rename(r, root, "data", obj, root, "denied",
		    0, false), EROFS);
		if (getenv("FSKIT_TEST_DRAIN")) {
			puts("Ready to drain");
			fflush(stdout);
			REQUIRE(getchar() == 'G');
		}
	}
	EXPECT(zfs_fskit_remote_readdir_next(r, root, 0, &ent, &attr), 0);
	REQUIRE(!strcmp(ent.name, "data") && ent.obj_id == obj);
	REQUIRE(attr.size == sizeof (expected) && attr.uid == getuid());
	EXPECT(zfs_fskit_remote_readdir_next(r, root, ent.next_cookie, &ent,
	    NULL), ENOENT);
	EXPECT(zfs_fskit_remote_read(r, obj, 0, sizeof (got), got, &actual), 0);
	REQUIRE(actual == sizeof (expected) && !memcmp(got, expected, actual));
	EXPECT(zfs_fskit_remote_sync(r), 0);
	zfs_fskit_remote_close(r);
	printf("remote %s OK (%zu bytes)\n", argv[1], actual);
	return (0);
}
