// SPDX-License-Identifier: CDDL-1.0
#define FSKIT_NO_POSIX_WRAPPER
#include <errno.h>
#include <fcntl.h>
#include <sys/param.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include "fskit_client.h"
#include "fskit_rpc.h"

struct zfs_fskit_remote {
	int fd;
	bool read_only, provenance;
	atomic_bool failed;
	pthread_mutex_t send_lock, reply_lock;
	pthread_cond_t turn;
	uint64_t sent, received;
};

/* Only serialize requested fields, including when a caller leaves the
 * other members or trailing padding uninitialized. */
static void
metadata_payload(zfs_fskit_metadata_t *payload,
    const zfs_fskit_metadata_t *change)
{
	memset(payload, 0, sizeof (*payload));
	if (change == NULL)
		return;
	payload->fields = change->fields;
	if (change->fields & ZFS_FSKIT_META_MODE)
		payload->mode = change->mode;
	if (change->fields & ZFS_FSKIT_META_ATIME)
		payload->atime = change->atime;
	if (change->fields & ZFS_FSKIT_META_MTIME)
		payload->mtime = change->mtime;
	if (change->fields & ZFS_FSKIT_META_BTIME)
		payload->btime = change->btime;
	if (change->fields & ZFS_FSKIT_META_FLAGS)
		payload->flags = change->flags;
	if (change->fields & ZFS_FSKIT_META_UID)
		payload->uid = change->uid;
	if (change->fields & ZFS_FSKIT_META_GID)
		payload->gid = change->gid;
}

/* A mismatched reply cannot confirm a change or supply cached attributes. */
static bool
metadata_matches(uint64_t obj, const zfs_fskit_metadata_t *change,
    const zfs_item_attrs_t *attr)
{
	return (attr->obj_id == obj &&
	    (!(change->fields & ZFS_FSKIT_META_UID) || attr->uid == change->uid) &&
	    (!(change->fields & ZFS_FSKIT_META_GID) || attr->gid == change->gid) &&
	    (!(change->fields & ZFS_FSKIT_META_MODE) ||
	    (attr->mode & ALLPERMS) == change->mode) &&
	    (!(change->fields & ZFS_FSKIT_META_FLAGS) ||
	    (attr->flags & ZFS_FSKIT_WRITABLE_FLAGS) == change->flags) &&
	    (!(change->fields & ZFS_FSKIT_META_BTIME) ||
	    (attr->btime.tv_sec == change->btime.tv_sec &&
	    attr->btime.tv_nsec == change->btime.tv_nsec)) &&
	    (!(change->fields & ZFS_FSKIT_META_MTIME) ||
	    (attr->mtime.tv_sec == change->mtime.tv_sec &&
	    attr->mtime.tv_nsec == change->mtime.tv_nsec)) &&
	    (!(change->fields & ZFS_FSKIT_META_ATIME) ||
	    (attr->atime.tv_sec == change->atime.tv_sec &&
	    attr->atime.tv_nsec == change->atime.tv_nsec)));
}

/* A single authenticated stream, ordered in each direction. The caller
 * pins the mount until exchange returns. Never take send_lock to receive:
 * another writer may already be filling the socket with the next payload.
 * A framing failure poisons both directions, without ever reusing the fd. */
