// SPDX-License-Identifier: CDDL-1.0
#ifndef ZFS_FSKIT_CLIENT_H
#define ZFS_FSKIT_CLIENT_H

#include <stdbool.h>
#include "zfs_fskit.h"

/* A mount is bound to a single daemon connection. Never reconnect a stale
 * item handle to a daemon that may have recycled the object number. */
typedef struct zfs_fskit_remote zfs_fskit_remote_t;

#pragma clang assume_nonnull begin
int zfs_fskit_remote_probe(const char *, uint64_t *);
/* Probe access without holding the service's single volume connection. */
int zfs_fskit_remote_probe_access(const char *, uint64_t *, bool *);
int zfs_fskit_remote_open(const char *, uint64_t, zfs_fskit_remote_t *_Nullable *_Nonnull);
int zfs_fskit_remote_open_mount(const char *, uint64_t,
    zfs_fskit_remote_t *_Nullable *_Nonnull);
bool zfs_fskit_remote_provenance(const zfs_fskit_remote_t *);
bool zfs_fskit_remote_readonly(const zfs_fskit_remote_t *);
bool zfs_fskit_remote_failed(const zfs_fskit_remote_t *);
void zfs_fskit_remote_close(zfs_fskit_remote_t *_Nullable);
int zfs_fskit_remote_root_obj(zfs_fskit_remote_t *, uint64_t *);
int zfs_fskit_remote_statfs(zfs_fskit_remote_t *, uint64_t *, uint64_t *,
    uint64_t *, uint64_t *);
int zfs_fskit_remote_getattr(zfs_fskit_remote_t *, uint64_t, zfs_item_attrs_t *);
int zfs_fskit_remote_lookup(zfs_fskit_remote_t *, uint64_t, const char *,
    uint64_t *);
/* attrs.obj_id is zero when no snapshot is available. The final output is
 * true only for ENOENT confirmed by the name lookup itself. */
int zfs_fskit_remote_lookup_attrs(zfs_fskit_remote_t *, uint64_t, const char *,
    uint64_t *, zfs_item_attrs_t *, bool *);
/* Resolved outputs hold ZFS_FSKIT_NAME_SIZE bytes including the NUL. */
int zfs_fskit_remote_lookup_resolved(zfs_fskit_remote_t *, uint64_t, const char *,
    uint64_t *, zfs_item_attrs_t *, bool *, char *,
    zfs_fskit_companion_t *_Nullable);
int zfs_fskit_remote_readdir_next(zfs_fskit_remote_t *, uint64_t, uint64_t,
    zfs_dirent_t *, zfs_item_attrs_t *_Nullable);
int zfs_fskit_remote_readdir_batch(zfs_fskit_remote_t *, uint64_t, uint64_t,
    bool, zfs_readdir_entry_t *, size_t, size_t *);
int zfs_fskit_remote_read(zfs_fskit_remote_t *, uint64_t, off_t, size_t,
    void *, size_t *);
int zfs_fskit_remote_create(zfs_fskit_remote_t *, uint64_t, const char *,
    uint32_t, uint32_t, uint32_t, uint64_t *);
int zfs_fskit_remote_create_attrs(zfs_fskit_remote_t *, uint64_t, const char *,
    uint32_t, uint32_t, uint32_t, const zfs_fskit_metadata_t *_Nullable,
    uint64_t *, zfs_item_attrs_t *);
int zfs_fskit_remote_symlink(zfs_fskit_remote_t *, uint64_t, const char *,
    const char *, uint32_t, uint32_t, uint64_t *);
int zfs_fskit_remote_symlink_attrs(zfs_fskit_remote_t *, uint64_t, const char *,
    const char *, uint32_t, uint32_t, const zfs_fskit_metadata_t *_Nullable,
    uint64_t *, zfs_item_attrs_t *);
int zfs_fskit_remote_readlink(zfs_fskit_remote_t *, uint64_t, char *, size_t);
int zfs_fskit_remote_link(zfs_fskit_remote_t *, uint64_t, uint64_t, const char *);
int zfs_fskit_remote_write(zfs_fskit_remote_t *, uint64_t, off_t, size_t,
    const void *, size_t *);
int zfs_fskit_remote_truncate(zfs_fskit_remote_t *, uint64_t, uint64_t);
int zfs_fskit_remote_set_metadata(zfs_fskit_remote_t *, uint64_t,
    const zfs_fskit_metadata_t *, zfs_item_attrs_t *);
/* Apply size to regular files and return the resulting attributes. */
int zfs_fskit_remote_truncate_getattr(zfs_fskit_remote_t *, uint64_t, uint64_t,
    zfs_item_attrs_t *, bool *);
int zfs_fskit_remote_remove(zfs_fskit_remote_t *, uint64_t, const char *,
    uint64_t);
int zfs_fskit_remote_unlink(zfs_fskit_remote_t *, uint64_t, const char *,
    uint64_t, bool);
int zfs_fskit_remote_rename(zfs_fskit_remote_t *, uint64_t, const char *,
    uint64_t, uint64_t, const char *, uint64_t, bool);
int zfs_fskit_remote_rename_resolved(zfs_fskit_remote_t *, uint64_t, const char *,
    uint64_t, uint64_t, const char *, uint64_t, bool, char *);
int zfs_fskit_remote_reclaim(zfs_fskit_remote_t *, uint64_t);
int zfs_fskit_remote_reclaim_status(zfs_fskit_remote_t *, uint64_t, bool *);
int zfs_fskit_remote_sync(zfs_fskit_remote_t *);
/* No value crosses this boundary. NULL name and parent 0 denote the root. */
int zfs_fskit_remote_macl_probe(zfs_fskit_remote_t *, uint64_t, uint64_t,
    const char *_Nullable);
int zfs_fskit_remote_getxattr(zfs_fskit_remote_t *, uint64_t,
    const char *, void *_Nullable, size_t *);
int zfs_fskit_remote_listxattr(zfs_fskit_remote_t *, uint64_t,
    void *_Nullable, size_t *);
int zfs_fskit_remote_setxattr(zfs_fskit_remote_t *, uint64_t,
    const char *, const void *_Nullable, size_t, uint32_t);
int zfs_fskit_remote_removexattr(zfs_fskit_remote_t *, uint64_t, const char *);
#pragma clang assume_nonnull end
#endif
