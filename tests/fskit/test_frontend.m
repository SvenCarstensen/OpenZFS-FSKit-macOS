// SPDX-License-Identifier: CDDL-1.0

#define FSKIT_NO_POSIX_WRAPPER
#import "ZFSVolume.h"
#import "VolumeLabel.h"
#include <assert.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <limits.h>
#include <stdatomic.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include "fskit_client.h"
#include "RuntimeProbe.h"

static const uint64_t fixture_guid = 42;
static const uint64_t root_object = 34, child_object = 35;
static const uint64_t second_child_object = 36;
/* The parallel metadata fixture also uses this 19-byte file. */
static const char replaced_data[] = "previous file bytes";
static unsigned runtime_probe_count;
static unsigned probe_count, open_count, close_count, export_count, reclaim_count;
static unsigned remote_read_count, remote_write_count, remote_sync_count;
static atomic_uint remote_getattr_count;
static unsigned remote_lookup_count, remote_truncate_getattr_count;
static atomic_uint remote_getxattr_count, remote_listxattr_count;
static int probe_error, sync_error;

struct fixture_parallel_writes {
	dispatch_semaphore_t entered[2];
	dispatch_semaphore_t release[2];
	dispatch_semaphore_t getattr_entered;
	dispatch_semaphore_t getattr_release;
	unsigned created_files;
	atomic_uint completed_writes;
	atomic_bool completed_getattr;
};

struct fixture_parallel_metadata;

struct fixture_xattr {
	bool present;
	size_t length;
	unsigned char bytes[32];
};

struct zfs_fskit_remote {
	struct fixture_parallel_metadata *parallel_metadata;
	char name[ZFS_FSKIT_NAME_SIZE];
	char alias[ZFS_FSKIT_NAME_SIZE];
	const char *equivalent_name;
	const char *second_name;
	uint32_t mode, gid, flags;
	struct timespec atime, mtime, btime;
	unsigned metadata_count;
	int metadata_error;
	bool inherit_group;
	bool created;
	bool linked;
	bool drop_on_sync;
	bool disconnected;
	bool unconfirmed_lookup;
	zfs_fskit_companion_t companion;
	bool supports_provenance;
	bool second_lookup;
	bool second_unlinked;
	int child_reclaim_error;
	int second_reclaim_error;
	unsigned second_reclaim_count;
	int child_getattr_error_once;
	int truncate_error;
	int rename_error;
	unsigned rename_count;
	uint64_t available_bytes;
	unsigned char data[32];
	size_t size;
	int read_error;
	bool short_read;
	size_t xattr_size;
	int macl_probe_error;
	unsigned macl_probe_count;
	struct fixture_xattr provenance;
	struct fixture_xattr finder_info;
	struct fixture_parallel_writes *parallel_writes;
	struct fixture_remainder *remainder;
};

static zfs_fskit_remote_t *local_name_lookup;

static void
wait_for_event(dispatch_semaphore_t event, const char *description)
{
	if (dispatch_semaphore_wait(event,
	    dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)) != 0) {
		fprintf(stderr, "Timed out waiting for %s\n", description);
		abort();
	}
}

int
zfs_fskit_remote_probe(const char *pool, uint64_t *guid)
{
	probe_count++;
	if (probe_error != 0)
		return (probe_error);
	if (fskit_runtime_probe_name(pool))
		runtime_probe_count++;
	else if (strcmp(pool, "Fixture") != 0)
		return (ENOENT);
	*guid = fixture_guid;
	return (0);
}

int
zfs_fskit_remote_open(const char *pool, uint64_t guid, zfs_fskit_remote_t **out)
{
	assert(strcmp(pool, "Fixture") == 0 && guid == fixture_guid);
	open_count++;
	*out = calloc(1, sizeof (**out));
	if (*out == NULL)
		return (ENOMEM);
	(*out)->available_bytes = 16 * 1024;
	return (0);
}

int
zfs_fskit_remote_open_mount(const char *pool, uint64_t guid,
    zfs_fskit_remote_t **out)
{
	return (zfs_fskit_remote_open(pool, guid, out));
}

bool
zfs_fskit_remote_readonly(const zfs_fskit_remote_t *remote)
{
	return (false);
}

bool
zfs_fskit_remote_provenance(const zfs_fskit_remote_t *remote)
{
	return (remote != NULL && remote->supports_provenance);
}

bool
zfs_fskit_remote_failed(const zfs_fskit_remote_t *remote)
{
	return (remote->disconnected);
}

void
zfs_fskit_remote_close(zfs_fskit_remote_t *remote)
{
	close_count++;
	free(remote);
}

int
zfs_fskit_remote_root_obj(zfs_fskit_remote_t *remote, uint64_t *object)
{
	*object = root_object;
	return (0);
}

int
zfs_fskit_remote_statfs(zfs_fskit_remote_t *remote, uint64_t *available,
    uint64_t *used, uint64_t *freeFiles, uint64_t *usedFiles)
{
	*available = remote->available_bytes;
	*used = 4 * 1024;
	*usedFiles = 2;
	*freeFiles = (UINT64_C(1) << 48) - *usedFiles;
	return (0);
}

static int
fixture_getattr(zfs_fskit_remote_t *remote, uint64_t object, zfs_item_attrs_t *attrs)
{
	if (object == second_child_object) {
		if (!remote->second_lookup && !remote->second_unlinked)
			return (ESTALE);
		*attrs = (zfs_item_attrs_t){ .obj_id = object,
		    .parent_id = root_object, .mode = S_IFREG | 0600,
		    .size = sizeof (replaced_data) - 1, .nlink = remote->second_lookup };
		return (0);
	}
	if (object == child_object && !remote->created)
		return (ENOENT);
	assert(object == root_object || object == child_object);
	*attrs = (zfs_item_attrs_t){
		.obj_id = object,
		.parent_id = root_object,
		.mode = object == root_object ? S_IFDIR | 0755 : remote->mode,
		.size = object == root_object ? 0 : remote->size,
		.nlink = object == root_object ? 1 : remote->linked + (remote->alias[0] != 0),
	};
	if (object == child_object) {
		attrs->uid = geteuid();
		attrs->gid = remote->gid;
		attrs->flags = remote->flags;
		attrs->atime = remote->atime;
		attrs->mtime = remote->mtime;
		attrs->btime = remote->btime;
	}
	return (0);
}

int
zfs_fskit_remote_getattr(zfs_fskit_remote_t *remote, uint64_t object,
    zfs_item_attrs_t *attrs)
{
	remote_getattr_count++;
	if (remote->disconnected)
		return (ESTALE);
	if (object == child_object && remote->child_getattr_error_once != 0) {
		int error = remote->child_getattr_error_once;
		remote->child_getattr_error_once = 0;
		return (error);
	}
	struct fixture_parallel_writes *writes = remote->parallel_writes;
	if (writes != NULL && writes->getattr_entered != NULL) {
		assert(object == root_object);
		dispatch_semaphore_signal(writes->getattr_entered);
		wait_for_event(writes->getattr_release, "getattr release");
		atomic_store(&writes->completed_getattr, true);
	}
	return (fixture_getattr(remote, object, attrs));
}

int
zfs_fskit_remote_lookup(zfs_fskit_remote_t *remote, uint64_t dir,
    const char *name, uint64_t *object)
{
	assert(dir == root_object);
	if (remote->disconnected)
		return (ESTALE);
	if (remote->second_lookup && strcmp(name, remote->second_name ?: "other") == 0) {
		*object = second_child_object;
		return (0);
	}
	if ((!remote->linked || strcmp(remote->name, name) != 0) &&
	    strcmp(remote->alias, name) != 0)
		return (ENOENT);
	*object = child_object;
	return (0);
}

int
zfs_fskit_remote_lookup_attrs(zfs_fskit_remote_t *remote, uint64_t dir,
    const char *name, uint64_t *object, zfs_item_attrs_t *attrs, bool *missing)
{
	remote_lookup_count++;
	int rc = zfs_fskit_remote_lookup(remote, dir, name, object);
	*attrs = (zfs_item_attrs_t){0};
	*missing = rc == ENOENT && !remote->unconfirmed_lookup;
	return (rc == 0 ? fixture_getattr(remote, *object, attrs) : rc);
}

int
zfs_fskit_remote_lookup_resolved(zfs_fskit_remote_t *remote, uint64_t dir,
    const char *name, uint64_t *object, zfs_item_attrs_t *attrs, bool *missing,
    char *resolved, zfs_fskit_companion_t *sidecar)
{
	if (sidecar)
		*sidecar = remote->companion;
	int rc = zfs_fskit_remote_lookup_attrs(remote, dir, name, object, attrs, missing);
	if (rc == ENOENT && *missing && (remote->linked || remote->second_lookup) &&
	    remote->equivalent_name != NULL &&
	    strcmp(name, remote->equivalent_name) == 0) {
		name = remote->second_lookup && remote->second_name != NULL ?
		    remote->second_name : remote->name;
		rc = zfs_fskit_remote_lookup_attrs(remote, dir, name, object, attrs, missing);
	}
	if (rc == 0)
		strlcpy(resolved, name, sizeof (remote->name));
	return (rc);
}

static int fixture_remainder_readdir(zfs_fskit_remote_t *, uint64_t, uint64_t,
    bool, zfs_readdir_entry_t *, size_t, size_t *);

int
zfs_fskit_remote_readdir_batch(zfs_fskit_remote_t *remote, uint64_t dir,
    uint64_t cursor, bool with_attrs, zfs_readdir_entry_t *entries,
    size_t capacity, size_t *count)
{
	if (remote->disconnected)
		return (ESTALE);
	if (remote->remainder != NULL)
		return (fixture_remainder_readdir(remote, dir, cursor, with_attrs,
		    entries, capacity, count));
	assert(dir == root_object && cursor <= 32 && cursor % 16 == 0);
	const char *names[] = { remote->linked ? remote->name : "", remote->alias };
	*count = 0;
	for (size_t i = cursor / 16; i < 2 && *count < capacity; i++) {
		if (names[i][0] == '\0')
			continue;
		zfs_readdir_entry_t *entry = &entries[(*count)++];
		*entry = (zfs_readdir_entry_t){0};
		strlcpy(entry->dirent.name, names[i], sizeof (entry->dirent.name));
		entry->dirent.obj_id = child_object;
		entry->dirent.next_cookie = (i + 1) * 16;
		entry->attrs.mode = remote->mode & S_IFMT;
		if (with_attrs)
			assert(fixture_getattr(remote, child_object, &entry->attrs) == 0);
	}
	return (0);
}

int
zfs_fskit_remote_read(zfs_fskit_remote_t *remote, uint64_t object, off_t offset,
    size_t length, void *buffer, size_t *actual)
{
	assert(offset >= 0);
	remote_read_count++;
	if (remote->disconnected)
		return (ESTALE);
	const void *data = remote->data;
	size_t size = remote->size;
	if (object == second_child_object) {
		if (!remote->second_lookup && !remote->second_unlinked)
			return (ESTALE);
		data = replaced_data;
		size = sizeof (replaced_data) - 1;
	} else {
		assert(object == child_object && remote->created);
	}
	if (remote->read_error != 0)
		return (remote->read_error);
	size_t start = MIN((uint64_t)offset, size);
	*actual = MIN(length, size - start);
	if (remote->short_read && *actual != 0)
		(*actual)--;
	memcpy(buffer, (const char *)data + start, *actual);
	return (0);
}

int
zfs_fskit_remote_create(zfs_fskit_remote_t *remote, uint64_t dir,
    const char *name, uint32_t mode, uint32_t uid, uint32_t gid, uint64_t *object)
{
	assert(dir == root_object && uid == geteuid() && gid == getegid());
	struct fixture_parallel_writes *writes = remote->parallel_writes;
	if (writes != NULL) {
		assert(writes->created_files < 2 && S_ISREG(mode));
		*object = writes->created_files++ == 0 ? child_object :
		    second_child_object;
		return (0);
	}
	if (remote->linked)
		return (EEXIST);
	strlcpy(remote->name, name, sizeof (remote->name));
	remote->mode = mode;
	remote->gid = gid;
	if (remote->inherit_group) {
		remote->gid++;
		if (S_ISDIR(mode))
			remote->mode |= S_ISGID;
	}
	remote->created = true;
	remote->linked = true;
	*object = child_object;
	return (0);
}

static void
fixture_apply_metadata(zfs_fskit_remote_t *remote, const zfs_fskit_metadata_t *change)
{
	assert((change->fields & ~(ZFS_FSKIT_META_MODE | ZFS_FSKIT_META_ATIME |
	    ZFS_FSKIT_META_MTIME | ZFS_FSKIT_META_BTIME | ZFS_FSKIT_META_FLAGS |
	    ZFS_FSKIT_META_UID | ZFS_FSKIT_META_GID)) == 0);
	if (change->fields & ZFS_FSKIT_META_MODE) {
		assert((change->mode & ~(0777u | S_ISVTX)) == 0);
		remote->mode = (remote->mode & ~(0777u | S_ISVTX)) | change->mode;
	}
	if ((change->fields & ZFS_FSKIT_META_GID) && remote->gid != change->gid) {
		remote->gid = change->gid;
		if (S_ISREG(remote->mode))
			remote->mode &= ~(S_ISUID | S_ISGID);
	}
	if (change->fields & ZFS_FSKIT_META_ATIME)
		remote->atime = change->atime;
	if (change->fields & ZFS_FSKIT_META_MTIME)
		remote->mtime = change->mtime;
	if (change->fields & ZFS_FSKIT_META_BTIME)
		remote->btime = change->btime;
	if (change->fields & ZFS_FSKIT_META_FLAGS) {
		assert((change->flags & ~ZFS_FSKIT_WRITABLE_FLAGS) == 0);
		remote->flags = (remote->flags & ~ZFS_FSKIT_WRITABLE_FLAGS) | change->flags;
	}
}

static int
fixture_validate_identity(const zfs_fskit_metadata_t *change, bool inherits_gid)
{
	if (change != NULL &&
	    (((change->fields & ZFS_FSKIT_META_UID) && change->uid != geteuid()) ||
	    ((change->fields & ZFS_FSKIT_META_GID) &&
	    (change->gid != getegid() || inherits_gid))))
		return (EPERM);
	return (0);
}

static int
fixture_validate_creation(const zfs_fskit_metadata_t *change, bool inherits_gid)
{
	if (change != NULL && (change->fields & ZFS_FSKIT_META_FLAGS) &&
	    (change->flags & ZFS_FSKIT_USER_PROTECTION))
		return (ENOTSUP);
	return (fixture_validate_identity(change, inherits_gid));
}

int
zfs_fskit_remote_create_attrs(zfs_fskit_remote_t *remote, uint64_t dir,
    const char *name, uint32_t mode, uint32_t uid, uint32_t gid,
    const zfs_fskit_metadata_t *initial, uint64_t *object, zfs_item_attrs_t *attrs)
{
	int rc = fixture_validate_creation(initial, remote->inherit_group);
	if (rc == 0)
		rc = zfs_fskit_remote_create(remote, dir, name, mode, uid, gid, object);
	if (rc || remote->parallel_writes != NULL) {
		*attrs = (zfs_item_attrs_t){0};
		return (rc);
	}
	if (initial != NULL) {
		assert((initial->fields & ZFS_FSKIT_META_MODE) == 0);
		fixture_apply_metadata(remote, initial);
	}
	return (fixture_getattr(remote, *object, attrs));
}

