/* SPDX-License-Identifier: CDDL-1.0 */
#ifndef FSKIT_POOL_H
#define FSKIT_POOL_H

#include <stdint.h>
#include <sys/fs/zfs.h>
#include <sys/nvpair.h>

#ifdef __cplusplus
extern "C" {
#endif

#define	FSKIT_POOL_VDEVS	4

/*
 * Initialize the isolated userspace engine once, before opening a pool.
 * Export the pool and release filesystem handles before shutting down.
 * Operations return errno values. Only one pool can be open at a time.
 */
int fskit_pool_init(void);
void fskit_pool_fini(void);
int fskit_pool_create(const char *pool,
    const char *const paths[FSKIT_POOL_VDEVS]);
int fskit_pool_import(const char *pool,
    const char *const paths[FSKIT_POOL_VDEVS]);
int fskit_pool_import_readonly(const char *pool,
    const char *const paths[FSKIT_POOL_VDEVS]);
/*
 * Open a pool on two to four validated, exclusively claimed raw GPT
 * partition descriptors. Use "." with fd -1 for trailing unused slots.
 * The caller retains ownership of the descriptors and must keep their
 * claims until the pool is exported.
 * The descriptors must be O_RDWR for writes or O_RDONLY for read-only use.
 * A read-only import also accepts one missing member with a NULL path
 * paired with fd -1. The labels identify the missing member by GUID.
 */
int fskit_pool_open_disks(const char *pool,
    const char *const paths[FSKIT_POOL_VDEVS],
    const int fds[FSKIT_POOL_VDEVS], int create, int read_only);
/* Layout is "mirror", "raidz1", "raidz2", or "raidz3". */
int fskit_pool_create_disks_layout(const char *pool,
    const char *const paths[FSKIT_POOL_VDEVS],
    const int fds[FSKIT_POOL_VDEVS], const char *layout);
/* Returns the layout of the open disk pool, or NULL. */
const char *fskit_pool_disk_layout(void);
/*
 * Require this GUID before read-write import. A clean import also checks
 * device I/O counters and the pool's permanent error count.
 */
int fskit_pool_open_disks_checked(const char *pool,
    const char *const paths[FSKIT_POOL_VDEVS],
    const int fds[FSKIT_POOL_VDEVS], uint64_t expected_guid, int require_clean);
int fskit_pool_open_disks_readonly_checked(const char *pool,
    const char *const paths[FSKIT_POOL_VDEVS],
    const int fds[FSKIT_POOL_VDEVS], uint64_t expected_guid);
/*
 * Check or rebuild an exported disk pool. The zero-based target indexes
 * the replacement in the supplied paths and fds. ZFS identifies the
 * failed leaf by GUID. All fds must be O_RDONLY for planning or O_RDWR
 * for rebuilding. The caller retains its claims until return.
 */
int fskit_pool_check_rebuild_disks(const char *pool,
    const char *const paths[FSKIT_POOL_VDEVS],
    const int fds[FSKIT_POOL_VDEVS], unsigned int target,
    uint64_t expected_guid, uint64_t minimum_bytes);
int fskit_pool_rebuild_disks(const char *pool,
    const char *const paths[FSKIT_POOL_VDEVS],
    const int fds[FSKIT_POOL_VDEVS], unsigned int target,
    uint64_t expected_guid, uint64_t minimum_bytes);
/*
 * Rename a complete exported pool on claimed O_RDWR descriptors. Success
 * requires a read-only reimport and export under the new name.
 * An error after the write import can leave the new name on disk.
 */
int fskit_pool_rename_disks(const char *pool,
    const char *const paths[FSKIT_POOL_VDEVS],
    const int fds[FSKIT_POOL_VDEVS], uint64_t expected_guid, const char *new_name);
/* Destroy a verified, complete disk pool on claimed O_RDWR descriptors. */
int fskit_pool_destroy_disks(const char *pool,
    const char *const paths[FSKIT_POOL_VDEVS],
    const int fds[FSKIT_POOL_VDEVS], uint64_t expected_guid);
/* Allocate new files with O_EXCL and keep their descriptors pinned through
 * initialization. Sizes are bytes, not sectors or MiB. */
int fskit_pool_create_sized(const char *pool,
    const char *const paths[FSKIT_POOL_VDEVS], uint64_t bytes);
int fskit_pool_replace_sized(const char *pool, const char *old_path,
    const char *new_path, uint64_t bytes);
int fskit_pool_recover_sized(const char *pool,
    const char *const paths[FSKIT_POOL_VDEVS], const char *new_path,
    uint64_t bytes);
int fskit_pool_export(const char *pool);
boolean_t fskit_pool_export_suspended(const char *pool);
int fskit_pool_guid(const char *pool, uint64_t *guid);
/* The caller frees the returned status with nvlist_free(). */
int fskit_pool_status(const char *pool, nvlist_t **config);
int fskit_pool_snapshot(const char *pool, const char *snapshot);
int fskit_pool_scrub(const char *pool);
int fskit_pool_replace(const char *pool, const char *old_path,
    const char *new_path);
int fskit_pool_wait(const char *pool, zpool_wait_activity_t activity);
/* Repair an exported pool given three surviving members and one NULL slot. */
int fskit_pool_recover(const char *pool,
    const char *const paths[FSKIT_POOL_VDEVS], const char *new_path);

#ifdef __cplusplus
}
#endif

#endif
