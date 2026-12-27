// SPDX-License-Identifier: CDDL-1.0
/*
 * Foreground, unprivileged service for a single mirror or RAIDZ pool.
 * A same-user control request can inspect the live pool or start a scrub.
 * The mount socket cannot import, rename, replace, export, run arbitrary
 * ioctls or choose host-side paths.
 */
#define FSKIT_NO_POSIX_WRAPPER
#include <sys/zfs_context.h>
#include <sys/avl.h>
#include <sys/stat.h>
#include <sys/socket.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <pthread.h>
#include <dispatch/dispatch.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <zfs_namecheck.h>
#include "fskit_pool.h"
#include "fskit_disks.h"
#include "fskit_endpoint.h"
#include "fskit_rpc.h"
#include "RuntimeProbe.h"
#include "fskit_extension_peer.h"
#include "fskit_macl_probe.h"

static volatile sig_atomic_t stopping;
static bool read_only;
static const int *disk_fds;
static bool export_unconfirmed;

#define	POOL_EXPORT_CHECK_NS	NSEC_PER_SEC

static int
export_pool(const char *pool, int64_t check_interval)
{
	dispatch_semaphore_t finished = dispatch_semaphore_create(0);
	dispatch_group_t watchdog = dispatch_group_create();
	dispatch_group_async(watchdog,
	    dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		while (dispatch_semaphore_wait(finished,
		    dispatch_time(DISPATCH_TIME_NOW, check_interval)) != 0) {
			if (!fskit_pool_export_suspended(pool))
				continue;
			/* Let an early export refusal complete normally. A pool
			 * suspended during final TXG work has no in-process resume. */
			if (dispatch_semaphore_wait(finished,
			    dispatch_time(DISPATCH_TIME_NOW, check_interval)) == 0)
				break;
			const char message[] =
			    "Pool suspended during export. Clean export unconfirmed.\n";
			(void) write(STDERR_FILENO, message, sizeof (message) - 1);
			_exit(EXIT_FAILURE);
		}
	});

	int error = fskit_pool_export(pool);
	dispatch_semaphore_signal(finished);
	dispatch_group_wait(watchdog, DISPATCH_TIME_FOREVER);
	dispatch_release(watchdog);
	dispatch_release(finished);
	if (error != 0) {
		export_unconfirmed = true;
		fprintf(stderr, "Pool export failed: %s (%d). Clean export "
		    "unconfirmed.\n", error == ESHUTDOWN ? "pool suspended" :
		    strerror(error), error);
	}
	return (error);
}

static void
terminate_service(int signo)
{
	(void) signo;
	stopping = 1;
}

/* Object numbers are not capabilities. Only accept objects already returned
 * by root, lookup or create in the current connection. Never let an RPC
 * identify a ZAP or an arbitrary internal DMU object by guessing its ID. */
struct handle {
	avl_node_t node;
	uint64_t id;
	bool directory;
	bool may_be_unlinked;
};

static int
compare_handles(const void *a, const void *b)
{
	const struct handle *left = a, *right = b;
	return (TREE_CMP(left->id, right->id));
}

static struct handle *
find_handle(avl_tree_t *handles, uint64_t obj, avl_index_t *where)
{
	struct handle key = { .id = obj };
	return (avl_find(handles, &key, where));
}

/* Creation supplies reserved storage and the type validated by the backend. */
static int
remember(const char *pool, avl_tree_t *handles, uint64_t obj,
    struct handle *h, uint32_t mode, zfs_item_attrs_t *snapshot)
{
	avl_index_t where;
	if (find_handle(handles, obj, &where)) {
		free(h);
		return (0);
	}
	bool may_be_unlinked = false;
	if (!h) {
		zfs_item_attrs_t attr;
		int err = zfs_fskit_getattr(pool, obj, &attr);
		if (err)
			return (err);
		h = malloc(sizeof (*h));
		if (!h)
			return (ENOMEM);
		mode = attr.mode;
		may_be_unlinked = attr.nlink == 0;
		/* Preserve the attributes we already paid to read. A known
		 * handle deliberately returns no snapshot, not stale data. */
		*snapshot = attr;
	}
	struct handle entry = {
		.id = obj,
		.directory = S_ISDIR(mode),
		.may_be_unlinked = may_be_unlinked,
	};
	*h = entry;
	avl_insert(handles, h, where);
	return (0);
}

static int
reclaim_handle(const char *pool, const struct handle *h, bool *retained)
{
	zfs_item_attrs_t attr;
	int err = zfs_fskit_getattr(pool, h->id, &attr);
	/* Reclaim can modify the object even if it later reports an error. */
	if (retained != NULL)
		*retained = err != 0 && err != ENOENT && err != ESTALE;
	if (!err && !read_only && !attr.nlink)
		err = zfs_fskit_reclaim(pool, h->id);
	return (err);
}

/* A macOS program can create an AppleDouble file just to record
 * provenance. That does not make the empty FinderInfo and resource
 * slots authoritative. Recognize only the standard empty layout and
 * never modify the companion. All other layouts keep legacy fallback. */
static bool
provenance_only(const unsigned char *data)
{
	static const unsigned char header[] = {
		0, 5, 0x16, 7, 0, 2, 0, 0, /* AppleDouble v2 */
	};
	static const unsigned char descriptors[] = {
		0, 2,
		0, 0, 0, 9, 0, 0, 0, 50, 0, 0, 0x0e, 0xb0,
		0, 0, 0, 2, 0, 0, 0x0e, 0xe2, 0, 0, 1, 0x1e
	};
	/* One entry at 120. macOS can reserve an empty provenance
	 * slot on FSKit or write the 11-byte value. Check both lengths
	 * and require the entire unused region to be empty. */
	unsigned char size = data[103];
	if (size != 0 && size != 11)
		return (false);
	const unsigned char attributes[] = {
		'A', 'T', 'T', 'R', 0, 0, 0, 0, 0, 0, 0x0e, 0xe2,
		0, 0, 0, 152, 0, 0, 0, size,
		0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1,
		0, 0, 0, 152, 0, 0, 0, size, 0, 0, 21
	};
	static const char key[] = "com.apple.provenance";
	static const char label[] = "This resource fork intentionally left blank   ";
	static const unsigned char empty_map[30] = {
		[2] = 1, [6] = 1, [15] = 30,
		[25] = 28, [27] = 30, [28] = 255, [29] = 255
	};
	static const unsigned char zeros[3810] = {0};
	const unsigned char *fork = data + 3810;
	return (memcmp(data, header, sizeof (header)) == 0 &&
	    memcmp(data + 24, descriptors, sizeof (descriptors)) == 0 &&
	    memcmp(data + 50, zeros, 34) == 0 &&
	    memcmp(data + 84, attributes, sizeof (attributes)) == 0 &&
	    memcmp(data + 131, key, sizeof (key)) == 0 &&
	    memcmp(data + 152 + size, zeros, 3810 - 152 - size) == 0 &&
	    memcmp(fork, empty_map, 16) == 0 &&
	    memcmp(fork + 16, label, sizeof (label)) == 0 &&
	    memcmp(fork + 16 + sizeof (label), zeros, 240 - sizeof (label)) == 0 &&
	    memcmp(fork + 256, empty_map, sizeof (empty_map)) == 0);
}

static int
legacy_companion(const char *pool, uint64_t parent, const char *name,
    uint64_t *fallback)
{
	char companion[ZFS_FSKIT_NAME_SIZE] = "._";
	if (strlcpy(companion + 2, name, sizeof (companion) - 2) >=
	    sizeof (companion) - 2)
		return (0);
	uint64_t obj;
	bool missing = false;
	int error = zfs_fskit_lookup_checked(pool, parent, companion,
	    &obj, &missing);
	if (error)
		return (error == ENOENT && missing ? 0 : error);
	*fallback = ZFS_FSKIT_COMPANION_LEGACY;
	zfs_item_attrs_t attr;
	error = zfs_fskit_getattr(pool, obj, &attr);
	unsigned char data[4096];
	if (error || !S_ISREG(attr.mode) || attr.nlink != 1 ||
	    attr.size != sizeof (data) || attr.uid != geteuid() ||
	    !(attr.mode & S_IRUSR))
		return (error);
	size_t actual = 0;
	error = zfs_fskit_read(pool, obj, 0, sizeof (data), data, &actual);
	if (!error && actual == sizeof (data) && provenance_only(data))
		*fallback = ZFS_FSKIT_COMPANION_PROVENANCE;
	return (error);
}