int
zfs_fskit_remote_write(zfs_fskit_remote_t *remote, uint64_t object, off_t offset,
    size_t length, const void *buffer, size_t *actual)
{
	*actual = 0;
	struct fixture_parallel_writes *writes = remote->parallel_writes;
	if (writes != NULL) {
		assert((object == child_object || object == second_child_object) &&
		    offset == 0 && length > 1);
		unsigned slot = object == child_object ? 0 : 1;
		dispatch_semaphore_signal(writes->entered[slot]);
		wait_for_event(writes->release[slot], "write release");
		*actual = slot == 0 ? length - 1 : length;
		atomic_fetch_add(&writes->completed_writes, 1);
		return (slot == 0 ? ENOSPC : 0);
	}
	assert(offset >= 0);
	remote_write_count++;
	if (remote->disconnected || (object == second_child_object &&
	    !remote->second_lookup && !remote->second_unlinked))
		return (ESTALE);
	assert(object == child_object && remote->created);
	if ((remote->flags & (UF_IMMUTABLE | SF_IMMUTABLE)) ||
	    ((remote->flags & (UF_APPEND | SF_APPEND)) && (uint64_t)offset != remote->size))
		return (EPERM);
	if ((uint64_t)offset >= sizeof (remote->data))
		return (ENOSPC);
	*actual = MIN(length, sizeof (remote->data) - offset);
	memcpy(remote->data + offset, buffer, *actual);
	remote->size = MAX(remote->size, (size_t)offset + *actual);
	return (*actual == length ? 0 : ENOSPC);
}

int
zfs_fskit_remote_truncate_getattr(zfs_fskit_remote_t *remote, uint64_t object,
    uint64_t size, zfs_item_attrs_t *attrs, bool *consumed)
{
	remote_truncate_getattr_count++;
	*consumed = false;
	int rc = fixture_getattr(remote, object, attrs);
	if (rc || !S_ISREG(attrs->mode))
		return (rc);
	if (size > sizeof (remote->data))
		return (EFBIG);
	remote->size = size;
	*consumed = true;
	if (remote->truncate_error)
		return (remote->truncate_error);
	return (fixture_getattr(remote, object, attrs));
}

int
zfs_fskit_remote_set_metadata(zfs_fskit_remote_t *remote, uint64_t object,
    const zfs_fskit_metadata_t *change, zfs_item_attrs_t *attrs)
{
	assert(object == child_object && remote->created);
	assert(S_ISREG(remote->mode) || S_ISDIR(remote->mode) || S_ISLNK(remote->mode));
	assert(change->fields != 0);
	int rc = fixture_validate_identity(change, false);
	if (rc)
		return (rc);
	if ((change->fields & ZFS_FSKIT_META_FLAGS) &&
	    (change->flags & ZFS_FSKIT_USER_PROTECTION) &&
	    change->fields != ZFS_FSKIT_META_FLAGS)
		return (EPERM);
	if ((change->fields & ZFS_FSKIT_META_MODE) &&
	    (change->mode & S_ISVTX) && !S_ISDIR(remote->mode))
		return (ENOTSUP);
	remote->metadata_count++;
	if (remote->metadata_error != 0)
		return (remote->metadata_error);
	fixture_apply_metadata(remote, change);
	return (fixture_getattr(remote, object, attrs));
}

int
zfs_fskit_remote_unlink(zfs_fskit_remote_t *remote, uint64_t dir,
    const char *name, uint64_t object, bool is_dir)
{
	assert(dir == root_object && object == child_object && !is_dir);
	if (remote->linked && strcmp(remote->name, name) == 0)
		remote->linked = false;
	else if (strcmp(remote->alias, name) == 0)
		remote->alias[0] = 0;
	else
		return (ESTALE);
	return (0);
}

int
zfs_fskit_remote_remove(zfs_fskit_remote_t *remote, uint64_t dir,
    const char *name, uint64_t object)
{
	return (zfs_fskit_remote_unlink(remote, dir, name, object, false));
}

int
zfs_fskit_remote_rename(zfs_fskit_remote_t *remote, uint64_t from,
    const char *oldName, uint64_t object, uint64_t to, const char *newName,
    uint64_t over, bool replace)
{
	remote->rename_count++;
	assert(from == root_object && to == root_object && object == child_object);
	assert(remote->linked);
	if (replace) {
		assert(remote->second_lookup && over == second_child_object &&
		    remote->second_name != NULL && strcmp(newName, remote->second_name) == 0);
	} else {
		assert(over == 0);
	}
	if (strcmp(remote->name, oldName) != 0)
		return (ESTALE);
	strlcpy(remote->name, newName, sizeof (remote->name));
	if (replace) {
		remote->second_lookup = false;
		remote->second_unlinked = true;
	}
	return (remote->rename_error);
}

int
zfs_fskit_remote_rename_resolved(zfs_fskit_remote_t *remote, uint64_t from,
    const char *oldName, uint64_t object, uint64_t to, const char *newName,
    uint64_t over, bool replace, char *resolved)
{
	if (replace && remote->second_name != NULL && remote->equivalent_name != NULL &&
	    strcmp(newName, remote->equivalent_name) == 0)
		newName = remote->second_name;
	int rc = zfs_fskit_remote_rename(remote, from, oldName, object, to, newName,
	    over, replace);
	if (rc == 0)
		strlcpy(resolved, newName, sizeof (remote->name));
	return (rc);
}

int
zfs_fskit_remote_reclaim_status(zfs_fskit_remote_t *remote, uint64_t object,
    bool *retained)
{
	*retained = false;
	if (object == second_child_object) {
		remote->second_reclaim_count++;
		if (!remote->second_unlinked)
			return (ESTALE);
		if (remote->second_reclaim_error != 0) {
			*retained = true;
			return (remote->second_reclaim_error);
		}
		remote->second_unlinked = false;
		return (0);
	}
	assert(object == child_object);
	reclaim_count++;
	if (!remote->linked)
		remote->created = false;
	return (remote->child_reclaim_error);
}

int
zfs_fskit_remote_sync(zfs_fskit_remote_t *remote)
{
	remote_sync_count++;
	if (remote->parallel_writes != NULL) {
		assert(atomic_load(&remote->parallel_writes->completed_writes) == 2);
		assert(atomic_load(&remote->parallel_writes->completed_getattr));
	}
	if (remote->disconnected)
		return (ESTALE);
	if (remote->drop_on_sync) {
		remote->disconnected = true;
		return (ECONNRESET);
	}
	return (sync_error);
}

int
zfs_fskit_remote_symlink(zfs_fskit_remote_t *remote, uint64_t parent,
    const char *name, const char *target, uint32_t uid, uint32_t gid, uint64_t *object)
{
	int rc = zfs_fskit_remote_create(remote, parent, name, S_IFLNK | 0777,
	    uid, gid, object);
	assert(strlen(target) < sizeof (remote->data));
	if (rc == 0)
		remote->size = strlcpy((char *)remote->data, target, sizeof (remote->data));
	return (rc);
}

int
zfs_fskit_remote_symlink_attrs(zfs_fskit_remote_t *remote, uint64_t parent,
    const char *name, const char *target, uint32_t uid, uint32_t gid,
    const zfs_fskit_metadata_t *initial, uint64_t *object, zfs_item_attrs_t *attrs)
{
	int rc = fixture_validate_creation(initial, remote->inherit_group);
	if (rc == 0)
		rc = zfs_fskit_remote_symlink(remote, parent, name, target, uid, gid, object);
	if (rc || remote->parallel_writes != NULL) {
		*attrs = (zfs_item_attrs_t){0};
		return (rc);
	}
	if (initial != NULL)
		fixture_apply_metadata(remote, initial);
	return (fixture_getattr(remote, *object, attrs));
}

int
zfs_fskit_remote_readlink(zfs_fskit_remote_t *remote, uint64_t object,
    char *target, size_t capacity)
{
	assert(object == child_object && S_ISLNK(remote->mode));
	if (remote->size >= capacity)
		return (ERANGE);
	memcpy(target, remote->data, remote->size + 1);
	return (0);
}

int
zfs_fskit_remote_link(zfs_fskit_remote_t *remote, uint64_t object,
    uint64_t parent, const char *name)
{
	assert(object == child_object && parent == root_object);
	strlcpy(remote->alias, name, sizeof (remote->alias));
	return (0);
}

/* Fail any attempt to use a real block device. */
void zfs_fskit_init(void) {}
void fskit_register_device(const char *path, uint64_t size) { abort(); }
void fskit_unregister_device(const char *path) { abort(); }
int zfs_fskit_pool_import(const char *pool, uint64_t guid, const char *device) { abort(); }
int zfs_fskit_pool_import_fd(const char *pool, uint64_t guid, int fd) { abort(); }
void zfs_fskit_pool_export(const char *pool) { export_count++; }
int zfs_fskit_probe_buf(const void *buffer, size_t length, char *pool,
    size_t pool_len, uint64_t *guid) { abort(); }
int zfs_fskit_root_obj(const char *pool, uint64_t *object)
{
	*object = root_object;
	return (0);
}
int zfs_fskit_getattr(const char *pool, uint64_t object, zfs_item_attrs_t *attrs)
{
	zfs_fskit_remote_t fixture = {0};
	return (zfs_fskit_remote_getattr(&fixture, object, attrs));
}
int zfs_fskit_lookup(const char *pool, uint64_t dir, const char *name,
    uint64_t *object) { abort(); }
int
zfs_fskit_lookup_resolved(const char *pool, uint64_t dir, const char *name,
    uint64_t *object, bool *absent, char *resolved)
{
	assert(local_name_lookup != NULL && strcmp(pool, "Fixture") == 0);
	zfs_item_attrs_t attrs;
	return (zfs_fskit_remote_lookup_resolved(local_name_lookup, dir, name,
	    object, &attrs, absent, resolved, NULL));
}
int zfs_fskit_readdir_batch(const char *pool, uint64_t dir, uint64_t cursor,
    bool with_attrs, zfs_readdir_entry_t *entries, size_t capacity,
    size_t *count) { abort(); }
int zfs_fskit_readlink(const char *pool, uint64_t object, char *target,
    size_t capacity) { abort(); }
int zfs_fskit_read(const char *pool, uint64_t object, off_t offset, size_t length,
    void *buffer, size_t *actual) { abort(); }

@interface FixtureOptions : NSObject
@property (nonatomic) NSArray<NSString *> *taskOptions;
@end
@implementation FixtureOptions
@end

/* FSFileName initializers stop at NUL. Inject malformed data at the callback. */
@interface FixtureNameData : NSObject
@property (nonatomic) NSData *data;
@end
@implementation FixtureNameData
@end

/* A direct callback test has no kernel vnode lookup receipt. */
@interface ZFSVolume (ReclaimTestHooks)
- (BOOL)beginAttributeRead:(FSItem *)item;
@end

@interface ReclaimFixtureVolume : ZFSVolume
@property (nonatomic, strong) FSItem *pausedAttributeItem;
@property (nonatomic, strong) dispatch_semaphore_t attributeReadEntered;
@property (nonatomic, strong) dispatch_semaphore_t attributeReadRelease;
@end
@implementation ReclaimFixtureVolume
- (void)attemptReclaim:(FSItem *)item block:(void (^)(void))block
{
	block();
}
- (BOOL)beginAttributeRead:(FSItem *)item
{
	BOOL began = [super beginAttributeRead:item];
	if (began && _pausedAttributeItem == item) {
		dispatch_semaphore_signal(_attributeReadEntered);
		wait_for_event(_attributeReadRelease, "attribute read release after reclaim");
	}
	return (began);
}
@end

#if ZFS_FSKIT_HANDLERS
/* FSKit creates FSContext instances. Direct callbacks supply the caller IDs. */
@interface FixtureOperationContext : NSObject
- (NSInteger)realUserID;
- (NSInteger)effectiveUserID;
- (NSInteger)realGroupID;
- (NSInteger)effectiveGroupID;
@end
@implementation FixtureOperationContext
- (NSInteger)realUserID { return (getuid()); }
- (NSInteger)effectiveUserID { return (geteuid()); }
- (NSInteger)realGroupID { return (getgid()); }
- (NSInteger)effectiveGroupID { return (getegid()); }
@end

@interface HandlerFixtureVolume : ReclaimFixtureVolume
@property (nonatomic) unsigned rejectedAttributeReads;
@end
@implementation HandlerFixtureVolume
- (void)getAttributes:(FSItemGetAttributesRequest *)request ofItem:(FSItem *)item
         replyHandler:(void (^)(FSItemAttributes *, NSError *))reply
{
	[super getAttributes:request ofItem:item
	    replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		if (item == nil || error.code == ESTALE)
			self.rejectedAttributeReads++;
		reply(attrs, error);
	}];
}
@end
#endif

@interface FixturePacker : NSObject
@property (nonatomic) NSMutableArray<FSFileName *> *names;
@property (nonatomic) NSUInteger capacity;
@property (nonatomic) FSDirectoryCookie cookie;
@property (nonatomic) FSItemType lastType;
@property (nonatomic) FSItemAttributes *lastAttributes;
@end
@implementation FixturePacker
- (BOOL)packEntryWithName:(FSFileName *)name itemType:(FSItemType)type
                   itemID:(FSItemID)itemID nextCookie:(FSDirectoryCookie)cookie
               attributes:(FSItemAttributes *)attrs
{
	if (_names.count == _capacity)
		return (NO);
	[_names addObject:name];
	_cookie = cookie;
	_lastType = type;
	_lastAttributes = attrs;
	return (YES);
}
@end

static FSItem *
activate(ZFSVolume *volume, FSTaskOptions *options)
{
	__block FSItem *root = nil;
	[volume activateWithOptions:options replyHandler:^(FSItem *item, NSError *error) {
		assert(error == nil);
		root = item;
	}];
	assert(root != nil);
	return (root);
}

static void
expect_error(NSError *error, int code)
{
	assert(error.code == code);
	assert(code == 0 || [error.domain isEqualToString:NSPOSIXErrorDomain]);
}

