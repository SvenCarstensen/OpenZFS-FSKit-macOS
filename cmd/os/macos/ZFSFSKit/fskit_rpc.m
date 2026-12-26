// SPDX-License-Identifier: CDDL-1.0
#define FSKIT_NO_POSIX_WRAPPER
#import <Foundation/Foundation.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <sys/uio.h>
#include "fskit_rpc.h"

#ifndef FSKIT_APP_GROUP
#define FSKIT_APP_GROUP "group.org.openzfsonosx.fskit"
#endif

/* Accept exact opaque bytes, or strictly canonical UTF-8 equivalents.
 * Do not turn malformed replies into paths, case folds or substitutions. */
bool
fsr_name_matches(const char *requested, const char *stored)
{
	size_t len = strnlen(stored, ZFS_FSKIT_NAME_SIZE);
	if (!len || len == ZFS_FSKIT_NAME_SIZE || memchr(stored, '/', len))
		return (false);
	if (strcmp(requested, stored) == 0)
		return (true);
	@autoreleasepool {
		NSString *a = CFBridgingRelease(CFStringCreateWithBytes(NULL,
		    (const UInt8 *)requested, strlen(requested),
		    kCFStringEncodingUTF8, false));
		NSString *b = CFBridgingRelease(CFStringCreateWithBytes(NULL,
		    (const UInt8 *)stored, len, kCFStringEncodingUTF8, false));
		return (a != nil && b != nil &&
		    [a.precomposedStringWithCanonicalMapping isEqualToString:
		    b.precomposedStringWithCanonicalMapping]);
	}
}

/* Neither the host nor the path in a mount URL can select the endpoint. */
static int
resolve_address(struct sockaddr_un *un, bool *managed)
{
	@autoreleasepool {
		if (geteuid() == 0 || getuid() != geteuid())
			return (EPERM);
		NSString *path = nil;
#ifndef FSKIT_EXTENSION
		/* Non-sandboxed integration tests with an isolated endpoint. */
		const char *test = getenv("ZFS_FSKIT_SOCKET");
		if (test) {
			if (managed)
				*managed = false;
			path = [NSString stringWithUTF8String:test];
		} else
#endif
		{
			NSURL *group = [[NSFileManager defaultManager]
			    containerURLForSecurityApplicationGroupIdentifier:
			    @FSKIT_APP_GROUP];
			if (!group)
				return (EACCES);
			NSString *dir = [group.path stringByAppendingPathComponent:@"zfs"];
			if (managed)
				*managed = true;
#ifndef FSKIT_EXTENSION
			if (!managed && mkdir(dir.fileSystemRepresentation, 0700) &&
			    errno != EEXIST)
				return (errno);
#endif
			path = [dir stringByAppendingPathComponent:@"s"];
		}
		if (!path.isAbsolutePath || !path.fileSystemRepresentation)
			return (EINVAL);
		memset(un, 0, sizeof (*un));
		un->sun_family = AF_UNIX;
		un->sun_len = sizeof (*un);
		if (strlcpy(un->sun_path, path.fileSystemRepresentation,
		    sizeof (un->sun_path)) >= sizeof (un->sun_path))
			return (ENAMETOOLONG);
		if (!managed) {
			const char *dir = path.stringByDeletingLastPathComponent.fileSystemRepresentation;
			struct stat st;
			if (lstat(dir, &st) != 0)
				return (errno);
			if (!S_ISDIR(st.st_mode) || st.st_uid != geteuid() ||
			    (st.st_mode & 077))
				return (EACCES);
		}
		return (0);
	}
}

int
fsr_address(struct sockaddr_un *un)
{
	return (resolve_address(un, NULL));
}

int
fsr_server_address(struct sockaddr_un *un, bool *managed)
{
	return (resolve_address(un, managed));
}

/* macOS local streams can default to 8 KiB. Give both directions more
 * room for contiguous transfers. Preserve larger system defaults and
 * fall back to short sends/receives if the kernel declines the hint. */
static void
tune_stream(int fd, int option)
{
	int current, target = 256 * 1024;
	socklen_t size = sizeof (current);
	if (getsockopt(fd, SOL_SOCKET, option, &current, &size) == 0 &&
	    size == sizeof (current) && current < target)
		(void) setsockopt(fd, SOL_SOCKET, option, &target, sizeof (target));
}

