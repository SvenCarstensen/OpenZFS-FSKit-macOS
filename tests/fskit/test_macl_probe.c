// SPDX-License-Identifier: CDDL-1.0
/* Standalone synthetic metadata and lookup responses. No user attributes. */
#include <assert.h>
#include <stdio.h>
#include "fskit_macl_probe.h"

struct responses {
	uint64_t root_object, parent, owner, reported_owner, resolved_owner;
	const char *name, *resolved, *companion;
	uint32_t nlink, mode;
	int root_error, getattr_error, owner_error, companion_error, xattr_error;
	bool owner_missing, companion_missing;
	size_t xattr_size;
	unsigned root_calls, getattr_calls, owner_calls, companion_calls, xattr_calls;
};

static struct responses state;

static void
reset(void)
{
	state = (struct responses){
	    .root_object = 1, .parent = 1, .owner = 2,
	    .reported_owner = 2, .resolved_owner = 2,
	    .name = "owner", .resolved = "owner", .companion = "._owner",
	    .nlink = 1, .mode = S_IFREG,
	    .companion_error = ENOENT, .companion_missing = true,
	    .xattr_error = ENOATTR
	};
}

int
zfs_fskit_root_obj(const char *pool, uint64_t *object)
{
	assert(strcmp(pool, "synthetic") == 0);
	state.root_calls++;
	*object = state.root_object;
	return (state.root_error);
}

int
zfs_fskit_getattr(const char *pool, uint64_t object, zfs_item_attrs_t *attr)
{
	assert(strcmp(pool, "synthetic") == 0 && object == state.owner);
	state.getattr_calls++;
	*attr = (zfs_item_attrs_t){
	    .obj_id = state.reported_owner, .parent_id = state.parent,
	    .mode = state.mode, .nlink = state.nlink
	};
	return (state.getattr_error);
}

int
zfs_fskit_lookup_resolved(const char *pool, uint64_t parent, const char *name,
    uint64_t *object, bool *missing, char *stored)
{
	assert(strcmp(pool, "synthetic") == 0 && parent == state.parent);
	assert(strcmp(name, state.name) == 0);
	state.owner_calls++;
	*object = state.resolved_owner;
	*missing = state.owner_missing;
	(void) strlcpy(stored, state.resolved, ZFS_FSKIT_NAME_SIZE);
	return (state.owner_error);
}

int
zfs_fskit_lookup_checked(const char *pool, uint64_t parent, const char *name,
    uint64_t *object, bool *missing)
{
	assert(strcmp(pool, "synthetic") == 0 && parent == state.parent);
	assert(strcmp(name, state.companion) == 0);
	state.companion_calls++;
	*object = 3;
	*missing = state.companion_missing;
	return (state.companion_error);
}

int
zfs_fskit_getxattr(const char *pool, uint64_t object, const char *name,
    void *value, size_t *size)
{
	assert(strcmp(pool, "synthetic") == 0 && object == state.owner);
	assert(strcmp(name, ZFS_FSKIT_MACL) == 0 && value == NULL && *size == 0);
	state.xattr_calls++;
	*size = state.xattr_size;
	return (state.xattr_error);
}

static void
expect(int result, unsigned owner_calls, unsigned companion_calls,
    unsigned xattr_calls)
{
	assert(fskit_macl_probe("synthetic", state.owner, state.parent,
	    state.name) == result);
	assert(state.owner_calls == owner_calls);
	assert(state.companion_calls == companion_calls);
	assert(state.xattr_calls == xattr_calls);
}

int
main(void)
{
	reset();
	expect(ENOATTR, 1, 1, 1);
	reset();
	state.mode = S_IFDIR;
	state.nlink = 4;
	expect(ENOATTR, 1, 1, 1);
	reset();
	state.nlink = 2;
	expect(ENOTSUP, 0, 0, 0);
	reset();
	state.nlink = 0;
	expect(ENOTSUP, 0, 0, 0);
	reset();
	state.reported_owner = 99;
	expect(ENOTSUP, 0, 0, 0);
	reset();
	state.getattr_error = EIO;
	expect(EIO, 0, 0, 0);
	reset();
	state.getattr_error = ENOATTR;
	expect(EIO, 0, 0, 0);
	reset();
	state.resolved_owner = 77;
	expect(ENOTSUP, 1, 0, 0);
	reset();
	state.resolved = "rewritten";
	expect(ENOTSUP, 1, 0, 0);
	reset();
	state.owner_error = EEXIST;
	expect(ENOTSUP, 1, 0, 0);
	reset();
	state.owner_error = ENOENT;
	state.owner_missing = true;
	expect(ENOTSUP, 1, 0, 0);
	reset();
	state.owner_error = EIO;
	expect(EIO, 1, 0, 0);
	reset();
	state.owner_error = ENOATTR;
	expect(EIO, 1, 0, 0);
	reset();
	state.name = "._owner";
	expect(ENOTSUP, 0, 0, 0);
	reset();
	state.name = state.resolved = "récent";
	state.companion = "._récent";
	expect(ENOATTR, 1, 1, 1);
	reset();
	state.name = state.resolved = "récent";
	state.companion = "._récent";
	state.companion_error = EEXIST;
	expect(ENOTSUP, 1, 1, 0);
	reset();
	state.companion_error = 0;
	expect(ENOTSUP, 1, 1, 0);
	reset();
	state.companion_missing = false;
	expect(ENOTSUP, 1, 1, 0);
	reset();
	state.companion_error = EIO;
	expect(EIO, 1, 1, 0);
	reset();
	state.companion_error = ENOATTR;
	expect(EIO, 1, 1, 0);
	reset();
	state.xattr_error = 0;
	expect(ENOTSUP, 1, 1, 1);
	reset();
	state.xattr_error = 0;
	state.xattr_size = 99;
	expect(ENOTSUP, 1, 1, 1);
	reset();
	state.xattr_error = EACCES;
	expect(EACCES, 1, 1, 1);
	reset();
	state.xattr_error = EIO;
	expect(EIO, 1, 1, 1);
	reset();
	expect(ENOATTR, 1, 1, 1);
	state.companion_error = 0;
	expect(ENOTSUP, 2, 2, 1);
	reset();
	state.owner = state.root_object;
	state.companion = "._.";
	assert(fskit_macl_probe("synthetic", state.owner, 0, "") == ENOATTR);
	assert(state.root_calls == 1 && state.getattr_calls == 0 &&
	    state.owner_calls == 0 && state.companion_calls == 1 &&
	    state.xattr_calls == 1);
	reset();
	state.owner = state.root_object;
	state.companion = "._.";
	state.companion_error = 0;
	assert(fskit_macl_probe("synthetic", state.owner, 0, "") == ENOTSUP);
	assert(state.companion_calls == 1 && state.xattr_calls == 0);
	reset();
	assert(fskit_macl_probe("synthetic", state.owner, 0, "") == ENOTSUP);
	assert(state.root_calls == 1 && state.companion_calls == 0);
	reset();
	state.root_error = ENOATTR;
	assert(fskit_macl_probe("synthetic", state.owner, 0, "") == EIO);
	assert(state.root_calls == 1 && state.companion_calls == 0);
	puts("30 synthetic MACL probe cases passed");
	return (0);
}
