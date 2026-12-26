/*
 * Copyright (c) 2025 Jorgen Lundman <lundman@lundman.net>
 *
 * zfs_fskit.h — Pure-C interface between the ObjC FSKit layer and libzpool.
 *
 * All functions use plain C types only (no ObjC, no FSKit headers).
 * The ObjC layer (ZFSFileSystem.m, ZFSVolume.m) calls these helpers,
 * which in turn call into libzpool / DMU / SA directly.
 */

#ifndef ZFS_FSKIT_H
#define	ZFS_FSKIT_H

#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>
#include <string.h>
#include <time.h>
#include <sys/types.h>	/* off_t */
#include <sys/stat.h>	/* UF_* flags */

#ifdef __cplusplus
extern "C" {
#endif

/* ------------------------------------------------------------------ */
/* Plain-C attribute snapshot for a ZFS item */
/* ------------------------------------------------------------------ */

typedef struct zfs_item_attrs {
	uint32_t	mode;		/* S_IFXXX | permissions */
	uint64_t	size;		/* file size in bytes */
	uint32_t	uid;
	uint32_t	gid;
	uint32_t	flags;		/* BSD UF_ flags */
	uint32_t	nlink;		/* hard link count */
	uint64_t	obj_id;		/* DMU object number */
	struct timespec	atime;
	struct timespec	mtime;
	struct timespec	ctime;
	struct timespec btime;	/* birth time */
	uint64_t	parent_id;	/* ZPL parent, canonical for directories */
} zfs_item_attrs_t;

/* Deliberately separate from truncation. */
#define	ZFS_FSKIT_META_MODE	(1u << 0)
#define	ZFS_FSKIT_META_ATIME	(1u << 1)
#define	ZFS_FSKIT_META_MTIME	(1u << 2)
#define	ZFS_FSKIT_META_BTIME	(1u << 3)
#define	ZFS_FSKIT_META_FLAGS	(1u << 4)
#define	ZFS_FSKIT_META_UID	(1u << 5)
#define	ZFS_FSKIT_META_GID	(1u << 6)
#define	ZFS_FSKIT_USER_PROTECTION	(UF_IMMUTABLE | UF_APPEND)
#define	ZFS_FSKIT_WRITE_PROTECTION \
	(ZFS_FSKIT_USER_PROTECTION | SF_IMMUTABLE | SF_APPEND)
#define	ZFS_FSKIT_WRITABLE_FLAGS \
	(UF_HIDDEN | UF_NODUMP | ZFS_FSKIT_USER_PROTECTION)

typedef struct zfs_fskit_metadata {
	uint32_t fields, mode;
	struct timespec atime, mtime;
	struct timespec btime;
	uint32_t flags;	/* replacement for ZFS_FSKIT_WRITABLE_FLAGS */
	uint32_t uid, gid;
} zfs_fskit_metadata_t;

int zfs_fskit_set_metadata(const char *_Nonnull pool, uint64_t obj,
    const zfs_fskit_metadata_t *_Nonnull change, zfs_item_attrs_t *_Nonnull attrs);

/* Includes space for the terminating NUL. */
#define	ZFS_FSKIT_NAME_SIZE	256

/* A single directory entry returned by zfs_fskit_readdir_next(). */
typedef struct zfs_dirent {
	char		name[ZFS_FSKIT_NAME_SIZE];	/* entry name (NUL-terminated) */
	uint64_t	obj_id;		/* child DMU object number */
	uint64_t	next_cookie;	/* opaque cursor for the next call */
	int		is_dir;		/* 1 if directory, 0 otherwise */
} zfs_dirent_t;

typedef struct zfs_readdir_entry {
	zfs_dirent_t	dirent;
	/* Only the type bits of mode are provided for names-only reads. */
	zfs_item_attrs_t attrs;
} zfs_readdir_entry_t;

/* ------------------------------------------------------------------ */
/* Engine lifecycle */
/* ------------------------------------------------------------------ */

/*
 * Initialise the ZFS engine (kernel_init).
 * Must be called once before any other zfs_fskit_* functions.
 */
void zfs_fskit_init(void);

/* The isolated file-vdev service uses this instead of zfs_fskit_init(). */
int zfs_fskit_init_writable_engine(void);
void zfs_fskit_fini_writable_engine(void);

/*
 * Permit mutations of the named open root dataset only if all of its
 * physical vdevs are regular files in the supplied absolute path list.
 * The service must verify ownership of the test pool and pin its files
 * before importing it. Quiesce requests and disable writes before export
 * or any vdev reconfiguration.
 */
int zfs_fskit_enable_test_writes(const char *_Nonnull pool,
    uint64_t expected_guid, const char *_Nonnull const *_Nonnull vdev_paths,
    size_t count);
void zfs_fskit_disable_test_writes(const char *_Nonnull pool);

#define	ZFS_FSKIT_DISK_VDEVS	4
#define	ZFS_FSKIT_DISK_ASHIFT	12
#define	ZFS_FSKIT_DISK_MARKER	"openzfs-fskit-block-v1"
#define	ZFS_FSKIT_DISK_PROPERTY	"org.openzfs.fskit:backend"
#define	ZFS_FSKIT_DISK_MISSING_PATH	"/"
#define	ZFS_FSKIT_DISK_REBUILD_MISSING_PATH "/dev/rdisk4294967295s4294967295"

typedef struct zfs_fskit_disk {
	const char *_Nonnull path;
	int fd;
	dev_t device;
	uint64_t guid;
} zfs_fskit_disk_t;

/* The only non-flat disk topology accepted during recovery. */
typedef struct zfs_fskit_replacing {
	uint64_t parent, old_leaf, new_leaf;
} zfs_fskit_replacing_t;

typedef struct zfs_fskit_disk_topology {
	size_t count;
	uint64_t parity;	/* Zero for a mirror, one to three for RAIDZ. */
} zfs_fskit_disk_topology_t;

static inline bool
zfs_fskit_disk_topology_valid(zfs_fskit_disk_topology_t topology)
{
	return (topology.count >= 2 && topology.count <= ZFS_FSKIT_DISK_VDEVS &&
	    topology.parity <= 3 && topology.parity < topology.count);
}

/* Compare an open raw partition descriptor with its current device node. */
int zfs_fskit_disk_identity(const char *_Nonnull path, int fd,
    dev_t *_Nonnull device);
/*
 * missing_guid is zero for a complete pool. A read-only missing member
 * uses the sentinel path and fd -1 at the corresponding leaf index.
 */
int zfs_fskit_check_disk_pool(const char *_Nonnull pool, uint64_t guid,
    uint64_t top_guid, zfs_fskit_disk_topology_t topology,
    const zfs_fskit_disk_t *_Nonnull disks, uint64_t missing_guid);
int zfs_fskit_check_disk_rebuild(const char *_Nonnull pool, uint64_t guid,
    uint64_t top_guid, zfs_fskit_disk_topology_t topology,
    const zfs_fskit_disk_t *_Nonnull disks, uint64_t missing_guid);
int zfs_fskit_check_disk_resume(const char *_Nonnull pool, uint64_t guid,
    uint64_t top_guid, zfs_fskit_disk_topology_t topology,
    const zfs_fskit_disk_t *_Nonnull disks,
    const zfs_fskit_replacing_t *_Nonnull resume);
/* Registers the pinned writable members. Disable before export. */
int zfs_fskit_enable_disk_writes(const char *_Nonnull pool, uint64_t guid,
    uint64_t top_guid, zfs_fskit_disk_topology_t topology,
    const zfs_fskit_disk_t *_Nonnull disks);

/* ------------------------------------------------------------------ */
/* Pool probe / import / export */
/* ------------------------------------------------------------------ */

/*
 * Probe a BSD disk name (e.g. "disk2s1") for a ZFS vdev label.
 * Opens the device directly — only works outside the App Sandbox.
 * Returns 0 and fills poolname / pool_guid on success.
 * Returns -1 if no valid ZFS label is found.
 */
int zfs_fskit_probe_bsd(const char *_Nonnull bsdname,
    char *_Nonnull poolname, size_t poolname_len,
    uint64_t *_Nonnull pool_guid);

/*
 * Probe a ZFS vdev label from a raw buffer.
 *
 * Use this inside the FSKit App Sandbox where direct device open is blocked.
 * The caller reads the device through FSBlockDeviceResource.readInto:
 * and passes the resulting bytes here.
 *
 * buf      — raw bytes read from the START of the vdev (at least 256 KB).
 * buf_len  — number of valid bytes in buf (must be >= 256 * 1024).
 *
 * Tries all four vdev labels (two at the start, two at the end — the
 * end-of-device labels require end_offset to be non-zero).
 * end_offset  — byte offset of the END of the device
 *               (blockCount * blockSize); pass 0 to skip the tail labels.
 *
 * Returns 0 and fills poolname / pool_guid on success.
 * Returns -1 if no valid ZFS label is found.
 */
int zfs_fskit_probe_buf(const void *_Nonnull buf, size_t buf_len,
    char *_Nonnull poolname, size_t poolname_len,
    uint64_t *_Nonnull pool_guid);

/*
 * Import a pool by name + GUID from a single vdev device path.
 * Returns 0 on success, errno on failure.
 */
int zfs_fskit_pool_import(const char *_Nonnull poolname,
    uint64_t pool_guid,
    const char *_Nonnull bsdname);

/*
 * Import a pool using a pre-opened file descriptor.
 *
 * FSKit sandbox blocks open("/dev/diskX") in loadResource.  However FSKit
 * itself opens the device and holds an fd in our process.  This function
 * accepts that fd and passes /dev/fd/<fd> to spa_import so the vdev layer
 * uses the already-open descriptor rather than opening by path.
 *
 * Returns 0 on success, errno on failure.
 */
int zfs_fskit_pool_import_fd(const char *_Nonnull poolname,
    uint64_t pool_guid,
    int devfd);

/*
 * Force-export a pool.
 */
void zfs_fskit_pool_export(const char *_Nonnull poolname);

/* ------------------------------------------------------------------ */
/* Root object lookup */
/* ------------------------------------------------------------------ */

/*
 * Look up the DMU object number of the root directory for a pool/dataset.
 * Reads the "ROOT" key from the master node ZAP (object 1).
 * Returns 0 on success; *root_obj_out is filled with the object number.
 */
int zfs_fskit_root_obj(const char *_Nonnull poolname,
    uint64_t *_Nonnull root_obj_out);

/* ------------------------------------------------------------------ */
/* VFS operations */
/* ------------------------------------------------------------------ */

/*
 * Fill in *attrs for ZFS object 'obj' in dataset 'poolname'.
 * Returns 0 on success, errno on failure.
 */
int zfs_fskit_getattr(const char *_Nonnull poolname,
    uint64_t obj,
    zfs_item_attrs_t *_Nonnull attrs);

/*
 * Look up a directory entry by name.
 * Sets *child_obj to the ZFS object number of the found entry.
 * Returns 0 on success, ENOENT if not found.
 */
int zfs_fskit_lookup(const char *_Nonnull poolname,
    uint64_t dir_obj,
    const char *_Nonnull name,
    uint64_t *_Nonnull child_obj);
/* Sets absent only when a named entry is missing from a valid directory. */
int zfs_fskit_lookup_checked(const char *_Nonnull poolname, uint64_t dir_obj,
    const char *_Nonnull name, uint64_t *_Nonnull child_obj,
    bool *_Nonnull absent);
/* On success, resolved receives the stored bytes (ZFS_FSKIT_NAME_SIZE). */
int zfs_fskit_lookup_resolved(const char *_Nonnull poolname, uint64_t dir_obj,
    const char *_Nonnull name, uint64_t *_Nonnull child_obj,
    bool *_Nonnull absent, char *_Nonnull resolved);

/*
 * Read one directory entry starting at 'cookie'.
 *   cookie == 0  → start from the beginning (FSDirectoryCookieInitial)
 *   cookie  > 0  → resume from the serialised ZAP cursor position
 *
 * On success (0): *ent is filled; ent->next_cookie holds the value to
 *   pass on the next call.
 * Returns ENOENT when there are no more entries.
 * If attrs_out is non-NULL, the entry's attributes are filled too.
 */
int zfs_fskit_readdir_next(const char *_Nonnull poolname,
    uint64_t dir_obj,
    uint64_t cookie,
    zfs_dirent_t *_Nonnull ent,
    zfs_item_attrs_t *_Nullable attrs_out);

/*
 * Fill up to capacity records using one ZAP cursor. On success, a short
 * batch marks the end of the directory. Resume from the last packed entry's
 * next_cookie, which may be earlier than the end of the batch.
 */
int zfs_fskit_readdir_batch(const char *_Nonnull poolname, uint64_t dir_obj,
    uint64_t cookie, bool with_attrs, zfs_readdir_entry_t *_Nonnull entries,
    size_t capacity, size_t *_Nonnull count);

/*
 * Read up to 'length' bytes of file data at 'offset' into 'buf'.
 * Clamps to the logical file size (ZPL_SIZE from SA); reads past EOF
 * set *actual_out = 0 without error.
 * Returns 0 on success, errno on I/O error.
 */
int zfs_fskit_read(const char *_Nonnull poolname,
    uint64_t obj,
    off_t offset,
    size_t length,
    void *_Nonnull buf,
    size_t *_Nonnull actual_out);

int zfs_fskit_statfs(const char *_Nonnull pool,
    uint64_t *_Nonnull available_bytes, uint64_t *_Nonnull used_bytes,
    uint64_t *_Nonnull available_objects, uint64_t *_Nonnull used_objects);

/* Sample the root dataset's referenced bytes. Returns EBUSY on contention. */
int zfs_fskit_root_compression(const char *_Nonnull pool,
    uint64_t *_Nonnull uncompressed_bytes, uint64_t *_Nonnull compressed_bytes);

/*
 * Mutations return errno. Names are single components. create accepts
 * S_IFREG and S_IFDIR with mode bits. Namespace operations check the
 * caller's object IDs while holding the same lock as lookups.
 */
int zfs_fskit_create(const char *_Nonnull pool, uint64_t parent,
    const char *_Nonnull name, uint32_t mode, uint32_t uid, uint32_t gid,
    uint64_t *_Nonnull obj);
/* Apply optional initial times and flags in the creation transaction. */
int zfs_fskit_create_attrs(const char *_Nonnull pool, uint64_t parent,
    const char *_Nonnull name, uint32_t mode, uint32_t uid, uint32_t gid,
    const zfs_fskit_metadata_t *_Nullable initial, uint64_t *_Nonnull obj,
    zfs_item_attrs_t *_Nullable attrs);
int zfs_fskit_symlink(const char *_Nonnull pool, uint64_t parent,
    const char *_Nonnull name, const char *_Nonnull target, uint32_t uid,
    uint32_t gid, uint64_t *_Nonnull obj);
/* Initial metadata may also supply the symlink's permission bits. */
int zfs_fskit_symlink_attrs(const char *_Nonnull pool, uint64_t parent,
    const char *_Nonnull name, const char *_Nonnull target, uint32_t uid,
    uint32_t gid, const zfs_fskit_metadata_t *_Nullable initial,
    uint64_t *_Nonnull obj, zfs_item_attrs_t *_Nullable attrs);
/* target includes a trailing NUL. Returns ERANGE if capacity is too small. */
int zfs_fskit_readlink(const char *_Nonnull pool, uint64_t obj,
    char *_Nonnull target, size_t capacity);
int zfs_fskit_link(const char *_Nonnull pool, uint64_t obj, uint64_t parent,
    const char *_Nonnull name);
int zfs_fskit_write(const char *_Nonnull pool, uint64_t obj, off_t offset,
    size_t length, const void *_Nonnull buf, size_t *_Nonnull actual);
int zfs_fskit_truncate(const char *_Nonnull pool, uint64_t obj, uint64_t size);
/* Return attributes with the resulting size. For non-regular objects,
 * return attributes with consumed clear. Preserve consumption if a
 * successful truncate is followed by a failed attribute read. */
int zfs_fskit_truncate_getattr(const char *_Nonnull pool, uint64_t obj,
    uint64_t size, zfs_item_attrs_t *_Nonnull attrs, bool *_Nonnull consumed);
int zfs_fskit_unlink(const char *_Nonnull pool, uint64_t parent,
    const char *_Nonnull name, uint64_t expected_obj, bool is_dir);
/* Pass dst_obj=0 if the destination must be absent. */
int zfs_fskit_rename(const char *_Nonnull pool,
    uint64_t src_parent, const char *_Nonnull src_name, uint64_t src_obj,
    uint64_t dst_parent, const char *_Nonnull dst_name, uint64_t dst_obj,
    bool replace);
int zfs_fskit_rename_resolved(const char *_Nonnull pool,
    uint64_t src_parent, const char *_Nonnull src_name, uint64_t src_obj,
    uint64_t dst_parent, const char *_Nonnull dst_name, uint64_t dst_obj,
    bool replace, char *_Nonnull resolved);
/* Call only after FSKit releases the final reference to the item. */
int zfs_fskit_reclaim(const char *_Nonnull pool, uint64_t obj);
/* Finish interrupted unlinks after import, before publishing any handles. */
int zfs_fskit_drain_unlinked(const char *_Nonnull pool);

typedef enum {
	ZFS_FSKIT_COMPANION_NONE,
	ZFS_FSKIT_COMPANION_LEGACY,
	ZFS_FSKIT_COMPANION_PROVENANCE
} zfs_fskit_companion_t;

#define	ZFS_FSKIT_XATTR_MAX	(64U * 1024U)
#define	ZFS_FSKIT_RESOURCE_FORK	"com.apple.ResourceFork"
#define	ZFS_FSKIT_RESOURCE_FORK_MAX	(1024U * 1024U)
#define	ZFS_FSKIT_MACL		"com.apple.macl"
#define	ZFS_FSKIT_PROVENANCE	"com.apple.provenance"
#define	ZFS_FSKIT_ACL_BACKUP	"org.openzfs.fskit.macos.acl"
#define	ZFS_FSKIT_PERMISSIONS_BACKUP	"org.openzfs.fskit.macos.permissions"
#define	ZFS_FSKIT_XATTR_NAME_MAX	127U
#define	ZFS_FSKIT_XATTR_CREATE	1U
#define	ZFS_FSKIT_XATTR_REPLACE	2U

/* A resource fork is a separate file. Keep ordinary attributes and
 * the aggregate list of names bounded independently. */
static inline size_t
zfs_fskit_xattr_limit(const char *_Nullable name)
{
	return (name != NULL && strcmp(name, ZFS_FSKIT_RESOURCE_FORK) == 0 ?
	    ZFS_FSKIT_RESOURCE_FORK_MAX : ZFS_FSKIT_XATTR_MAX);
}

/*
 * GET and LIST take a size query when the buffer is NULL. Otherwise *size
 * is the buffer capacity on entry. Success and ERANGE report the required
 * size. LIST contains consecutive NUL-terminated names. The packed SA,
 * including its encoding overhead, is subject to a separate ZFS limit.
 * SET accepts zero, CREATE, or REPLACE. Inline writes require xattr=sa.
 * The resource fork uses an xattr directory. Other directory-backed
 * attributes remain read-only.
 */
int zfs_fskit_getxattr(const char *_Nonnull pool, uint64_t obj,
    const char *_Nonnull name, void *_Nullable value, size_t *_Nonnull size);
int zfs_fskit_setxattr(const char *_Nonnull pool, uint64_t obj,
    const char *_Nonnull name, const void *_Nullable value, size_t size,
    uint32_t flags);
int zfs_fskit_removexattr(const char *_Nonnull pool, uint64_t obj,
    const char *_Nonnull name);
int zfs_fskit_listxattr(const char *_Nonnull pool, uint64_t obj,
    void *_Nullable names, size_t *_Nonnull size);

int zfs_fskit_sync(const char *_Nonnull pool);
/* Wait for the latest transaction committed through this writable bridge. */
int zfs_fskit_sync_committed(const char *_Nonnull pool);

#ifdef __cplusplus
}
#endif

#endif /* ZFS_FSKIT_H */
