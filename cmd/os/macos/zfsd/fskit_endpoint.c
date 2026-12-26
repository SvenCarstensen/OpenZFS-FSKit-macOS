// SPDX-License-Identifier: CDDL-1.0
#define	FSKIT_NO_POSIX_WRAPPER
#include "fskit_endpoint.h"

#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/proc_info.h>
#include <unistd.h>

static bool
same_inode(const struct stat *a, const struct stat *b)
{
	return (a->st_dev == b->st_dev && a->st_ino == b->st_ino);
}

static bool
private_directory(const struct stat *st)
{
	return (S_ISDIR(st->st_mode) && st->st_uid == geteuid() &&
	    (st->st_mode & 0777) == 0700);
}

static bool
private_socket(const struct stat *st)
{
	return (S_ISSOCK(st->st_mode) && st->st_uid == geteuid() &&
	    st->st_nlink == 1 && (st->st_mode & 077) == 0);
}

static bool
same_socket(const struct stat *a, const struct stat *b)
{
	return (private_socket(b) && same_inode(a, b) &&
	    a->st_birthtimespec.tv_sec == b->st_birthtimespec.tv_sec &&
	    a->st_birthtimespec.tv_nsec == b->st_birthtimespec.tv_nsec);
}

static int
check_group(const fskit_endpoint_t *ep)
{
	char path[sizeof (ep->path)];
	strlcpy(path, ep->path, sizeof (path));
	*strrchr(path, '/') = '\0';
	struct stat pinned, current;
	if (fstat(ep->group, &pinned) || lstat(path, &current))
		return (errno);
	if (!S_ISDIR(current.st_mode) || current.st_uid != geteuid() ||
	    (current.st_mode & 022) || !same_inode(&pinned, &current))
		return (EACCES);
	return (0);
}

static int
check_directory(const fskit_endpoint_t *ep)
{
	struct stat pinned, current;
	if (fstat(ep->directory, &pinned) || lstat(ep->path, &current))
		return (errno);
	if (!private_directory(&pinned) || !private_directory(&current) ||
	    !same_inode(&pinned, &current))
		return (EACCES);
	return (ep->group >= 0 ? check_group(ep) : 0);
}

static int
open_default_directory(fskit_endpoint_t *ep, enum fskit_endpoint_mode mode)
{
	char *name = strrchr(ep->path, '/');
	if (name == ep->path || name == NULL || strcmp(name + 1, "zfs") != 0)
		return (EINVAL);
	*name = '\0';
	ep->group = open(ep->path, O_RDONLY | O_DIRECTORY | O_CLOEXEC |
	    O_NOFOLLOW_ANY);
	*name = '/';
	if (ep->group < 0)
		return (errno);
	struct stat st;
	if (fstat(ep->group, &st))
		return (errno);
	if (st.st_uid != geteuid() || (st.st_mode & 022))
		return (EACCES);
	/*
	 * Lock the app group itself. The lock stays effective if the private
	 * zfs subdirectory is moved aside while a service is running.
	 */
	if (flock(ep->group, LOCK_EX | LOCK_NB))
		return (errno == EWOULDBLOCK ? EADDRINUSE : errno);
	int flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW;
	ep->directory = openat(ep->group, name + 1, flags);
	if (ep->directory >= 0)
		return (0);
	if (errno != ENOENT)
		return (errno);
	if (mode == FSKIT_ENDPOINT_CHECK)
		return (check_group(ep));
	if (mkdirat(ep->group, name + 1, 0700) && errno != EEXIST)
		return (errno);
	ep->directory = openat(ep->group, name + 1, flags);
	return (ep->directory >= 0 ? 0 : errno);
}

static int
probe(const struct sockaddr_un *un, int type)
{
	int fd = socket(AF_UNIX, type, 0);
	if (fd < 0)
		return (errno);
	int err = 0;
	if (fcntl(fd, F_SETFD, FD_CLOEXEC) || fcntl(fd, F_SETFL, O_NONBLOCK) ||
	    connect(fd, (const struct sockaddr *)un, sizeof (*un)))
		err = errno;
	close(fd);
	if (err == ECONNREFUSED)
		return (0);
	return (err == 0 || err == EPROTOTYPE ? EADDRINUSE : err);
}