static void
test_url(FSTaskOptions *options)
{
	id<FSUnaryFileSystemOperations> fs = [[NSClassFromString(@"ZFSFileSystem") alloc] init];
	assert(fs != nil);
	unsigned before = probe_count;
	for (NSString *invalid in @[@"zfs://example.invalid/Fixture", @"zfs://localhost/",
	    @"zfs://localhost/Fixture%2Fchild", @"zfs://localhost:23/Fixture",
	    @"zfs://someone@localhost/Fixture", @"zfs://localhost/Fixture?ro=1",
	    @"zfs://localhost/Fixture%00", @"file://localhost/Fixture",
	    @"zfs://localhost/Fixture?openzfs-runtime=1",
	    @"zfs://localhost/openzfs_runtime_0123456789abcdef0123456789abcdeg?openzfs-runtime=1"]) {
		FSGenericURLResource *resource = [[FSGenericURLResource alloc]
		    initWithURL:[NSURL URLWithString:invalid]];
		[fs probeResource:resource replyHandler:^(FSProbeResult *result, NSError *error) {
			assert(error == nil && result.result == FSMatchResultNotRecognized);
		}];
		assert(probe_count == before);
	}

	/* A malicious or mistaken server could report a usable GUID. The
	 * private runtime probe is still never exposed as a real volume. */
	FSGenericURLResource *runtime = [[FSGenericURLResource alloc]
	    initWithURL:[NSURL URLWithString:
	    @"zfs://localhost/openzfs_runtime_0123456789abcdef0123456789abcdef?openzfs-runtime=1"]];
	unsigned previous_open = open_count;
	[fs probeResource:runtime replyHandler:^(FSProbeResult *result, NSError *error) {
		assert(error == nil && result.result == FSMatchResultNotRecognized);
	}];
	[fs loadResource:runtime options:options replyHandler:^(FSVolume *volume, NSError *error) {
		assert(volume == nil);
		expect_error(error, ENODEV);
	}];
	assert(runtime_probe_count == 2 && open_count == previous_open);

	FSGenericURLResource *resource = [[FSGenericURLResource alloc]
	    initWithURL:[NSURL URLWithString:@"zfs://localhost/Fixture"]];
	probe_error = ECONNREFUSED;
	[fs probeResource:resource replyHandler:^(FSProbeResult *result, NSError *error) {
		assert(result == nil);
		expect_error(error, ECONNREFUSED);
	}];
	probe_error = 0;
	__block NSUUID *uuid;
	[fs probeResource:resource replyHandler:^(FSProbeResult *result, NSError *error) {
		assert(error == nil && result.result == FSMatchResultUsable);
		assert([result.name isEqualToString:@"Fixture"]);
		uuid = result.containerID.uuid;
	}];
	[fs loadResource:resource options:options replyHandler:^(FSVolume *volume, NSError *error) {
		assert(error == nil && [volume.volumeID.uuid isEqual:uuid]);
		ZFSVolume *zvol = (ZFSVolume *)volume;
		FSItem *root = activate(zvol, options);
		FSItemGetAttributesRequest *get = [FSItemGetAttributesRequest new];
		get.wantedAttributes = FSItemAttributeSupportsLimitedXAttrs;
		[zvol getAttributes:get ofItem:root replyHandler:^(FSItemAttributes *attrs, NSError *err) {
			assert(err == nil && [attrs isValid:FSItemAttributeSupportsLimitedXAttrs]);
			assert(!attrs.supportsLimitedXAttrs);
		}];
#if ZFS_FSKIT_HANDLERS
		FSContext *context = (FSContext *)[FixtureOperationContext new];
		[zvol openItem:root withModes:FSVolumeOpenModesRead context:context
		    replyHandler:^(NSError *err) { assert(err == nil); }];
		[zvol closeItem:root keepingModes:0 context:context
		    replyHandler:^(NSError *err) { assert(err == nil); }];
		[zvol openItem:root withModes:FSVolumeOpenModesWrite context:context
		    replyHandler:^(NSError *err) { expect_error(err, EROFS); }];
#else
		[zvol openItem:root withModes:FSVolumeOpenModesWrite replyHandler:^(NSError *err) {
			expect_error(err, EROFS);
		}];
#endif
	}];
	[fs unloadResource:resource options:options replyHandler:^(NSError *error) {
		assert(error == nil);
	}];
	assert(close_count == 1 && export_count == 0);
}

static void
test_archive_sync(FSTaskOptions *options)
{
	zfs_fskit_remote_t *remote;
	assert(zfs_fskit_remote_open("Fixture", fixture_guid, &remote) == 0);
	ZFSVolume *volume = [[ZFSVolume alloc] initWithPoolName:@"Fixture"
	    poolGUID:fixture_guid remote:remote readOnly:NO];
	FSItem *root = activate(volume, options);
	FSFileName *name = [FSFileName nameWithCString:
	    "org.openzfsonosx.fskit.archive-sync-v1.0123456789abcdef0123456789abcdef"];
	unsigned syncs = remote_sync_count;
	[volume getXattrNamed:name ofItem:root replyHandler:^(NSData *value, NSError *error) {
		assert(error == nil && [value isEqualToData:name.data]);
	}];
	assert(remote_sync_count == syncs + 1);
	FSFileName *invalid = [FSFileName nameWithCString:
	    "org.openzfsonosx.fskit.archive-sync-v1.invalid"];
	[volume getXattrNamed:invalid ofItem:root replyHandler:^(NSData *value, NSError *error) {
		assert(value == nil);
		expect_error(error, EINVAL);
	}];
	[volume setXattrNamed:name toData:name.data onItem:root policy:FSSetXattrPolicyAlwaysSet
	    replyHandler:^(NSError *error) {
		expect_error(error, EPERM);
	}];
	[volume listXattrsOfItem:root replyHandler:^(NSArray<FSFileName *> *names, NSError *error) {
		assert(error == nil);
		for (FSFileName *entry in names)
			assert(![entry.data isEqualToData:name.data]);
	}];
	assert(remote_sync_count == syncs + 1);
	sync_error = EIO;
	[volume getXattrNamed:name ofItem:root replyHandler:^(NSData *value, NSError *error) {
		assert(value == nil);
		expect_error(error, EIO);
	}];
	sync_error = 0;
	remote->drop_on_sync = true;
	[volume getXattrNamed:name ofItem:root replyHandler:^(NSData *value, NSError *error) {
		assert(value == nil);
		expect_error(error, ECONNRESET);
	}];
	assert(remote_sync_count == syncs + 3);
	assert([volume finishWithForce:YES] == 0);

	assert(zfs_fskit_remote_open("Fixture", fixture_guid, &remote) == 0);
	ZFSVolume *readonly = [[ZFSVolume alloc] initWithPoolName:@"Fixture"
	    poolGUID:fixture_guid remote:remote readOnly:YES];
	root = activate(readonly, options);
	syncs = remote_sync_count;
	[readonly getXattrNamed:name ofItem:root replyHandler:^(NSData *value, NSError *error) {
		assert(value == nil);
		expect_error(error, EROFS);
	}];
	assert(remote_sync_count == syncs);
	assert([readonly finishWithForce:NO] == 0);
}

static void
test_xattr_reads(ZFSVolume *volume, FSItem *file, zfs_fskit_remote_t *remote)
{
	FSFileName *tag = [FSFileName nameWithCString:"com.apple.metadata:_kMDItemUserTags"];
	__block NSData *saved;
	for (NSNumber *length in @[@0, @512, @513, @1027]) {
		remote->xattr_size = length.unsignedIntegerValue;
		unsigned calls = remote_getxattr_count;
		[volume getXattrNamed:tag ofItem:file replyHandler:^(NSData *value, NSError *error) {
			assert(error == nil && value != nil && value.length == length.unsignedIntegerValue);
			saved = value;
		}];
		assert(remote_getxattr_count == calls + 1);
	}
	unsigned calls = remote_listxattr_count;
	[volume listXattrsOfItem:file replyHandler:^(NSArray<FSFileName *> *names, NSError *error) {
		assert(error == nil && names.count == 1 && [names[0].data isEqual:tag.data]);
	}];
	assert(remote_listxattr_count == calls + 1);
	assert(saved.length == 1027 && ((const unsigned char *)saved.bytes)[0] == 0x7f);
	calls = remote_getxattr_count;
	FSFileName *missing = [FSFileName nameWithCString:"com.apple.quarantine"];
	[volume getXattrNamed:missing ofItem:file replyHandler:^(NSData *value, NSError *error) {
		assert(value == nil);
		expect_error(error, ENOATTR);
	}];
	assert(remote_getxattr_count == calls + 1);

	assert(![volume respondsToSelector:@selector(supportedXattrNamesForItem:)]);
	assert(volume.maximumXattrSize == ZFS_FSKIT_RESOURCE_FORK_MAX);
	[volume getXattrNamed:[FSFileName nameWithCString:ZFS_FSKIT_RESOURCE_FORK]
	    ofItem:file replyHandler:^(NSData *value, NSError *error) {
		assert(value == nil);
		expect_error(error, ENOATTR);
	}];
	assert(remote_getxattr_count == calls + 2);
	calls = remote_getxattr_count;
	for (NSString *key in @[@ZFS_FSKIT_ACL_BACKUP, @ZFS_FSKIT_PERMISSIONS_BACKUP,
	    @"com.apple.system.Security", @"org.openzfs.test.unsupported"]) {
		[volume getXattrNamed:[FSFileName nameWithString:key] ofItem:file
		    replyHandler:^(NSData *value, NSError *error) {
			assert(value == nil);
			expect_error(error, ([key isEqualToString:@ZFS_FSKIT_ACL_BACKUP] ||
			    [key isEqualToString:@ZFS_FSKIT_PERMISSIONS_BACKUP]) ?
			    ENOATTR : ENOTSUP);
		}];
	}
	assert(remote_getxattr_count == calls);
}

static FSItem *
lookup_xattr_fixture(ZFSVolume *volume, FSItem *root)
{
	FSFileName *name = [FSFileName nameWithCString:"xattr-fixture"];
	__block FSItem *file;
	[volume lookupItemNamed:name inDirectory:root
	    replyHandler:^(FSItem *item, FSFileName *resolved, NSError *error) {
		assert(error == nil && [resolved.data isEqual:name.data]);
		file = item;
	}];
	assert(file != nil);
	return (file);
}

static void
expect_xattr(ZFSVolume *volume, FSItem *file, FSFileName *name,
    NSData *expected, int code)
{
	[volume getXattrNamed:name ofItem:file replyHandler:^(NSData *value, NSError *error) {
		expect_error(error, code);
		assert(expected ? [value isEqualToData:expected] : value == nil);
	}];
}

static void
expect_xattr_change(ZFSVolume *volume, FSItem *file, FSFileName *name,
    NSData *value, FSSetXattrPolicy policy, int code)
{
	[volume setXattrNamed:name toData:value onItem:file policy:policy
	    replyHandler:^(NSError *error) {
		expect_error(error, code);
	}];
}

static void
test_macl_xattr(FSTaskOptions *options)
{
	FSFileName *macl = [FSFileName nameWithCString:ZFS_FSKIT_MACL];
	FSFileName *tag = [FSFileName nameWithCString:"com.apple.metadata:_kMDItemUserTags"];
	for (unsigned readonly = 0; readonly < 2; readonly++) {
		zfs_fskit_remote_t *remote;
		assert(zfs_fskit_remote_open("Fixture", fixture_guid, &remote) == 0);
		ZFSVolume *volume = [[ZFSVolume alloc] initWithPoolName:@"Fixture"
		    poolGUID:fixture_guid remote:remote readOnly:readonly != 0];
		FSItem *root = activate(volume, options);
		remote->macl_probe_error = ENOATTR;
		expect_xattr(volume, root, macl, nil, ENOATTR);
		assert(remote->macl_probe_count == 1);

		remote->created = remote->linked = true;
		remote->mode = S_IFREG | 0600;
		strlcpy(remote->name, "xattr-fixture", sizeof (remote->name));
		FSItem *file = lookup_xattr_fixture(volume, root);
		expect_xattr(volume, file, macl, nil, ENOATTR);
		assert(remote->macl_probe_count == 2);

		/* The server can find AppleDouble metadata after the item was looked up. */
		remote->macl_probe_error = ENOTSUP;
		expect_xattr(volume, file, macl, nil, ENOTSUP);
		assert(remote->macl_probe_count == 3);

		/* A cached legacy hint cannot override a fresh probe. */
		remote->companion = ZFS_FSKIT_COMPANION_LEGACY;
		assert(lookup_xattr_fixture(volume, root) == file);
		const struct { int probe_error, expected; } cases[] = {
			{ EIO, EIO }, { ENOATTR, ENOATTR }, { 0, EPROTO },
		};
		for (size_t i = 0; i < sizeof (cases) / sizeof (cases[0]); i++) {
			remote->macl_probe_error = cases[i].probe_error;
			expect_xattr(volume, file, macl, nil, cases[i].expected);
			assert(remote->macl_probe_count == 4 + i);
		}

		unsigned probes = remote->macl_probe_count;
		FSFileName *other = [FSFileName nameWithCString:ZFS_FSKIT_MACL ".test"];
		expect_xattr(volume, file, other, nil, ENOTSUP);
		[volume listXattrsOfItem:file replyHandler:^(NSArray<FSFileName *> *names, NSError *error) {
			assert(error == nil && names.count == 1 && [names[0].data isEqual:tag.data]);
		}];
		int denied = readonly ? EROFS : ENOTSUP;
		expect_xattr_change(volume, file, macl, [NSData data], FSSetXattrPolicyAlwaysSet, denied);
		expect_xattr_change(volume, file, macl, nil, FSSetXattrPolicyDelete, denied);
		assert(remote->macl_probe_count == probes);

		remote->equivalent_name = "XATTR-FIXTURE";
		remote->macl_probe_error = ENOATTR;
		FSFileName *equivalent = [FSFileName nameWithCString:remote->equivalent_name];
		FSFileName *stored = [FSFileName nameWithCString:remote->name];
		[volume lookupItemNamed:equivalent inDirectory:root
		    replyHandler:^(FSItem *item, FSFileName *resolved, NSError *error) {
			assert(error == nil && item == file && [resolved.data isEqual:stored.data]);
		}];
		expect_xattr(volume, file, macl, nil, ENOTSUP);
		assert(lookup_xattr_fixture(volume, root) == file);
		expect_xattr(volume, file, macl, nil, ENOTSUP);
		assert(remote->macl_probe_count == probes);
		assert([volume finishWithForce:NO] == 0);
	}
}

static void
test_macl_name_change(FSTaskOptions *options, bool link)
{
	zfs_fskit_remote_t *remote;
	assert(zfs_fskit_remote_open("Fixture", fixture_guid, &remote) == 0);
	remote->created = remote->linked = true;
	remote->mode = S_IFREG | 0600;
	strlcpy(remote->name, "xattr-fixture", sizeof (remote->name));
	remote->macl_probe_error = ENOATTR;
	ZFSVolume *volume = [[ZFSVolume alloc] initWithPoolName:@"Fixture"
	    poolGUID:fixture_guid remote:remote readOnly:NO];
	FSItem *root = activate(volume, options);
	FSItem *file = lookup_xattr_fixture(volume, root);
	FSFileName *macl = [FSFileName nameWithCString:ZFS_FSKIT_MACL];
	expect_xattr(volume, file, macl, nil, ENOATTR);
	assert(remote->macl_probe_count == 1);

	FSFileName *newName = [FSFileName nameWithCString:"another-name"];
	if (link) {
		[volume createLinkToItem:file named:newName inDirectory:root
		    replyHandler:^(FSFileName *name, NSError *error) {
			assert(error == nil && [name.data isEqual:newName.data]);
		}];
	} else {
		[volume renameItem:file inDirectory:root named:[FSFileName nameWithCString:remote->name]
		    toNewName:newName inDirectory:root overItem:nil
		    replyHandler:^(FSFileName *name, NSError *error) {
			assert(error == nil && [name.data isEqual:newName.data]);
		}];
	}
	expect_xattr(volume, file, macl, nil, ENOTSUP);
	assert(remote->macl_probe_count == 1);
	[volume lookupItemNamed:newName inDirectory:root
	    replyHandler:^(FSItem *item, FSFileName *resolved, NSError *error) {
		assert(error == nil && item == file && [resolved.data isEqual:newName.data]);
	}];
	expect_xattr(volume, file, macl, nil, ENOTSUP);
	assert(remote->macl_probe_count == 1);
	assert([volume finishWithForce:NO] == 0);
}

