// SPDX-License-Identifier: CDDL-1.0
/* Test-only fsync failures on named items inside a private archive fixture. */
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int
archive_test_fsync(int fd)
{
	static int interrupted;
	const char *root = getenv("FSKIT_TEST_ARCHIVE_SYNC_ROOT");
	const char *name = getenv("FSKIT_TEST_ARCHIVE_SYNC_NAME");
	char path[PATH_MAX];
	if (root == NULL || name == NULL || fcntl(fd, F_GETPATH, path) != 0)
		return (fsync(fd));
	size_t length = strlen(root);
	if (strncmp(path, root, length) != 0 ||
	    (path[length] != '/' && path[length] != '\0') ||
	    strcmp(strrchr(path, '/') + 1, name) != 0)
		return (fsync(fd));
	int retry = getenv("FSKIT_TEST_ARCHIVE_SYNC_INTERRUPT") != NULL;
	if (retry && interrupted)
		return (fsync(fd));
	interrupted = 1;
	fprintf(stderr, "Injected fsync %s at %s\n", retry ? "EINTR" : "EIO",
	    path);
	errno = retry ? EINTR : EIO;
	return (-1);
}

__attribute__((used, section("__DATA,__interpose")))
static const struct {
	int (*replacement)(int);
	int (*original)(int);
} archive_sync_fault = {archive_test_fsync, fsync};