/* These socket limits apply to an interval with no I/O progress. Keep
 * control and OPEN handshakes short. An established volume also waits for
 * queued operations, transaction group commits, and peer backpressure. */
static int
set_timeouts(int fd, time_t seconds)
{
	struct timeval timeout = { .tv_sec = seconds };
	if (setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof (timeout)) ||
	    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof (timeout)))
		return (errno);
	return (0);
}

int
fsr_set_volume_timeouts(int fd)
{
	return (set_timeouts(fd, 300));
}

int
fsr_check_peer(int fd)
{
	uid_t uid;
	gid_t gid;
	int on = 1;
	if (getpeereid(fd, &uid, &gid) != 0 || !uid || uid != geteuid())
		return (EPERM);
	if (setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof (on)))
		return (errno);
	int err = set_timeouts(fd, 30);
	if (err)
		return (err);
	tune_stream(fd, SO_SNDBUF);
	tune_stream(fd, SO_RCVBUF);
	return (0);
}

int
fsr_send(int fd, const void *buf, size_t len)
{
	while (len) {
		ssize_t n = send(fd, buf, len, 0);
		if (n < 0 && errno == EINTR)
			continue;
		if (n <= 0)
			return (n ? errno : EPIPE);
		len -= n;
		buf = (const char *)buf + n;
	}
	return (0);
}

/* A send lock or ordered reply ticket covers the entire frame. Advance
 * past a short write, including a split inside the header, exactly once. */
int
fsr_send_frame(int fd, const void *header, size_t hlen,
    const void *body, size_t len)
{
	if (!len)
		return (fsr_send(fd, header, hlen));
	struct iovec parts[] = {
		{ (void *)header, hlen }, { (void *)body, len }
	};
	ssize_t n;
	do {
		n = writev(fd, parts, 2);
	} while (n < 0 && errno == EINTR);
	if (n <= 0)
		return (n ? errno : EPIPE);
	if ((size_t)n < hlen) {
		int err = fsr_send(fd, (const char *)header + n, hlen - n);
		return (err ? err : fsr_send(fd, body, len));
	}
	size_t sent = (size_t)n - hlen;
	return (fsr_send(fd, (const char *)body + sent, len - sent));
}

int
fsr_recv(int fd, void *buf, size_t len)
{
	while (len) {
		ssize_t n = recv(fd, buf, len, 0);
		if (n < 0 && errno == EINTR)
			continue;
		if (n <= 0)
			return (n ? errno : ECONNRESET);
		len -= n;
		buf = (char *)buf + n;
	}
	return (0);
}

/*
 * Each record contains the name bytes without a NUL, an optional native
 * attribute snapshot, and this trailer without its tail padding. The
 * trailer lets the receiver expand the records backwards in place.
 */
typedef struct fsr_dirent_trailer {
	uint64_t object, cookie;
	uint16_t type, name_length;
} fsr_dirent_trailer_t;

#define	FSR_DIRENT_TRAILER_SIZE (offsetof(fsr_dirent_trailer_t, name_length) + \
    sizeof (uint16_t))
#define	FSR_DIRENT_NAME_MAX (sizeof (((zfs_dirent_t *)0)->name) - 1)

_Static_assert(FSR_DIRENT_TRAILER_SIZE + FSR_DIRENT_NAME_MAX +
    sizeof (zfs_item_attrs_t) <= sizeof (zfs_readdir_entry_t),
    "packed directory records must fit their unpacked slots");
_Static_assert(FSR_DIRENT_NAME_MAX <= UINT16_MAX && S_IFMT <= UINT16_MAX,
    "name length and type must fit their wire fields");

static bool
fsr_readdir_valid_name(const char *name, size_t length)
{
	return (length != 0 && length <= FSR_DIRENT_NAME_MAX &&
	    !memchr(name, '\0', length) && !memchr(name, '/', length) &&
	    !(name[0] == '.' && (length == 1 ||
	    (length == 2 && name[1] == '.'))));
}