static int
dispatch_request(const char *pool, avl_tree_t *handles, fsr_request_t *q,
    fsr_reply_t *p, void *data)
{
	if (read_only) {
		switch (q->op) {
		case FSR_ROOT:
		case FSR_GETATTR:
		case FSR_GETXATTR:
		case FSR_MACL_PROBE:
		case FSR_LISTXATTR:
		case FSR_STATFS:
		case FSR_LOOKUP:
		case FSR_READDIR:
		case FSR_READDIR_BATCH:
		case FSR_READ:
		case FSR_READLINK:
		case FSR_RECLAIM:
			break;
		case FSR_SYNC:
			return (0);
		default:
			return (EROFS);
		}
	}
	uint64_t *v = p->value;
	struct handle *h = find_handle(handles, q->obj, NULL);
	bool directory = h && h->directory;
	if (q->op != FSR_ROOT && q->op != FSR_STATFS && q->op != FSR_SYNC &&
	    !h)
		return (ESTALE);
	switch (q->op) {
	case FSR_ROOT:
	case FSR_LOOKUP: {
		if (q->op == FSR_LOOKUP && !directory)
			return (ENOTDIR);
		bool absent = false;
		int err = q->op == FSR_ROOT ? zfs_fskit_root_obj(pool, v) :
		    zfs_fskit_lookup_resolved(pool, q->obj, q->name, v,
		    &absent, p->dirent.name);
		v[1] = absent;
		/* Preserve earlier AppleDouble metadata. A companion is only
		 * a hint for fallback, never an object handle or a file to edit. */
		if (!err && q->op == FSR_LOOKUP && (q->flags & FSR_LOOKUP_SIDECAR) &&
		    strcmp(q->name, ".") && strcmp(q->name, "..") &&
		    strncmp(p->dirent.name, "._", 2))
			err = legacy_companion(pool, q->obj, p->dirent.name, &v[2]);
		return (err ? err : remember(pool, handles, *v, NULL, 0,
		    &p->attr));
	}
	case FSR_CREATE:
	case FSR_SYMLINK: {
		if (!directory)
			return (ENOTDIR);
		zfs_fskit_metadata_t initial;
		memcpy(&initial, data, sizeof (initial));
		struct handle *created = malloc(sizeof (*created));
		if (!created)
			return (ENOMEM);
		uint32_t mode = q->flags;
		int err;
		if (q->op == FSR_SYMLINK) {
			mode = S_IFLNK;
			err = zfs_fskit_symlink_attrs(pool, q->obj, q->name,
			    (const char *)data + sizeof (initial), geteuid(),
			    getegid(), &initial, v, &p->attr);
		} else {
			/* The storage engine's offline fixtures can make set-ID
			 * objects. Never expose that authority through this socket. */
			err = mode & (S_ISUID | S_ISGID) ? ENOTSUP :
			    zfs_fskit_create_attrs(pool, q->obj, q->name,
			    mode, geteuid(), getegid(), &initial, v, &p->attr);
		}
		if (err) {
			free(created);
			return (err);
		}
		return (remember(pool, handles, *v, created, mode, &p->attr));
	}
	case FSR_STATFS:
		return (zfs_fskit_statfs(pool, v, v + 1, v + 2, v + 3));
	case FSR_MACL_PROBE: {
		/* Keep namespace validation, companion and native absence checks
		 * serialized with link, rename, creation, and metadata mutations. */
		if (q->flags || q->target || q->expected || *q->other ||
		    (!q->value && *q->name))
			return (EINVAL);
		if (q->value) {
			struct handle *dir = find_handle(handles, q->value, NULL);
			if (!dir || !dir->directory)
				return (ENOTSUP);
		}
		return (fskit_macl_probe(pool, h->id, q->value, q->name));
	}
	case FSR_GETXATTR:
	case FSR_LISTXATTR: {
		if (q->flags > 1 || (q->flags && q->length))
			return (EINVAL);
		size_t len = q->length;
		void *buf = q->flags ? NULL : data;
		int err = q->op == FSR_GETXATTR ?
		    zfs_fskit_getxattr(pool, q->obj, q->name, buf, &len) :
		    zfs_fskit_listxattr(pool, q->obj, buf, &len);
		if (len > zfs_fskit_xattr_limit(q->op == FSR_GETXATTR ?
		    q->name : NULL))
			return (E2BIG);
		if (!err && buf && len > q->length)
			return (EIO);
		v[0] = !err && buf ? len : 0;
		v[1] = len;
		return (err);
	}
	case FSR_SETXATTR:
		return (zfs_fskit_setxattr(pool, q->obj, q->name, data,
		    q->length, q->flags));
	case FSR_REMOVEXATTR:
		return (zfs_fskit_removexattr(pool, q->obj, q->name));
	case FSR_GETATTR:
		return (zfs_fskit_getattr(pool, q->obj, &p->attr));
	case FSR_READDIR:
		if (!directory)
			return (ENOTDIR);
		return (zfs_fskit_readdir_next(pool, q->obj, q->value,
		    &p->dirent, &p->attr));
	case FSR_READDIR_BATCH: {
		if (!directory)
			return (ENOTDIR);
		size_t count;
		int err = zfs_fskit_readdir_batch(pool, q->obj, q->value,
		    (q->flags & FSR_READDIR_ATTRS) != 0, data,
		    q->length / sizeof (zfs_readdir_entry_t), &count);
		return (err ? err : fsr_readdir_pack(q, p, data, count));
	}
	case FSR_READ:
	case FSR_WRITE: {
		if (directory)
			return (EISDIR);
		if (q->value > INT64_MAX - q->length)
			return (EINVAL);
		size_t actual = 0;
		int err = q->op == FSR_READ ?
		    zfs_fskit_read(pool, q->obj, q->value, q->length, data,
		    &actual) :
		    zfs_fskit_write(pool, q->obj, q->value, q->length, data,
		    &actual);
		if (actual > q->length)
			return (EIO);
		*v = actual;
		return (err);
	}
	case FSR_LINK: {
		struct handle *dir = find_handle(handles, q->value, NULL);
		if (!dir || !dir->directory)
			return (ESTALE);
		return (zfs_fskit_link(pool, q->obj, q->value, q->name));
	}
	case FSR_READLINK: {
		int err = zfs_fskit_readlink(pool, q->obj, data, q->length);
		if (!err) {
			*v = strnlen(data, q->length) + 1;
			if (*v > q->length)
				return (EIO);
		}
		return (err);
	}
	case FSR_SET_METADATA: {
		zfs_fskit_metadata_t change;
		if (q->length != sizeof (change))
			return (EINVAL);
		memcpy(&change, data, sizeof (change));
		return (zfs_fskit_set_metadata(pool, q->obj, &change, &p->attr));
	}
	case FSR_TRUNCATE:
		if (q->value > INT64_MAX)
			return (EFBIG);
		return (zfs_fskit_truncate(pool, q->obj, q->value));
	case FSR_TRUNCATE_GETATTR: {
		bool consumed = false;
		int err = zfs_fskit_truncate_getattr(pool, q->obj, q->value,
		    &p->attr, &consumed);
		*v = consumed;
		return (err);
	}
	case FSR_UNLINK: {
		struct handle *item = find_handle(handles, q->value, NULL);
		if (!directory || !item)
			return (ESTALE);
		if (q->flags > FSR_UNLINK_BY_HANDLE)
			return (EINVAL);
		/* FSKit already supplies the exact item. Preserve typed POSIX
		 * calls and verify the binding again inside the transaction. */
		bool is_dir = q->flags == FSR_UNLINK_BY_HANDLE ?
		    item->directory : q->flags != 0;
		/* Sync can fail after commit. */
		item->may_be_unlinked = true;
		return (zfs_fskit_unlink(pool, q->obj, q->name, q->value,
		    is_dir));
	}
	case FSR_RENAME: {
		struct handle *target = find_handle(handles, q->target, NULL);
		struct handle *replaced = find_handle(handles, q->expected,
		    NULL);
		if (!directory || !target || !target->directory ||
		    !find_handle(handles, q->value, NULL) ||
		    (q->expected && !replaced))
			return (ESTALE);
		if (replaced)
			replaced->may_be_unlinked = true;
		return (zfs_fskit_rename_resolved(pool, q->obj, q->name,
		    q->value, q->target, q->other, q->expected, q->flags != 0,
		    p->dirent.name));
	}
	case FSR_RECLAIM: {
		bool retained = false;
		int err = h->may_be_unlinked ? reclaim_handle(pool, h, &retained) : 0;
		*v = retained;
		if (!retained) {
			avl_remove(handles, h);
			free(h);
		}
		return (err);
	}
	case FSR_SYNC:
		return (zfs_fskit_sync(pool));
	default:
		return (ENOTSUP);
	}
}

static bool
valid_component(const char *s)
{
	return (*s && !strchr(s, '/') && strcmp(s, ".") && strcmp(s, ".."));
}

/* The poll thread owns the namespace and the AVL tree. READ, WRITE,
 * GETATTR and xattr reads may overlap on different objects. While they run the
 * poll thread cannot mutate it, release handles or export the pool.
 * Each data slot owns its payload through the ordered socket reply. */
#define	IO_DEPTH	4
#define	WRITE_STREAM_BUFFERS	2u

/* Byte positions and terminal states are protected by io_window.lock. */
struct write_stream {
	size_t received, completed;
	bool stopped, aborted;
};

struct io_job {
	struct io_window *window;
	const char *pool;
	avl_tree_t *handles;
	fsr_request_t request;
	int fd;
	uint64_t ticket;
	void *data;
	struct write_stream stream;
};

struct io_window {
	bool provenance, sync_mutations;
	pthread_mutex_t lock;
	pthread_cond_t changed;
	uint64_t submitted, replied;
	struct io_job jobs[IO_DEPTH];
};

static void
io_drain(struct io_window *w)
{
	pthread_mutex_lock(&w->lock);
	while (w->replied != w->submitted)
		pthread_cond_wait(&w->changed, &w->lock);
	pthread_mutex_unlock(&w->lock);
}