static void
test_provenance_xattrs(FSTaskOptions *options)
{
	const unsigned char provenance_bytes[] = {0, 0x80, 2, 0xff, 4, 0, 6, 7, 8, 9, 10};
	const unsigned char finder_bytes[32] = { 'T', 'E', 'X', 'T' };
	NSData *payload = [NSData dataWithBytes:provenance_bytes length:sizeof (provenance_bytes)];
	NSData *finder_data = [NSData dataWithBytes:finder_bytes length:sizeof (finder_bytes)];
	NSData *empty = [NSData data];
	FSFileName *provenance = [FSFileName nameWithCString:ZFS_FSKIT_PROVENANCE];
	FSFileName *finder = [FSFileName nameWithCString:"com.apple.FinderInfo"];
	FSFileName *acl = [FSFileName nameWithCString:ZFS_FSKIT_ACL_BACKUP];
	FSFileName *unsupported = [FSFileName nameWithCString:"org.openzfs.test.unsupported"];
	const struct {
		bool native;
		bool readonly;
		zfs_fskit_companion_t companion;
	} cases[] = {
		{ true, false, ZFS_FSKIT_COMPANION_NONE },
		{ true, true, ZFS_FSKIT_COMPANION_NONE },
		{ false, false, ZFS_FSKIT_COMPANION_PROVENANCE },
		{ true, false, ZFS_FSKIT_COMPANION_PROVENANCE },
	};
	for (size_t i = 0; i < sizeof (cases) / sizeof (cases[0]); i++) {
		zfs_fskit_remote_t *remote;
		assert(zfs_fskit_remote_open("Fixture", fixture_guid, &remote) == 0);
		remote->supports_provenance = cases[i].native;
		remote->companion = cases[i].companion;
		remote->created = remote->linked = true;
		remote->mode = S_IFREG | 0600;
		strlcpy(remote->name, "xattr-fixture", sizeof (remote->name));
		if (cases[i].readonly) {
			remote->provenance.present = true;
			remote->provenance.length = sizeof (provenance_bytes);
			memcpy(remote->provenance.bytes, provenance_bytes, sizeof (provenance_bytes));
		}
		ZFSVolume *volume = [[ZFSVolume alloc] initWithPoolName:@"Fixture"
		    poolGUID:fixture_guid remote:remote readOnly:cases[i].readonly];
		FSItem *root = activate(volume, options);
		FSItem *file = lookup_xattr_fixture(volume, root);
		if (cases[i].readonly) {
			expect_xattr(volume, file, provenance, payload, 0);
			expect_xattr_change(volume, file, provenance, empty, FSSetXattrPolicyAlwaysSet, EROFS);
			expect_xattr_change(volume, file, provenance, nil, FSSetXattrPolicyDelete, EROFS);
			expect_xattr(volume, file, provenance, payload, 0);
		} else if (cases[i].companion == ZFS_FSKIT_COMPANION_PROVENANCE) {
			expect_xattr(volume, file, provenance, nil, ENOTSUP);
			expect_xattr_change(volume, file, provenance, payload, FSSetXattrPolicyAlwaysSet, ENOTSUP);
			expect_xattr_change(volume, file, provenance, nil, FSSetXattrPolicyDelete, ENOTSUP);
			assert(!remote->provenance.present);
			expect_xattr(volume, file, finder, nil, ENOATTR);
			expect_xattr_change(volume, file, finder, finder_data, FSSetXattrPolicyMustCreate, 0);
			expect_xattr(volume, file, finder, finder_data, 0);
		} else {
			expect_xattr(volume, file, provenance, nil, ENOATTR);
			expect_xattr_change(volume, file, provenance, payload, FSSetXattrPolicyMustReplace, ENOATTR);
			expect_xattr_change(volume, file, provenance, empty, FSSetXattrPolicyMustCreate, 0);
			expect_xattr(volume, file, provenance, empty, 0);
			expect_xattr_change(volume, file, provenance, payload, FSSetXattrPolicyMustCreate, EEXIST);
			expect_xattr_change(volume, file, provenance, payload, FSSetXattrPolicyMustReplace, 0);
			expect_xattr(volume, file, provenance, payload, 0);
			[volume listXattrsOfItem:file replyHandler:^(NSArray<FSFileName *> *names, NSError *error) {
				assert(error == nil && names.count == 2 && [names[1].data isEqual:provenance.data]);
			}];
			expect_xattr_change(volume, file, provenance, nil, FSSetXattrPolicyDelete, 0);
			expect_xattr(volume, file, provenance, nil, ENOATTR);
			[volume listXattrsOfItem:file replyHandler:^(NSArray<FSFileName *> *names, NSError *error) {
				assert(error == nil && names.count == 1 && ![names[0].data isEqual:provenance.data]);
			}];
			expect_xattr_change(volume, file, acl, payload, FSSetXattrPolicyAlwaysSet, EPERM);
			expect_xattr_change(volume, file, unsupported, payload, FSSetXattrPolicyAlwaysSet, ENOTSUP);

			/* A companion discovered later cannot shadow an existing native value. */
			expect_xattr_change(volume, file, provenance, payload, FSSetXattrPolicyMustCreate, 0);
			remote->companion = ZFS_FSKIT_COMPANION_PROVENANCE;
			assert(lookup_xattr_fixture(volume, root) == file);
			expect_xattr(volume, file, provenance, payload, 0);
		}
		[volume deactivateWithOptions:0 replyHandler:^(NSError *error) {
			assert(error == nil);
		}];
	}
}

static void
test_operations(FSTaskOptions *options)
{
	zfs_fskit_remote_t *remote;
	assert(zfs_fskit_remote_open("Fixture", fixture_guid, &remote) == 0);
	ZFSVolume *volume = [[ZFSVolume alloc] initWithPoolName:@"Fixture" poolGUID:fixture_guid
	    remote:remote readOnly:NO];
	ZFSVolume *block = [[ZFSVolume alloc] initWithPoolName:@"Block" poolGUID:43];
	FSItem *root = activate(volume, options);
	FSItem *foreign = activate(block, options);
	assert(![volume isVolumeRenameInhibited] && [block isVolumeRenameInhibited]);
	FSFileName *display = [FSFileName nameWithString:@"Urlaub 2026"];
	__block unsigned labels = 0;
	[volume setVolumeName:display replyHandler:^(FSFileName *result, NSError *error) {
		assert(!error && [result.data isEqual:display.data]);
		labels++;
	}];
	[volume setVolumeName:[FSFileName nameWithString:@"../invalid"]
	    replyHandler:^(FSFileName *result, NSError *error) {
		assert(result == nil && error.code == EINVAL);
		labels++;
	}];
	[block setVolumeName:display replyHandler:^(FSFileName *result, NSError *error) {
		assert(result == nil && error.code == EROFS);
		labels++;
	}];
	assert(labels == 3 && zfs_volume_label(@"Other", fixture_guid) == nil);
	assert([zfs_volume_label(@"Fixture", fixture_guid)[@"name"] isEqual:@"Urlaub 2026"]);
	assert(unlink(zfs_volume_label_url(fixture_guid).fileSystemRepresentation) == 0);
	FSItemGetAttributesRequest *get = [[FSItemGetAttributesRequest alloc] init];
	FSItemSetAttributesRequest *set = [[FSItemSetAttributesRequest alloc] init];
	FSFileName *name = [FSFileName nameWithString:@"sample"];
	FSFileName *renamed = [FSFileName nameWithString:@"renamed"];
	FSFileName *committedName = [FSFileName nameWithString:@"renamed-despite-error"];
	NSData *data = [@"ZFS" dataUsingEncoding:NSUTF8StringEncoding];
	__block FSItem *child;
	void (^expectMissing)(FSFileName *) = ^(FSFileName *filename) {
		[volume lookupItemNamed:filename inDirectory:root
		    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
			assert(item == nil && used == nil);
			expect_error(error, ENOENT);
		}];
	};
	void (^expectChild)(FSFileName *) = ^(FSFileName *filename) {
		[volume lookupItemNamed:filename inDirectory:root
		    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
			assert(error == nil && item == child && used == filename);
		}];
	};

	[volume getAttributes:get ofItem:root replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		assert(error == nil && attrs.fileID == FSItemIDRootDirectory);
	}];
	[block getAttributes:get ofItem:foreign replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		assert(error == nil && attrs.fileID == FSItemIDRootDirectory);
		assert(!attrs.supportsLimitedXAttrs);
	}];
	[volume getAttributes:get ofItem:foreign replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		assert(attrs == nil);
		expect_error(error, ESTALE);
	}];
	[block createItemNamed:name type:FSItemTypeFile inDirectory:foreign attributes:set
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		expect_error(error, EROFS);
	}];
	[block writeBytes:data toFile:foreign atOffset:0 replyHandler:^(size_t actual, NSError *error) {
		assert(actual == 0);
		expect_error(error, EROFS);
	}];
	[volume createItemNamed:[FSFileName nameWithString:@"../x"] type:FSItemTypeFile
	    inDirectory:root attributes:set replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		expect_error(error, EINVAL);
	}];
	unsigned lookups = remote_lookup_count;
	remote->unconfirmed_lookup = true;
	expectMissing(name);
	expectMissing(name);
	assert(remote_lookup_count == lookups + 2);
	remote->unconfirmed_lookup = false;
	expectMissing(name);
	expectMissing(name);
	assert(remote_lookup_count == lookups + 3);
	set.mode = 0640;
	set.uid = geteuid();
	set.gid = getegid() + 1;
	[volume createItemNamed:name type:FSItemTypeFile inDirectory:root attributes:set
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		assert(item == nil && used == nil);
		expect_error(error, EPERM);
	}];
	assert(set.consumedAttributes == 0 && !remote->created);
	set.gid = getegid();
	[volume createItemNamed:name type:FSItemTypeFile inDirectory:root attributes:set
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		assert(error == nil && used == name);
		child = item;
	}];
	assert(child != nil && set.consumedAttributes ==
	    (FSItemAttributeMode | FSItemAttributeUID | FSItemAttributeGID));
	/* No lookup is needed to serve the first GETATTR after CREATE. */
	unsigned stats = remote_getattr_count;
	[volume getAttributes:get ofItem:child replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		assert(error == nil && attrs.size == 0 && attrs.mode == 0640);
		assert([attrs isValid:FSItemAttributeSupportsLimitedXAttrs] && !attrs.supportsLimitedXAttrs);
	}];
	assert(remote_getattr_count == stats);
	expectChild(name);
	[volume getAttributes:get ofItem:child replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		assert(error == nil && attrs.size == 0 && attrs.mode == 0640);
	}];
	assert(remote_getattr_count == stats);
	[volume getAttributes:get ofItem:child replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		assert(error == nil && attrs.size == 0);
	}];
	assert(remote_getattr_count == stats + 1);

	expectChild(name);
	[volume writeBytes:data toFile:child atOffset:0 replyHandler:^(size_t actual, NSError *error) {
		assert(actual == data.length && error == nil);
	}];
	[volume getAttributes:get ofItem:child replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		assert(error == nil && attrs.size == data.length);
	}];
	assert(remote_getattr_count == stats + 2);
	expectChild(name);
	[volume writeBytes:data toFile:child atOffset:31 replyHandler:^(size_t actual, NSError *error) {
		assert(actual == 1);
		expect_error(error, ENOSPC);
	}];
	[volume getAttributes:get ofItem:child replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		assert(error == nil && attrs.size == 32);
	}];
	assert(remote_getattr_count == stats + 3);
	[volume writeBytes:data toFile:child atOffset:-1 replyHandler:^(size_t actual, NSError *error) {
		assert(actual == 0);
		expect_error(error, EINVAL);
	}];
	[set invalidateAllProperties];
	set.size = 2;
	stats = remote_getattr_count;
	unsigned truncates = remote_truncate_getattr_count;
	[volume setAttributes:set onItem:child replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		assert(error == nil && attrs.size == 2);
	}];
	assert(set.consumedAttributes == FSItemAttributeSize);
	assert(remote_getattr_count == stats && remote_truncate_getattr_count == truncates + 1);
	test_xattr_reads(volume, child, remote);
	remote->companion = ZFS_FSKIT_COMPANION_LEGACY;
	expectChild(name);
	remote->companion = ZFS_FSKIT_COMPANION_NONE;
	FSFileName *legacyInfo = [FSFileName nameWithString:@"com.apple.FinderInfo"];
	[volume getXattrNamed:legacyInfo ofItem:child replyHandler:^(NSData *value, NSError *err) {
		assert(!value);
		expect_error(err, ENOTSUP);
	}];
	[volume setXattrNamed:legacyInfo toData:[NSMutableData dataWithLength:32]
	    onItem:child policy:FSSetXattrPolicyAlwaysSet replyHandler:^(NSError *err) {
		expect_error(err, ENOTSUP);
	}];

	FixturePacker *packer = [[FixturePacker alloc] init];
	packer.names = [[NSMutableArray alloc] init];
	packer.capacity = 1;
	__block FSDirectoryVerifier verifier;
	[volume enumerateDirectory:root startingAtCookie:FSDirectoryCookieInitial
	    verifier:FSDirectoryVerifierInitial providingAttributes:nil
	    usingPacker:(FSDirectoryEntryPacker *)packer
	    replyHandler:^(FSDirectoryVerifier current, NSError *error) {
		assert(error == nil);
		verifier = current;
	}];
	assert(packer.names.count == 1 && [packer.names.firstObject.string isEqualToString:@"."]);
	packer.capacity = 3;
	[volume enumerateDirectory:root startingAtCookie:packer.cookie
	    verifier:verifier providingAttributes:nil usingPacker:(FSDirectoryEntryPacker *)packer
	    replyHandler:^(FSDirectoryVerifier current, NSError *error) {
		assert(error == nil && current == verifier);
	}];
	assert(packer.names.count == 3 && [packer.names[1].string isEqualToString:@".."] &&
	    [packer.names[2].string isEqualToString:@"sample"]);
	assert(packer.lastType == FSItemTypeFile && packer.lastAttributes == nil);
	expectMissing(renamed);
	[volume renameItem:child inDirectory:root named:name toNewName:renamed
	    inDirectory:root overItem:nil replyHandler:^(FSFileName *used, NSError *error) {
		assert(error == nil && used == renamed);
	}];
	[volume enumerateDirectory:root startingAtCookie:packer.cookie
	    verifier:verifier providingAttributes:nil usingPacker:(FSDirectoryEntryPacker *)packer
	    replyHandler:^(FSDirectoryVerifier current, NSError *error) {
		assert(current != verifier && error.code == FSErrorInvalidDirectoryCookie);
	}];
	expectChild(renamed);
	expectMissing(committedName);
	remote->rename_error = EIO;
	[volume renameItem:child inDirectory:root named:renamed toNewName:committedName
	    inDirectory:root overItem:nil replyHandler:^(FSFileName *used, NSError *error) {
		assert(used == nil);
		expect_error(error, EIO);
	}];
	expectChild(committedName);
	stats = remote_getattr_count;
	[volume removeItem:child named:committedName fromDirectory:root replyHandler:^(NSError *error) {
		assert(error == nil);
	}];
	assert(remote_getattr_count == stats);
	NSMutableData *read = [[NSMutableData alloc] initWithLength:4];
	[volume readBytesFromFile:child offset:0 length:4 intoBuffer:(FSMutableFileDataBuffer *)read
	    replyHandler:^(size_t actual, NSError *error) {
		assert(error == nil && actual == 2 && memcmp(read.bytes, "ZF", 2) == 0);
	}];
	[volume getAttributes:get ofItem:child replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		assert(error == nil && attrs.linkCount == 0);
	}];
	[volume reclaimItem:child replyHandler:^(NSError *error) { assert(error == nil); }];
	/* Direct calls have no kernel vnode lookup receipt. FSKit 27 defers
	 * tryReclaimWithBlock: in this harness until teardown handles pending work. */
	if (@available(macOS 27.0, *))
		assert(reclaim_count == 0);
	else
		assert(reclaim_count == 1);

	sync_error = EIO;
	[volume synchronizeWithFlags:FSSyncFlagsWait replyHandler:^(NSError *error) {
		expect_error(error, EIO);
	}];
	assert([volume finishWithForce:NO] == EIO && close_count == 1);
	sync_error = 0;
	assert([volume finishWithForce:NO] == 0 && close_count == 2);
	assert([volume finishWithForce:NO] == 0 && close_count == 2);
	assert(reclaim_count == 1);
	[volume getAttributes:get ofItem:child replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		expect_error(error, ESTALE);
	}];
	assert([block finishWithForce:NO] == 0 && export_count == 1);
}