static int
exchange(zfs_fskit_remote_t *r, fsr_request_t *q, fsr_reply_t *p,
    const void *src, void *dst)
{
	q->version = FSR_VERSION;
	pthread_mutex_lock(&r->send_lock);
	uint64_t seq = r->sent++;
	int err = fsr_send_frame(r->fd, q, sizeof (*q), src,
	    src ? q->length : 0);
	if (err) {
		atomic_store(&r->failed, true);
		shutdown(r->fd, SHUT_RDWR);
	}
	pthread_mutex_unlock(&r->send_lock);

	pthread_mutex_lock(&r->reply_lock);
	while (seq != r->received)
		pthread_cond_wait(&r->turn, &r->reply_lock);
	if (!err)
		err = fsr_recv(r->fd, p, sizeof (*p));
	if (!err && (p->version != FSR_VERSION || p->error > ELAST ||
	    ((dst || q->op == FSR_WRITE || q->op == FSR_WRITE_STREAM) &&
	    p->value[0] > q->length)))
		err = EPROTO;
	/* Validate both lengths before consuming bytes or releasing the
	 * next reader. A bad frame must never desynchronize the stream. */
	if (!err && (q->op == FSR_GETXATTR || q->op == FSR_LISTXATTR) &&
	    (p->value[1] > zfs_fskit_xattr_limit(q->op == FSR_GETXATTR ?
	    q->name : NULL) ||
	    p->value[0] != (p->error || !dst ? 0 : p->value[1])))
		err = EPROTO;
	if (!err && !p->error && (q->op == FSR_LOOKUP || q->op == FSR_RENAME) &&
	    !fsr_name_matches(q->op == FSR_LOOKUP ? q->name : q->other,
	    p->dirent.name))
		err = EPROTO;
	if (!err && !p->error && q->op == FSR_SET_METADATA &&
	    !metadata_matches(q->obj, src, &p->attr))
		err = EPROTO;
	if (!err && !p->error && (q->op == FSR_CREATE || q->op == FSR_SYMLINK)) {
		uint32_t kind = q->op == FSR_SYMLINK ? S_IFLNK : (q->flags & S_IFMT);
		if (!p->value[0] || p->attr.parent_id != q->obj ||
		    (p->attr.mode & S_IFMT) != kind ||
		    (kind != S_IFDIR && (p->attr.mode & S_ISGID)) ||
		    (q->op == FSR_CREATE &&
		    ((p->attr.mode ^ q->flags) & (0777 | S_ISUID | S_ISVTX))) ||
		    !metadata_matches(p->value[0], src, &p->attr))
			err = EPROTO;
	}
	if (!err && !p->error && q->op == FSR_GETATTR &&
	    p->attr.obj_id != q->obj)
		err = EPROTO;
	/* A MACL probe can only report a miss, fallback or a real error. */
	if (!err && q->op == FSR_MACL_PROBE && (!p->error ||
	    p->value[0] || p->value[1] || p->value[2] || p->value[3]))
		err = EPROTO;
	if (!err && q->op == FSR_RECLAIM && p->value[0] &&
	    (p->value[0] != 1 || !p->error || p->error == ENOENT ||
	    p->error == ESTALE))
		err = EPROTO;
	if (!err && q->op == FSR_READDIR_BATCH)
		err = fsr_readdir_check_reply(q, p);
	if (!err && !p->error && dst)
		err = fsr_recv(r->fd, dst, p->value[0]);
	if (!err && !p->error && q->op == FSR_READDIR_BATCH)
		err = fsr_readdir_unpack(q, p, dst);
	if (err) {
		atomic_store(&r->failed, true);
		shutdown(r->fd, SHUT_RDWR);
		/* No acknowledged bytes may be inferred from a partial reply. */
		memset(p, 0, sizeof (*p));
	}
	r->received++;
	pthread_cond_broadcast(&r->turn);
	pthread_mutex_unlock(&r->reply_lock);
	return (err ? err : (int)p->error);
}

/* A known transport failure also ends the lifetime of cached answers.
 * A filesystem errno delivered in a complete frame does not. */
bool
zfs_fskit_remote_failed(const zfs_fskit_remote_t *r)
{
	return (atomic_load(&r->failed));
}

bool
zfs_fskit_remote_provenance(const zfs_fskit_remote_t *r)
{
	return (r->provenance);
}

bool
zfs_fskit_remote_readonly(const zfs_fskit_remote_t *r)
{
	return (r->read_only);
}

void
zfs_fskit_remote_close(zfs_fskit_remote_t *r)
{
	if (r) {
		if (r->fd >= 0)
			close(r->fd);
		pthread_cond_destroy(&r->turn);
		pthread_mutex_destroy(&r->reply_lock);
		pthread_mutex_destroy(&r->send_lock);
		free(r);
	}
}

