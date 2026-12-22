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

#define	REQUIRE(x) do { if (!(x)) { \
	fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); \
	exit(1); \
} } while (0)
#define	CHECK(x) do { int rc = (x); if (rc != 0) { \
	fprintf(stderr, "%s:%d: %s: %s (%d)\n", __FILE__, __LINE__, \
	    #x, strerror(rc), rc); \
	exit(1); \
} } while (0)

#define	SMALL_FILES 1200
#define	SMALL_MAX 4096u
#define	WORKERS 8
#define	LARGE_CHUNK (1280u * 1024u + 17u)
#define	LARGE_CHUNKS 4
#define	NAME_LEN 16
#define	BATCH_CAPACITY 32
#define	STREAM_CHUNK (4u * 1024u * 1024u)
#define	STREAM_SIZE (8u * STREAM_CHUNK + 17u)

/* The small files cycle evenly through 512, 1024, ..., 4096 bytes. */
_Static_assert(SMALL_FILES % (SMALL_MAX / 512u) == 0, "uneven size cycle");
_Static_assert(SMALL_FILES * ((512u + SMALL_MAX) / 2) + STREAM_SIZE +
    WORKERS * LARGE_CHUNKS * LARGE_CHUNK <= 80u * 1024u * 1024u,
    "copy fixture exceeds 80 MiB");

static double
now(void)
{
	struct timespec ts;
	REQUIRE(clock_gettime(CLOCK_MONOTONIC, &ts) == 0);
	return ((double)ts.tv_sec + (double)ts.tv_nsec / 1e9);
}

static void
print_rate(const char *label, unsigned files, size_t bytes, double elapsed)
{
	REQUIRE(elapsed > 0);
	printf("%s: %.3f s, %.1f files/s, %.2f MB/s (%u files, %zu bytes)\n",
	    label, elapsed, files / elapsed, bytes / (1e6 * elapsed),
	    files, bytes);
}

static void
fill_payload(unsigned char *buf, size_t size, uint32_t seed)
{
	/* A fixed seed per file makes every run use identical data. */
	for (size_t i = 0; i < size; i++) {
		seed ^= seed << 13;
		seed ^= seed >> 17;
		seed ^= seed << 5;
		buf[i] = (unsigned char)seed;
	}
}

static void
file_name(char name[NAME_LEN], unsigned index)
{
	(void) snprintf(name, NAME_LEN, "file-%04u", index);
}

static size_t
small_size(unsigned index)
{
	return (512u * (1 + index % (SMALL_MAX / 512u)));
}

static uint64_t
create_item(zfs_fskit_remote_t *remote, uint64_t parent, const char *name,
    mode_t mode)
{
	uint64_t object;
	CHECK(zfs_fskit_remote_create(remote, parent, name, mode, getuid(),
	    getgid(), &object));
	return (object);
}

static uint64_t
lookup_item(zfs_fskit_remote_t *remote, uint64_t parent, const char *name)
{
	uint64_t object;
	CHECK(zfs_fskit_remote_lookup(remote, parent, name, &object));
	return (object);
}

static void
check_file(zfs_fskit_remote_t *remote, uint64_t object, size_t size)
{
	zfs_item_attrs_t attr;
	CHECK(zfs_fskit_remote_getattr(remote, object, &attr));
	REQUIRE(attr.obj_id == object && S_ISREG(attr.mode) && attr.size == size);
}

static void
write_bytes(zfs_fskit_remote_t *remote, uint64_t object, size_t offset,
    const unsigned char *expected, size_t size)
{
	size_t actual;
	CHECK(zfs_fskit_remote_write(remote, object, offset, size, expected,
	    &actual));
	REQUIRE(actual == size);
}

static void
read_bytes(zfs_fskit_remote_t *remote, uint64_t object, size_t offset,
    const unsigned char *expected, unsigned char *got, size_t size, bool tail)
{
	size_t actual;
	CHECK(zfs_fskit_remote_read(remote, object, offset, size + tail, got,
	    &actual));
	if (actual != size || memcmp(got, expected, size) != 0) {
		fprintf(stderr, "Read mismatch at object %llu, offset %zu "
		    "(expected %zu bytes, got %zu)\n",
		    (unsigned long long)object, offset, size, actual);
		exit(1);
	}
}

static void
check_eof(zfs_fskit_remote_t *remote, uint64_t object, size_t offset)
{
	unsigned char byte;
	size_t actual;
	CHECK(zfs_fskit_remote_read(remote, object, offset, 1, &byte, &actual));
	REQUIRE(actual == 0);
}