/* Never run two requests for the same object out of order. */
static struct io_job *
io_slot(struct io_window *w, uint64_t object)
{
	pthread_mutex_lock(&w->lock);
	for (;;) {
		bool busy = w->submitted - w->replied >= IO_DEPTH;
		for (uint64_t t = w->replied; !busy && t != w->submitted; t++)
			busy = w->jobs[t % IO_DEPTH].request.obj == object;
		if (!busy)
			break;
		pthread_cond_wait(&w->changed, &w->lock);
	}
	struct io_job *job = &w->jobs[w->submitted % IO_DEPTH];
	pthread_mutex_unlock(&w->lock);
	return (job);
}

static void *
write_stream_buffer(struct io_job *job, size_t offset)
{
	size_t index = (offset / FSR_MAX_WRITE) % WRITE_STREAM_BUFFERS;
	return ((char *)job->data + index * FSR_MAX_WRITE);
}

/* The poll thread receives a chunk while the worker commits its predecessor.
 * A stopped worker leaves the receiver to consume the rest of the frame. */
static int
receive_write_stream(struct io_job *job)
{
	struct io_window *w = job->window;
	struct write_stream *s = &job->stream;
	int fd = job->fd;
	size_t length = job->request.length;
	size_t offset = 0;
	while (offset < length) {
		pthread_mutex_lock(&w->lock);
		while (!s->stopped && offset - s->completed >=
		    WRITE_STREAM_BUFFERS * FSR_MAX_WRITE)
			pthread_cond_wait(&w->changed, &w->lock);
		pthread_mutex_unlock(&w->lock);

		size_t n = MIN(length - offset, FSR_MAX_WRITE);
		int err = fsr_recv(fd, write_stream_buffer(job, offset), n);

		pthread_mutex_lock(&w->lock);
		if (err)
			s->aborted = true;
		else
			s->received = offset + n;
		pthread_cond_broadcast(&w->changed);
		pthread_mutex_unlock(&w->lock);
		if (err) {
			shutdown(fd, SHUT_RDWR);
			return (err);
		}
		offset += n;
	}
	return (0);
}

static bool
run_write_stream(struct io_job *job, fsr_reply_t *p)
{
	struct io_window *w = job->window;
	struct write_stream *s = &job->stream;
	const fsr_request_t *request = &job->request;

	pthread_mutex_lock(&w->lock);
	if (request->value > INT64_MAX - request->length) {
		p->error = EINVAL;
		s->stopped = true;
		pthread_cond_broadcast(&w->changed);
	}
	while (!s->stopped && s->completed < request->length) {
		while (!s->aborted && s->received == s->completed)
			pthread_cond_wait(&w->changed, &w->lock);
		if (s->aborted)
			break;
		size_t offset = s->completed;
		fsr_request_t chunk = { .op = FSR_WRITE, .obj = request->obj,
		    .value = request->value + offset,
		    .length = MIN(request->length - offset, FSR_MAX_WRITE) };
		pthread_mutex_unlock(&w->lock);

		fsr_reply_t result = {0};
		p->error = dispatch_request(job->pool, job->handles, &chunk,
		    &result, write_stream_buffer(job, offset));
		p->value[0] += result.value[0];

		pthread_mutex_lock(&w->lock);
		s->completed = offset + chunk.length;
		s->stopped = p->error || result.value[0] < chunk.length;
		pthread_cond_broadcast(&w->changed);
	}
	/* Retain the slot and withhold the reply until framing is complete,
	 * including bytes discarded after a short write or a backend error. */
	while (!s->aborted && s->received < request->length)
		pthread_cond_wait(&w->changed, &w->lock);
	bool complete = !s->aborted;
	pthread_mutex_unlock(&w->lock);
	return (complete);
}

static void
sync_mount_reply(const char *pool, fsr_reply_t *p)
{
	/* A partial mutation can leave committed work even when its own error
	 * takes precedence. Preserve the reply's confirmed byte count. */
	int error = zfs_fskit_sync_committed(pool);
	if (!p->error)
		p->error = error;
}

static bool
modifies_metadata(uint32_t op)
{
	switch (op) {
	case FSR_CREATE:
	case FSR_SYMLINK:
	case FSR_TRUNCATE:
	case FSR_TRUNCATE_GETATTR:
	case FSR_SET_METADATA:
	case FSR_LINK:
	case FSR_UNLINK:
	case FSR_RENAME:
	case FSR_SETXATTR:
	case FSR_REMOVEXATTR:
		return (true);
	default:
		return (false);
	}
}

static void
io_run(void *arg)
{
	struct io_job *job = arg;
	struct io_window *w = job->window;
	fsr_reply_t p = { .version = FSR_VERSION };
	bool complete = true;
	if (job->request.op == FSR_WRITE_STREAM)
		complete = run_write_stream(job, &p);
	else
		p.error = dispatch_request(job->pool, job->handles, &job->request,
		    &p, job->data);
	/* FSKit pushes cached file contents through these writes during
	 * vnode fsync, without a separate item-level storage barrier. Wait
	 * once per complete request, including a multi-chunk stream. */
	if (complete && w->sync_mutations && p.value[0] != 0 &&
	    (job->request.op == FSR_WRITE || job->request.op == FSR_WRITE_STREAM))
		sync_mount_reply(job->pool, &p);
	pthread_mutex_lock(&w->lock);
	while (w->replied != job->ticket)
		pthread_cond_wait(&w->changed, &w->lock);
	pthread_mutex_unlock(&w->lock);

	/* Send in wire order even if DMU completed out of order. A transport
	 * failure invalidates the session, including any queued replies. */
	bool payload = job->request.op == FSR_READ ||
	    job->request.op == FSR_GETXATTR || job->request.op == FSR_LISTXATTR;
	size_t bytes = !p.error && payload ? p.value[0] : 0;
	if (complete && fsr_send_frame(job->fd, &p, sizeof (p), job->data,
	    bytes))
		shutdown(job->fd, SHUT_RDWR);
	pthread_mutex_lock(&w->lock);
	w->replied++;
	pthread_cond_broadcast(&w->changed);
	pthread_mutex_unlock(&w->lock);
}

static int
check_metadata_peer(int fd, const void *data)
{
	zfs_fskit_metadata_t change;
	memcpy(&change, data, sizeof (change));
	if (!(change.fields & (ZFS_FSKIT_META_UID | ZFS_FSKIT_META_GID)))
		return (0);
	uid_t uid;
	gid_t gid;
	if (getpeereid(fd, &uid, &gid) != 0 || uid == 0 || uid != geteuid())
		return (EPERM);
	if (((change.fields & ZFS_FSKIT_META_UID) && change.uid != uid) ||
	    ((change.fields & ZFS_FSKIT_META_GID) && change.gid != gid))
		return (EPERM);
	return (0);
}

/* Nonzero return tears down the stream. Never retry a mutation after
 * transport failure. A failed operation with intact framing returns errno. */
static int
process(int fd, const char *pool, avl_tree_t *handles, struct io_window *w)
{
	fsr_request_t q;
	fsr_reply_t p = { .version = FSR_VERSION };
	int err = fsr_recv(fd, &q, sizeof (q));
	if (err)
		return (err);
	bool stream = q.op == FSR_WRITE_STREAM;
	const size_t header = sizeof (zfs_fskit_metadata_t);
	bool metadata = q.op == FSR_CREATE || q.op == FSR_SET_METADATA;
	size_t limit = q.op == FSR_WRITE ? FSR_MAX_WRITE : FSR_MAX_IO;
	if (stream)
		limit = FSR_MAX_WRITE_STREAM;
	if (q.version != FSR_VERSION || q.length > limit ||
	    (stream && q.length <= FSR_MAX_WRITE) ||
	    (q.length && !stream && q.op != FSR_READ && q.op != FSR_WRITE &&
	    q.op != FSR_SYMLINK && q.op != FSR_READLINK &&
	    q.op != FSR_READDIR_BATCH && q.op != FSR_GETXATTR &&
	    q.op != FSR_LISTXATTR && q.op != FSR_SETXATTR &&
	    !metadata) ||
	    (metadata && q.length != header) ||
	    !memchr(q.name, 0, sizeof (q.name)) ||
	    (q.op == FSR_LISTXATTR && q.length > ZFS_FSKIT_XATTR_MAX) ||
	    ((q.op == FSR_GETXATTR || q.op == FSR_SETXATTR) &&
	    q.length > zfs_fskit_xattr_limit(q.name)) ||
	    (q.op == FSR_READDIR_BATCH && (!q.length ||
	    q.length % sizeof (zfs_readdir_entry_t) ||
	    (q.flags & ~FSR_READDIR_ATTRS))) ||
	    (q.op == FSR_READLINK && (!q.length || q.length > FSR_MAX_LINK)) ||
	    (q.op == FSR_SYMLINK && (q.length <= header ||
	    q.length > header + FSR_MAX_LINK)) ||
	    !memchr(q.other, 0, sizeof (q.other)))
		return (EPROTO);
	bool io = stream || q.op == FSR_READ || q.op == FSR_WRITE ||
	    q.op == FSR_GETATTR || q.op == FSR_GETXATTR || q.op == FSR_LISTXATTR;
	if (!io)
		io_drain(w);
	struct io_job *job = io ? io_slot(w, q.obj) : &w->jobs[0];
	void *data = job->data;
	if ((metadata || q.op == FSR_WRITE || q.op == FSR_SYMLINK ||
	    q.op == FSR_SETXATTR) &&
	    (err = fsr_recv(fd, data, q.length)))
		return (err);
	if (io) {
		job->request = q;
		job->window = w;
		job->fd = fd;
		job->pool = pool;
		job->handles = handles;
		if (stream)
			job->stream = (struct write_stream){0};
		pthread_mutex_lock(&w->lock);
		job->ticket = w->submitted++;
		pthread_mutex_unlock(&w->lock);
		dispatch_async_f(dispatch_get_global_queue(
		    QOS_CLASS_USER_INITIATED, 0), job, io_run);
		return (stream ? receive_write_stream(job) : 0);
	}
	if (q.op == FSR_SYMLINK && strnlen((const char *)data + header,
	    q.length - header) != q.length - header - 1)
		return (EPROTO);
	bool dot = q.op == FSR_LOOKUP &&
	    (!strcmp(q.name, "..") || !strcmp(q.name, "."));
	if (((q.op == FSR_LOOKUP || q.op == FSR_CREATE || q.op == FSR_UNLINK ||
	    q.op == FSR_SYMLINK || q.op == FSR_LINK || q.op == FSR_RENAME) &&
	    !dot && !valid_component(q.name)) ||
	    (q.op == FSR_MACL_PROBE && q.value && !valid_component(q.name)) ||
	    (q.op == FSR_RENAME && !valid_component(q.other)))
		p.error = EINVAL;
	else if ((q.op == FSR_SETXATTR || q.op == FSR_REMOVEXATTR) &&
	    !strcmp(q.name, ZFS_FSKIT_PROVENANCE) && !w->provenance)
		p.error = read_only ? EROFS : EPERM;
	else {
		if (!read_only && (metadata || q.op == FSR_SYMLINK))
			p.error = check_metadata_peer(fd, data);
		if (!p.error) {
			p.error = dispatch_request(pool, handles, &q, &p, data);
			/* Directory fsync may not call the module at all. Finish
			 * writes to names and metadata on the mutation itself. */
			if (w->sync_mutations && modifies_metadata(q.op))
				sync_mount_reply(pool, &p);
		}
	}
	bool payload = !p.error && (q.op == FSR_READLINK ||
	    q.op == FSR_READDIR_BATCH);
	return (fsr_send_frame(fd, &p, sizeof (p), data,
	    payload ? p.value[0] : 0));
}