static int
check_process_sockets(pid_t pid, const char *path)
{
	errno = 0;
	int size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, NULL, 0);
	if (size <= 0)
		return (errno == ESRCH ? 0 : (errno ? errno : EIO));
	struct proc_fdinfo *fds = malloc(size);
	if (!fds)
		return (ENOMEM);

	errno = 0;
	int bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, fds, size);
	int err = bytes <= 0 ? errno : 0;
	if (err == ESRCH)
		err = 0;
	if (bytes >= size)
		err = EAGAIN;
	else if (bytes > 0 && (size_t)bytes % sizeof (*fds))
		err = EIO;
	for (size_t i = 0; !err && bytes > 0 &&
	    i < (size_t)bytes / sizeof (*fds); i++) {
		if (fds[i].proc_fdtype != PROX_FDTYPE_SOCKET)
			continue;
		struct socket_fdinfo info;
		errno = 0;
		int result = proc_pidfdinfo(pid, fds[i].proc_fd,
		    PROC_PIDFDSOCKETINFO, &info, sizeof (info));
		if (result != sizeof (info)) {
			/* Processes and descriptors can vanish at any time. */
			if (result > 0 || (errno != ESRCH && errno != EBADF &&
			    errno != ENOTSOCK))
				err = result <= 0 && errno ? errno : EIO;
			continue;
		}
		if (info.psi.soi_kind == SOCKINFO_UN &&
		    strncmp(info.psi.soi_proto.pri_un.unsi_addr.ua_sun.sun_path,
		    path, sizeof (((struct sockaddr_un *)0)->sun_path)) == 0)
			err = EADDRINUSE;
	}
	free(fds);
	return (err);
}

/*
 * A legacy service can close its listener while an accepted mount session
 * still owns the endpoint. Its accepted socket retains the local address.
 * If the OS withholds socket information, ownership cannot be ruled out.
 */
static int
check_legacy_sessions(const char *path)
{
	errno = 0;
	int size = proc_listpids(PROC_UID_ONLY, geteuid(), NULL, 0);
	if (size <= 0)
		return (errno ? errno : EIO);
	pid_t *pids = malloc(size);
	if (!pids)
		return (ENOMEM);
	errno = 0;
	int bytes = proc_listpids(PROC_UID_ONLY, geteuid(), pids, size);
	int err = 0;
	if (bytes <= 0)
		err = errno ? errno : EIO;
	if (bytes >= size)
		err = EAGAIN;
	else if (bytes > 0 && (size_t)bytes % sizeof (*pids))
		err = EIO;
	for (size_t i = 0; !err && i < (size_t)bytes / sizeof (*pids); i++)
		if (pids[i] > 0)
			err = check_process_sockets(pids[i], path);
	free(pids);
	return (err);
}

static int
check_existing(fskit_endpoint_t *ep, const struct sockaddr_un *un,
    bool remove)
{
	struct stat before, after;
	if (fstatat(ep->directory, ep->name, &before, AT_SYMLINK_NOFOLLOW))
		return (errno == ENOENT ?
		    check_legacy_sessions(ep->address.sun_path) : errno);
	if (!private_socket(&before))
		return (EADDRINUSE);

	/*
	 * On Darwin a live bound stream returns EPROTOTYPE to a datagram
	 * connect, even before listen or with a full accept queue. A stream
	 * connect also rejects an active socket of another type. Require
	 * ECONNREFUSED from both, then verify the name still refers to the
	 * same private socket before removing it.
	 */
	int err = probe(un, SOCK_DGRAM);
	if (!err)
		err = probe(un, SOCK_STREAM);
	if (!err)
		err = check_legacy_sessions(ep->address.sun_path);
	if (err)
		return (err);
	if (fstatat(ep->directory, ep->name, &after, AT_SYMLINK_NOFOLLOW))
		return (errno);
	if (!same_socket(&before, &after))
		return (EADDRINUSE);
	if (remove && unlinkat(ep->directory, ep->name, 0))
		return (errno);
	return (0);
}

