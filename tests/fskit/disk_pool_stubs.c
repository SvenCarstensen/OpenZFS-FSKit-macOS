/* SPDX-License-Identifier: CDDL-1.0 */

/*
 * Native macOS syscall stubs for the disk pool regression test. Compile
 * against the SDK headers, without libspl's stat/open replacements.
 */
#include <sys/disk.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "disk_pool_stubs.h"

static const char *const paths[][FSKIT_TEST_DISK_FIXTURES] = {
	{
		"/dev/rdisk4294900001s1", "/dev/rdisk4294900002s1",
		"/dev/rdisk4294900003s1", "/dev/rdisk4294900004s1",
		"/dev/rdisk4294900005s1"
	}, {
		"/dev/rdisk4294800001s1", "/dev/rdisk4294800002s1",
		"/dev/rdisk4294800003s1", "/dev/rdisk4294800004s1",
		"/dev/rdisk4294800005s1"
	}
};

static struct stat fixtures[FSKIT_TEST_DISK_FIXTURES];
static atomic_uint numbering;
static atomic_uint_fast64_t write_requests;
static atomic_uint_fast64_t read_requests[FSKIT_TEST_DISK_FIXTURES];
static atomic_size_t write_at_flush_slot = FSKIT_TEST_DISK_FIXTURES;
static atomic_size_t fail_flush_slot = FSKIT_TEST_DISK_FIXTURES;
static atomic_bool fail_file_flush;
static struct stat fail_file_identity;
static const void *write_at_flush_data;
static size_t write_at_flush_length;
static off_t write_at_flush_offset;
static atomic_size_t interrupt_slot = FSKIT_TEST_DISK_FIXTURES;
static const void *interrupt_pattern;
static size_t interrupt_pattern_length;

int
fskit_test_disk_register(size_t slot, int fd)
{
	struct stat st;

	if (slot >= FSKIT_TEST_DISK_FIXTURES || fixtures[slot].st_ino != 0)
		return (EINVAL);
	if (fstat(fd, &st) != 0)
		return (errno);
	if (!S_ISREG(st.st_mode) || st.st_nlink != 1 || st.st_ino == 0 ||
	    st.st_uid != geteuid() || (st.st_mode & 077) != 0 ||
	    st.st_size <= 0 || st.st_size % FSKIT_TEST_SECTOR_BYTES != 0)
		return (EINVAL);
	fixtures[slot] = st;
	return (0);
}

const char *
fskit_test_disk_path(size_t slot)
{
	return (paths[atomic_load(&numbering)][slot]);
}

void
fskit_test_disk_renumber(void)
{
	atomic_store(&numbering, 1);
}

uint64_t
fskit_test_disk_write_requests(void)
{
	return (atomic_load(&write_requests));
}

uint64_t
fskit_test_disk_read_requests(size_t slot)
{
	return (atomic_load(&read_requests[slot]));
}

void
fskit_test_disk_write_at_flush(size_t slot, const void *buf, size_t length,
    off_t offset)
{
	write_at_flush_data = buf;
	write_at_flush_length = length;
	write_at_flush_offset = offset;
	atomic_store(&write_at_flush_slot, slot);
}

void
fskit_test_disk_dirty_at_flush(size_t slot)
{
	static const unsigned char sector[FSKIT_TEST_SECTOR_BYTES] = { 1 };
	fskit_test_disk_write_at_flush(slot, sector, sizeof (sector), 0);
}

void
fskit_test_disk_fail_flush(size_t slot)
{
	atomic_store(&fail_flush_slot, slot);
}

int
fskit_test_file_fail_flush(int fd)
{
	if (fstat(fd, &fail_file_identity) != 0)
		return (errno);
	if (!S_ISREG(fail_file_identity.st_mode))
		return (EINVAL);
	atomic_store(&fail_file_flush, true);
	return (0);
}

void
fskit_test_disk_interrupt_on_write(size_t slot, const void *pattern,
    size_t length)
{
	interrupt_pattern = pattern;
	interrupt_pattern_length = length;
	atomic_store(&interrupt_slot, slot);
}

static bool
disk_path(const char *path)
{
	return (strncmp(path, "/dev/disk", sizeof ("/dev/disk") - 1) == 0 ||
	    strncmp(path, "/dev/rdisk", sizeof ("/dev/rdisk") - 1) == 0);
}

static size_t
fixture_slot(const struct stat *st)
{
	if (S_ISREG(st->st_mode)) {
		for (size_t i = 0; i < FSKIT_TEST_DISK_FIXTURES; i++) {
			if (fixtures[i].st_ino != 0 &&
			    fixtures[i].st_dev == st->st_dev &&
			    fixtures[i].st_ino == st->st_ino)
				return (i);
		}
	}
	return (FSKIT_TEST_DISK_FIXTURES);
}

static void
raw_stat(struct stat *st, size_t slot)
{
	st->st_mode = (st->st_mode & ~S_IFMT) | S_IFCHR;
	st->st_rdev = makedev(1, slot + 1);
}

static int
mock_fstat(int fd, struct stat *st)
{
	if (fstat(fd, st) != 0)
		return (-1);
	size_t slot = fixture_slot(st);
	if (slot < FSKIT_TEST_DISK_FIXTURES)
		raw_stat(st, slot);
	return (0);
}