/* One short-lived administrative connection shares the imported pool.
 * A scrub starts asynchronously in OpenZFS. Neither operation takes over
 * the filesystem connection or imports or opens a device. */
struct live_control {
	const char *const *paths;
	dispatch_group_t group;
	dispatch_semaphore_t reads, scrub;
};

struct live_member {
	uint64_t slot, guid, state, read_errors, write_errors, checksum_errors;
};

struct live_report {
	uint64_t healthy, count, function, state, paused, examined, total, errors;
	struct live_member members[FSKIT_DISKS];
};

static int start_control(int, const char *, uint64_t, bool,
    struct live_control *);

static int
handshake(int fd, const char *pool, uint64_t guid, bool busy,
    struct io_window *window, struct live_control *control)
{
	fsr_request_t q;
	fsr_reply_t p = { .version = FSR_VERSION };
	if (fsr_check_peer(fd) || fsr_recv(fd, &q, sizeof (q)))
		return (-1);
	bool live = q.op == FSR_LIVE_STATUS || q.op == FSR_START_SCRUB;
	uint32_t allowed = q.op == FSR_OPEN ? FSR_OPEN_SYNC_MUTATIONS : 0;
	if (q.version != FSR_VERSION || q.length || (q.flags & ~allowed) ||
	    (!live && q.op != FSR_PROBE && q.op != FSR_OPEN))
		p.error = EPROTO;
	else if (strncmp(q.name, pool, sizeof (q.name)))
		p.error = ENOENT;
	else if ((live || q.op == FSR_OPEN) && q.value != guid)
		p.error = ESTALE;
	else if (stopping || (q.op == FSR_OPEN && busy))
		p.error = EBUSY;
	else if (live) {
		if (!control || !busy)
			p.error = ENOTCONN;
		else if (q.op == FSR_START_SCRUB && read_only)
			p.error = EROFS;
		else
			p.error = start_control(fd, pool, guid,
			    q.op == FSR_START_SCRUB, control);
		if (!p.error)
			return (-1); /* worker owns its duplicate */
	} else {
		p.value[0] = guid;
		p.value[1] = read_only;
		/* A worker startup failure must not silently change the mount's
		 * metadata capabilities. A probe needs no write authorization. */
		if (q.op == FSR_OPEN) {
			bool verified;
			if (!fskit_check_extension_peer(fd, NULL, &verified))
				p.error = EAGAIN;
			else
				p.value[2] = verified;
			p.value[3] = q.flags;
		}
	}
	if (!p.error && q.op == FSR_OPEN)
		p.error = fsr_set_volume_timeouts(fd);
	if (fsr_send(fd, &p, sizeof (p)) || p.error || q.op != FSR_OPEN)
		return (-1);
	/* Probes and rejected connections must not affect the active peer. */
	window->provenance = p.value[2] != 0;
	window->sync_mutations = !read_only && (q.flags & FSR_OPEN_SYNC_MUTATIONS);
	return (fd);
}

static int
disconnect_volume(int fd, const char *pool, avl_tree_t *handles)
{
	close(fd);
	int err = 0;
	void *cookie = NULL;
	struct handle *h;
	/*
	 * Only unlink and rename over an item can remove its last link.
	 * Marked handles may need reclamation. The rest can just be freed.
	 */
	while ((h = avl_destroy_nodes(handles, &cookie)) != NULL) {
		if (!read_only && h->may_be_unlinked) {
			int rc = reclaim_handle(pool, h, NULL);
			if (!err)
				err = rc;
		}
		free(h);
	}
	avl_destroy(handles);
	/* A failed reclaim must not skip the barrier for unrelated writes. */
	int sync_error = read_only ? 0 : zfs_fskit_sync(pool);
	return (err ? err : sync_error);
}

static const vdev_stat_t *
get_vdev_stats(nvlist_t *node)
{
	uint64_t *values;
	uint_t count;
	if (nvlist_lookup_uint64_array(node, ZPOOL_CONFIG_VDEV_STATS, &values,
	    &count) || count < sizeof (vdev_stat_t) / sizeof (*values))
		return (NULL);
	return ((const vdev_stat_t *)values);
}

static int
check_vdev_health(nvlist_t *node, bool *healthy)
{
	const vdev_stat_t *vs = get_vdev_stats(node);
	if (!vs)
		return (EINVAL);
	if (vs->vs_state != VDEV_STATE_HEALTHY || vs->vs_read_errors ||
	    vs->vs_write_errors || vs->vs_checksum_errors)
		*healthy = false;
	nvlist_t **children;
	uint_t count;
	int err = nvlist_lookup_nvlist_array(node, ZPOOL_CONFIG_CHILDREN,
	    &children, &count);
	if (err)
		return (err == ENOENT ? 0 : err);
	for (uint_t i = 0; i < count; i++) {
		err = check_vdev_health(children[i], healthy);
		if (err)
			return (err);
	}
	return (0);
}

static int
check_pool_health(nvlist_t *config, uint64_t guid, bool *healthy)
{
	uint64_t current, errors;
	nvlist_t *root;
	*healthy = false;
	if (nvlist_lookup_uint64(config, ZPOOL_CONFIG_POOL_GUID, &current) ||
	    current != guid || current == 0)
		return (ESTALE);
	/* A cache flush can suspend a pool with no leaf read/write errors. */
	if (nvlist_exists(config, ZPOOL_CONFIG_SUSPENDED))
		return (0);
	int err = nvlist_lookup_uint64(config, ZPOOL_CONFIG_ERRCOUNT, &errors);
	if (err || errors != 0)
		return (err);
	err = nvlist_lookup_nvlist(config, ZPOOL_CONFIG_VDEV_TREE, &root);
	if (err)
		return (err);
	bool clean = true;
	err = check_vdev_health(root, &clean);
	*healthy = !err && clean;
	return (err);
}