static void
small_files(zfs_fskit_remote_t *remote, uint64_t dir, bool write)
{
	unsigned char expected[SMALL_MAX], got[SMALL_MAX + 1];
	size_t bytes = 0;
	double start = now();

	for (unsigned i = 0; i < SMALL_FILES; i++) {
		char name[NAME_LEN];
		file_name(name, i);
		size_t size = small_size(i);
		fill_payload(expected, size, i + 1);
		if (write) {
			uint64_t object = create_item(remote, dir, name,
			    S_IFREG | 0600);
			write_bytes(remote, object, 0, expected, size);
		} else {
#ifdef FSR_MAX_WRITE
			uint64_t object;
			zfs_item_attrs_t attr;
			bool absent;
			CHECK(zfs_fskit_remote_lookup_attrs(remote, dir, name,
			    &object, &attr, &absent));
			REQUIRE(!absent && attr.obj_id == object &&
			    S_ISREG(attr.mode) && attr.size == size);
#else
			/* Allow the same benchmark to be run against build 2424. */
			uint64_t object = lookup_item(remote, dir, name);
			check_file(remote, object, size);
#endif
			read_bytes(remote, object, 0, expected, got, size, true);
			check_eof(remote, object, size);
		}
		bytes += size;
	}
	print_rate(write ? "Small-file create and write" : "Small-file reimport read",
	    SMALL_FILES, bytes, now() - start);
}

/* Send the same single large request to both generations of the client.
 * The older one splits this into synchronous frames internally. */
static void
sequential_file(zfs_fskit_remote_t *remote, uint64_t root, bool write)
{
	unsigned char *expected = malloc(STREAM_SIZE);
	REQUIRE(expected != NULL);
	fill_payload(expected, STREAM_SIZE, 23);
	if (write) {
		uint64_t file = create_item(remote, root, "stream", S_IFREG | 0600);
		double start = now();
		write_bytes(remote, file, 0, expected, STREAM_SIZE);
		print_rate("Sequential write", 1, STREAM_SIZE, now() - start);
	} else {
		uint64_t file = lookup_item(remote, root, "stream");
		unsigned char *got = malloc(STREAM_SIZE + 1);
		REQUIRE(got != NULL);
		check_file(remote, file, STREAM_SIZE);
		read_bytes(remote, file, 0, expected, got, STREAM_SIZE, true);
		check_eof(remote, file, STREAM_SIZE);
		free(got);
	}
	free(expected);
}

/* Emulate CREATE + first GETATTR + remove + final RECLAIM. Each name is
 * new. Compare the same externally observable sequence in both builds. */
static void
metadata_cycle(zfs_fskit_remote_t *r, uint64_t parent)
{
	double start = now();
	for (unsigned i = 0; i < SMALL_FILES; i++) {
		char name[NAME_LEN];
		file_name(name, i);
		zfs_item_attrs_t attr;
		uint64_t obj;
#ifdef ZFS_FSKIT_META_BTIME
		CHECK(zfs_fskit_remote_create_attrs(r, parent, name, S_IFREG | 0600,
		    getuid(), getgid(), NULL, &obj, &attr));
#elif defined(FSR_UNLINK_BY_HANDLE)
		CHECK(zfs_fskit_remote_create_attrs(r, parent, name, S_IFREG | 0600,
		    getuid(), getgid(), &obj, &attr));
#else
		obj = create_item(r, parent, name, S_IFREG | 0600);
		CHECK(zfs_fskit_remote_getattr(r, obj, &attr));
#endif
		REQUIRE(attr.obj_id == obj && attr.size == 0 &&
		    S_ISREG(attr.mode) && attr.nlink == 1);
#ifdef FSR_UNLINK_BY_HANDLE
		CHECK(zfs_fskit_remote_remove(r, parent, name, obj));
#else
		CHECK(zfs_fskit_remote_getattr(r, obj, &attr));
		CHECK(zfs_fskit_remote_unlink(r, parent, name, obj, S_ISDIR(attr.mode)));
#endif
		CHECK(zfs_fskit_remote_reclaim(r, obj));
	}
	double elapsed = now() - start;
	REQUIRE(elapsed > 0);
	printf("Create/stat/remove/reclaim: %.3f s, %.1f files/s (%u files)\n",
	    elapsed, SMALL_FILES / elapsed, SMALL_FILES);
}