static int
begin(const char *pool, uint64_t *guid, zfs_fskit_remote_t **out, bool *read_only,
    uint32_t flags)
{
	fsr_request_t q = { .op = out ? FSR_OPEN : FSR_PROBE, .value = *guid,
	    .flags = flags };
	fsr_reply_t p;
	struct sockaddr_un un;
	if (strlcpy(q.name, pool, sizeof (q.name)) >= sizeof (q.name))
		return (ENAMETOOLONG);
	int err = fsr_address(&un);
	if (err)
		return (err);
	zfs_fskit_remote_t *r = calloc(1, sizeof (*r));
	if (!r)
		return (ENOMEM);
	atomic_init(&r->failed, false);
	err = pthread_mutex_init(&r->send_lock, NULL);
	if (!err) {
		err = pthread_mutex_init(&r->reply_lock, NULL);
		if (!err) {
			err = pthread_cond_init(&r->turn, NULL);
			if (err)
				pthread_mutex_destroy(&r->reply_lock);
		}
		if (err)
			pthread_mutex_destroy(&r->send_lock);
	}
	if (err) {
		free(r);
		return (err);
	}
	r->fd = socket(AF_UNIX, SOCK_STREAM, 0);
	if (r->fd < 0 || fcntl(r->fd, F_SETFD, FD_CLOEXEC) < 0 ||
	    connect(r->fd, (struct sockaddr *)&un, sizeof (un)))
		err = errno;
	if (!err)
		err = fsr_check_peer(r->fd);
	if (!err)
		err = exchange(r, &q, &p, NULL, NULL);
	if (!err && (p.value[1] > 1 || p.value[2] > 1 || (!out && p.value[2]) ||
	    p.value[3] != flags))
		err = EPROTO;
	if (!err && (!p.value[0] || (out && *guid != p.value[0])))
		err = ESTALE;
	if (!err && out)
		err = fsr_set_volume_timeouts(r->fd);
	if (!err) {
		*guid = p.value[0];
		r->read_only = p.value[1] != 0;
		r->provenance = p.value[2] != 0;
		if (read_only)
			*read_only = r->read_only;
	}
	if (out && !err)
		*out = r;
	else
		zfs_fskit_remote_close(r);
	return (err);
}

int
zfs_fskit_remote_probe(const char *pool, uint64_t *guid)
{
	*guid = 0;
	return (begin(pool, guid, NULL, NULL, 0));
}

int
zfs_fskit_remote_probe_access(const char *pool, uint64_t *guid, bool *read_only)
{
	*guid = 0;
	*read_only = true;
	return (begin(pool, guid, NULL, read_only, 0));
}

int
zfs_fskit_remote_open(const char *pool, uint64_t guid, zfs_fskit_remote_t **out)
{
	*out = NULL;
	return (begin(pool, &guid, out, NULL, 0));
}

int
zfs_fskit_remote_open_mount(const char *pool, uint64_t guid,
    zfs_fskit_remote_t **out)
{
	*out = NULL;
	return (begin(pool, &guid, out, NULL, FSR_OPEN_SYNC_MUTATIONS));
}

static int
request(zfs_fskit_remote_t *r, fsr_request_t q, const char *name,
    const char *other, fsr_reply_t *p)
{
	fsr_reply_t discarded;
	if ((name && strlcpy(q.name, name, sizeof (q.name)) >= sizeof (q.name)) ||
	    (other && strlcpy(q.other, other, sizeof (q.other)) >= sizeof (q.other)))
		return (ENAMETOOLONG);
	return (exchange(r, &q, p ? p : &discarded, NULL, NULL));
}

int
zfs_fskit_remote_macl_probe(zfs_fskit_remote_t *r, uint64_t object,
    uint64_t parent, const char *name)
{
	if ((parent == 0) != (name == NULL) || (name && !*name))
		return (EINVAL);
	fsr_request_t q = { .op = FSR_MACL_PROBE, .obj = object, .value = parent };
	return (request(r, q, name, NULL, NULL));
}

