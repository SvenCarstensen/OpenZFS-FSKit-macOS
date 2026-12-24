// SPDX-License-Identifier: CDDL-1.0
/* Deterministic rolling file set for a single private soak pool. */
#include <CommonCrypto/CommonDigest.h>
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include "fskit_client.h"

#define CHECK(x) do { int rc = (x); if (rc) { \
	fprintf(stderr, "%s:%d: %s (%d)\n", #x, __LINE__, strerror(rc), rc); \
	exit(1); } } while (0)
#define REQUIRE(x) CHECK((x) ? 0 : EIO)
#define SLOTS 64
#define MAX_SIZE (128 * 1024 + 1)

#define READERS 3

static _Thread_local unsigned char expected[MAX_SIZE], actual[MAX_SIZE + 1];
static zfs_fskit_remote_t *client;
static uint64_t root;

static void
name_for(unsigned slot, char *name)
{
	(void) snprintf(name, 32, "slot-%02u-čřšť.bin", slot);
}

/* Generation g replaces slot g % SLOTS. No expected data comes from ZFS. */
static size_t
generate(unsigned g)
{
	size_t size = 4097 + (g * 7919u) % (MAX_SIZE - 4096);
	uint32_t n = g + 1;
	for (size_t i = 0; i < size; i++) {
		n ^= n << 13;
		n ^= n >> 17;
		n ^= n << 5;
		expected[i] = (unsigned char)n;
	}
	return (size);
}

/* One writer and three readers share the same remote session. Resolve
 * distinct objects first so the service can overlap the data requests.
 * The next generation only starts after all readers have joined. */
static pthread_mutex_t gate = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t ready = PTHREAD_COND_INITIALIZER;
static unsigned arrived;

static void
align_requests(void)
{
	CHECK(pthread_mutex_lock(&gate));
	if (++arrived == READERS + 1)
		CHECK(pthread_cond_broadcast(&ready));
	while (arrived < READERS + 1)
		CHECK(pthread_cond_wait(&ready, &gate));
	CHECK(pthread_mutex_unlock(&gate));
}

static size_t
verify_file(unsigned g, CC_SHA256_CTX *hash)
{
	uint64_t object;
	char name[32];
	name_for(g % SLOTS, name);
	CHECK(zfs_fskit_remote_lookup(client, root, name, &object));
	zfs_item_attrs_t attr;
	CHECK(zfs_fskit_remote_getattr(client, object, &attr));
	size_t length = generate(g), n;
	REQUIRE(S_ISREG(attr.mode) && attr.size == length && attr.nlink == 1);
	if (!hash)
		align_requests();
	CHECK(zfs_fskit_remote_read(client, object, 0, length + 1, actual, &n));
	REQUIRE(n == length && memcmp(actual, expected, n) == 0);
	if (hash)
		REQUIRE(CC_SHA256_Update(hash, actual, (CC_LONG)n));
	n = 4097;
	CHECK(zfs_fskit_remote_getxattr(client, object, "com.apple.FinderInfo",
	    actual, &n));
	REQUIRE(n == 32 && memcmp(actual, expected, n) == 0);
	n = 4097;
	CHECK(zfs_fskit_remote_getxattr(client, object, ZFS_FSKIT_RESOURCE_FORK,
	    actual, &n));
	REQUIRE(n == 4097 && memcmp(actual, expected, n) == 0);
	CHECK(zfs_fskit_remote_reclaim(client, object));
	return (length);
}

static void *
reader(void *arg)
{
	(void) verify_file(*(unsigned *)arg, NULL);
	return (NULL);
}

