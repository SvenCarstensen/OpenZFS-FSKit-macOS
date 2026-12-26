/* SPDX-License-Identifier: CDDL-1.0 */
#ifndef FSKIT_DISK_POOL_STUBS_H
#define	FSKIT_DISK_POOL_STUBS_H

#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

#define	FSKIT_TEST_DISKS		4
#define	FSKIT_TEST_DISK_FIXTURES	(FSKIT_TEST_DISKS + 1)
#define	FSKIT_TEST_SECTOR_BYTES	4096
#define	FSKIT_TEST_REBUILD_INTERRUPTED	42

/* Register freshly created regular files before initializing libzpool. */
int fskit_test_disk_register(size_t slot, int fd);
const char *fskit_test_disk_path(size_t slot);
void fskit_test_disk_renumber(void);
uint64_t fskit_test_disk_write_requests(void);
uint64_t fskit_test_disk_read_requests(size_t slot);
void fskit_test_disk_dirty_at_flush(size_t slot);
void fskit_test_disk_fail_flush(size_t slot);
int fskit_test_file_fail_flush(int fd);
void fskit_test_disk_write_at_flush(size_t slot, const void *buf, size_t length,
    off_t offset);
void fskit_test_disk_interrupt_on_write(size_t slot, const void *pattern,
    size_t length);

#endif