struct start_gate {
	pthread_mutex_t lock;
	pthread_cond_t ready;
	unsigned waiting;
	bool start;
};

struct large_job {
	zfs_fskit_remote_t *remote;
	struct start_gate *gate;
	uint64_t object;
	unsigned index;
	size_t size;
	unsigned char *expected;
	unsigned char *got;
	bool write;
};

static void *
large_io(void *arg)
{
	struct large_job *job = arg;
	struct start_gate *gate = job->gate;
	CHECK(pthread_mutex_lock(&gate->lock));
	gate->waiting++;
	CHECK(pthread_cond_broadcast(&gate->ready));
	while (!gate->start)
		CHECK(pthread_cond_wait(&gate->ready, &gate->lock));
	CHECK(pthread_mutex_unlock(&gate->lock));

	/*
	 * Even workers start with a read of their seeded prefix. Odd workers
	 * start with a write, then validate the seed after their first write.
	 * All workers share the connection, each with its own file and buffers.
	 */
	bool delayed_seed = job->write && job->index % 2 != 0;
	if (!delayed_seed)
		read_bytes(job->remote, job->object, 0, job->expected,
		    job->got, LARGE_CHUNK, false);
	for (size_t offset = LARGE_CHUNK; offset < job->size;
	    offset += LARGE_CHUNK) {
		size_t remaining = job->size - offset;
		size_t size = remaining < LARGE_CHUNK ? remaining : LARGE_CHUNK;
		if (job->write)
			write_bytes(job->remote, job->object, offset,
			    job->expected + offset, size);
		/* Size must reflect this worker's acknowledged writes even
		 * while unrelated objects still have transfers in flight. */
		check_file(job->remote, job->object,
		    job->write ? offset + size : job->size);
		read_bytes(job->remote, job->object, offset,
		    job->expected + offset, job->got, size, size == remaining);
		if (delayed_seed) {
			read_bytes(job->remote, job->object, 0, job->expected,
			    job->got, LARGE_CHUNK, false);
			delayed_seed = false;
		}
	}
	check_eof(job->remote, job->object, job->size);
	return (NULL);
}

static void
large_files(zfs_fskit_remote_t *remote, uint64_t dir, bool write)
{
	struct start_gate gate = { .lock = PTHREAD_MUTEX_INITIALIZER,
	    .ready = PTHREAD_COND_INITIALIZER };
	pthread_t threads[WORKERS];
	struct large_job jobs[WORKERS];
	size_t bytes = 0;

	for (unsigned i = 0; i < WORKERS; i++) {
		struct large_job *job = &jobs[i];
		*job = (struct large_job){ .remote = remote, .gate = &gate,
		    .index = i, .size = LARGE_CHUNKS * LARGE_CHUNK - i * 107u,
		    .write = write };
		job->expected = malloc(job->size);
		job->got = malloc(LARGE_CHUNK + 1);
		REQUIRE(job->expected != NULL && job->got != NULL);
		fill_payload(job->expected, job->size, 0x862dba31u + i);
		char name[NAME_LEN];
		file_name(name, i);
		if (write) {
			job->object = create_item(remote, dir, name, S_IFREG | 0600);
			write_bytes(remote, job->object, 0, job->expected, LARGE_CHUNK);
			bytes += job->size - LARGE_CHUNK;
		} else {
			job->object = lookup_item(remote, dir, name);
			check_file(remote, job->object, job->size);
		}
		bytes += job->size;
		CHECK(pthread_create(&threads[i], NULL, large_io, job));
	}

	CHECK(pthread_mutex_lock(&gate.lock));
	while (gate.waiting != WORKERS)
		CHECK(pthread_cond_wait(&gate.ready, &gate.lock));
	double start = now();
	gate.start = true;
	CHECK(pthread_cond_broadcast(&gate.ready));
	CHECK(pthread_mutex_unlock(&gate.lock));

	for (unsigned i = 0; i < WORKERS; i++)
		CHECK(pthread_join(threads[i], NULL));
	print_rate(write ? "Large-file mixed read/write, 8 threads" :
	    "Large-file reimport read, 8 threads", WORKERS, bytes, now() - start);

	for (unsigned i = 0; i < WORKERS; i++) {
		free(jobs[i].got);
		free(jobs[i].expected);
	}
	CHECK(pthread_cond_destroy(&gate.ready));
	CHECK(pthread_mutex_destroy(&gate.lock));
}