static int
bind_socket(fskit_endpoint_t *ep, const struct sockaddr_un *un)
{
	ep->listener = socket(AF_UNIX, SOCK_STREAM, 0);
	if (ep->listener < 0)
		return (errno);
	if (fcntl(ep->listener, F_SETFD, FD_CLOEXEC) ||
	    bind(ep->listener, (const struct sockaddr *)un, sizeof (*un)))
		return (errno);
	if (fstatat(ep->directory, ep->name, &ep->bound, AT_SYMLINK_NOFOLLOW))
		return (errno);
	if (!private_socket(&ep->bound))
		return (EADDRINUSE);
	ep->published = true;
	return (0);
}

/*
 * Call before starting pool threads. Darwin has no bindat/connectat.
 * Resolve both operations relative to the validated private directory.
 */
int
fskit_endpoint_open(fskit_endpoint_t *ep, const struct sockaddr_un *un,
    bool managed, enum fskit_endpoint_mode mode)
{
	fskit_endpoint_t initial = FSKIT_ENDPOINT_INITIALIZER;
	*ep = initial;
	const char *name = strrchr(un->sun_path, '/');
	if (un->sun_path[0] != '/' || name == NULL || !name[1] ||
	    strcmp(name + 1, ".") == 0 || strcmp(name + 1, "..") == 0 ||
	    (managed && strcmp(name + 1, "s") != 0) ||
	    (!managed && mode != FSKIT_ENDPOINT_SERVE))
		return (EINVAL);
	ep->address = *un;
	size_t len = name == un->sun_path ? 1 : (size_t)(name - un->sun_path);
	memcpy(ep->path, un->sun_path, len);
	ep->path[len] = '\0';
	strlcpy(ep->name, name + 1, sizeof (ep->name));

	int err, cwd = -1;
	if (managed) {
		err = open_default_directory(ep, mode);
		if (err)
			goto out;
		if (ep->directory < 0) {
			err = check_legacy_sessions(ep->address.sun_path);
			goto out;
		}
	} else {
		ep->directory = open(ep->path,
		    O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
		if (ep->directory < 0)
			return (errno);
	}
	err = check_directory(ep);
	if (err || !managed)
		goto out;
	cwd = open(".", O_SEARCH | O_CLOEXEC);
	if (cwd < 0 || fchdir(ep->directory)) {
		err = errno;
		goto out;
	}
	struct sockaddr_un relative = *un;
	strlcpy(relative.sun_path, ep->name, sizeof (relative.sun_path));
	err = check_existing(ep, &relative, mode == FSKIT_ENDPOINT_SERVE);
	if (!err && mode == FSKIT_ENDPOINT_SERVE)
		err = bind_socket(ep, &relative);
	if (fchdir(cwd) && !err)
		err = errno;
	if (!err)
		err = check_directory(ep);
out:
	if (cwd >= 0)
		close(cwd);
	if (err)
		fskit_endpoint_close(ep);
	return (err);
}

int
fskit_endpoint_listen(fskit_endpoint_t *ep)
{
	int err = check_directory(ep);
	/*
	 * A custom endpoint is published only when the pool is ready. Bind
	 * exclusively and preserve whatever may already own the pathname.
	 */
	if (!err && ep->listener < 0)
		err = bind_socket(ep, &ep->address);
	if (!err && listen(ep->listener, 4))
		err = errno;
	return (err);
}

void
fskit_endpoint_stop(fskit_endpoint_t *ep)
{
	if (ep->listener >= 0) {
		close(ep->listener);
		ep->listener = -1;
	}
}

void
fskit_endpoint_close(fskit_endpoint_t *ep)
{
	fskit_endpoint_stop(ep);
	if (ep->directory >= 0) {
		struct stat current;
		if (ep->published && !fstatat(ep->directory, ep->name, &current,
		    AT_SYMLINK_NOFOLLOW) && same_socket(&ep->bound, &current))
			(void) unlinkat(ep->directory, ep->name, 0);
		close(ep->directory);
		ep->directory = -1;
	}
	if (ep->group >= 0) {
		close(ep->group);
		ep->group = -1;
	}
}