int
fsr_readdir_pack(const fsr_request_t *q, fsr_reply_t *p,
    zfs_readdir_entry_t *entries, size_t count)
{
	if (count > q->length / sizeof (*entries))
		return (EIO);

	size_t attr_size = q->flags & FSR_READDIR_ATTRS ?
	    sizeof (zfs_item_attrs_t) : 0;
	char *const start = (char *)entries;
	char *out = start;
	uint64_t cookie = q->value;
	for (size_t i = 0; i < count; i++) {
		const zfs_readdir_entry_t *entry = &entries[i];
		const zfs_dirent_t *ent = &entry->dirent;
		size_t length = strnlen(ent->name, sizeof (ent->name));
		if (!fsr_readdir_valid_name(ent->name, length) ||
		    !ent->obj_id || !ent->next_cookie ||
		    ent->next_cookie == cookie || ent->next_cookie == q->value ||
		    (attr_size && entry->attrs.obj_id != ent->obj_id))
			return (EIO);
		fsr_dirent_trailer_t trailer = {
		    .object = ent->obj_id,
		    .cookie = ent->next_cookie,
		    .type = entry->attrs.mode & S_IFMT,
		    .name_length = (uint16_t)length,
		};
		/* A compact record is never larger than the source slot. */
		memmove(out, ent->name, length);
		out += length;
		if (attr_size) {
			memmove(out, &entry->attrs, attr_size);
			out += attr_size;
		}
		memcpy(out, &trailer, FSR_DIRENT_TRAILER_SIZE);
		out += FSR_DIRENT_TRAILER_SIZE;
		cookie = trailer.cookie;
	}
	p->value[0] = out - start;
	p->value[1] = count;
	return (0);
}

int
fsr_readdir_check_reply(const fsr_request_t *q, const fsr_reply_t *p)
{
	uint64_t length = p->value[0], count = p->value[1];
	size_t base = FSR_DIRENT_TRAILER_SIZE;
	if (q->flags & FSR_READDIR_ATTRS)
		base += sizeof (zfs_item_attrs_t);
	if (p->value[2] || p->value[3] || (p->error && (length || count)) ||
	    count > q->length / sizeof (zfs_readdir_entry_t) ||
	    length < count * (base + 1) ||
	    length > count * (base + FSR_DIRENT_NAME_MAX))
		return (EPROTO);
	return (0);
}

int
fsr_readdir_unpack(const fsr_request_t *q, const fsr_reply_t *p,
    zfs_readdir_entry_t *entries)
{
	int err = fsr_readdir_check_reply(q, p);
	if (err)
		return (err);
	size_t attr_size = q->flags & FSR_READDIR_ATTRS ?
	    sizeof (zfs_item_attrs_t) : 0;
	size_t base = FSR_DIRENT_TRAILER_SIZE + attr_size;
	const char *const start = (const char *)entries;
	size_t remaining = p->value[0];
	uint64_t next_cookie = 0;
	for (size_t i = p->value[1]; i != 0; i--) {
		if (remaining <= base)
			return (EPROTO);
		fsr_dirent_trailer_t trailer;
		memcpy(&trailer, start + remaining - FSR_DIRENT_TRAILER_SIZE,
		    FSR_DIRENT_TRAILER_SIZE);
		if (trailer.name_length > remaining - base ||
		    !trailer.object || !trailer.cookie ||
		    trailer.cookie == next_cookie || trailer.cookie == q->value ||
		    (trailer.type & ~S_IFMT))
			return (EPROTO);
		remaining -= base + trailer.name_length;
		/* Malformed lengths must not let an output slot overwrite
		 * the still-unread records at the start of the buffer. */
		if (remaining > (i - 1) * sizeof (*entries) ||
		    !fsr_readdir_valid_name(start + remaining, trailer.name_length))
			return (EPROTO);
		const char *name = start + remaining;
		zfs_item_attrs_t attrs = { .mode = trailer.type };
		if (attr_size) {
			memcpy(&attrs, name + trailer.name_length, attr_size);
			if (attrs.obj_id != trailer.object ||
			    (attrs.mode & S_IFMT) != trailer.type)
				return (EPROTO);
		}
		zfs_readdir_entry_t *entry = &entries[i - 1];
		memmove(entry->dirent.name, name, trailer.name_length);
		memset(entry->dirent.name + trailer.name_length, 0,
		    sizeof (entry->dirent.name) - trailer.name_length);
		entry->dirent.obj_id = trailer.object;
		entry->dirent.next_cookie = trailer.cookie;
		entry->dirent.is_dir = S_ISDIR(trailer.type);
		entry->attrs = attrs;
		next_cookie = trailer.cookie;
	}
	return (remaining ? EPROTO : 0);
}