static void
test_create_metadata(FSTaskOptions *options, FSItemType type)
{
	zfs_fskit_remote_t *remote;
	assert(zfs_fskit_remote_open("Fixture", fixture_guid, &remote) == 0);
	ZFSVolume *volume = [[ZFSVolume alloc] initWithPoolName:@"Fixture"
	    poolGUID:fixture_guid remote:remote readOnly:NO];
	FSItem *root = activate(volume, options);
	FSFileName *name = [FSFileName nameWithCString:"initial-metadata"];
	BOOL symlink = type == FSItemTypeSymlink;
	BOOL inherited = type == FSItemTypeDirectory;
	remote->inherit_group = inherited;
	void (^create)(FSItemSetAttributesRequest *, void (^)(FSItem *, FSFileName *, NSError *)) =
	    ^(FSItemSetAttributesRequest *attrs, void (^reply)(FSItem *, FSFileName *, NSError *)) {
		if (symlink) {
			[volume createSymbolicLinkNamed:name inDirectory:root attributes:attrs
			    linkContents:[FSFileName nameWithCString:"target"] replyHandler:reply];
		} else {
			[volume createItemNamed:name type:type inDirectory:root attributes:attrs
			    replyHandler:reply];
		}
	};
	struct timespec birth = { .tv_sec = 100, .tv_nsec = 123456789 };
	FSItemSetAttributesRequest *set = [FSItemSetAttributesRequest new];
	set.mode = 0750;
	set.uid = geteuid();
	if (!inherited)
		set.gid = getegid();
	set.birthTime = birth;
	set.flags = UF_IMMUTABLE | UF_HIDDEN;
	create(set, ^(FSItem *item, FSFileName *used, NSError *error) {
		assert(item == nil && used == nil);
		expect_error(error, ENOTSUP);
	});
	assert(set.consumedAttributes == 0 && !remote->created);

	set.flags = UF_COMPRESSED | UF_TRACKED | UF_HIDDEN;
	__block FSItem *child = nil;
	create(set, ^(FSItem *item, FSFileName *used, NSError *error) {
		assert(error == nil && item && [used.data isEqual:name.data]);
		child = item;
	});
	assert(child && remote->metadata_count == 0);
	FSItemAttribute consumed = FSItemAttributeBirthTime | FSItemAttributeUID;
	if (!inherited)
		consumed |= FSItemAttributeMode | FSItemAttributeGID;
	assert(set.consumedAttributes == consumed);
	unsigned stats = remote_getattr_count;
	[volume getAttributes:[FSItemGetAttributesRequest new] ofItem:child
	    replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		assert(error == nil && attrs.type == type && attrs.flags == UF_HIDDEN);
		assert(attrs.mode == (inherited ? S_ISGID | 0750 : 0750));
		assert(attrs.gid == getegid() + inherited);
		assert(attrs.birthTime.tv_sec == birth.tv_sec && attrs.birthTime.tv_nsec == birth.tv_nsec);
	}];
	assert(remote_getattr_count == stats);
	assert([volume finishWithForce:NO] == 0);
}

static void
test_set_metadata(FSTaskOptions *options, FSItemType type)
{
	zfs_fskit_remote_t *remote;
	assert(zfs_fskit_remote_open("Fixture", fixture_guid, &remote) == 0);
	ZFSVolume *volume = [[ZFSVolume alloc] initWithPoolName:@"Fixture"
	    poolGUID:fixture_guid remote:remote readOnly:NO];
	FSItem *root = activate(volume, options);
	FSFileName *name = [FSFileName nameWithCString:"metadata"];
	FSItemSetAttributesRequest *set = [[FSItemSetAttributesRequest alloc] init];
	__block FSItem *child = nil;
	[volume createItemNamed:name type:type inDirectory:root attributes:set
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		assert(error == nil);
		child = item;
	}];
	assert(child != nil);
	BOOL file = type == FSItemTypeFile;
	remote->size = file ? 15 : 0;
	remote->atime = (struct timespec){ .tv_sec = 100, .tv_nsec = 123 };
	[volume lookupItemNamed:name inDirectory:root
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		assert(error == nil && item == child);
	}];

	uint32_t mode = file ? 0644 : 0755;
	struct timespec atime = remote->atime;
	struct timespec mtime = { .tv_sec = 200, .tv_nsec = 987654321 };
	struct timespec birth = { .tv_sec = 50, .tv_nsec = 765432109 };
	FSItemAttribute consumed = FSItemAttributeMode | FSItemAttributeModifyTime |
	    FSItemAttributeBirthTime | FSItemAttributeFlags;
	set.mode = (file ? S_IFREG : S_IFDIR) | mode;
	set.modifyTime = mtime;
	set.birthTime = birth;
	set.flags = UF_NODUMP | UF_HIDDEN;
	set.gid = getegid();
	consumed |= FSItemAttributeGID;
	if (file) {
		atime = (struct timespec){ .tv_sec = 150, .tv_nsec = 123456789 };
		set.accessTime = atime;
		consumed |= FSItemAttributeAccessTime;
	}
	[volume setAttributes:set onItem:child replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		assert(error == nil && attrs.type == type && attrs.mode == mode);
		assert(attrs.accessTime.tv_sec == atime.tv_sec &&
		    attrs.accessTime.tv_nsec == atime.tv_nsec);
		assert(attrs.modifyTime.tv_sec == mtime.tv_sec &&
		    attrs.modifyTime.tv_nsec == mtime.tv_nsec);
		assert(attrs.birthTime.tv_sec == birth.tv_sec &&
		    attrs.birthTime.tv_nsec == birth.tv_nsec);
		assert(attrs.flags == (UF_NODUMP | UF_HIDDEN));
	}];
	assert(set.consumedAttributes == consumed && remote->metadata_count == 1);
	FSItemGetAttributesRequest *get = [[FSItemGetAttributesRequest alloc] init];
	[volume getAttributes:get ofItem:child replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		assert(error == nil && attrs.mode == mode && attrs.modifyTime.tv_sec == mtime.tv_sec);
		assert(attrs.birthTime.tv_nsec == birth.tv_nsec && attrs.flags == (UF_NODUMP | UF_HIDDEN));
	}];

	[set invalidateAllProperties];
	set.modifyTime = (struct timespec){ .tv_sec = 300 };
	remote->metadata_error = EPERM;
	[volume setAttributes:set onItem:child replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		assert(attrs == nil);
		expect_error(error, EPERM);
	}];
	assert(set.consumedAttributes == 0 && remote->metadata_count == 2);
	assert(remote->mtime.tv_sec == mtime.tv_sec);
	remote->metadata_error = 0;

	set.mode = mode | S_ISUID;
	[volume setAttributes:set onItem:child replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		assert(attrs == nil);
		expect_error(error, ENOTSUP);
	}];
	assert(set.consumedAttributes == 0 && remote->metadata_count == 2);

	[set invalidateAllProperties];
	set.flags = UF_HIDDEN | UF_APPEND;
	set.birthTime = (struct timespec){ .tv_sec = 40 };
	int appendError = file ? (ZFS_FSKIT_HANDLERS ? EBUSY : ENOTSUP) : EPERM;
	[volume setAttributes:set onItem:child replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		assert(attrs == nil);
		expect_error(error, appendError);
	}];
	assert(set.consumedAttributes == 0 && remote->metadata_count == 2);
	assert(remote->btime.tv_sec == birth.tv_sec && remote->flags == (UF_NODUMP | UF_HIDDEN));

	set.flags = UF_HIDDEN | UF_COMPRESSED;
	set.size = 0;
	unsigned truncates = remote_truncate_getattr_count;
	if (file) {
		[volume setAttributes:set onItem:child replyHandler:^(FSItemAttributes *attrs, NSError *error) {
			assert(attrs == nil);
			expect_error(error, ENOTSUP);
		}];
		assert(set.consumedAttributes == 0 && remote->metadata_count == 2);
		assert(remote->size == 15 && remote->btime.tv_sec == birth.tv_sec);
		set.size = 15;
	}
	[volume setAttributes:set onItem:child replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		assert(error == nil && attrs.size == (file ? 15 : 0) && attrs.flags == UF_HIDDEN);
		assert(attrs.birthTime.tv_sec == 40);
	}];
	assert(set.consumedAttributes == (FSItemAttributeBirthTime | (file ? FSItemAttributeSize : 0)));
	assert(remote->metadata_count == 3 && remote_truncate_getattr_count == truncates);

	[set invalidateAllProperties];
	if (file) {
		set.flags = UF_COMPRESSED | UF_TRACKED;
		set.size = 10;
		[volume setAttributes:set onItem:child replyHandler:^(FSItemAttributes *attrs, NSError *error) {
			assert(error == nil && attrs.size == 10 && attrs.flags == UF_HIDDEN);
		}];
		assert(set.consumedAttributes == FSItemAttributeSize && remote->metadata_count == 3);
		[set invalidateAllProperties];
	}
	set.flags = 0;
	[volume setAttributes:set onItem:child replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		assert(error == nil && attrs.flags == 0 && attrs.birthTime.tv_sec == 40);
	}];
	assert(set.consumedAttributes == FSItemAttributeFlags && remote->metadata_count == 4);
	if (file && !ZFS_FSKIT_HANDLERS) {
		remote->flags = UF_APPEND;
		[volume openItem:child withModes:FSVolumeOpenModesWrite
		    replyHandler:^(NSError *error) { expect_error(error, EPERM); }];
		[volume openItem:child withModes:FSVolumeOpenModesRead
		    replyHandler:^(NSError *error) { expect_error(error, 0); }];
	}
	assert([volume finishWithForce:NO] == 0);
}

#if ZFS_FSKIT_HANDLERS
static void
test_append_writeback(FSTaskOptions *options)
{
	zfs_fskit_remote_t *remote;
	assert(zfs_fskit_remote_open("Fixture", fixture_guid, &remote) == 0);
	ZFSVolume *volume = [[ZFSVolume alloc] initWithPoolName:@"Fixture"
	    poolGUID:fixture_guid remote:remote readOnly:NO];
	FSItem *root = activate(volume, options);
	FSFileName *name = [FSFileName nameWithString:@"append-writeback"];
	__block FSItem *child = nil;
	[volume createItemNamed:name type:FSItemTypeFile inDirectory:root
	    attributes:[FSItemSetAttributesRequest new]
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		assert(item && used == name && !error);
		child = item;
	}];
	void (^write)(const char *, off_t, int) = ^(const char *bytes, off_t offset,
	    int expected) {
		NSData *data = [NSData dataWithBytes:bytes length:strlen(bytes)];
		[volume writeBytes:data toFile:child atOffset:offset
		    replyHandler:^(size_t actual, NSError *error) {
			expect_error(error, expected);
			assert(actual == (expected == 0 ? data.length : 0));
		}];
	};
	write("original", 0, 0);
	FSItemSetAttributesRequest *flags = [FSItemSetAttributesRequest new];
	flags.flags = UF_APPEND;
	[volume setAttributes:flags onItem:child
	    replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		assert(!attrs && flags.consumedAttributes == 0);
		expect_error(error, EBUSY);
	}];
	[volume closeItem:child keepingModes:0 replyHandler:^(NSError *error) {
		expect_error(error, 0);
	}];
	[volume setAttributes:flags onItem:child
	    replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		assert(attrs && attrs.flags == UF_APPEND && !error);
	}];

	unsigned writes = remote_write_count;
	write("orig", 0, 0);
	write("changed!suffix", 0, EPERM);
	write("hole", 9, EPERM);
	remote->read_error = ETIMEDOUT;
	write("original-suffix", 0, ETIMEDOUT);
	remote->read_error = 0;
	remote->short_read = true;
	write("original-suffix", 0, EIO);
	remote->short_read = false;
	assert(remote_write_count == writes + 5 && remote->size == 8);
	assert(memcmp(remote->data, "original", remote->size) == 0);
	write("inal-tail", 4, 0);
	assert(remote_write_count == writes + 7 && remote->size == 13);
	assert(memcmp(remote->data, "original-tail", remote->size) == 0);
	write("original-tail", 0, 0);
	assert(remote_write_count == writes + 8 && remote->size == 13);

	id<FSVolumeReadWriteHandler> handler = volume;
	dispatch_semaphore_t later = dispatch_semaphore_create(0);
	dispatch_semaphore_t synced = dispatch_semaphore_create(0);
	dispatch_semaphore_t afterSync = dispatch_semaphore_create(0);
	[handler writeContents:[NSData dataWithBytes:"later" length:5] toFile:child atOffset:17
	    replyHandler:^(FSWriteFileResult *result, NSError *error) {
		assert(result && !error);
		dispatch_semaphore_signal(later);
	}];
	assert(dispatch_semaphore_wait(later, DISPATCH_TIME_NOW) != 0 && remote->size == 13);
	flags.flags = 0;
	[volume setAttributes:flags onItem:child
	    replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		assert(!attrs && flags.consumedAttributes == 0);
		expect_error(error, EBUSY);
	}];
	[volume reclaimItem:child replyHandler:^(NSError *error) {
		expect_error(error, EBUSY);
	}];
	assert([volume finishWithForce:NO] == EBUSY);
	FSFileName *receipt = [FSFileName nameWithCString:
	    "org.openzfsonosx.fskit.archive-sync-v1.0123456789abcdef0123456789abcdef"];
	[volume getXattrNamed:receipt ofItem:root replyHandler:^(NSData *value, NSError *error) {
		assert(!value);
		expect_error(error, EBUSY);
	}];
	[volume synchronizeWithFlags:FSSyncFlagsWait replyHandler:^(NSError *error) {
		expect_error(error, 0);
		dispatch_semaphore_signal(synced);
	}];
	assert(dispatch_semaphore_wait(synced, DISPATCH_TIME_NOW) != 0);
	[handler writeContents:[NSData dataWithBytes:"new" length:3] toFile:child atOffset:24
	    replyHandler:^(FSWriteFileResult *result, NSError *error) {
		assert(result && !error);
		dispatch_semaphore_signal(afterSync);
	}];
	/* Each advance arrives within the inactivity bound. The total delay
	 * exceeds it, so a fixed deadline would fail this legitimate append. */
	assert(dispatch_semaphore_wait(later,
	    dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) != 0);
	write("he", 13, 0);
	assert(dispatch_semaphore_wait(later,
	    dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) != 0);
	write("ad", 15, 0);
	wait_for_event(later, "later append after predecessor");
	wait_for_event(synced, "sync after deferred append");
	assert(remote->size == 22 && memcmp(remote->data, "original-tailheadlater", 22) == 0);
	assert(dispatch_semaphore_wait(afterSync, DISPATCH_TIME_NOW) != 0);
	write("++", 22, 0);
	wait_for_event(afterSync, "append admitted after the earlier sync");

	[handler writeContents:[NSData dataWithBytes:"gap" length:3] toFile:child atOffset:29
	    replyHandler:^(FSWriteFileResult *result, NSError *error) {
		assert(!result);
		expect_error(error, EIO);
		dispatch_semaphore_signal(later);
	}];
	[volume synchronizeWithFlags:FSSyncFlagsWait replyHandler:^(NSError *error) {
		expect_error(error, EIO);
		dispatch_semaphore_signal(synced);
	}];
	assert(dispatch_semaphore_wait(synced, DISPATCH_TIME_NOW) != 0);
	wait_for_event(later, "append timeout with no predecessor");
	wait_for_event(synced, "sync reports the failed append");
	assert(remote->size == 27 && memcmp(remote->data, "original-tailheadlater++new", 27) == 0);
	assert([volume finishWithForce:NO] == 0);
}
#endif

