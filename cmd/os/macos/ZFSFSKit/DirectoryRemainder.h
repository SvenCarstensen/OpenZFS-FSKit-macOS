// SPDX-License-Identifier: CDDL-1.0
#pragma once

#import <FSKit/FSKit.h>
#include <string.h>
#include "zfs_fskit.h"

enum { ZFSDirectoryBatchCapacity = 32 };

typedef struct {
	uint64_t object;
	FSDirectoryVerifier verifier;
	uint64_t cursor;
	bool with_attrs;
	FSItemAttribute wanted;
} ZFSDirectoryPosition;

/* One batch of unaccepted entries per volume, accessed under the volume monitor. */
typedef struct {
	ZFSDirectoryPosition position;
	size_t count;
	bool last_batch;
	zfs_readdir_entry_t entries[ZFSDirectoryBatchCapacity];
} ZFSDirectoryRemainder;

static inline void
ZFSDirectoryRemainderInvalidate(ZFSDirectoryRemainder *remainder)
{
	remainder->count = 0;
}

static inline void
ZFSDirectoryRemainderInvalidateAttributes(ZFSDirectoryRemainder *remainder,
    uint64_t object)
{
	if (!remainder->position.with_attrs)
		return;
	for (size_t i = 0; i < remainder->count; i++) {
		if (remainder->entries[i].dirent.obj_id == object) {
			ZFSDirectoryRemainderInvalidate(remainder);
			return;
		}
	}
}

static inline size_t
ZFSDirectoryRemainderTake(ZFSDirectoryRemainder *remainder,
    ZFSDirectoryPosition position, zfs_readdir_entry_t *entries, bool *last_batch)
{
	ZFSDirectoryPosition saved = remainder->position;
	size_t count = 0;
	if (remainder->count != 0 && saved.object == position.object &&
	    saved.verifier == position.verifier && saved.cursor == position.cursor &&
	    saved.with_attrs == position.with_attrs && saved.wanted == position.wanted) {
		count = remainder->count;
		memcpy(entries, remainder->entries, count * sizeof (*entries));
		*last_batch = remainder->last_batch;
	}
	ZFSDirectoryRemainderInvalidate(remainder);
	return (count);
}

static inline void
ZFSDirectoryRemainderStore(ZFSDirectoryRemainder *remainder,
    ZFSDirectoryPosition position, const zfs_readdir_entry_t *entries,
    size_t count, bool last_batch)
{
	memcpy(remainder->entries, entries, count * sizeof (*entries));
	remainder->position = position;
	remainder->count = count;
	remainder->last_batch = last_batch;
}
