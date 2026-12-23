// SPDX-License-Identifier: CDDL-1.0
/* File-vdev write-back cache for the separately linked power-cut lab. */
#ifdef POWERCUT_RPC_LAYOUT
#include <stdio.h>
#include "../../cmd/os/macos/ZFSFSKit/fskit_rpc.h"

int
main(void)
{
	printf("%zu %zu %zu %zu %zu %u %u %u %u %u %u %u\n",
	    sizeof (fsr_request_t), sizeof (fsr_reply_t),
	    sizeof (zfs_fskit_metadata_t), offsetof(fsr_request_t, value),
	    offsetof(fsr_reply_t, value), FSR_VERSION, FSR_PROBE, FSR_OPEN,
	    FSR_ROOT, FSR_CREATE, FSR_WRITE, FSR_SYNC);
	return (0);
}
#else
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#define	MEMBER_COUNT	4
#define	CACHE_BLOCK	4096

typedef struct cache_member {
	dev_t device;
	ino_t inode;
	size_t length;
	unsigned char *image;
	unsigned char *dirty;
} cache_member_t;

static cache_member_t members[MEMBER_COUNT];
static pthread_once_t setup_once = PTHREAD_ONCE_INIT;
static pthread_mutex_t cache_lock = PTHREAD_MUTEX_INITIALIZER;
static char arm_path[PATH_MAX];
static char range_path[PATH_MAX];
static const char *cut;
static bool enabled;

ssize_t powercut_pread(int, void *, size_t, off_t);
ssize_t powercut_pwrite(int, const void *, size_t, off_t);
int powercut_fsync(int);

static void
cache_error(const char *operation)
{
	perror(operation);
	_exit(124);
}

static void
cache_setup(void)
{
	const char *directory = getenv("FSKIT_POWERCUT_IMAGES");
	if (directory == NULL)
		return;
	cut = getenv("FSKIT_POWERCUT_BOUNDARY");
	if (!cut || snprintf(arm_path, sizeof (arm_path), "%s/armed", directory)
	    >= (int)sizeof (arm_path) ||
	    snprintf(range_path, sizeof (range_path), "%s/write-range", directory)
	    >= (int)sizeof (range_path)) {
		errno = EINVAL;
		cache_error("powercut configuration");
	}

	for (size_t i = 0; i < MEMBER_COUNT; i++) {
		cache_member_t *member = &members[i];
		char path[PATH_MAX];
		if (snprintf(path, sizeof (path), "%s/%zu.img", directory, i + 1)
		    >= (int)sizeof (path)) {
			errno = ENAMETOOLONG;
			cache_error("powercut image path");
		}
		int fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
		struct stat info;
		if (fd < 0 || fstat(fd, &info) < 0)
			cache_error("powercut open image");
		if (!S_ISREG(info.st_mode) || info.st_uid != geteuid() ||
		    (info.st_mode & 077) || info.st_nlink != 1 ||
		    info.st_size != 96 * 1024 * 1024) {
			errno = EINVAL;
			cache_error("powercut image metadata");
		}
		member->device = info.st_dev;
		member->inode = info.st_ino;
		member->length = (size_t)info.st_size;
		/* Copy-on-write pages model reads of data still in the cache. */
		member->image = mmap(NULL, member->length, PROT_READ | PROT_WRITE,
		    MAP_PRIVATE, fd, 0);
		if (member->image == MAP_FAILED)
			cache_error("powercut map image");
		if (close(fd) < 0)
			cache_error("powercut close image");
		member->dirty = calloc(member->length / CACHE_BLOCK, 1);
		if (member->dirty == NULL)
			cache_error("powercut allocate dirty map");
	}
	enabled = true;
	dprintf(STDERR_FILENO, "CACHE ready members=%d\n", MEMBER_COUNT);
}

static cache_member_t *
cache_find(int fd)
{
	pthread_once(&setup_once, cache_setup);
	struct stat info;
	if (!enabled || fstat(fd, &info) < 0 || !S_ISREG(info.st_mode))
		return (NULL);
	for (size_t i = 0; i < MEMBER_COUNT; i++)
		if (members[i].device == info.st_dev && members[i].inode == info.st_ino)
			return (&members[i]);
	return (NULL);
}

static bool
cache_armed(const char *boundary)
{
	return (strcmp(cut, boundary) == 0 && access(arm_path, F_OK) == 0);
}