static int
disk_stat(const char *path, struct stat *st)
{
	for (size_t slot = 0; slot < FSKIT_TEST_DISK_FIXTURES; slot++) {
		if (fixtures[slot].st_ino != 0 &&
		    strcmp(path, fskit_test_disk_path(slot)) == 0) {
			(void) atomic_fetch_add(&read_requests[slot], 1);
			*st = fixtures[slot];
			raw_stat(st, slot);
			return (0);
		}
	}
	errno = ENOENT;
	return (-1);
}

static int
mock_stat(const char *path, struct stat *st)
{
	return (disk_path(path) ? disk_stat(path, st) : stat(path, st));
}

static int
mock_lstat(const char *path, struct stat *st)
{
	return (disk_path(path) ? disk_stat(path, st) : lstat(path, st));
}

static int
mock_open(const char *path, int flags, ...)
{
	if (disk_path(path)) {
		fputs("disk pool test attempted to open a disk by path\n", stderr);
		abort();
	}
	if (!(flags & O_CREAT))
		return (open(path, flags));
	va_list ap;
	va_start(ap, flags);
	int mode = va_arg(ap, int);
	va_end(ap);
	return (open(path, flags, mode));
}

static int
mock_ioctl(int fd, unsigned long request, ...)
{
	struct stat st;
	if (fstat(fd, &st) != 0)
		return (-1);
	size_t slot = fixture_slot(&st);
	if (slot == FSKIT_TEST_DISK_FIXTURES) {
		errno = ENOTTY;
		return (-1);
	}
	if (request == DKIOCSYNCHRONIZECACHE) {
		if (slot == atomic_load(&fail_flush_slot)) {
			errno = EIO;
			return (-1);
		}
		if (atomic_compare_exchange_strong(&write_at_flush_slot, &slot,
		    FSKIT_TEST_DISK_FIXTURES)) {
			if (pwrite(fd, write_at_flush_data, write_at_flush_length,
			    write_at_flush_offset) != (ssize_t)write_at_flush_length)
				abort();
		}
		return (fsync(fd));
	}
	if (request != DKIOCGETBLOCKSIZE && request != DKIOCGETBLOCKCOUNT) {
		errno = ENOTTY;
		return (-1);
	}
	va_list ap;
	va_start(ap, request);
	if (request == DKIOCGETBLOCKSIZE)
		*va_arg(ap, uint32_t *) = FSKIT_TEST_SECTOR_BYTES;
	else
		*va_arg(ap, uint64_t *) = st.st_size / FSKIT_TEST_SECTOR_BYTES;
	va_end(ap);
	return (0);
}

static int
mock_fsync(int fd)
{
	struct stat st;
	if (atomic_load(&fail_file_flush) && fstat(fd, &st) == 0 &&
	    st.st_dev == fail_file_identity.st_dev &&
	    st.st_ino == fail_file_identity.st_ino) {
		errno = EIO;
		return (-1);
	}
	return (fsync(fd));
}

static bool
sector_io(size_t length, off_t offset)
{
	return (offset >= 0 && length % FSKIT_TEST_SECTOR_BYTES == 0 &&
	    offset % FSKIT_TEST_SECTOR_BYTES == 0);
}

static ssize_t
mock_pread(int fd, void *buf, size_t length, off_t offset)
{
	struct stat st;
	if (fstat(fd, &st) != 0)
		return (-1);
	size_t slot = fixture_slot(&st);
	if (slot < FSKIT_TEST_DISK_FIXTURES) {
		(void) atomic_fetch_add(&read_requests[slot], 1);
		if (!sector_io(length, offset)) {
			errno = EINVAL;
			return (-1);
		}
	}
	return (pread(fd, buf, length, offset));
}

static ssize_t
mock_pwrite(int fd, const void *buf, size_t length, off_t offset)
{
	struct stat st;
	if (fstat(fd, &st) != 0)
		return (-1);
	size_t slot = fixture_slot(&st);
	if (slot < FSKIT_TEST_DISK_FIXTURES) {
		(void) atomic_fetch_add(&write_requests, 1);
		if (!sector_io(length, offset)) {
			errno = EINVAL;
			return (-1);
		}
	}
	ssize_t written = pwrite(fd, buf, length, offset);
	if (written > 0 && slot < FSKIT_TEST_DISK_FIXTURES &&
	    slot == atomic_load(&interrupt_slot) &&
	    memmem(buf, (size_t)written, interrupt_pattern,
	    interrupt_pattern_length) != NULL) {
		/* Leave the reconstructed bytes on disk with the repair in flight. */
		_exit(fsync(fd) == 0 ? FSKIT_TEST_REBUILD_INTERRUPTED : 1);
	}
	return (written);
}

#define	INTERPOSE(replacement, original)					\
	__attribute__((used, section("__DATA,__interpose")))			\
	static const struct { const void *replacement, *original; }		\
	interpose_##original = { (const void *)&replacement, (const void *)&original }

INTERPOSE(mock_fstat, fstat);
INTERPOSE(mock_stat, stat);
INTERPOSE(mock_lstat, lstat);
INTERPOSE(mock_open, open);
INTERPOSE(mock_ioctl, ioctl);
INTERPOSE(mock_fsync, fsync);
INTERPOSE(mock_pread, pread);
INTERPOSE(mock_pwrite, pwrite);
