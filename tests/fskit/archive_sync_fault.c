// SPDX-License-Identifier: CDDL-1.0
/* Test-only synchronization faults scoped to a private archive fixture. */
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/xattr.h>
#include <unistd.h>

static const char *
archive_test_path(int fd, char path[PATH_MAX])
{
	const char *root = getenv("FSKIT_TEST_ARCHIVE_SYNC_ROOT");
	if (root == NULL || fcntl(fd, F_GETPATH, path) != 0)
		return (NULL);
	size_t length = strlen(root);
	if (strncmp(path, root, length) != 0 ||
	    (path[length] != '/' && path[length] != '\0'))
		return (NULL);
	return (path + length);
}

static int
archive_test_fsync(int fd)
{
	static int interrupted;
	const char *name = getenv("FSKIT_TEST_ARCHIVE_SYNC_NAME");
	char path[PATH_MAX];
	if (name == NULL || archive_test_path(fd, path) == NULL)
		return (fsync(fd));
	if (strcmp(strrchr(path, '/') + 1, name) != 0)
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

static int
archive_test_fstatfs(int fd, struct statfs *info)
{
	int result = fstatfs(fd, info);
	const char *type = getenv("FSKIT_TEST_ARCHIVE_SYNC_MOUNT_TYPE");
	const char *source = getenv("FSKIT_TEST_ARCHIVE_SYNC_MOUNT_SOURCE");
	const char *noowners = getenv("FSKIT_TEST_ARCHIVE_SYNC_NOOWNERS");
	char path[PATH_MAX];
	if (result == 0 && (noowners != NULL || (type != NULL && source != NULL))) {
		const char *relative = archive_test_path(fd, path);
		if (relative == NULL || *relative)
			return (result);
		if (noowners != NULL)
			info->f_flags |= MNT_IGNORE_OWNERSHIP;
		if (type != NULL && source != NULL) {
			strlcpy(info->f_fstypename, type,
			    sizeof (info->f_fstypename));
			strlcpy(info->f_mntfromname, source,
			    sizeof (info->f_mntfromname));
			info->f_flags &= ~MNT_ROOTFS;
			info->f_flags_ext |= MNT_EXT_FSKIT;
		}
	}
	return (result);
}

static ssize_t
archive_test_fgetxattr(int fd, const char *name, void *value, size_t size,
    uint32_t position, int options)
{
	static unsigned receipts;
	static char first[128];
	const char prefix[] = "org.openzfsonosx.fskit.archive-sync-v1.";
	const char stage[] = "/.zfs-fskit-archive-";
	const char *fault = getenv("FSKIT_TEST_ARCHIVE_SYNC_POOL");
	char path[PATH_MAX];
	const char *relative = fault ? archive_test_path(fd, path) : NULL;
	if (relative == NULL ||
	    strncmp(relative, stage, sizeof (stage) - 1) != 0 ||
	    strncmp(name, prefix, sizeof (prefix) - 1) != 0)
		return (fgetxattr(fd, name, value, size, position, options));
	fprintf(stderr, "Injected pool receipt %u\n", ++receipts);
	if (size != sizeof (prefix) - 1 + 32 || strlen(name) != size ||
	    position != 0 || options != 0) {
		errno = EINVAL;
		return (-1);
	}
	if (strcmp(fault, "offline") == 0) {
		errno = EIO;
		return (-1);
	}
	if (receipts == 1)
		strlcpy(first, name, sizeof (first));
	memcpy(value, strcmp(fault, "stale") == 0 ? first : name, size);
	return ((ssize_t)size);
}

__attribute__((used, section("__DATA,__interpose")))
static const struct {
	int (*replacement)(int);
	int (*original)(int);
} archive_sync_fault = {archive_test_fsync, fsync};

__attribute__((used, section("__DATA,__interpose")))
static const struct {
	int (*replacement)(int, struct statfs *);
	int (*original)(int, struct statfs *);
} archive_sync_mount = {archive_test_fstatfs, fstatfs};

__attribute__((used, section("__DATA,__interpose")))
static const struct {
	ssize_t (*replacement)(int, const char *, void *, size_t, uint32_t,
	    int);
	ssize_t (*original)(int, const char *, void *, size_t, uint32_t, int);
} archive_sync_receipt = {archive_test_fgetxattr, fgetxattr};
