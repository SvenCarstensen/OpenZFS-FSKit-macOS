// SPDX-License-Identifier: CDDL-1.0
/* The endpoint fixture uses a private, disposable app-group stand-in. */
#include "fskit_endpoint.h"

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#define	CHECK(expr) do { \
	if (!(expr)) { \
		fprintf(stderr, "%s:%d: %s (%s)\n", __FILE__, __LINE__, #expr, \
		    strerror(errno)); \
		exit(1); \
	} \
} while (0)

static int
old_socket(const struct sockaddr_un *un, int type)
{
	int fd = socket(AF_UNIX, type, 0);
	CHECK(fd >= 0);
	CHECK(bind(fd, (const struct sockaddr *)un, sizeof (*un)) == 0);
	return (fd);
}

static void
check_socket(const char *path, const struct stat *old)
{
	struct stat current;
	CHECK(lstat(path, &current) == 0);
	CHECK(S_ISSOCK(current.st_mode));
	if (old)
		CHECK(current.st_dev == old->st_dev &&
		    current.st_ino == old->st_ino);
}

static void
check_legacy_owner(const struct sockaddr_un *un)
{
	fskit_endpoint_t endpoint;
	int server = old_socket(un, SOCK_STREAM);
	struct stat old;
	CHECK(lstat(un->sun_path, &old) == 0);
	CHECK(fskit_endpoint_open(&endpoint, un, true, FSKIT_ENDPOINT_SERVE) ==
	    EADDRINUSE);
	CHECK(listen(server, 4) == 0);
	CHECK(fskit_endpoint_open(&endpoint, un, true, FSKIT_ENDPOINT_HOLD) ==
	    EADDRINUSE);
	int client = socket(AF_UNIX, SOCK_STREAM, 0);
	CHECK(client >= 0);
	CHECK(connect(client, (const struct sockaddr *)un, sizeof (*un)) == 0);
	int accepted = accept(server, NULL, NULL);
	CHECK(accepted >= 0);
	CHECK(close(server) == 0);
	CHECK(fskit_endpoint_open(&endpoint, un, true, FSKIT_ENDPOINT_CHECK) ==
	    EADDRINUSE);
	check_socket(un->sun_path, &old);
	CHECK(close(accepted) == 0);
	CHECK(close(client) == 0);

	CHECK(fskit_endpoint_open(&endpoint, un, true,
	    FSKIT_ENDPOINT_CHECK) == 0);
	fskit_endpoint_close(&endpoint);
	check_socket(un->sun_path, &old);
	CHECK(fskit_endpoint_open(&endpoint, un, true,
	    FSKIT_ENDPOINT_SERVE) == 0);
	CHECK(fskit_endpoint_listen(&endpoint) == 0);
	CHECK(endpoint.bound.st_ino != old.st_ino);
	fskit_endpoint_close(&endpoint);
	CHECK(lstat(un->sun_path, &old) != 0 && errno == ENOENT);

	server = old_socket(un, SOCK_DGRAM);
	CHECK(fskit_endpoint_open(&endpoint, un, true, FSKIT_ENDPOINT_SERVE) ==
	    EADDRINUSE);
	check_socket(un->sun_path, NULL);
	CHECK(close(server) == 0 && unlink(un->sun_path) == 0);

	server = old_socket(un, SOCK_STREAM);
	CHECK(unlink(un->sun_path) == 0);
	CHECK(fskit_endpoint_open(&endpoint, un, true, FSKIT_ENDPOINT_HOLD) ==
	    EADDRINUSE);
	CHECK(close(server) == 0);
}

static void
check_foreign_paths(const struct sockaddr_un *un)
{
	fskit_endpoint_t endpoint;
	struct stat original, current;
	int fd = open(un->sun_path, O_CREAT | O_EXCL | O_WRONLY, 0600);
	CHECK(fd >= 0 && close(fd) == 0);
	CHECK(fskit_endpoint_open(&endpoint, un, true, FSKIT_ENDPOINT_SERVE) ==
	    EADDRINUSE);
	CHECK(lstat(un->sun_path, &current) == 0 && S_ISREG(current.st_mode));
	CHECK(unlink(un->sun_path) == 0 &&
	    symlink("target", un->sun_path) == 0);
	CHECK(fskit_endpoint_open(&endpoint, un, true, FSKIT_ENDPOINT_SERVE) ==
	    EADDRINUSE);
	CHECK(lstat(un->sun_path, &current) == 0 && S_ISLNK(current.st_mode));
	CHECK(unlink(un->sun_path) == 0);

	fd = old_socket(un, SOCK_STREAM);
	CHECK(close(fd) == 0);
	CHECK(lstat(un->sun_path, &original) == 0);
	CHECK(fskit_endpoint_open(&endpoint, un, false,
	    FSKIT_ENDPOINT_SERVE) == 0);
	CHECK(fskit_endpoint_listen(&endpoint) == EADDRINUSE);
	fskit_endpoint_close(&endpoint);
	check_socket(un->sun_path, &original);
	CHECK(chmod(un->sun_path, 0777) == 0);
	CHECK(fskit_endpoint_open(&endpoint, un, true, FSKIT_ENDPOINT_SERVE) ==
	    EADDRINUSE);
	check_socket(un->sun_path, &original);
	CHECK(unlink(un->sun_path) == 0);
}