static int
read_live_report(const char *pool, uint64_t guid, const char *const *paths,
    struct live_report *report)
{
	nvlist_t *config = NULL, *root, **top, **leaves;
	uint_t n, count;
	bool healthy;
	int err = fskit_pool_status(pool, &config);
	if (!err)
		err = check_pool_health(config, guid, &healthy);
	if (err)
		goto out;
	report->healthy = healthy;
	err = EIO;
	if (nvlist_lookup_nvlist(config, ZPOOL_CONFIG_VDEV_TREE, &root) ||
	    nvlist_lookup_nvlist_array(root, ZPOOL_CONFIG_CHILDREN, &top, &n) ||
	    n != 1 || nvlist_lookup_nvlist_array(top[0], ZPOOL_CONFIG_CHILDREN,
	    &leaves, &count) || !count || count > FSKIT_DISKS)
		goto out;
	unsigned used = 0;
	for (uint_t i = 0; i < count; i++) {
		struct live_member *m = &report->members[i];
		const vdev_stat_t *vs = get_vdev_stats(leaves[i]);
		const char *path;
		if (!vs || nvlist_lookup_string(leaves[i], ZPOOL_CONFIG_PATH,
		    &path) || nvlist_lookup_uint64(leaves[i], ZPOOL_CONFIG_GUID,
		    &m->guid) || !m->guid)
			goto out;
		for (uint_t slot = 0; slot < count; slot++) {
			if (paths[slot] && !strcmp(paths[slot], path)) {
				m->slot = slot + 1;
				break;
			}
		}
		/* A degraded readonly import can use a placeholder. Never
		 * attribute errors to another slot based on traversal order. */
		if (m->slot && (used & (1u << m->slot)))
			goto out;
		used |= 1u << m->slot;
		m->state = vs->vs_state;
		m->read_errors = vs->vs_read_errors;
		m->write_errors = vs->vs_write_errors;
		m->checksum_errors = vs->vs_checksum_errors;
	}
	report->count = count;
	uint64_t *values;
	if (nvlist_exists(root, ZPOOL_CONFIG_SCAN_STATS)) {
		if (nvlist_lookup_uint64_array(root, ZPOOL_CONFIG_SCAN_STATS,
		    &values, &n) || n < sizeof (pool_scan_stat_t) / sizeof (*values))
			goto out;
		const pool_scan_stat_t *scan = (const pool_scan_stat_t *)values;
		report->function = scan->pss_func;
		report->state = scan->pss_state;
		report->paused = !!scan->pss_pass_scrub_pause;
		report->examined = scan->pss_examined;
		report->total = scan->pss_to_examine;
		report->errors = scan->pss_errors;
	}
	err = 0;
out:
	nvlist_free(config);
	return (err);
}

static int
start_control(int fd, const char *pool, uint64_t guid, bool scrub,
    struct live_control *control)
{
	dispatch_semaphore_t available = scrub ? control->scrub : control->reads;
	if (dispatch_semaphore_wait(available, DISPATCH_TIME_NOW))
		return (EBUSY);
	int client = fcntl(fd, F_DUPFD_CLOEXEC, 0);
	if (client < 0) {
		int err = errno;
		dispatch_semaphore_signal(available);
		return (err);
	}
	dispatch_group_async(control->group,
	    dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
		fsr_reply_t reply = { .version = FSR_VERSION, .value = { guid } };
		struct live_report report = {0};
		if (scrub)
			reply.error = fskit_pool_scrub(pool);
		else
			reply.error = read_live_report(pool, guid, control->paths,
			    &report);
		if (!scrub && !reply.error)
			reply.value[1] = sizeof (report);
		(void) fsr_send_frame(client, &reply, sizeof (reply), &report,
		    reply.value[1]);
		close(client);
		dispatch_semaphore_signal(available);
	});
	return (0);
}

static void
report_disk_health(const char *pool, uint64_t guid)
{
	nvlist_t *config = NULL;
	bool healthy = false;
	int err = fskit_pool_status(pool, &config);
	if (!err)
		err = check_pool_health(config, guid, &healthy);
	nvlist_free(config);

	char line[2 * PIPE_BUF];
	size_t prefix_size = 0;
	uint64_t uncompressed, compressed;
	if (zfs_fskit_root_compression(pool, &uncompressed, &compressed) == 0) {
		int n = snprintf(line, PIPE_BUF,
		    "FSKIT_COMPRESSION %s %llu %llu %llu\n", pool,
		    (unsigned long long)guid, (unsigned long long)uncompressed,
		    (unsigned long long)compressed);
		if (n > 0 && n < PIPE_BUF)
			prefix_size = n;
	}
	int health_size = snprintf(line + prefix_size, PIPE_BUF,
	    "FSKIT_HEALTH %s %llu %s\n", pool, (unsigned long long)guid,
	    err ? "UNKNOWN" : healthy ? "ONLINE" : "ALERT");
	struct stat st;
	if (health_size <= 0 || health_size >= PIPE_BUF ||
	    fstat(STDERR_FILENO, &st))
		return;
	size_t size = prefix_size + health_size;
	if (S_ISFIFO(st.st_mode) || S_ISSOCK(st.st_mode)) {
		/* Keep serving if the output reader is slow or disconnects. */
		int flags = fcntl(STDERR_FILENO, F_GETFL);
		int nosigpipe = fcntl(STDERR_FILENO, F_GETNOSIGPIPE);
		if (flags < 0 || nosigpipe < 0 ||
		    fcntl(STDERR_FILENO, F_SETNOSIGPIPE, 1))
			return;
		if (fcntl(STDERR_FILENO, F_SETFL, flags | O_NONBLOCK) == 0) {
			if (S_ISFIFO(st.st_mode) && size > PIPE_BUF) {
				/* Keep health atomic for long pool names. */
				(void) write(STDERR_FILENO, line + prefix_size,
				    health_size);
			} else if (write(STDERR_FILENO, line, size) < 0 &&
			    errno == EAGAIN && prefix_size != 0) {
				(void) write(STDERR_FILENO, line + prefix_size,
				    health_size);
			}
			(void) fcntl(STDERR_FILENO, F_SETFL, flags);
		}
		(void) fcntl(STDERR_FILENO, F_SETNOSIGPIPE, nosigpipe);
	} else {
		(void) write(STDERR_FILENO, line, size);
	}
}

static int
prepare_endpoint(fskit_endpoint_t *endpoint, enum fskit_endpoint_mode mode)
{
	struct sockaddr_un un;
	bool managed;
	int err = fsr_server_address(&un, &managed);
	if (err)
		return (err);
	if (!managed && mode != FSKIT_ENDPOINT_SERVE)
		return (EINVAL);
	return (fskit_endpoint_open(endpoint, &un, managed, mode));
}

static int
endpoint_idle(bool hold)
{
	struct stat input;
	if (hold && (fstat(STDIN_FILENO, &input) || !S_ISFIFO(input.st_mode)))
		return (EINVAL);
	fskit_endpoint_t endpoint;
	int err = prepare_endpoint(&endpoint, hold ? FSKIT_ENDPOINT_HOLD :
	    FSKIT_ENDPOINT_CHECK);
	if (err)
		return (err);
	if (hold) {
		if (puts("idle") == EOF || fflush(stdout)) {
			err = errno;
		} else {
			/* The caller keeps its pipe open for the operation. */
			char unused;
			ssize_t n;
			do {
				n = read(STDIN_FILENO, &unused, 1);
			} while (n < 0 && errno == EINTR);
			if (n != 0)
				err = n < 0 ? errno : EINVAL;
		}
	}
	fskit_endpoint_close(&endpoint);
	return (err);
}

/* Confirm the task FSKit chose without taking any device descriptors
 * or creating a pool. An authenticated probe still reports no volume. */
static int
probe_extension(const char *challenge, const char *path, const char *hash)
{
	struct stat input;
	struct fskit_pinned_extension pinned = { .path = path };
	const char *hex = "0123456789abcdef";
	if (!fskit_runtime_probe_name(challenge) || *path != '/' ||
	    strlen(hash) != 2 * sizeof (pinned.hash) ||
	    strspn(hash, hex) != strlen(hash) || getenv("ZFS_FSKIT_SOCKET") ||
	    fstat(STDIN_FILENO, &input) || !S_ISFIFO(input.st_mode))
		return (EINVAL);
	for (size_t i = 0; i < sizeof (pinned.hash); i++) {
		pinned.hash[i] = (strchr(hex, hash[2*i]) - hex) * 16 +
		    (strchr(hex, hash[2*i + 1]) - hex);
	}

	fskit_endpoint_t endpoint;
	int err = prepare_endpoint(&endpoint, FSKIT_ENDPOINT_SERVE);
	if (err)
		return (err);
	err = fskit_endpoint_listen(&endpoint);
	if (err)
		goto out;
	if (puts("ready") == EOF || fflush(stdout)) {
		err = EIO;
		goto out;
	}

	const hrtime_t deadline = gethrtime() + 10LL * NANOSEC;
	struct pollfd fds[] = {
		{ .fd = endpoint.listener, .events = POLLIN },
		{ .fd = STDIN_FILENO, .events = POLLIN }
	};
	for (;;) {
		hrtime_t remaining = deadline - gethrtime();
		if (remaining <= 0) {
			err = ETIMEDOUT;
			break;
		}
		int events = poll(fds, 2, (int)((remaining + 999999) / 1000000));
		if (events < 0 && errno == EINTR)
			continue;
		if (events <= 0 || fds[1].revents || !(fds[0].revents & POLLIN)) {
			err = events < 0 ? errno : (events == 0 ? ETIMEDOUT :
			    ECANCELED);
			break;
		}
		int fd = accept(endpoint.listener, NULL, NULL);
		if (fd < 0) {
			err = errno;
			break;
		}
		struct timeval timeout = { .tv_sec = 1 };
		fsr_request_t q;
		fsr_reply_t p = { .version = FSR_VERSION, .error = ENODEV };
		if (fsr_check_peer(fd) || setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO,
		    &timeout, sizeof (timeout)) || setsockopt(fd, SOL_SOCKET,
		    SO_SNDTIMEO, &timeout, sizeof (timeout)) ||
		    fsr_recv(fd, &q, sizeof (q))) {
			close(fd);
			continue;
		}
		bool requested = q.version == FSR_VERSION && q.op == FSR_PROBE &&
		    !q.length && !q.flags && !q.value &&
		    !strncmp(q.name, challenge, sizeof (q.name));
		bool verified = false;
		if (requested && (!fskit_check_extension_peer(fd, &pinned,
		    &verified) || !verified))
			p.error = EPERM;
		int reply = fsr_send(fd, &p, sizeof (p));
		close(fd);
		if (requested) {
			err = reply ? reply : (verified ? 0 : EPERM);
			break;
		}
	}