static void
publish(unsigned g)
{
	uint64_t object, old = 0;
	char name[32];
	name_for(g % SLOTS, name);
	size_t length = generate(g), written;
	if (g >= SLOTS)
		CHECK(zfs_fskit_remote_lookup(client, root, name, &old));
	CHECK(zfs_fskit_remote_create(client, root, "pending",
	    S_IFREG | 0600, getuid(), getgid(), &object));
	pthread_t threads[READERS];
	unsigned previous[READERS];
	if (g >= SLOTS) {
		arrived = 0;
		for (unsigned i = 0; i < READERS; i++) {
			previous[i] = g - 1 - i * (SLOTS / READERS);
			CHECK(pthread_create(&threads[i], NULL, reader,
			    &previous[i]));
		}
		align_requests();
	}
	CHECK(zfs_fskit_remote_write(client, object, 0, length, expected, &written));
	REQUIRE(written == length);
	CHECK(zfs_fskit_remote_setxattr(client, object, "com.apple.FinderInfo",
	    expected, 32, ZFS_FSKIT_XATTR_CREATE));
	CHECK(zfs_fskit_remote_setxattr(client, object, ZFS_FSKIT_RESOURCE_FORK,
	    expected, 4097, ZFS_FSKIT_XATTR_CREATE));
	CHECK(zfs_fskit_remote_rename(client, root, "pending", object, root,
	    name, old, old != 0));
	if (old)
		CHECK(zfs_fskit_remote_reclaim(client, old));
	if (g >= SLOTS)
		for (unsigned i = 0; i < READERS; i++)
			CHECK(pthread_join(threads[i], NULL));
	CHECK(zfs_fskit_remote_reclaim(client, object));
}

static void
verify(unsigned end)
{
	CC_SHA256_CTX hash;
	REQUIRE(CC_SHA256_Init(&hash));
	size_t total = 0;
	uint64_t cookie = 0;
	unsigned count = 0;
	bool seen[SLOTS] = { false };
	for (;;) {
		zfs_dirent_t e;
		int result = zfs_fskit_remote_readdir_next(client, root, cookie, &e, NULL);
		if (result == ENOENT)
			break;
		CHECK(result);
		REQUIRE(++count <= SLOTS && e.next_cookie != cookie);
		unsigned index;
		char name[32];
		REQUIRE(memchr(e.name, 0, sizeof (e.name)) != NULL &&
		    sscanf(e.name, "slot-%u", &index) == 1 && index < SLOTS &&
		    !seen[index] && !e.is_dir && e.next_cookie != 0);
		name_for(index, name);
		REQUIRE(strcmp(e.name, name) == 0);
		seen[index] = true;
		cookie = e.next_cookie;
	}
	REQUIRE(count == SLOTS);
	for (unsigned g = end - SLOTS; g < end; g++)
		total += verify_file(g, &hash);
	unsigned char digest[CC_SHA256_DIGEST_LENGTH];
	REQUIRE(CC_SHA256_Final(digest, &hash));
	printf("%u %u %zu ", end, SLOTS, total);
	for (size_t i = 0; i < sizeof (digest); i++)
		printf("%02x", digest[i]);
	puts("");
	fflush(stdout);
}

int
main(int argc, char **argv)
{
	/* A private socket and randomly generated laboratory name are mandatory. */
	const char *endpoint = getenv("ZFS_FSKIT_SOCKET");
	struct stat st;
	if (argc != 5 || geteuid() == 0 || !endpoint || endpoint[0] != '/' ||
	    lstat(endpoint, &st) || !S_ISSOCK(st.st_mode) || st.st_uid != geteuid() ||
	    strncmp(argv[1], "fskit_soak_", 11) || strlen(argv[1]) != 43)
		return (2);
	unsigned start = (unsigned)strtoul(argv[2], NULL, 10);
	unsigned end = (unsigned)strtoul(argv[3], NULL, 10);
	unsigned pause_ms = (unsigned)strtoul(argv[4], NULL, 10);
	REQUIRE(end >= SLOTS && end <= 10000000 && start <= end &&
	    (start == 0 || start >= SLOTS) && pause_ms <= 60000);
	uint64_t guid;
	CHECK(zfs_fskit_remote_probe(argv[1], &guid));
	CHECK(zfs_fskit_remote_open(argv[1], guid, &client));
	REQUIRE(zfs_fskit_remote_readonly(client) == (start == end));
	CHECK(zfs_fskit_remote_root_obj(client, &root));
	if (start)
		verify(start);
	for (unsigned g = start; g < end; g++) {
		publish(g);
		if (g + 1 < SLOTS)
			continue;
		CHECK(zfs_fskit_remote_sync(client));
		if (g + 1 == end || (g + 1) % 8 == 0)
			verify(g + 1);
		if (pause_ms && g + 1 < end)
			usleep(pause_ms * 1000);
	}
	zfs_fskit_remote_close(client);
	printf("parallel_reads %u\n",
	    (end - (start ? start : SLOTS)) * READERS);
	return (0);
}