int
zfs_fskit_remote_root_obj(zfs_fskit_remote_t *r, uint64_t *obj)
{
	fsr_reply_t p;
	int err = request(r, (fsr_request_t){ .op = FSR_ROOT }, NULL, NULL, &p);
	if (!err)
		*obj = p.value[0];
	return (err);
}

int
zfs_fskit_remote_statfs(zfs_fskit_remote_t *r, uint64_t *avail, uint64_t *used,
    uint64_t *freeobjs, uint64_t *objects)
{
	fsr_reply_t p;
	int err = request(r, (fsr_request_t){ .op = FSR_STATFS }, NULL, NULL, &p);
	if (!err) {
		*avail = p.value[0];
		*used = p.value[1];
		*freeobjs = p.value[2];
		*objects = p.value[3];
	}
	return (err);
}

int
zfs_fskit_remote_getattr(zfs_fskit_remote_t *r, uint64_t obj, zfs_item_attrs_t *a)
{
	fsr_reply_t p;
	fsr_request_t q = { .op = FSR_GETATTR, .obj = obj };
	int err = request(r, q, NULL, NULL, &p);
	if (!err)
		*a = p.attr;
	return (err);
}

int
zfs_fskit_remote_lookup(zfs_fskit_remote_t *r, uint64_t dir, const char *name,
    uint64_t *obj)
{
	zfs_item_attrs_t attr;
	bool absent;
	return (zfs_fskit_remote_lookup_attrs(r, dir, name, obj, &attr,
	    &absent));
}

int
zfs_fskit_remote_lookup_attrs(zfs_fskit_remote_t *r, uint64_t dir,
    const char *name, uint64_t *obj, zfs_item_attrs_t *attr, bool *absent)
{
	char stored[ZFS_FSKIT_NAME_SIZE];
	return (zfs_fskit_remote_lookup_resolved(r, dir, name, obj, attr,
	    absent, stored, NULL));
}

int
zfs_fskit_remote_lookup_resolved(zfs_fskit_remote_t *r, uint64_t dir,
    const char *name, uint64_t *obj, zfs_item_attrs_t *attr, bool *absent,
    char *resolved, zfs_fskit_companion_t *sidecar)
{
	fsr_reply_t p = {0};
	fsr_request_t q = { .op = FSR_LOOKUP, .obj = dir,
	    .flags = sidecar ? FSR_LOOKUP_SIDECAR : 0 };
	*absent = false;
	memset(attr, 0, sizeof (*attr));
	int err = request(r, q, name, NULL, &p);
	if (err) {
		/* Only a failed directory search is a cacheable miss. */
		*absent = err == ENOENT && p.value[1] == 1;
		return (err);
	}
	if (!p.value[0] || p.value[1] ||
	    p.value[2] > ZFS_FSKIT_COMPANION_PROVENANCE ||
	    (p.attr.obj_id && p.attr.obj_id != p.value[0]))
		return (EPROTO);
	(void) strlcpy(resolved, p.dirent.name, ZFS_FSKIT_NAME_SIZE);
	if (sidecar)
		*sidecar = (zfs_fskit_companion_t)p.value[2];
	*obj = p.value[0];
	*attr = p.attr;
	return (0);
}

int
zfs_fskit_remote_readdir_next(zfs_fskit_remote_t *r, uint64_t dir, uint64_t cookie,
    zfs_dirent_t *ent, zfs_item_attrs_t *a)
{
	fsr_reply_t p;
	fsr_request_t q = { .op = FSR_READDIR, .obj = dir, .value = cookie };
	int err = request(r, q, NULL, NULL, &p);
	if (!err) {
		if (!memchr(p.dirent.name, 0, sizeof (p.dirent.name)))
			return (EPROTO);
		*ent = p.dirent;
		if (a)
			*a = p.attr;
	}
	return (err);
}

