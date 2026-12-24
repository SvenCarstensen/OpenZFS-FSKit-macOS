// SPDX-License-Identifier: CDDL-1.0
/* Pause the test writer inside the service, after the second full chunk.
 * The engine, transport, on-disk format and client are unmodified. */
#define FSKIT_NO_POSIX_WRAPPER
#include <sys/zfs_context.h>
#include "zfs_fskit.h"

static int
checkpoint_write(const char *pool, uint64_t object, off_t offset, size_t length,
    const void *buf, size_t *written)
{
	int error = zfs_fskit_write(pool, object, offset, length, buf, written);
	if (error || length != 4 * 1024 * 1024 ||
	    offset != 65539 + 4 * 1024 * 1024 || *written != length)
		return (error);
	puts("Two append chunks accepted by the engine");
	fflush(stdout);
	/* A private pipe lets the parent wait for this precise boundary.
	 * Losing the parent must never leave the worker waiting forever. */
	char next;
	return (read(STDIN_FILENO, &next, 1) == 1 && next == 'R' ? 0 : EIO);
}

int fixture_service(int, char **);
#define main fixture_service
#define zfs_fskit_write checkpoint_write
#include "../../cmd/os/macos/zfsd/fskit_service.c"
#undef zfs_fskit_write
#undef main

int
main(int argc, char **argv)
{
	/* Serving an existing device or choosing any other verb is forbidden. */
	const char *prefix = "fskit_client_crash_";
	const char *path = getenv("ZFS_FSKIT_SOCKET");
	const char *dir = "/.local-build/cc.";
	const char *part = path ? strstr(path, dir) : NULL;
	const char *end = part ? strchr(part + strlen(dir), '/') : NULL;
	struct stat st;
	if (getuid() == 0 || geteuid() != getuid() || argc != 7 ||
	    strcmp(argv[1], "serve") || strncmp(argv[2], prefix, strlen(prefix)) ||
	    strlen(argv[2]) != strlen(prefix) + 16 ||
	    strspn(argv[2] + strlen(prefix), "0123456789abcdef") != 16 ||
	    !end || strcmp(end, "/s") || path[0] != '/' ||
	    lstat(".", &st) || (st.st_mode & 077) || st.st_uid != getuid())
		return (2);

	char cwd[PATH_MAX];
	if (!getcwd(cwd, sizeof (cwd)) || strlen(cwd) != (size_t)(end - path) ||
	    strncmp(cwd, path, strlen(cwd)))
		return (2);
	for (int i = 0; i < 4; i++) {
		char image[PATH_MAX];
		int len = snprintf(image, sizeof (image), "%s/%d.img", cwd, i);
		if (len < 0 || (size_t)len >= sizeof (image) ||
		    strcmp(argv[3 + i], image) || lstat(image, &st) ||
		    !S_ISREG(st.st_mode) || st.st_uid != getuid() || st.st_nlink != 1)
			return (2);
	}
	return (fixture_service(argc, argv));
}