static void
check_crash(const struct sockaddr_un *un)
{
	int pipefd[2], parent[2];
	CHECK(pipe(pipefd) == 0 && pipe(parent) == 0);
	pid_t child = fork();
	CHECK(child >= 0);
	fskit_endpoint_t endpoint;
	if (!child) {
		close(pipefd[0]);
		close(parent[1]);
		CHECK(fskit_endpoint_open(&endpoint, un, true,
		    FSKIT_ENDPOINT_SERVE) == 0);
		CHECK(fskit_endpoint_listen(&endpoint) == 0);
		CHECK(write(pipefd[1], "r", 1) == 1);
		char unused;
		(void) read(parent[0], &unused, 1);
		fskit_endpoint_close(&endpoint);
		_exit(1);
	}
	char ready;
	CHECK(close(parent[0]) == 0);
	CHECK(close(pipefd[1]) == 0);
	CHECK(read(pipefd[0], &ready, 1) == 1 && ready == 'r');
	CHECK(close(pipefd[0]) == 0);
	struct stat old;
	CHECK(lstat(un->sun_path, &old) == 0);
	CHECK(fskit_endpoint_open(&endpoint, un, true, FSKIT_ENDPOINT_SERVE) ==
	    EADDRINUSE);
	int status;
	CHECK(kill(child, SIGKILL) == 0 && waitpid(child, &status, 0) == child);
	CHECK(close(parent[1]) == 0);
	CHECK(WIFSIGNALED(status) && WTERMSIG(status) == SIGKILL);
	check_socket(un->sun_path, &old);

	CHECK(fskit_endpoint_open(&endpoint, un, true,
	    FSKIT_ENDPOINT_SERVE) == 0);
	CHECK(fskit_endpoint_listen(&endpoint) == 0);
	CHECK(endpoint.bound.st_ino != old.st_ino);
	fskit_endpoint_stop(&endpoint);
	fskit_endpoint_t next;
	CHECK(fskit_endpoint_open(&next, un, true, FSKIT_ENDPOINT_HOLD) ==
	    EADDRINUSE);
	fskit_endpoint_close(&endpoint);
	CHECK(fskit_endpoint_open(&next, un, true, FSKIT_ENDPOINT_HOLD) == 0);
	fskit_endpoint_close(&next);
}

int
main(void)
{
	umask(077);
	char root[] = "/private/tmp/fskit-endpoint.XXXXXXXX";
	CHECK(mkdtemp(root));
	struct sockaddr_un un = {
		.sun_family = AF_UNIX,
		.sun_len = sizeof (un)
	};
	CHECK(snprintf(un.sun_path, sizeof (un.sun_path),
	    "%s/zfs/s", root) > 0);
	char directory[sizeof (un.sun_path)], moved[sizeof (un.sun_path)];
	CHECK(snprintf(directory, sizeof (directory), "%s/zfs", root) > 0);
	CHECK(snprintf(moved, sizeof (moved), "%s/previous", root) > 0);
	fskit_endpoint_t endpoint, other;
	CHECK(fskit_endpoint_open(&endpoint, &un, true,
	    FSKIT_ENDPOINT_CHECK) == 0);
	fskit_endpoint_close(&endpoint);
	CHECK(access(directory, F_OK) != 0 && errno == ENOENT);
	CHECK(fskit_endpoint_open(&endpoint, &un, true,
	    FSKIT_ENDPOINT_HOLD) == 0);
	CHECK(rename(directory, moved) == 0 && mkdir(directory, 0700) == 0);
	CHECK(fskit_endpoint_open(&other, &un, true, FSKIT_ENDPOINT_SERVE) ==
	    EADDRINUSE);
	fskit_endpoint_close(&endpoint);
	CHECK(rmdir(moved) == 0);

	check_legacy_owner(&un);
	check_foreign_paths(&un);
	check_crash(&un);

	CHECK(rmdir(directory) == 0 && rmdir(root) == 0);
	puts("FSKit endpoint ownership and crash recovery passed.");
	return (0);
}