static void
record_entry(const zfs_dirent_t *entry, const zfs_item_attrs_t *attr,
    bool seen[SMALL_FILES], uint64_t *cookie)
{
	REQUIRE(memchr(entry->name, '\0', sizeof (entry->name)) != NULL);
	unsigned index;
	char extra;
	REQUIRE(sscanf(entry->name, "file-%u%c", &index, &extra) == 1);
	REQUIRE(index < SMALL_FILES && !seen[index]);
	char name[NAME_LEN];
	file_name(name, index);
	REQUIRE(strcmp(entry->name, name) == 0);
	REQUIRE(entry->next_cookie != 0 && entry->next_cookie != *cookie);
	REQUIRE(!entry->is_dir && entry->obj_id != 0 &&
	    entry->obj_id == attr->obj_id && S_ISREG(attr->mode) &&
	    attr->size == small_size(index));
	seen[index] = true;
	*cookie = entry->next_cookie;
}

static void
scan_directory(zfs_fskit_remote_t *remote, uint64_t dir, bool batch)
{
	bool seen[SMALL_FILES] = { false };
	uint64_t cookie = 0;
	size_t calls = 0, total = 0;
	double start = now();
#ifdef FSR_READDIR_ATTRS
	zfs_readdir_entry_t entries[BATCH_CAPACITY];
#else
	REQUIRE(!batch);
#endif

	/* Each invocation sends one RPC, including any needed EOF check. */
	for (;;) {
		calls++;
#ifdef FSR_READDIR_ATTRS
		if (batch) {
			size_t count;
			CHECK(zfs_fskit_remote_readdir_batch(remote, dir, cookie,
			    true, entries, BATCH_CAPACITY, &count));
			REQUIRE(count <= BATCH_CAPACITY);
			for (size_t i = 0; i < count; i++)
				record_entry(&entries[i].dirent, &entries[i].attrs,
				    seen, &cookie);
			total += count;
			if (count < BATCH_CAPACITY)
				break;
			continue;
		}
#endif
		zfs_dirent_t entry;
		zfs_item_attrs_t attr;
		int result = zfs_fskit_remote_readdir_next(remote, dir, cookie,
		    &entry, &attr);
		if (result == ENOENT)
			break;
		CHECK(result);
		record_entry(&entry, &attr, seen, &cookie);
		total++;
	}
	REQUIRE(total == SMALL_FILES);
	printf("readdir_%s with attrs: %zu files, %zu RPCs, %.3f s\n",
	    batch ? "batch" : "next", total, calls, now() - start);
}

int
main(int argc, char **argv)
{
	if (argc != 3 || (strcmp(argv[1], "write") != 0 &&
	    strcmp(argv[1], "verify") != 0)) {
		fprintf(stderr, "Usage: %s <write|verify> POOL\n", argv[0]);
		return (2);
	}
	REQUIRE(getenv("ZFS_FSKIT_SOCKET") != NULL);
	alarm(180);
	bool write = strcmp(argv[1], "write") == 0;
	uint64_t guid, root;
	zfs_fskit_remote_t *remote;
	CHECK(zfs_fskit_remote_probe(argv[2], &guid));
	CHECK(zfs_fskit_remote_open(argv[2], guid, &remote));
	REQUIRE(zfs_fskit_remote_readonly(remote) == !write);
	CHECK(zfs_fskit_remote_root_obj(remote, &root));

	if (write) {
		uint64_t small = create_item(remote, root, "small", S_IFDIR | 0700);
		uint64_t large = create_item(remote, root, "large", S_IFDIR | 0700);
		small_files(remote, small, true);
		large_files(remote, large, true);
		double start = now();
		CHECK(zfs_fskit_remote_sync(remote));
		printf("Sync: %.3f s\n", now() - start);
		double start_stream = now();
		sequential_file(remote, root, true);
		CHECK(zfs_fskit_remote_sync(remote));
		printf("Stream including sync: %.3f s\n", now() - start_stream);
		metadata_cycle(remote, root);
		CHECK(zfs_fskit_remote_sync(remote));
	} else {
		uint64_t small = lookup_item(remote, root, "small");
		uint64_t large = lookup_item(remote, root, "large");
		small_files(remote, small, false);
		large_files(remote, large, false);
		sequential_file(remote, root, false);
		scan_directory(remote, small, false);
#ifdef FSR_READDIR_ATTRS
		scan_directory(remote, small, true);
#endif
	}
	zfs_fskit_remote_close(remote);
	return (0);
}