out:
	fskit_endpoint_close(&endpoint);
	return (err);
}

static int
serve(const char *pool, uint64_t guid, const char *const *paths,
    fskit_endpoint_t *endpoint)
{
	struct live_control control = { paths, dispatch_group_create(),
	    dispatch_semaphore_create(2), dispatch_semaphore_create(1) };
	struct io_window window = { .lock = PTHREAD_MUTEX_INITIALIZER,
	    .changed = PTHREAD_COND_INITIALIZER };
	const size_t slot_size = WRITE_STREAM_BUFFERS * FSR_MAX_WRITE;
	unsigned char *data = malloc(IO_DEPTH * slot_size);
	if (data)
		for (unsigned i = 0; i < IO_DEPTH; i++)
			window.jobs[i].data = data + i * slot_size;
	struct pollfd fds[2] = { {-1, POLLIN, 0}, {-1, POLLIN, 0} };
	avl_tree_t handles;
	int err = data ? fskit_endpoint_listen(endpoint) : ENOMEM;
	if (err)
		goto out;
	fds[0].fd = endpoint->listener;
	printf("Serving zfs://localhost/%s\n", pool);
	fflush(stdout);
	bool monitor = disk_fds && !read_only;
	hrtime_t last_report = 0;
	if (monitor) {
		report_disk_health(pool, guid);
		last_report = gethrtime();
	}
	/* Keep serving an existing mount until its last handle is released.
	 * A stop request closes admission before exporting the pool. */
	while (!stopping || fds[1].fd >= 0) {
		if (stopping && fds[0].fd >= 0) {
			fskit_endpoint_stop(endpoint);
			fds[0].fd = -1;
		}
		if (monitor && gethrtime() - last_report >= 10LL * NANOSEC) {
			report_disk_health(pool, guid);
			last_report = gethrtime();
		}
		if (poll(fds, 2, 250) < 0) {
			if (errno == EINTR)
				continue;
			err = errno;
			break;
		}
		if (fds[1].revents &&
		    process(fds[1].fd, pool, &handles, &window)) {
			io_drain(&window);
			err = disconnect_volume(fds[1].fd, pool, &handles);
			fds[1].fd = -1;
			if (err)
				break;
		}
		if (fds[0].revents && !stopping) {
			int fd = accept(fds[0].fd, NULL, NULL);
			if (fd < 0) {
				if (errno == EINTR)
					continue;
				err = errno;
				break;
			}
			if (handshake(fd, pool, guid, fds[1].fd >= 0,
			    &window, &control) < 0) {
				close(fd);
			} else {
				avl_create(&handles, compare_handles,
				    sizeof (struct handle),
				    offsetof(struct handle, node));
				fds[1].fd = fd;
			}
		}
	}
out:
	/* Keep claims until every control operation has left OpenZFS.
	 * A long healthy scan start may still be waiting for its TXG. */
	while (dispatch_group_wait(control.group,
	    dispatch_time(DISPATCH_TIME_NOW, NANOSEC))) {
		if (fskit_pool_export_suspended(pool)) {
			fprintf(stderr, "%s: suspended during live operation; "
			    "clean export unconfirmed\n", pool);
			_exit(EXIT_FAILURE);
		}
	}
	dispatch_release(control.reads);
	dispatch_release(control.scrub);
	dispatch_release(control.group);
	io_drain(&window);
	pthread_mutex_destroy(&window.lock);
	pthread_cond_destroy(&window.changed);
	if (fds[1].fd >= 0) {
		int close_err = disconnect_volume(fds[1].fd, pool, &handles);
		if (!err)
			err = close_err;
	}
	fskit_endpoint_stop(endpoint);
	free(data);
	return (err);
}

static int
create_image(const char *path)
{
	if (*path != '/' || !strncmp(path, "/dev/", 5))
		return (EINVAL);
	int flags = O_CREAT | O_EXCL | O_CLOEXEC | O_RDWR;
#ifdef O_NOFOLLOW_ANY
	flags |= O_NOFOLLOW_ANY;
#else
	flags |= O_NOFOLLOW;
#endif
	int fd = open(path, flags, 0600);
	if (fd < 0)
		return (errno);
	int err = ftruncate(fd, 128 * 1024 * 1024) ? errno : 0;
	if (close(fd) && !err)
		err = errno;
	return (err);
}

static int
show_vdev(nvlist_t *node, int level)
{
	const char *type, *path;
	uint64_t *values;
	uint_t n;
	nvlist_t **children;
	const vdev_stat_t *vs = get_vdev_stats(node);
	if (!vs || nvlist_lookup_string(node, ZPOOL_CONFIG_TYPE, &type))
		return (EINVAL);
	if (nvlist_lookup_string(node, ZPOOL_CONFIG_PATH, &path))
		path = "";
	const char *state = "UNHEALTHY";
	if (vs->vs_state == VDEV_STATE_HEALTHY)
		state = "ONLINE";
	else if (vs->vs_state == VDEV_STATE_DEGRADED)
		state = "DEGRADED";
	if (disk_fds && !strcmp(type, VDEV_TYPE_DISK) &&
	    !strcmp(path, ZFS_FSKIT_DISK_MISSING_PATH)) {
		path = "-";
		state = "UNAVAIL";
	}
	printf("%*s%s %s %s read=%llu write=%llu checksum=%llu\n", level,
	    "", type, path, state, (unsigned long long)vs->vs_read_errors,
	    (unsigned long long)vs->vs_write_errors,
	    (unsigned long long)vs->vs_checksum_errors);
	uint64_t ashift;
	if (level == 2 && !nvlist_lookup_uint64(node, ZPOOL_CONFIG_ASHIFT,
	    &ashift))
		printf("    ashift=%llu\n", (unsigned long long)ashift);
	if (!level && !nvlist_lookup_uint64_array(node, ZPOOL_CONFIG_SCAN_STATS,
	    &values, &n) && n * sizeof (*values) >= sizeof (pool_scan_stat_t)) {
		const pool_scan_stat_t *scan = (const pool_scan_stat_t *)values;
		if (scan->pss_func == POOL_SCAN_SCRUB ||
		    scan->pss_func == POOL_SCAN_RESILVER) {
			printf("scan %s %s errors=%llu processed=%llu\n",
			    scan->pss_func == POOL_SCAN_SCRUB ? "scrub" : "resilver",
			    scan->pss_state == DSS_FINISHED ? "finished" :
			    scan->pss_state == DSS_SCANNING ? "in progress" :
			    "incomplete", (unsigned long long)scan->pss_errors,
			    (unsigned long long)scan->pss_processed);
		}
	}
	if (!nvlist_lookup_nvlist_array(node, ZPOOL_CONFIG_CHILDREN,
	    &children, &n)) {
		for (uint_t i = 0; i < n; i++) {
			int err = show_vdev(children[i], level + 2);
			if (err)
				return (err);
		}
	}
	return (0);
}