int
zfs_fskit_remote_readdir_batch(zfs_fskit_remote_t *r, uint64_t dir,
    uint64_t cookie, bool with_attrs, zfs_readdir_entry_t *entries,
    size_t capacity, size_t *count)
{
	*count = 0;
	if (capacity == 0 || capacity > FSR_MAX_IO / sizeof (*entries))
		return (EINVAL);
	fsr_request_t q = { .op = FSR_READDIR_BATCH, .obj = dir, .value = cookie,
	    .length = capacity * sizeof (*entries),
	    .flags = with_attrs ? FSR_READDIR_ATTRS : 0 };
	fsr_reply_t p;
	int err = exchange(r, &q, &p, NULL, entries);
	if (!err)
		*count = p.value[1];
	return (err);
}

int
zfs_fskit_remote_create(zfs_fskit_remote_t *r, uint64_t dir, const char *name,
    uint32_t mode, uint32_t uid, uint32_t gid, uint64_t *obj)
{
	zfs_item_attrs_t attrs;
	return (zfs_fskit_remote_create_attrs(r, dir, name, mode, uid, gid,
	    NULL, obj, &attrs));
}

int
zfs_fskit_remote_create_attrs(zfs_fskit_remote_t *r, uint64_t dir, const char *name,
    uint32_t mode, uint32_t uid, uint32_t gid, const zfs_fskit_metadata_t *initial,
    uint64_t *obj, zfs_item_attrs_t *attrs)
{
	/* Legacy positional IDs never select the actual owner. Explicit
	 * requests in the metadata are checked against the socket peer. */
	(void) uid;
	(void) gid;
	fsr_reply_t p;
	zfs_fskit_metadata_t payload;
	metadata_payload(&payload, initial);
	fsr_request_t q = { .op = FSR_CREATE, .obj = dir, .flags = mode,
	    .length = sizeof (payload) };
	if (strlcpy(q.name, name, sizeof (q.name)) >= sizeof (q.name))
		return (ENAMETOOLONG);
	int err = exchange(r, &q, &p, &payload, NULL);
	if (!err) {
		*obj = p.value[0];
		*attrs = p.attr;
	}
	return (err);
}

int
zfs_fskit_remote_symlink(zfs_fskit_remote_t *r, uint64_t dir, const char *name,
    const char *target, uint32_t uid, uint32_t gid, uint64_t *obj)
{
	zfs_item_attrs_t attrs;
	return (zfs_fskit_remote_symlink_attrs(r, dir, name, target, uid, gid,
	    NULL, obj, &attrs));
}

int
zfs_fskit_remote_symlink_attrs(zfs_fskit_remote_t *r, uint64_t dir, const char *name,
    const char *target, uint32_t uid, uint32_t gid, const zfs_fskit_metadata_t *initial,
    uint64_t *obj, zfs_item_attrs_t *attrs)
{
	(void) uid;
	(void) gid;
	size_t len = strnlen(target, FSR_MAX_LINK);
	if (len == FSR_MAX_LINK)
		return (ENAMETOOLONG);
	struct {
		zfs_fskit_metadata_t initial;
		char target[FSR_MAX_LINK];
	} payload;
	metadata_payload(&payload.initial, initial);
	memcpy(payload.target, target, len + 1);
	fsr_request_t q = { .op = FSR_SYMLINK, .obj = dir,
	    .length = sizeof (payload.initial) + len + 1 };
	if (strlcpy(q.name, name, sizeof (q.name)) >= sizeof (q.name))
		return (ENAMETOOLONG);
	fsr_reply_t p;
	int err = exchange(r, &q, &p, &payload, NULL);
	if (!err) {
		*obj = p.value[0];
		*attrs = p.attr;
	}
	return (err);
}

int
zfs_fskit_remote_readlink(zfs_fskit_remote_t *r, uint64_t obj, char *target,
    size_t capacity)
{
	if (!capacity)
		return (ERANGE);
	fsr_request_t q = { .op = FSR_READLINK, .obj = obj,
	    .length = capacity < FSR_MAX_LINK ? capacity : FSR_MAX_LINK };
	fsr_reply_t p;
	int err = exchange(r, &q, &p, NULL, target);
	if (!err && (!p.value[0] || target[p.value[0] - 1]))
		return (EPROTO);
	return (err);
}