static void
test_set_metadata_readonly(FSTaskOptions *options)
{
	zfs_fskit_remote_t *remote;
	assert(zfs_fskit_remote_open("Fixture", fixture_guid, &remote) == 0);
	ZFSVolume *volume = [[ZFSVolume alloc] initWithPoolName:@"Fixture"
	    poolGUID:fixture_guid remote:remote readOnly:YES];
	FSItem *root = activate(volume, options);
	FSItemSetAttributesRequest *set = [[FSItemSetAttributesRequest alloc] init];
	set.mode = 0700;
	[volume setAttributes:set onItem:root replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		assert(attrs == nil);
		expect_error(error, EROFS);
	}];
	assert(set.consumedAttributes == 0 && remote->metadata_count == 0);
	assert([volume finishWithForce:NO] == 0);
}

static void
test_filename_roundtrip(FSTaskOptions *options, NSData *bytes, const char *equivalent)
{
	zfs_fskit_remote_t *remote;
	assert(zfs_fskit_remote_open("Fixture", fixture_guid, &remote) == 0);
	ZFSVolume *volume = [[ZFSVolume alloc] initWithPoolName:@"Fixture"
	    poolGUID:fixture_guid remote:remote readOnly:NO];
	FSItem *root = activate(volume, options);
	FSFileName *name = [FSFileName nameWithData:bytes];
	FSItemSetAttributesRequest *set = [[FSItemSetAttributesRequest alloc] init];
	__block FSItem *child = nil;
	[volume createItemNamed:name type:FSItemTypeFile inDirectory:root attributes:set
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		assert(error == nil && [used.data isEqual:bytes]);
		child = item;
	}];
	assert(child != nil);
	assert(strlen(remote->name) == bytes.length &&
	    memcmp(remote->name, bytes.bytes, bytes.length) == 0);
	[volume lookupItemNamed:name inDirectory:root
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		assert(error == nil && item == child && [used.data isEqual:bytes]);
	}];
	__block FSFileName *stored = name;
	if (equivalent != NULL) {
		remote->equivalent_name = equivalent;
		FSFileName *query = [FSFileName nameWithCString:equivalent];
		assert(![query.data isEqual:bytes]);
		[volume lookupItemNamed:query inDirectory:root
		    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
			assert(error == nil && item == child && [used.data isEqual:bytes]);
			stored = used;
		}];
	}

	FixturePacker *packer = [[FixturePacker alloc] init];
	packer.names = [NSMutableArray array];
	packer.capacity = 1;
	FSItemGetAttributesRequest *get = [[FSItemGetAttributesRequest alloc] init];
	get.wantedAttributes = FSItemAttributeFileID;
	[volume enumerateDirectory:root startingAtCookie:FSDirectoryCookieInitial
	    verifier:FSDirectoryVerifierInitial providingAttributes:get
	    usingPacker:(FSDirectoryEntryPacker *)packer
	    replyHandler:^(FSDirectoryVerifier verifier, NSError *error) {
		assert(error == nil);
	}];
	assert(packer.names.count == 1 && [packer.names.firstObject.data isEqual:bytes]);
	assert(packer.lastAttributes.fileID == child_object);

	FSFileName *renamed = [FSFileName nameWithCString:"renamed"];
	[volume renameItem:child inDirectory:root named:stored
	    toNewName:renamed inDirectory:root overItem:nil
	    replyHandler:^(FSFileName *used, NSError *error) {
		assert(error == nil && [used.data isEqual:renamed.data]);
	}];
	assert(strcmp(remote->name, "renamed") == 0);
	[volume renameItem:child inDirectory:root named:renamed toNewName:name
	    inDirectory:root overItem:nil replyHandler:^(FSFileName *used, NSError *error) {
		assert(error == nil && [used.data isEqual:bytes]);
	}];
	[volume removeItem:child named:packer.names.firstObject fromDirectory:root
	    replyHandler:^(NSError *error) { assert(error == nil); }];
	assert(!remote->linked);
	assert([volume finishWithForce:NO] == 0);
}

static void
test_local_filename_lookup(FSTaskOptions *options, const char *query, const char *stored)
{
	zfs_fskit_remote_t fixture = {
		.equivalent_name = query,
		.mode = S_IFREG | 0600,
		.created = true,
		.linked = true,
	};
	assert(strlcpy(fixture.name, stored, sizeof (fixture.name)) < sizeof (fixture.name));
	local_name_lookup = &fixture;
	ZFSVolume *volume = [[ZFSVolume alloc] initWithPoolName:@"Fixture" poolGUID:fixture_guid];
	FSItem *root = activate(volume, options);
	NSData *expected = [NSData dataWithBytes:stored length:strlen(stored)];
	[volume lookupItemNamed:[FSFileName nameWithCString:query] inDirectory:root
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		assert(error == nil && item != nil && [used.data isEqual:expected]);
	}];
	assert([volume finishWithForce:NO] == 0);
	local_name_lookup = NULL;
}

static void
test_rename_over_equivalent_filename(FSTaskOptions *options, const char *query,
    const char *stored)
{
	zfs_fskit_remote_t *remote;
	assert(zfs_fskit_remote_open("Fixture", fixture_guid, &remote) == 0);
	remote->second_lookup = true;
	remote->second_name = stored;
	remote->equivalent_name = query;
	ZFSVolume *volume = [[ZFSVolume alloc] initWithPoolName:@"Fixture"
	    poolGUID:fixture_guid remote:remote readOnly:NO];
	FSItem *root = activate(volume, options);
	FSFileName *source = [FSFileName nameWithCString:"source"];
	FSFileName *destination = [FSFileName nameWithCString:query];
	FSFileName *expected = [FSFileName nameWithCString:stored];
	FSItemSetAttributesRequest *set = [[FSItemSetAttributesRequest alloc] init];
	__block FSItem *child = nil;
	[volume createItemNamed:source type:FSItemTypeFile inDirectory:root attributes:set
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		assert(error == nil);
		child = item;
	}];
	__block FSItem *replaced = nil;
	[volume lookupItemNamed:destination inDirectory:root
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		assert(error == nil && [used.data isEqual:expected.data]);
		replaced = item;
	}];
	assert(child != nil && replaced != nil && child != replaced);
	[volume renameItem:child inDirectory:root named:source toNewName:destination
	    inDirectory:root overItem:replaced replyHandler:^(FSFileName *used, NSError *error) {
		assert(error == nil && [used.data isEqual:expected.data]);
	}];
	assert(!remote->second_lookup && strcmp(remote->name, stored) == 0);
	[volume lookupItemNamed:expected inDirectory:root
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		assert(error == nil && item == child && [used.data isEqual:expected.data]);
	}];
	assert([volume finishWithForce:NO] == 0);
}

static void
test_rename_over_reclaim(FSTaskOptions *options)
{
	zfs_fskit_remote_t *remote;
	assert(zfs_fskit_remote_open("Fixture", fixture_guid, &remote) == 0);
	remote->second_lookup = true;
	remote->second_name = "destination";
	ReclaimFixtureVolume *volume = [[ReclaimFixtureVolume alloc] initWithPoolName:@"Fixture"
	    poolGUID:fixture_guid remote:remote readOnly:NO];
	FSVolumeSupportedCapabilities *caps = volume.supportedVolumeCapabilities;
	assert(caps.supports64BitObjectIDs && !caps.supportsPersistentObjectIDs);
	assert(caps.supportsHiddenFiles && !caps.doesNotSupportImmutableFiles &&
	    !caps.doesNotSupportSettingFilePermissions && !caps.supportsDocumentID);
	FSItem *root = activate(volume, options);
	FSFileName *temporaryName = [FSFileName nameWithString:@"copy-temporary"];
	FSFileName *destinationName = [FSFileName nameWithCString:remote->second_name];
	NSData *newData = [@"replacement bytes" dataUsingEncoding:NSUTF8StringEncoding];
	NSData *oldData = [NSData dataWithBytes:replaced_data length:sizeof (replaced_data) - 1];
	__block FSItem *temporary = nil, *displaced = nil;
	[volume createItemNamed:temporaryName type:FSItemTypeFile inDirectory:root
	    attributes:[FSItemSetAttributesRequest new]
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		assert(error == nil && used == temporaryName);
		temporary = item;
	}];
	assert(temporary != nil);
	[volume writeBytes:newData toFile:temporary atOffset:0
	    replyHandler:^(size_t actual, NSError *error) {
		assert(error == nil && actual == newData.length);
	}];
	[volume lookupItemNamed:destinationName inDirectory:root
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		assert(error == nil && used == destinationName);
		displaced = item;
	}];
	assert(displaced != nil && displaced != temporary);
	[volume renameItem:temporary inDirectory:root named:temporaryName
	    toNewName:destinationName inDirectory:root overItem:displaced
	    replyHandler:^(FSFileName *used, NSError *error) {
		assert(error == nil && used == destinationName);
	}];
	assert(remote->second_unlinked);

	remote->second_reclaim_error = EIO;
	[volume reclaimItem:displaced replyHandler:^(NSError *error) {
		expect_error(error, EIO);
	}];
	assert(remote->second_reclaim_count == 1 && remote->second_unlinked);
	FSItemGetAttributesRequest *get = [FSItemGetAttributesRequest new];
	get.wantedAttributes = FSItemAttributeFileID | FSItemAttributeSize |
	    FSItemAttributeLinkCount;
	[volume getAttributes:get ofItem:displaced
	    replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		assert(error == nil && attrs.fileID == second_child_object &&
		    attrs.linkCount == 0 && attrs.size == oldData.length);
	}];
	void (^expectContents)(FSItem *, NSData *) = ^(FSItem *item, NSData *data) {
		NSMutableData *read = [NSMutableData dataWithLength:data.length + 1];
		[volume readBytesFromFile:item offset:0 length:read.length
		    intoBuffer:(FSMutableFileDataBuffer *)read
		    replyHandler:^(size_t actual, NSError *error) {
			assert(error == nil && actual == data.length &&
			    memcmp(read.bytes, data.bytes, actual) == 0);
		}];
	};
	expectContents(displaced, oldData);
	expectContents(temporary, newData);

	/* Register both attribute reads before reclaim can remove the item. */
	volume.pausedAttributeItem = displaced;
	volume.attributeReadEntered = dispatch_semaphore_create(0);
	volume.attributeReadRelease = dispatch_semaphore_create(0);
	dispatch_group_t requests = dispatch_group_create();
	dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0);
	FSItemAttribute wanted = get.wantedAttributes;
	__block FSItemAttributes *first = nil, *second = nil;
	for (unsigned i = 0; i < 2; i++) {
		dispatch_group_async(requests, queue, ^{
			FSItemGetAttributesRequest *request = [FSItemGetAttributesRequest new];
			request.wantedAttributes = wanted;
			[volume getAttributes:request ofItem:displaced
			    replyHandler:^(FSItemAttributes *attrs, NSError *error) {
				assert(error == nil);
				if (i == 0)
					first = attrs;
				else
					second = attrs;
			}];
		});
	}
	wait_for_event(volume.attributeReadEntered, "first attribute read before reclaim");
	wait_for_event(volume.attributeReadEntered, "second attribute read before reclaim");
	volume.pausedAttributeItem = nil;
	remote->second_reclaim_error = 0;
	[volume reclaimItem:displaced replyHandler:^(NSError *error) { assert(error == nil); }];
	assert(remote->second_reclaim_count == 2 && !remote->second_unlinked);
	remote->second_name = "reused";
	remote->second_lookup = true;
	FSFileName *reusedName = [FSFileName nameWithCString:remote->second_name];
	__block FSItem *reused = nil;
	[volume lookupItemNamed:reusedName inDirectory:root
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		assert(error == nil && used == reusedName);
		reused = item;
	}];
	assert(reused != nil && reused != displaced && reused != temporary);

	void (^expectStaleAttributes)(FSItem *) = ^(FSItem *item) {
		unsigned before = remote_getattr_count;
		__block BOOL replied = NO;
		[volume getAttributes:[FSItemGetAttributesRequest new] ofItem:item
		    replyHandler:^(FSItemAttributes *attrs, NSError *error) {
			assert(attrs == nil);
			expect_error(error, ESTALE);
			replied = YES;
		}];
		assert(replied && remote_getattr_count == before);
	};
	unsigned stats = remote_getattr_count;
	expectStaleAttributes(displaced);
	dispatch_semaphore_signal(volume.attributeReadRelease);
	dispatch_semaphore_signal(volume.attributeReadRelease);
	assert(dispatch_group_wait(requests,
	    dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)) == 0);
	assert(remote_getattr_count == stats);
	assert(first != nil && second != nil && first != second);
	assert(first.fileID == second_child_object && second.fileID == first.fileID &&
	    first.linkCount == 0 && second.linkCount == first.linkCount &&
	    first.size == oldData.length && second.size == first.size);

	[volume reclaimItem:displaced replyHandler:^(NSError *error) { assert(error == nil); }];
	assert(remote->second_reclaim_count == 2 && remote->second_lookup);
	__block BOOL reusedAttributes = NO;
	[volume getAttributes:get ofItem:reused
	    replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		assert(error == nil && attrs.fileID == second_child_object &&
		    attrs.linkCount == 1 && attrs.size == oldData.length);
		reusedAttributes = YES;
	}];
	assert(reusedAttributes);
	void (^expectStaleIO)(FSItem *) = ^(FSItem *item) {
		unsigned reads = remote_read_count, writes = remote_write_count;
		NSMutableData *read = [NSMutableData dataWithLength:oldData.length];
		__block unsigned refused = 0;
		[volume readBytesFromFile:item offset:0 length:read.length
		    intoBuffer:(FSMutableFileDataBuffer *)read
		    replyHandler:^(size_t actual, NSError *error) {
			assert(actual == 0);
			expect_error(error, ESTALE);
			refused++;
		}];
		[volume writeBytes:oldData toFile:item atOffset:0
		    replyHandler:^(size_t actual, NSError *error) {
			assert(actual == 0);
			expect_error(error, ESTALE);
			refused++;
		}];
		assert(refused == 2 && remote_read_count == reads && remote_write_count == writes);
	};
	expectStaleIO(displaced);
	[volume lookupItemNamed:destinationName inDirectory:root
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		assert(error == nil && item == temporary && used == destinationName);
	}];
	[volume getAttributes:get ofItem:temporary
	    replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		assert(error == nil && attrs.fileID == child_object &&
		    attrs.linkCount == 1 && attrs.size == newData.length);
	}];
	expectContents(temporary, newData);

	/* This error follows the loss of the handle, so the item cannot stay live. */
	[volume removeItem:temporary named:destinationName fromDirectory:root
	    replyHandler:^(NSError *error) { assert(error == nil); }];
	assert(remote->created && !remote->linked);
	remote->child_reclaim_error = EIO;
	unsigned reclaims = reclaim_count;
	__block BOOL reportedError = NO;
	[volume reclaimItem:temporary replyHandler:^(NSError *error) {
		expect_error(error, EIO);
		reportedError = YES;
	}];
	assert(reportedError && reclaim_count == reclaims + 1 && !remote->created);
	expectStaleAttributes(temporary);
	expectStaleIO(temporary);
	[volume reclaimItem:temporary replyHandler:^(NSError *error) { assert(error == nil); }];
	assert(reclaim_count == reclaims + 1);
	assert([volume finishWithForce:NO] == 0);
	assert(reclaim_count == reclaims + 1);
}

