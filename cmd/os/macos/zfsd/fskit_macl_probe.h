// SPDX-License-Identifier: CDDL-1.0
#pragma once

#include <errno.h>
#include <string.h>
#include <sys/stat.h>
#include "zfs_fskit.h"

/* The serial service dispatch has already checked the live item and parent
 * handles. Preserve the system fallback whenever either lookup is uncertain. */
static int
fskit_macl_probe(const char *pool, uint64_t object, uint64_t parent,
    const char *name)
{
	uint64_t found;
	bool missing = false;
	int error;
	if (parent == 0) {
		error = zfs_fskit_root_obj(pool, &found);
		if (error != 0)
			goto lookup_error;
		if (found != object)
			return (ENOTSUP);
		parent = object;
		name = ".";
	} else {
		if (object == parent || strncmp(name, "._", 2) == 0)
			return (ENOTSUP);
		zfs_item_attrs_t attr;
		error = zfs_fskit_getattr(pool, object, &attr);
		if (error != 0)
			goto lookup_error;
		/* Directories cannot be hard-linked. Their count includes dot
		 * entries, so a linked directory has at least two links. */
		if (attr.obj_id != object || attr.parent_id != parent ||
		    (S_ISDIR(attr.mode) ? attr.nlink < 2 : attr.nlink != 1))
			return (ENOTSUP);

		char stored[ZFS_FSKIT_NAME_SIZE];
		error = zfs_fskit_lookup_resolved(pool, parent, name, &found,
		    &missing, stored);
		if ((error == ENOENT && missing) || error == EEXIST)
			return (ENOTSUP);
		if (error != 0)
			goto lookup_error;
		if (found != object || strcmp(stored, name) != 0)
			return (ENOTSUP);
	}

	char companion[ZFS_FSKIT_NAME_SIZE] = "._";
	if (strlcpy(companion + 2, name, sizeof (companion) - 2) >=
	    sizeof (companion) - 2)
		return (ENOTSUP);
	error = zfs_fskit_lookup_checked(pool, parent, companion, &found,
	    &missing);
	if (error == 0 || error == EEXIST || (error == ENOENT && !missing))
		return (ENOTSUP);
	if (error != ENOENT)
		goto lookup_error;

	size_t size = 0;
	error = zfs_fskit_getxattr(pool, object, ZFS_FSKIT_MACL, NULL, &size);
	return (error == 0 ? ENOTSUP : error);

lookup_error:
	return (error == ENOATTR ? EIO : error);
}