int
zfs_fskit_remote_link(zfs_fskit_remote_t *r, uint64_t obj, uint64_t dir,
    const char *name)
{
	fsr_request_t q = { .op = FSR_LINK, .obj = obj, .value = dir };
	return (request(r, q, name, NULL, NULL));
}

static int
transfer(zfs_fskit_remote_t *r, uint64_t obj, off_t off, size_t length,
    const char *src, char *dst, size_t *actual)
{
	*actual = 0;
	if (off < 0 || length > (uint64_t)(INT64_MAX - off))
		return (EINVAL);
	const size_t limit = src ? FSR_MAX_WRITE_STREAM : FSR_MAX_IO;
	while (*actual < length) {
		size_t n = length - *actual;
		fsr_request_t q = { .op = FSR_READ,
		    .obj = obj, .value = off + *actual,
		    .length = n > limit ? limit : n };
		if (src)
			q.op = q.length > FSR_MAX_WRITE ? FSR_WRITE_STREAM : FSR_WRITE;
		fsr_reply_t p;
		int err = exchange(r, &q, &p, src ? src + *actual : NULL,
		    dst ? dst + *actual : NULL);
		/* A commit can succeed before a synchronous flush fails.
		 * Preserve the confirmed count AND the error. Never retry. */
		if (!err || src)
			*actual += p.value[0];
		if (err)
			return (err);
		if (p.value[0] < q.length)
			break;
	}
	return (0);
}

int
zfs_fskit_remote_read(zfs_fskit_remote_t *r, uint64_t obj, off_t off, size_t len,
    void *buf, size_t *actual)
{
	return (transfer(r, obj, off, len, NULL, buf, actual));
}

int
zfs_fskit_remote_write(zfs_fskit_remote_t *r, uint64_t obj, off_t off, size_t len,
    const void *buf, size_t *actual)
{
	return (transfer(r, obj, off, len, buf, NULL, actual));
}

int
zfs_fskit_remote_truncate(zfs_fskit_remote_t *r, uint64_t obj, uint64_t size)
{
	fsr_request_t q = { .op = FSR_TRUNCATE, .obj = obj, .value = size };
	return (request(r, q, NULL, NULL, NULL));
}

int
zfs_fskit_remote_set_metadata(zfs_fskit_remote_t *r, uint64_t obj,
    const zfs_fskit_metadata_t *change, zfs_item_attrs_t *attrs)
{
	fsr_request_t q = { .op = FSR_SET_METADATA, .obj = obj,
	    .length = sizeof (*change) };
	fsr_reply_t p;
	zfs_fskit_metadata_t payload;
	metadata_payload(&payload, change);
	int err = exchange(r, &q, &p, &payload, NULL);
	if (!err)
		*attrs = p.attr;
	return (err);
}

int
zfs_fskit_remote_truncate_getattr(zfs_fskit_remote_t *r, uint64_t obj,
    uint64_t size, zfs_item_attrs_t *attrs, bool *consumed)
{
	*consumed = false;
	fsr_request_t q = { .op = FSR_TRUNCATE_GETATTR, .obj = obj, .value = size };
	fsr_reply_t p;
	int err = request(r, q, NULL, NULL, &p);
	if (p.version != FSR_VERSION)
		return (err);
	if (p.value[0] > 1)
		return (EPROTO);
	if (!err) {
		if (p.attr.obj_id != obj ||
		    (p.value[0] != 0) != S_ISREG(p.attr.mode) ||
		    (p.value[0] && p.attr.size != size))
			return (EPROTO);
		*attrs = p.attr;
	}
	*consumed = p.value[0] != 0;
	return (err);
}

int
zfs_fskit_remote_remove(zfs_fskit_remote_t *r, uint64_t dir,
    const char *name, uint64_t expected)
{
	fsr_request_t q = { .op = FSR_UNLINK, .obj = dir, .value = expected,
	    .flags = FSR_UNLINK_BY_HANDLE };
	return (request(r, q, name, NULL, NULL));
}

int
zfs_fskit_remote_unlink(zfs_fskit_remote_t *r, uint64_t dir, const char *name,
    uint64_t expected, bool is_dir)
{
	fsr_request_t q = { .op = FSR_UNLINK, .obj = dir, .value = expected,
	    .flags = is_dir };
	return (request(r, q, name, NULL, NULL));
}