#if ZFS_FSKIT_HANDLERS
API_AVAILABLE(macos(27.0))
static void
test_handler_rename(FSTaskOptions *options, FSItemType type)
{
	zfs_fskit_remote_t *remote;
	assert(zfs_fskit_remote_open("Fixture", fixture_guid, &remote) == 0);
	HandlerFixtureVolume *volume = [[HandlerFixtureVolume alloc]
	    initWithPoolName:@"Fixture" poolGUID:fixture_guid remote:remote readOnly:NO];
	assert([volume conformsToProtocol:@protocol(FSVolumeHandler)]);
	id<FSVolumeHandler> handler = (id<FSVolumeHandler>)volume;
	FSContext *context = (FSContext *)[FixtureOperationContext new];
	__block BOOL activated = NO;
	[handler activateVolumeWithOptions:options
	    replyHandler:^(FSActivateResult *result, NSError *error) {
		assert(error == nil && result != nil);
		activated = YES;
	}];
	assert(activated);
	/* Result objects expose initializers but no item accessors. */
	FSItem *root = activate(volume, options);
	FSItem *(^lookup)(FSFileName *) = ^FSItem *(FSFileName *name) {
		__block FSItem *found = nil;
		[volume lookupItemNamed:name inDirectory:root
		    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
			assert(error == nil && item != nil && [used.data isEqual:name.data]);
			found = item;
		}];
		assert(found != nil);
		return (found);
	};

	FSFileName *source = [FSFileName nameWithString:@"temporary"];
	FSFileName *destination = [FSFileName nameWithString:@"new-destination"];
	FSItemSetAttributesRequest *attrs = [FSItemSetAttributesRequest new];
	__block BOOL created = NO;
	if (type == FSItemTypeSymlink) {
		[handler createSymbolicLinkNamed:source inDirectory:root attributes:attrs
		    linkContents:[FSFileName nameWithString:@"../target"] context:context
		    replyHandler:^(FSCreateSymlinkResult *result, NSError *error) {
			assert(error == nil && result != nil);
			created = YES;
		}];
	} else {
		[handler createItemNamed:source type:type inDirectory:root attributes:attrs
		    context:context replyHandler:^(FSCreateItemResult *result, NSError *error) {
			assert(error == nil && result != nil);
			created = YES;
		}];
	}
	assert(created);
	FSItem *item = lookup(source);
	void (^expectGetattrError)(void) = ^{
		unsigned stats = remote_getattr_count;
		remote->child_getattr_error_once = EIO;
		FSItemGetAttributesRequest *request = [FSItemGetAttributesRequest new];
		request.wantedAttributes = FSItemAttributeFileID | FSItemAttributeMode;
		__block BOOL replied = NO;
		[handler getAttributes:request ofItem:item
		    context:context replyHandler:^(FSGetAttributesResult *result, NSError *error) {
			assert(result == nil);
			expect_error(error, EIO);
			replied = YES;
		}];
		assert(replied && remote_getattr_count == stats + 1);
		assert(remote->child_getattr_error_once == 0);
	};

	if (type == FSItemTypeFile) {
		assert([volume conformsToProtocol:@protocol(FSVolumeReadWriteHandler)]);
		id<FSVolumeReadWriteHandler> io = (id<FSVolumeReadWriteHandler>)volume;
		NSData *data = [@"copied bytes" dataUsingEncoding:NSUTF8StringEncoding];
		NSMutableData *read = [NSMutableData dataWithLength:data.length];
		__block BOOL wrote = NO, readBack = NO;
		unsigned writes = remote_write_count;
		remote->child_getattr_error_once = EIO;
		[io writeContents:data toFile:item atOffset:0
		    replyHandler:^(FSWriteFileResult *result, NSError *error) {
			assert(error == nil && result != nil);
			wrote = YES;
		}];
		assert(wrote && remote_write_count == writes + 1);
		assert(remote->child_getattr_error_once == 0);
		expectGetattrError();

		__block BOOL full = NO;
		[io writeContents:data toFile:item atOffset:sizeof (remote->data)
		    replyHandler:^(FSWriteFileResult *result, NSError *error) {
			assert(result == nil);
			expect_error(error, ENOSPC);
			full = YES;
		}];
		assert(full && remote_write_count == writes + 2 && remote->size == data.length);
		[io readFromFile:item offset:0 length:read.length
		    intoBuffer:(FSMutableFileDataBuffer *)read
		    replyHandler:^(FSReadFileResult *result, NSError *error) {
			assert(error == nil && result != nil);
			readBack = YES;
		}];
		assert(readBack && [read isEqual:data]);
	}

	__block BOOL missing = NO;
	[handler lookupItemNamed:destination inDirectory:root context:context
	    replyHandler:^(FSLookupItemResult *result, NSError *error) {
		assert(result == nil);
		expect_error(error, ENOENT);
		missing = YES;
	}];
	assert(missing);
	__block unsigned renames = 0;
	void (^expectRename)(FSRenameItemResult *, NSError *) =
	    ^(FSRenameItemResult *result, NSError *error) {
		assert(error == nil && result != nil);
		renames++;
	};
	remote->child_getattr_error_once = EIO;
	[handler renameItem:item inDirectory:root named:source toNewName:destination
	    inDirectory:root overItem:nil context:context replyHandler:expectRename];
	assert(renames == 1 && remote->rename_count == 1 && volume.rejectedAttributeReads == 0);
	assert(remote->child_getattr_error_once == 0);
	expectGetattrError();
	assert(lookup(destination) == item);

	__block BOOL lookedUp = NO;
	[handler lookupItemNamed:destination inDirectory:root context:context
	    replyHandler:^(FSLookupItemResult *result, NSError *error) {
		assert(error == nil && result != nil);
		lookedUp = YES;
	}];
	assert(lookedUp);

	if (type == FSItemTypeFile) {
		remote->second_lookup = true;
		remote->second_name = "existing-destination";
		FSFileName *replacement = [FSFileName nameWithCString:remote->second_name];
		FSItem *displaced = lookup(replacement);
		assert(displaced != item);
		[handler renameItem:item inDirectory:root named:destination toNewName:replacement
		    inDirectory:root overItem:displaced context:context replyHandler:expectRename];
		assert(renames == 2 && volume.rejectedAttributeReads == 0);
		assert(remote->second_unlinked && lookup(replacement) == item);
		[handler reclaimItem:displaced replyHandler:^(NSError *error) {
			assert(error == nil);
		}];
		assert(remote->second_reclaim_count == 1 && !remote->second_unlinked);
		unsigned stats = remote_getattr_count;
		__block BOOL stale = NO;
		[handler getAttributes:[FSItemGetAttributesRequest new] ofItem:displaced
		    context:context replyHandler:^(FSGetAttributesResult *result, NSError *error) {
			assert(result == nil);
			expect_error(error, ESTALE);
			stale = YES;
		}];
		assert(stale && remote_getattr_count == stats);

		/* The initial name no longer refers to this object in the service. */
		__block BOOL renameRejected = NO;
		[handler renameItem:item inDirectory:root named:source toNewName:destination
		    inDirectory:root overItem:nil context:context
		    replyHandler:^(FSRenameItemResult *result, NSError *error) {
			assert(result == nil);
			expect_error(error, ESTALE);
			renameRejected = YES;
		}];
		assert(renameRejected && remote->rename_count == 3 && lookup(replacement) == item);
	}
	assert([volume finishWithForce:NO] == 0);
}
#endif

static void
test_filenames(FSTaskOptions *options)
{
	const char nfd[] = "20mmbox-c\u030cr\u030cs\u030cr\u030ce\u030ca\u0301.stl";
	const char nfc[] = "20mmbox-\u010d\u0159\u0161\u0159\u011b\u00e1.stl";
	const char non_utf8[] = "native-\xff";
	test_filename_roundtrip(options,
	    [NSData dataWithBytes:nfd length:sizeof (nfd) - 1], nfc);
	test_filename_roundtrip(options,
	    [NSData dataWithBytes:nfc length:sizeof (nfc) - 1], nfd);
	test_local_filename_lookup(options, nfd, nfc);
	test_rename_over_equivalent_filename(options, nfd, nfc);
	test_filename_roundtrip(options,
	    [NSData dataWithBytes:non_utf8 length:sizeof (non_utf8) - 1], NULL);

	char longest[NAME_MAX + 1];
	memset(longest, 'a', sizeof (longest));
	/* Finish the largest allowed name with a multibyte character. */
	memcpy(longest + NAME_MAX - 2, "\xc3\xa9", 2);
	test_filename_roundtrip(options, [NSData dataWithBytes:longest length:NAME_MAX], NULL);

	zfs_fskit_remote_t *remote;
	assert(zfs_fskit_remote_open("Fixture", fixture_guid, &remote) == 0);
	ZFSVolume *volume = [[ZFSVolume alloc] initWithPoolName:@"Fixture"
	    poolGUID:fixture_guid remote:remote readOnly:NO];
	assert(volume.maximumNameLength == NAME_MAX && !volume.truncatesLongNames);
	FSItem *root = activate(volume, options);
	FSItemSetAttributesRequest *set = [[FSItemSetAttributesRequest alloc] init];
	/* The decomposed form of the same name is a byte over the limit. */
	memcpy(longest + NAME_MAX - 2, "e\xcc\x81", 3);
	FSFileName *too_long = [FSFileName nameWithBytes:longest length:sizeof (longest)];
	FixtureNameData *embedded_nul = [[FixtureNameData alloc] init];
	const char malformed[] = "name\0tail";
	embedded_nul.data = [NSData dataWithBytes:malformed length:sizeof (malformed) - 1];
	unsigned lookups = remote_lookup_count;
	for (FSFileName *invalid in @[too_long, [FSFileName nameWithCString:""],
	    [FSFileName nameWithCString:"folder/file"], (FSFileName *)embedded_nul]) {
		int code = invalid == too_long ? ENAMETOOLONG : EINVAL;
		[volume createItemNamed:invalid type:FSItemTypeFile inDirectory:root attributes:set
		    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
			assert(item == nil && used == nil);
			expect_error(error, code);
		}];
		[volume lookupItemNamed:invalid inDirectory:root
		    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
			assert(item == nil && used == nil);
			expect_error(error, code);
		}];
	}
	assert(!remote->created && remote_lookup_count == lookups);
	assert([volume finishWithForce:NO] == 0);
}

static void
test_statistics(void)
{
	zfs_fskit_remote_t *remote;
	assert(zfs_fskit_remote_open("Fixture", fixture_guid, &remote) == 0);
	ZFSVolume *volume = [[ZFSVolume alloc] initWithPoolName:@"Fixture" poolGUID:fixture_guid
	    remote:remote readOnly:NO];
	FSStatFSResult *stats = volume.volumeStatistics;
	assert(stats.availableBytes == 16 * 1024 && stats.freeFiles == 4 &&
	    stats.totalFiles == 6);

	remote->available_bytes = 1024;
	stats = volume.volumeStatistics;
	assert(stats.freeFiles == 0 && stats.totalFiles == 2);

	uint64_t freeBlocks = (UINT64_C(1) << 32) + 10;
	remote->available_bytes = freeBlocks * stats.blockSize;
	stats = volume.volumeStatistics;
	assert(stats.freeFiles == freeBlocks && stats.totalFiles == freeBlocks + 2);
	assert([volume finishWithForce:NO] == 0);
}

static void
test_links(FSTaskOptions *options)
{
	zfs_fskit_remote_t *remote;
	assert(zfs_fskit_remote_open("Fixture", fixture_guid, &remote) == 0);
	ZFSVolume *volume = [[ZFSVolume alloc] initWithPoolName:@"Fixture" poolGUID:fixture_guid
	    remote:remote readOnly:NO];
	FSItem *root = activate(volume, options);
	FSItemSetAttributesRequest *attrs = [[FSItemSetAttributesRequest alloc] init];
	FSFileName *name = [FSFileName nameWithString:@"symlink"];
	FSFileName *alias = [FSFileName nameWithString:@"hardlink"];
	FSFileName *target = [FSFileName nameWithString:@"../destination/file"];
	__block FSItem *symlink;
	[volume createSymbolicLinkNamed:name inDirectory:root attributes:attrs linkContents:target
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		assert(error == nil && item != nil && used == name);
		symlink = item;
	}];
	unsigned before = remote_getattr_count;
	[volume getAttributes:[FSItemGetAttributesRequest new] ofItem:symlink
	    replyHandler:^(FSItemAttributes *a, NSError *error) {
		assert(!error && a.size == target.data.length && a.type == FSItemTypeSymlink);
	}];
	assert(remote_getattr_count == before);
	[volume createLinkToItem:symlink named:alias inDirectory:root
	    replyHandler:^(FSFileName *used, NSError *error) {
		assert(error == nil && used == alias);
	}];
	FixturePacker *packer = [[FixturePacker alloc] init];
	packer.names = [[NSMutableArray alloc] init];
	packer.capacity = 1;
	FSItemGetAttributesRequest *get = [[FSItemGetAttributesRequest alloc] init];
	__block FSDirectoryVerifier verifier;
	[volume enumerateDirectory:root startingAtCookie:FSDirectoryCookieInitial
	    verifier:FSDirectoryVerifierInitial providingAttributes:get
	    usingPacker:(FSDirectoryEntryPacker *)packer
	    replyHandler:^(FSDirectoryVerifier current, NSError *error) {
		assert(error == nil);
		verifier = current;
	}];
	assert(packer.names.count == 1 && [packer.names[0].data isEqual:name.data]);
	assert(packer.lastType == FSItemTypeSymlink && packer.lastAttributes.linkCount == 2);
	packer.capacity = 2;
	[volume enumerateDirectory:root startingAtCookie:packer.cookie
	    verifier:verifier providingAttributes:get usingPacker:(FSDirectoryEntryPacker *)packer
	    replyHandler:^(FSDirectoryVerifier current, NSError *error) {
		assert(error == nil && current == verifier);
	}];
	assert(packer.names.count == 2 && [packer.names[1].data isEqual:alias.data]);
	[volume lookupItemNamed:alias inDirectory:root
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		assert(error == nil && item == symlink && used == alias);
	}];
	[volume removeItem:symlink named:name fromDirectory:root replyHandler:^(NSError *error) {
		assert(error == nil);
	}];
	[volume readSymbolicLink:symlink replyHandler:^(FSFileName *contents, NSError *error) {
		assert(error == nil && [contents.data isEqual:target.data]);
	}];
	assert([volume finishWithForce:NO] == 0);
}