/* Called under the cache lock so other leaves cannot flush at the cut. */
static void
cache_pause(const char *boundary, cache_member_t *member, size_t bytes)
{
	dprintf(STDERR_FILENO, "CACHE cut=%s leaf=%td bytes=%zu\n",
	    boundary, member - members + 1, bytes);
	for (;;)
		pause();
}

ssize_t
powercut_pread(int fd, void *buffer, size_t length, off_t offset)
{
	cache_member_t *member = cache_find(fd);
	if (member == NULL || offset < 0 || (uint64_t)offset >= member->length)
		return (pread(fd, buffer, length, offset));
	pthread_mutex_lock(&cache_lock);
	ssize_t count = pread(fd, buffer, length, offset);
	if (count > 0)
		memcpy(buffer, member->image + offset, (size_t)count);
	pthread_mutex_unlock(&cache_lock);
	return (count);
}

static void
cut_staged_write(int fd, cache_member_t *member, size_t length, off_t offset)
{
	unsigned char *stable = malloc(length);
	if (stable == NULL)
		cache_error("powercut allocate write snapshot");
	ssize_t count = pread(fd, stable, length, offset);
	if (count != (ssize_t)length) {
		if (count >= 0)
			errno = EIO;
		cache_error("powercut read write snapshot");
	}
	const unsigned char *staged = member->image + offset;
	if (memcmp(stable, staged, length) == 0) {
		free(stable);
		return;
	}
	FILE *range = fopen(range_path, "wbx");
	if (range == NULL || fwrite(stable, 1, length, range) != length ||
	    fwrite(staged, 1, length, range) != length || fclose(range) != 0)
		cache_error("powercut record write snapshot");
	free(stable);
	dprintf(STDERR_FILENO, "CACHE staged offset=%lld\n", (long long)offset);
	cache_pause("write-cache", member, length);
}

ssize_t
powercut_pwrite(int fd, const void *buffer, size_t length, off_t offset)
{
	cache_member_t *member = cache_find(fd);
	if (member == NULL)
		return (pwrite(fd, buffer, length, offset));
	if (offset < 0 || (uint64_t)offset > member->length ||
	    length > member->length - (size_t)offset) {
		errno = EINVAL;
		return (-1);
	}
	if (length == 0)
		return (0);
	pthread_mutex_lock(&cache_lock);
	memcpy(member->image + offset, buffer, length);
	size_t first = (size_t)offset / CACHE_BLOCK;
	size_t last = ((size_t)offset + length - 1) / CACHE_BLOCK;
	memset(member->dirty + first, 1, last - first + 1);
	if (cache_armed("write-cache"))
		cut_staged_write(fd, member, length, offset);
	pthread_mutex_unlock(&cache_lock);
	return ((ssize_t)length);
}

static int
write_blocks(int fd, cache_member_t *member, size_t first, size_t end)
{
	for (size_t offset = first; offset < end;) {
		ssize_t count = pwrite(fd, member->image + offset, end - offset,
		    (off_t)offset);
		if (count < 0 && errno == EINTR)
			continue;
		if (count <= 0) {
			if (count == 0)
				errno = EIO;
			return (-1);
		}
		offset += (size_t)count;
	}
	return (0);
}

int
powercut_fsync(int fd)
{
	cache_member_t *member = cache_find(fd);
	if (member == NULL)
		return (fsync(fd));
	pthread_mutex_lock(&cache_lock);
	size_t bytes = 0, blocks = member->length / CACHE_BLOCK;
	int result = 0;
	for (size_t block = 0; block < blocks;) {
		if (!member->dirty[block]) {
			block++;
			continue;
		}
		size_t first = block;
		while (block < blocks && member->dirty[block])
			block++;
		bytes += (block - first) * CACHE_BLOCK;
		result = write_blocks(fd, member, first * CACHE_BLOCK, block * CACHE_BLOCK);
		if (result < 0)
			break;
	}
	/* Complete the leaf's durable copy before acknowledging its flush. */
	if (result == 0)
		result = fsync(fd);
	if (result == 0 && bytes > 0) {
		memset(member->dirty, 0, blocks);
		dprintf(STDERR_FILENO, "CACHE flush leaf=%td bytes=%zu\n",
		    member - members + 1, bytes);
		if (cache_armed("first-flush"))
			cache_pause("first-flush", member, bytes);
	}
	pthread_mutex_unlock(&cache_lock);
	return (result);
}
#endif
