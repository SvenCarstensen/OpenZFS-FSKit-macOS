// SPDX-License-Identifier: CDDL-1.0
#define FSKIT_NO_POSIX_WRAPPER
#import <Foundation/Foundation.h>
#include <sys/stat.h>
#include <unistd.h>
#include <sys/uio.h>
#include "fskit_rpc.h"

#ifndef FSKIT_APP_GROUP
#define FSKIT_APP_GROUP "group.org.openzfsonosx.fskit"
#endif

/* Neither the host nor the path in a mount URL can select the endpoint. */
int
fsr_address(struct sockaddr_un *un)
{
	@autoreleasepool {
		if (geteuid() == 0 || getuid() != geteuid())
			return (EPERM);
		NSString *path = nil;
#ifndef FSKIT_EXTENSION
		/* Non-sandboxed integration tests with an isolated endpoint. */
		const char *test = getenv("ZFS_FSKIT_SOCKET");
		if (test)
			path = [NSString stringWithUTF8String:test];
		else
#endif
		{
			NSURL *group = [[NSFileManager defaultManager]
			    containerURLForSecurityApplicationGroupIdentifier:
			    @FSKIT_APP_GROUP];
			if (!group)
				return (EACCES);
			NSString *dir = [group.path stringByAppendingPathComponent:@"zfs"];
#ifndef FSKIT_EXTENSION
			if (mkdir(dir.fileSystemRepresentation, 0700) && errno != EEXIST)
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
		const char *dir = path.stringByDeletingLastPathComponent.fileSystemRepresentation;
		struct stat st;
		if (lstat(dir, &st) != 0)
			return (errno);
		if (!S_ISDIR(st.st_mode) || st.st_uid != geteuid() ||
		    (st.st_mode & 077))
			return (EACCES);
		return (0);
	}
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

int
fsr_check_peer(int fd)
{
	uid_t uid;
	gid_t gid;
	int on = 1;
	struct timeval timeout = { .tv_sec = 30 };
	if (getpeereid(fd, &uid, &gid) != 0 || !uid || uid != geteuid())
		return (EPERM);
	if (setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof (on)) ||
	    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof (timeout)) ||
	    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof (timeout)))
		return (errno);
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