int
zfs_fskit_remote_rename(zfs_fskit_remote_t *r, uint64_t dir, const char *name,
    uint64_t obj, uint64_t target, const char *other, uint64_t expected, bool replace)
{
	char stored[ZFS_FSKIT_NAME_SIZE];
	return (zfs_fskit_remote_rename_resolved(r, dir, name, obj, target,
	    other, expected, replace, stored));
}

int
zfs_fskit_remote_rename_resolved(zfs_fskit_remote_t *r, uint64_t dir,
    const char *name, uint64_t obj, uint64_t target, const char *other,
    uint64_t expected, bool replace, char *resolved)
{
	fsr_request_t q = { .op = FSR_RENAME, .obj = dir, .value = obj,
	    .target = target, .expected = expected, .flags = replace };
	fsr_reply_t p;
	int err = request(r, q, name, other, &p);
	if (err == 0)
		(void) strlcpy(resolved, p.dirent.name, ZFS_FSKIT_NAME_SIZE);
	return (err);
}

int
zfs_fskit_remote_reclaim(zfs_fskit_remote_t *r, uint64_t obj)
{
	bool retained;
	return (zfs_fskit_remote_reclaim_status(r, obj, &retained));
}

int
zfs_fskit_remote_reclaim_status(zfs_fskit_remote_t *r, uint64_t obj,
    bool *retained)
{
	fsr_request_t q = { .op = FSR_RECLAIM, .obj = obj };
	fsr_reply_t p = {0};
	int err = request(r, q, NULL, NULL, &p);
	*retained = p.value[0] == 1 && !zfs_fskit_remote_failed(r);
	return (err);
}

int
zfs_fskit_remote_sync(zfs_fskit_remote_t *r)
{
	return (request(r, (fsr_request_t){ .op = FSR_SYNC }, NULL, NULL, NULL));
}

static int
remote_xattr(zfs_fskit_remote_t *r, uint64_t obj, const char *name,
    void *buf, size_t *size)
{
	const size_t limit = zfs_fskit_xattr_limit(name);
	fsr_request_t q = { .op = name ? FSR_GETXATTR : FSR_LISTXATTR,
	    .obj = obj, .length = buf ? MIN(*size, limit) : 0,
	    .flags = buf == NULL };
	if (name && strlcpy(q.name, name, sizeof (q.name)) >= sizeof (q.name))
		return (ENAMETOOLONG);
	fsr_reply_t p;
	int err = exchange(r, &q, &p, NULL, buf);
	if (!err || err == ERANGE)
		*size = p.value[1];
	return (err);
}

int
zfs_fskit_remote_getxattr(zfs_fskit_remote_t *r, uint64_t obj,
    const char *name, void *value, size_t *size)
{
	return (remote_xattr(r, obj, name, value, size));
}

int
zfs_fskit_remote_listxattr(zfs_fskit_remote_t *r, uint64_t obj,
    void *names, size_t *size)
{
	return (remote_xattr(r, obj, NULL, names, size));
}

int
zfs_fskit_remote_setxattr(zfs_fskit_remote_t *r, uint64_t obj,
    const char *name, const void *value, size_t size, uint32_t flags)
{
	if (size > zfs_fskit_xattr_limit(name))
		return (E2BIG);
	if (size && !value)
		return (EINVAL);
	fsr_request_t q = { .op = FSR_SETXATTR, .obj = obj,
	    .length = size, .flags = flags };
	if (strlcpy(q.name, name, sizeof (q.name)) >= sizeof (q.name))
		return (ENAMETOOLONG);
	fsr_reply_t p;
	return (exchange(r, &q, &p, value, NULL));
}

int
zfs_fskit_remote_removexattr(zfs_fskit_remote_t *r, uint64_t obj, const char *name)
{
	fsr_request_t q = { .op = FSR_REMOVEXATTR, .obj = obj };
	return (request(r, q, name, NULL, NULL));
}