static void
test_parallel_writes(FSTaskOptions *options)
{
	zfs_fskit_remote_t *remote;
	assert(zfs_fskit_remote_open("Fixture", fixture_guid, &remote) == 0);
	struct fixture_parallel_writes writes = {
		.entered = {dispatch_semaphore_create(0), dispatch_semaphore_create(0)},
		.release = {dispatch_semaphore_create(0), dispatch_semaphore_create(0)},
		.getattr_entered = dispatch_semaphore_create(0),
		.getattr_release = dispatch_semaphore_create(0),
	};
	remote->parallel_writes = &writes;
	ZFSVolume *volume = [[ZFSVolume alloc] initWithPoolName:@"Fixture"
	    poolGUID:fixture_guid remote:remote readOnly:NO];
	FSItem *root = activate(volume, options);
	FSItemSetAttributesRequest *attrs = [[FSItemSetAttributesRequest alloc] init];
	NSMutableArray<FSItem *> *files = [[NSMutableArray alloc] init];
	for (NSString *name in @[@"first", @"second"]) {
		[volume createItemNamed:[FSFileName nameWithString:name]
		    type:FSItemTypeFile inDirectory:root attributes:attrs
		    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
			assert(error == nil && item != nil);
			[files addObject:item];
		}];
	}
	assert(files.count == 2 && files[0] != files[1]);

	NSData *data = [@"ZFS" dataUsingEncoding:NSUTF8StringEncoding];
	dispatch_queue_t queue = dispatch_queue_create("org.openzfs.fskit.test.io",
	    DISPATCH_QUEUE_CONCURRENT);
	dispatch_group_t requests = dispatch_group_create();
	dispatch_semaphore_t write_replies[] = {dispatch_semaphore_create(0),
	    dispatch_semaphore_create(0)};
	for (unsigned i = 0; i < 2; i++) {
		FSItem *file = files[i];
		dispatch_semaphore_t replied = write_replies[i];
		dispatch_group_async(requests, queue, ^{
			[volume writeBytes:data toFile:file atOffset:0
			    replyHandler:^(size_t actual, NSError *error) {
				assert(actual == data.length - (i == 0));
				expect_error(error, i == 0 ? ENOSPC : 0);
				dispatch_semaphore_signal(replied);
			}];
		});
		/* Do not release the first write before the second enters. */
		wait_for_event(writes.entered[i], i == 0 ? "first write" : "overlapping write");
	}

	FSItemGetAttributesRequest *get = [[FSItemGetAttributesRequest alloc] init];
	dispatch_semaphore_t getattr_reply = dispatch_semaphore_create(0);
	dispatch_group_async(requests, queue, ^{
		[volume getAttributes:get ofItem:root replyHandler:^(FSItemAttributes *result, NSError *error) {
			assert(error == nil && result.fileID == FSItemIDRootDirectory);
			dispatch_semaphore_signal(getattr_reply);
		}];
	});
	wait_for_event(writes.getattr_entered, "getattr overlapping both writes");

	unsigned syncs = remote_sync_count;
	dispatch_semaphore_t sync_started = dispatch_semaphore_create(0);
	dispatch_semaphore_t sync_reply = dispatch_semaphore_create(0);
	dispatch_group_async(requests, queue, ^{
		dispatch_semaphore_signal(sync_started);
		[volume synchronizeWithFlags:FSSyncFlagsWait replyHandler:^(NSError *error) {
			assert(error == nil);
			dispatch_semaphore_signal(sync_reply);
		}];
	});
	wait_for_event(sync_started, "sync start");
	assert(dispatch_semaphore_wait(sync_reply,
	    dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC)) != 0);
	dispatch_semaphore_signal(writes.release[0]);
	wait_for_event(write_replies[0], "partial write reply");
	assert(dispatch_semaphore_wait(sync_reply,
	    dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC)) != 0);
	dispatch_semaphore_signal(writes.release[1]);
	wait_for_event(write_replies[1], "complete write reply");
	assert(dispatch_semaphore_wait(sync_reply,
	    dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC)) != 0);
	dispatch_semaphore_signal(writes.getattr_release);
	wait_for_event(getattr_reply, "getattr reply");
	wait_for_event(sync_reply, "sync reply after writes and getattr");
	assert(dispatch_group_wait(requests,
	    dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)) == 0);
	assert(remote_sync_count == syncs + 1);
	remote->parallel_writes = NULL;
	assert([volume finishWithForce:NO] == 0);
}

static void
test_cached_attributes_disconnect(FSTaskOptions *options)
{
	zfs_fskit_remote_t *remote;
	assert(zfs_fskit_remote_open("Fixture", fixture_guid, &remote) == 0);
	ZFSVolume *volume = [[ZFSVolume alloc] initWithPoolName:@"Fixture"
	    poolGUID:fixture_guid remote:remote readOnly:NO];
	FSItem *root = activate(volume, options);
	FSFileName *name = [FSFileName nameWithString:@"cached"];
	__block FSItem *child;
	[volume createItemNamed:name type:FSItemTypeFile inDirectory:root
	    attributes:[[FSItemSetAttributesRequest alloc] init]
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		assert(error == nil && item != nil);
		child = item;
	}];
	[volume lookupItemNamed:name inDirectory:root
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		assert(error == nil && item == child);
	}];
	remote->disconnected = true;
	unsigned calls = remote_getattr_count;
	[volume getAttributes:[[FSItemGetAttributesRequest alloc] init]
	    ofItem:child replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		assert(attrs == nil);
		expect_error(error, ESTALE);
	}];
	assert(remote_getattr_count == calls + 1);
	assert([volume finishWithForce:YES] == 0);
}

static void
test_disconnect(FSTaskOptions *options)
{
	zfs_fskit_remote_t *remote;
	assert(zfs_fskit_remote_open("Fixture", fixture_guid, &remote) == 0);
	unsigned opened = open_count;
	unsigned closed = close_count;
	unsigned probed = probe_count;
	ZFSVolume *volume = [[ZFSVolume alloc] initWithPoolName:@"Fixture" poolGUID:fixture_guid
	    remote:remote readOnly:NO];
	FSItem *root = activate(volume, options);
	FSItemSetAttributesRequest *attrs = [[FSItemSetAttributesRequest alloc] init];
	FSFileName *name = [FSFileName nameWithString:@"disconnect"];
	__block FSItem *child;
	[volume createItemNamed:name type:FSItemTypeFile inDirectory:root attributes:attrs
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		assert(error == nil && item != nil);
		child = item;
	}];
	NSData *data = [@"ZFS" dataUsingEncoding:NSUTF8StringEncoding];
	[volume writeBytes:data toFile:child atOffset:0 replyHandler:^(size_t actual, NSError *error) {
		assert(actual == data.length && error == nil);
	}];

	remote->drop_on_sync = true;
	[volume synchronizeWithFlags:FSSyncFlagsWait replyHandler:^(NSError *error) {
		expect_error(error, ECONNRESET);
	}];
	assert([volume finishWithForce:NO] == ESTALE && close_count == closed);
	[volume synchronizeWithFlags:FSSyncFlagsWait replyHandler:^(NSError *error) {
		expect_error(error, ESTALE);
	}];
	NSMutableData *read = [[NSMutableData alloc] initWithLength:data.length];
	[volume readBytesFromFile:child offset:0 length:read.length intoBuffer:(FSMutableFileDataBuffer *)read
	    replyHandler:^(size_t actual, NSError *error) {
		assert(actual == 0);
		expect_error(error, ESTALE);
	}];
	[volume writeBytes:data toFile:child atOffset:0 replyHandler:^(size_t actual, NSError *error) {
		assert(actual == 0);
		expect_error(error, ESTALE);
	}];
	assert(open_count == opened && probe_count == probed);

	[volume deactivateWithOptions:FSDeactivateOptionsForce replyHandler:^(NSError *error) {
		assert(error == nil);
	}];
	assert(close_count == closed + 1);
	unsigned reads = remote_read_count;
	unsigned writes = remote_write_count;
	unsigned syncs = remote_sync_count;
	[volume readBytesFromFile:child offset:0 length:read.length intoBuffer:(FSMutableFileDataBuffer *)read
	    replyHandler:^(size_t actual, NSError *error) {
		assert(actual == 0);
		expect_error(error, ESTALE);
	}];
	[volume writeBytes:data toFile:child atOffset:0 replyHandler:^(size_t actual, NSError *error) {
		assert(actual == 0);
		expect_error(error, ENODEV);
	}];
	[volume synchronizeWithFlags:FSSyncFlagsWait replyHandler:^(NSError *error) {
		expect_error(error, ENODEV);
	}];
	[volume deactivateWithOptions:FSDeactivateOptionsForce replyHandler:^(NSError *error) {
		assert(error == nil);
	}];
	assert(close_count == closed + 1 && open_count == opened && probe_count == probed);
	assert(remote_read_count == reads && remote_write_count == writes && remote_sync_count == syncs);
}

#include "test_remainder.inc"
#include "test_parallel_metadata.inc"

int
main(void)
{
	@autoreleasepool {
		char dir[] = "/private/tmp/fskit-test-label-XXXXXXXX";
		assert(mkdtemp(dir) && setenv("ZFS_FSKIT_TEST_LABELS", dir, 1) == 0);
		FixtureOptions *options = [[FixtureOptions alloc] init];
		options.taskOptions = @[@"-o", @"ro,nosuid"];
		assert(ZFSReadOnlyMountRequested((FSTaskOptions *)options));
		options.taskOptions = @[@"--rdonly", @"-o", @"rw"];
		test_url((FSTaskOptions *)options);
		options.taskOptions = @[];
		test_operations((FSTaskOptions *)options);
		test_archive_sync((FSTaskOptions *)options);
		test_provenance_xattrs((FSTaskOptions *)options);
		test_macl_xattr((FSTaskOptions *)options);
		test_macl_name_change((FSTaskOptions *)options, false);
		test_macl_name_change((FSTaskOptions *)options, true);
		test_create_metadata((FSTaskOptions *)options, FSItemTypeFile);
		test_create_metadata((FSTaskOptions *)options, FSItemTypeDirectory);
		test_create_metadata((FSTaskOptions *)options, FSItemTypeSymlink);
		test_set_metadata((FSTaskOptions *)options, FSItemTypeFile);
		test_set_metadata((FSTaskOptions *)options, FSItemTypeDirectory);
#if ZFS_FSKIT_HANDLERS
		test_append_writeback((FSTaskOptions *)options);
#endif
		test_set_metadata_readonly((FSTaskOptions *)options);
		test_statistics();
		assert(rmdir(dir) == 0);
		test_links((FSTaskOptions *)options);
		test_filenames((FSTaskOptions *)options);
		test_rename_over_reclaim((FSTaskOptions *)options);
#if ZFS_FSKIT_HANDLERS
		if (@available(macOS 27.0, *)) {
			test_handler_rename((FSTaskOptions *)options, FSItemTypeFile);
			test_handler_rename((FSTaskOptions *)options, FSItemTypeDirectory);
			test_handler_rename((FSTaskOptions *)options, FSItemTypeSymlink);
		}
#endif
		test_directory_remainder((FSTaskOptions *)options);
		test_parallel_writes((FSTaskOptions *)options);
		test_parallel_metadata((FSTaskOptions *)options);
		test_cached_attributes_disconnect((FSTaskOptions *)options);
		test_disconnect((FSTaskOptions *)options);
		puts("FSKit frontend callbacks passed");
	}
	return (0);
}

static struct fixture_xattr *
fixture_xattr_named(zfs_fskit_remote_t *remote, const char *name)
{
	if (strcmp(name, ZFS_FSKIT_PROVENANCE) == 0) {
		assert(remote->supports_provenance);
		return (&remote->provenance);
	}
	if (strcmp(name, "com.apple.FinderInfo") == 0)
		return (&remote->finder_info);
	return (NULL);
}

int
zfs_fskit_remote_macl_probe(zfs_fskit_remote_t *remote, uint64_t object,
    uint64_t parent, const char *name)
{
	if (object == root_object) {
		assert(parent == 0 && name == NULL);
	} else {
		assert(object == child_object && parent == root_object && name != NULL);
		assert(strcmp(name, remote->name) == 0);
	}
	remote->macl_probe_count++;
	return (remote->macl_probe_error);
}

int
zfs_fskit_remote_getxattr(zfs_fskit_remote_t *remote, uint64_t object,
    const char *name, void *value, size_t *length)
{
	assert(strcmp(name, ZFS_FSKIT_MACL) != 0);
	remote_getxattr_count++;
	if (remote->parallel_metadata != NULL)
		return (fixture_parallel_xattr(remote->parallel_metadata,
		    object, true, name, value, length));
	assert(object == child_object);
	struct fixture_xattr *attr = fixture_xattr_named(remote, name);
	if (attr != NULL) {
		if (!attr->present)
			return (ENOATTR);
		size_t capacity = *length;
		*length = attr->length;
		if (value == NULL)
			return (0);
		if (capacity < *length)
			return (ERANGE);
		memcpy(value, attr->bytes, *length);
		return (0);
	}
	if (strcmp(name, "com.apple.metadata:_kMDItemUserTags") != 0)
		return (ENOATTR);
	size_t capacity = *length;
	*length = remote->xattr_size;
	if (capacity < *length)
		return (ERANGE);
	memset(value, 0x7f, *length);
	return (0);
}

int
zfs_fskit_remote_listxattr(zfs_fskit_remote_t *remote, uint64_t object,
    void *value, size_t *length)
{
	remote_listxattr_count++;
	if (remote->parallel_metadata != NULL)
		return (fixture_parallel_xattr(remote->parallel_metadata,
		    object, false, NULL, value, length));
	if (object == root_object) {
		*length = 0;
		return (0);
	}
	assert(object == child_object);
	const char tag[] = "com.apple.metadata:_kMDItemUserTags";
	const char provenance[] = ZFS_FSKIT_PROVENANCE;
	const char finder[] = "com.apple.FinderInfo";
	const char macl[] = ZFS_FSKIT_MACL;
	enum { otherCount = 5, otherLength = 112 };
	size_t capacity = *length;
	*length = sizeof (tag) + sizeof (macl) + otherCount * (otherLength + 1) +
	    (remote->provenance.present ? sizeof (provenance) : 0) +
	    (remote->finder_info.present ? sizeof (finder) : 0);
	if (capacity < *length)
		return (ERANGE);
	memcpy(value, tag, sizeof (tag));
	char *entry = (char *)value + sizeof (tag);
	if (remote->provenance.present) {
		memcpy(entry, provenance, sizeof (provenance));
		entry += sizeof (provenance);
	}
	if (remote->finder_info.present) {
		memcpy(entry, finder, sizeof (finder));
		entry += sizeof (finder);
	}
	memcpy(entry, macl, sizeof (macl));
	entry += sizeof (macl);
	for (unsigned i = 0; i < otherCount; i++, entry += otherLength + 1) {
		memset(entry, 'a' + i, otherLength);
		entry[otherLength] = '\0';
	}
	return (0);
}

int zfs_fskit_remote_setxattr(zfs_fskit_remote_t *r, uint64_t obj,
    const char *name, const void *val, size_t len, uint32_t flags)
{
	assert(strcmp(name, ZFS_FSKIT_MACL) != 0);
	if (r->parallel_metadata != NULL)
		return (fixture_parallel_setxattr(r->parallel_metadata, obj,
		    name, val, len, flags));
	struct fixture_xattr *attr = fixture_xattr_named(r, name);
	if (attr == NULL)
		return (ENOTSUP);
	assert(obj == child_object && len <= sizeof (attr->bytes));
	if (flags == ZFS_FSKIT_XATTR_CREATE && attr->present)
		return (EEXIST);
	if (flags == ZFS_FSKIT_XATTR_REPLACE && !attr->present)
		return (ENOATTR);
	if (len != 0)
		memcpy(attr->bytes, val, len);
	attr->length = len;
	attr->present = true;
	return (0);
}
int zfs_fskit_remote_removexattr(zfs_fskit_remote_t *r, uint64_t obj,
    const char *name)
{
	assert(strcmp(name, ZFS_FSKIT_MACL) != 0);
	if (r->parallel_metadata != NULL)
		return (ENOTSUP);
	struct fixture_xattr *attr = fixture_xattr_named(r, name);
	if (attr == NULL)
		return (ENOTSUP);
	assert(obj == child_object);
	if (!attr->present)
		return (ENOATTR);
	attr->present = false;
	return (0);
}