static int
run(const char *op, const char *pool, const char *const *paths, char **extra,
    uint64_t bytes, uint64_t expected_guid, const char *create_layout,
    bool report_created_guid, fskit_endpoint_t *endpoint)
{
	int err;
	uint64_t guid;
	if (pool_namecheck(pool, NULL, NULL))
		return (EINVAL);
	if (create_layout) {
		err = fskit_pool_create_disks_layout(pool, paths, disk_fds,
		    create_layout);
	} else if (expected_guid != 0 && read_only) {
		err = fskit_pool_open_disks_readonly_checked(pool, paths, disk_fds,
		    expected_guid);
	} else if (expected_guid != 0) {
		err = fskit_pool_open_disks_checked(pool, paths, disk_fds,
		    expected_guid, strcmp(op, "serve") == 0);
	} else if (disk_fds) {
		err = fskit_pool_open_disks(pool, paths, disk_fds, 0, read_only);
	} else if (!strcmp(op, "recover")) {
		const char *survivors[FSKIT_POOL_VDEVS];
		int missing = 0;
		for (int i = 0; i < FSKIT_POOL_VDEVS; i++) {
			survivors[i] = paths[i];
			if (!strcmp(paths[i], "-")) {
				survivors[i] = NULL;
				missing++;
			}
		}
		if (missing != 1)
			return (EINVAL);
		if (bytes)
			return (fskit_pool_recover_sized(pool, survivors, extra[0],
			    bytes));
		err = create_image(extra[0]);
		return (err ? err : fskit_pool_recover(pool, survivors, extra[0]));
	} else if (!strcmp(op, "create")) {
		for (int i = 0; i < FSKIT_POOL_VDEVS; i++) {
			struct stat st;
			if (paths[i][0] != '/')
				return (EINVAL);
			if (!lstat(paths[i], &st))
				return (EEXIST);
			if (errno != ENOENT)
				return (errno);
			for (int j = 0; j < i; j++)
				if (!strcmp(paths[i], paths[j]))
					return (EEXIST);
		}
		if (bytes) {
			err = fskit_pool_create_sized(pool, paths, bytes);
		} else {
			for (int i = 0; i < FSKIT_POOL_VDEVS; i++)
				if ((err = create_image(paths[i])))
					return (err);
			err = fskit_pool_create(pool, paths);
		}
	} else if (read_only) {
		err = fskit_pool_import_readonly(pool, paths);
	} else {
		err = fskit_pool_import(pool, paths);
	}
	if (err)
		return (err);
	err = fskit_pool_guid(pool, &guid);
	if (!err && endpoint) {
		err = serve(pool, guid, paths, endpoint);
	} else if (!err && !strcmp(op, "status")) {
		nvlist_t *config = NULL, *root;
		err = fskit_pool_status(pool, &config);
		if (!err)
			err = nvlist_lookup_nvlist(config, ZPOOL_CONFIG_VDEV_TREE,
			    &root);
		const char *layout = disk_fds ? fskit_pool_disk_layout() : "RAIDZ1";
		if (!err && !layout)
			err = EINVAL;
		if (!err) {
			printf("%s guid=%llu %s\n", pool,
			    (unsigned long long)guid, layout);
			err = show_vdev(root, 0);
		}
		uint64_t avail, used, free_objs, used_objs;
		if (!err)
			err = zfs_fskit_statfs(pool, &avail, &used, &free_objs,
			    &used_objs);
		if (!err) {
			uint64_t uncompressed, compressed;
			if (zfs_fskit_root_compression(pool, &uncompressed,
			    &compressed) == 0)
				printf("compression uncompressed_bytes=%llu "
				    "compressed_bytes=%llu\n",
				    (unsigned long long)uncompressed,
				    (unsigned long long)compressed);
			printf("dataset available_bytes=%llu "
			    "used_bytes=%llu\n", (unsigned long long)avail,
			    (unsigned long long)used);
		}
		nvlist_free(config);
	} else if (!err && !strcmp(op, "snapshot")) {
		err = fskit_pool_snapshot(pool, extra[0]);
	} else if (!err && !strcmp(op, "scrub")) {
		err = fskit_pool_scrub(pool);
		if (!err)
			err = fskit_pool_wait(pool, ZPOOL_WAIT_SCRUB);
	} else if (!err && !strcmp(op, "replace")) {
		err = bytes ? 0 : create_image(extra[1]);
		if (!err)
			err = fskit_pool_replace_sized(pool, paths[extra[0][0] - '1'],
			    extra[1], bytes);
		if (!err)
			err = fskit_pool_wait(pool, ZPOOL_WAIT_RESILVER);
	}
	int export_err = export_pool(pool, POOL_EXPORT_CHECK_NS);
	if (!err && !export_err && report_created_guid)
		printf("OpenZFS-Created-GUID %llu\n", (unsigned long long)guid);
	return (err ? err : export_err);
}

/* No path or executable is accepted as a disk capability. Recheck the
 * inherited device descriptors and claims under the service UID. */
static int
disk_request(int argc, char **argv)
{
	bool image = !strcmp(argv[1], "--virtual-fds");
	bool report_created_guid = !strcmp(argv[1], "--gui-create-fds");
	if (argc < 12)
		return (EINVAL);
	const char *op = argv[2];
	bool serve_ro_checked = strcmp(op, "serve-ro-checked") == 0;
	bool serve_readonly = strcmp(op, "serve-ro") == 0 || serve_ro_checked;
	bool serve_checked = strcmp(op, "serve-checked") == 0 || serve_ro_checked;
	bool scrub_checked = strcmp(op, "scrub-checked") == 0;
	bool snapshot_checked = strcmp(op, "snapshot-checked") == 0;
	bool status_checked = strcmp(op, "status-checked") == 0;
	bool checked = serve_checked || scrub_checked || snapshot_checked || status_checked;
	bool serving = strcmp(op, "serve") == 0 || serve_readonly || serve_checked;
	const fskit_disk_create_t *create = fskit_disk_create_request(op, true);
	bool snapshot = strcmp(op, "snapshot") == 0;
	bool rebuild = strcmp(op, "rebuild-confirmed") == 0;
	bool plan = strcmp(op, "plan-rebuild") == 0;
	bool destroy = strcmp(op, "destroy-confirmed") == 0;
	bool rename = strcmp(op, "rename-confirmed") == 0;
	int extras = rebuild || plan ? 4 : rename || snapshot_checked ? 2 :
	    snapshot || destroy || checked;
	int members = fskit_disk_member_count(argv + 4);
	if (argc != 12 + extras || !members ||
	    (report_created_guid && !create) ||
	    (create && members < create->minimum_members) ||
	    (!serving && !create && !snapshot && !checked && !rebuild && !plan &&
	    !destroy && !rename && strcmp(op, "status") && strcmp(op, "scrub")) ||
	    pool_namecheck(argv[3], NULL, NULL))
		return (EINVAL);
	read_only = plan || strcmp(op, "status") == 0 || status_checked || serve_readonly;
	fskit_rebuild_t replacement;
	const unsigned char *absent = NULL;
	int err;
	if (rebuild || plan) {
		err = fskit_disk_parse_rebuild(argv[3], argv + 12, &replacement);
		if (err)
			return (err);
		if (replacement.target >= (unsigned int)members)
			return (EINVAL);
		absent = replacement.old_uuid;
	}
	uint64_t expected_guid = 0;
	if (destroy || checked) {
		err = fskit_disk_parse_pool_guid(argv[3], argv[12 + snapshot_checked],
		    &expected_guid);
		if (err)
			return (err);
	}
	if (rename) {
		err = fskit_disk_parse_rename(argv[3], argv[12], argv[13],
		    &expected_guid);
		if (err)
			return (err);
	}
	if ((rebuild || destroy || rename) &&
	    (err = fskit_disk_protect_write()) != 0)
		return (err);
	fskit_disk_t set[FSKIT_DISKS], again[FSKIT_DISKS];
	int fds[FSKIT_DISKS];
	const char *paths[FSKIT_DISKS];
	for (int i = 0; i < FSKIT_DISKS; i++) {
		if (i >= members || !strcmp(argv[i + 4], "-")) {
			if ((i < members && (!read_only || absent)) ||
			    strcmp(argv[i + 8], "-1"))
				return (EINVAL);
			fds[i] = -1;
			continue;
		}
		const char *descriptor = argv[i + 8];
		if (!*descriptor ||
		    strspn(descriptor, "0123456789") != strlen(descriptor))
			return (EINVAL);
		errno = 0;
		long n = strtol(descriptor, NULL, 10);
		if (errno || n <= STDERR_FILENO || n > INT_MAX)
			return (EINVAL);
		fds[i] = (int)n;
	}
	err = fskit_disk_resolve(argv + 4, image, true, read_only, absent, set);
	if (absent && err == EBUSY)
		fprintf(stderr,
		    "The old partition UUID is still present in the IORegistry\n");
	if (err)
		return (err);
	for (int i = 0; i < FSKIT_DISKS; i++) {
		if ((err = fskit_disk_check(&set[i], fds[i], read_only)) != 0)
			return (err);
		if (fds[i] >= 0 && fcntl(fds[i], F_SETFD, FD_CLOEXEC))
			return (errno);
		paths[i] = set[i].unused ? "." :
		    set[i].omitted ? NULL : set[i].path;
	}
	fskit_endpoint_t endpoint = FSKIT_ENDPOINT_INITIALIZER;
	if (serving) {
		struct sigaction sa = { .sa_handler = terminate_service };
		sigemptyset(&sa.sa_mask);
		if (sigaction(SIGTERM, &sa, NULL) || sigaction(SIGINT, &sa, NULL))
			return (errno);
		err = prepare_endpoint(&endpoint, FSKIT_ENDPOINT_SERVE);
		if (err)
			return (err);
	}
	err = fskit_disk_claim(set);
	if (!err) {
		err = fskit_disk_resolve(argv + 4, image, true, read_only, absent,
		    again);
		if (absent && err == EBUSY)
			fprintf(stderr, "The old partition UUID appeared "
			    "in the IORegistry\n");
	}
	for (int i = 0; i < FSKIT_DISKS && !err; i++) {
		if (set[i].parent != again[i].parent ||
		    set[i].partition != again[i].partition)
			err = ENODEV;
		else
			err = fskit_disk_check(&again[i], fds[i], read_only);
	}
	if (!err && stopping)
		err = EINTR;
	if (!err && !(err = fskit_pool_init())) {
		if (destroy) {
			err = fskit_pool_destroy_disks(argv[3], paths, fds,
			    expected_guid);
		} else if (rename) {
			err = fskit_pool_rename_disks(argv[3], paths, fds,
			    expected_guid, argv[13]);
		} else if (rebuild) {
			err = fskit_pool_rebuild_disks(argv[3], paths, fds,
			    replacement.target, replacement.expected_guid,
			    replacement.minimum_bytes);
		} else if (plan) {
			err = fskit_pool_check_rebuild_disks(argv[3], paths, fds,
			    replacement.target, replacement.expected_guid,
			    replacement.minimum_bytes);
		} else {
			const char *operation = op;
			if (serving)
				operation = "serve";
			else if (scrub_checked)
				operation = "scrub";
			else if (snapshot_checked)
				operation = "snapshot";
			else if (status_checked)
				operation = "status";
			disk_fds = fds;
			err = run(operation, argv[3], paths, argv + 12,
			    0, expected_guid, create ? create->layout : NULL,
			    report_created_guid, serving ? &endpoint : NULL);
			disk_fds = NULL;
		}
		fskit_pool_fini();
	}
	/* Keep claims and descriptors together until process exit if the
	 * pool could still own device I/O after an unsuccessful export. */
	if (!export_unconfirmed) {
		for (int i = 0; i < FSKIT_DISKS; i++)
			if (fds[i] >= 0)
				close(fds[i]);
		fskit_disk_release();
		fskit_endpoint_close(&endpoint);
	}
	if (!err && plan)
		printf("Rebuild plan verified for %s (slot %u)\n", argv[3],
		    replacement.target + 1);
	if (!err && rebuild)
		printf("Rebuild complete for %s (slot %u)\n", argv[3],
		    replacement.target + 1);
	if (!err && destroy)
		printf("Destroyed pool %s\n", argv[3]);
	if (!err && rename)
		printf("Renamed %s to %s\n", argv[3], argv[13]);
	return (err);
}

static const char *
live_scan_state(const struct live_report *r)
{
	if (r->function != POOL_SCAN_SCRUB && r->function != POOL_SCAN_RESILVER)
		return ("none");
	switch (r->state) {
	case DSS_FINISHED: return ("finished");
	case DSS_CANCELED: return ("canceled");
	case DSS_SCANNING: return (r->paused ? "paused" : "running");
	default: return ("unknown");
	}
}

static int
live_client(const char *pool, const char *expected, bool scrub)
{
	uint64_t guid;
	int err = fskit_disk_parse_pool_guid(pool, expected, &guid);
	struct sockaddr_un un;
	if (!err)
		err = fsr_address(&un);
	if (err)
		return (err);
	int fd = socket(AF_UNIX, SOCK_STREAM, 0);
	if (fd < 0)
		return (errno);
	fsr_request_t q = { .version = FSR_VERSION, .value = guid,
	    .op = scrub ? FSR_START_SCRUB : FSR_LIVE_STATUS };
	fsr_reply_t reply;
	struct live_report report;
	if (strlcpy(q.name, pool, sizeof (q.name)) >= sizeof (q.name))
		err = ENAMETOOLONG;
	if (!err && connect(fd, (struct sockaddr *)&un, sizeof (un)))
		err = errno;
	if (!err)
		err = fsr_check_peer(fd);
	if (!err)
		err = fsr_send(fd, &q, sizeof (q));
	if (!err)
		err = fsr_recv(fd, &reply, sizeof (reply));
	if (!err && reply.version != FSR_VERSION)
		err = EPROTO;
	if (!err)
		err = reply.error;
	if (!err && (reply.value[0] != guid ||
	    reply.value[1] != (scrub ? 0 : sizeof (report))))
		err = EPROTO;
	if (!err && !scrub)
		err = fsr_recv(fd, &report, sizeof (report));
	close(fd);
	if (err || scrub)
		return (err);
	if (report.count == 0 || report.count > FSKIT_DISKS || report.healthy > 1)
		return (EPROTO);
	printf("{\"guid\":\"%llu\",\"healthy\":%s,\"scan\":\"%s\","
	    "\"state\":\"%s\",\"examined\":%llu,\"total\":%llu,\"errors\":%llu,"
	    "\"members\":[", guid, report.healthy ? "true" : "false",
	    report.function == POOL_SCAN_SCRUB ? "scrub" :
	    report.function == POOL_SCAN_RESILVER ? "resilver" : "none",
	    live_scan_state(&report), report.examined, report.total, report.errors);
	for (uint_t i = 0; i < report.count; i++) {
		const struct live_member *m = &report.members[i];
		printf("%s{\"slot\":%llu,\"guid\":\"%llu\",\"state\":\"%s\","
		    "\"read\":%llu,\"write\":%llu,\"checksum\":%llu}", i ? "," : "",
		    m->slot, m->guid, m->state == VDEV_STATE_HEALTHY ? "ONLINE" :
		    m->state == VDEV_STATE_DEGRADED ? "DEGRADED" : "UNAVAIL",
		    m->read_errors, m->write_errors, m->checksum_errors);
	}
	puts("]}");
	return (ferror(stdout) ? EIO : 0);
}

/* XNU CS_OPS_CDHASH returns the kernel's hash for the running executable.
 * This command performs no operations on pool media or the App Group. */
extern int csops(pid_t, unsigned int, void *, size_t);

static int
print_running_cdhash(void)
{
	unsigned char hash[20];
	if (csops(getpid(), 5, hash, sizeof (hash)) != 0)
		return (1);
	return (fwrite(hash, 1, sizeof (hash), stdout) == sizeof (hash) &&
	    fflush(stdout) == 0 ? 0 : 1);
}

int
main(int argc, char **argv)
{
	umask(077);
	if (!geteuid() || geteuid() != getuid()) {
		fprintf(stderr, "Run as an ordinary user.\n");
		return (1);
	}
	const char *op = argc > 1 ? argv[1] : "";
	if (argc == 2 && !strcmp(op, "runtime-cdhash"))
		return (print_running_cdhash());
	if (argc == 5 && !strcmp(op, "probe-extension")) {
		int rc = probe_extension(argv[2], argv[3], argv[4]);
		if (rc)
			fprintf(stderr, "%s: %s (%d)\n", op, strerror(rc), rc);
		return (rc ? 1 : 0);
	}
	if (!strcmp(op, "endpoint-idle")) {
		bool hold = argc == 3 && !strcmp(argv[2], "--hold");
		int rc = argc == 2 || hold ? endpoint_idle(hold) : EINVAL;
		if (rc)
			fprintf(stderr, "%s: %s (%d)\n", op, strerror(rc), rc);
		return (rc ? 1 : 0);
	}
	if (argc == 4 && (!strcmp(op, "live-status") || !strcmp(op, "live-scrub"))) {
		int rc = live_client(argv[2], argv[3], !strcmp(op, "live-scrub"));
		if (rc)
			fprintf(stderr, "%s: %s (%d)\n", op, strerror(rc), rc);
		return (rc ? 1 : 0);
	}
	if (!strcmp(op, "--disk-fds") || !strcmp(op, "--virtual-fds") ||
	    !strcmp(op, "--gui-create-fds")) {
		int rc = disk_request(argc, argv);
		if (rc)
			fprintf(stderr, "disk pool: %s (%d)\n", strerror(rc), rc);
		return (rc ? 1 : 0);
	}
	uint64_t bytes = 0;
	read_only = !strcmp(op, "serve-ro") || !strcmp(op, "status");
	if (!strcmp(op, "serve-ro"))
		op = "serve";
	if (!strcmp(op, "create-sized") || !strcmp(op, "replace-sized") ||
	    !strcmp(op, "recover-sized")) {
		const char *size = argv[argc - 1];
		errno = 0;
		unsigned long long mib = strtoull(size, NULL, 10);
		if (!*size || strspn(size, "0123456789") != strlen(size) ||
		    errno || mib < 64 || mib > (INT64_MAX >> 20)) {
			fprintf(stderr, "Expected a decimal size in MiB (at least 64)\n");
			return (2);
		}
		bytes = (uint64_t)mib << 20;
		op = !strcmp(op, "create-sized") ? "create" :
		    !strcmp(op, "replace-sized") ? "replace" : "recover";
		argc--;
	}
	if (!((argc == 7 && (!strcmp(op, "create") ||
	    !strcmp(op, "serve") || !strcmp(op, "status") ||
	    !strcmp(op, "scrub"))) ||
	    (argc == 8 && (!strcmp(op, "snapshot") ||
	    !strcmp(op, "recover"))) ||
	    (argc == 9 && !strcmp(op, "replace") && strlen(argv[7]) == 1 &&
	    argv[7][0] >= '1' && argv[7][0] <= '4'))) {
		fprintf(stderr, "usage: %s <create|serve|serve-ro|status|scrub|"
		    "snapshot|replace|recover> POOL IMAGE1 IMAGE2 IMAGE3 IMAGE4 "
		    "[SNAP | SLOT NEW | NEW]\n"
		    "Append -sized to create, replace or recover and supply the "
		    "size in MiB as the final argument for reserved images.\n",
		    argv[0]);
		return (2);
	}
	bool serving = strcmp(op, "serve") == 0;
	fskit_endpoint_t endpoint = FSKIT_ENDPOINT_INITIALIZER;
	int err;
	if (serving) {
		struct sigaction sa = { .sa_handler = terminate_service };
		sigemptyset(&sa.sa_mask);
		if (sigaction(SIGTERM, &sa, NULL) || sigaction(SIGINT, &sa, NULL))
			return (1);
		err = prepare_endpoint(&endpoint, FSKIT_ENDPOINT_SERVE);
		if (err)
			goto out;
	}
	err = fskit_pool_init();
	if (!err) {
		err = stopping ? EINTR : run(op, argv[2],
		    (const char *const *)&argv[3], argv + 7, bytes, 0, NULL, false,
		    serving ? &endpoint : NULL);
		fskit_pool_fini();
	}
out:
	if (!export_unconfirmed)
		fskit_endpoint_close(&endpoint);
	if (err)
		fprintf(stderr, "%s: %s (%d)\n", argv[1], strerror(err), err);
	return (err ? 1 : 0);
}
