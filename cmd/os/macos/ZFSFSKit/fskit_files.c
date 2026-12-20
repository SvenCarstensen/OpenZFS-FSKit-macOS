// SPDX-License-Identifier: CDDL-1.0
#define FSKIT_NO_POSIX_WRAPPER
#include <err.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include "fskit_client.h"
#include "fskit_rpc.h"

static int
validate_name(const char *name)
{
	if (name[0] == '\0' || strcmp(name, ".") == 0 || strcmp(name, "..") == 0)
		return (EINVAL);
	if (strlen(name) > NAME_MAX)
		return (ENAMETOOLONG);
	for (const unsigned char *p = (const unsigned char *)name; *p; p++) {
		if (*p == '/' || *p < ' ' || *p == 0x7f)
			return (EINVAL);
	}
	return (0);
}

static int
print_name(const char *name)
{
	for (const unsigned char *p = (const unsigned char *)name; *p; p++) {
		if (*p == '\\') {
			if (fputs("\\\\", stdout) == EOF)
				return (errno);
		} else if (*p < ' ' || *p >= 0x7f) {
			if (printf("\\x%02X", (unsigned int)*p) < 0)
				return (errno);
		} else if (putchar(*p) == EOF) {
			return (errno);
		}
	}
	return (putchar('\n') == EOF ? errno : 0);
}

static int
list_files(zfs_fskit_remote_t *remote, uint64_t root)
{
	zfs_readdir_entry_t batch[32];
	uint64_t cookie = 0;
	for (;;) {
		size_t count;
		int error = zfs_fskit_remote_readdir_batch(remote, root, cookie,
		    false, batch, sizeof (batch) / sizeof (batch[0]), &count);
		if (error)
			return (error);
		for (size_t i = 0; i < count; i++) {
			zfs_dirent_t *entry = &batch[i].dirent;
			if (S_ISREG(batch[i].attrs.mode) &&
			    (error = print_name(entry->name)) != 0)
				return (error);
			cookie = entry->next_cookie;
		}
		if (count < sizeof (batch) / sizeof (batch[0]))
			return (fflush(stdout) == EOF ? errno : 0);
	}
}

/* The CLI transfers a single file at a time. Keep large frames off-stack. */
static unsigned char transfer_buffer[FSR_MAX_IO];

static int
upload(zfs_fskit_remote_t *remote, uint64_t obj, int fd, off_t size)
{
	for (off_t offset = 0; offset < size;) {
		size_t length = size - offset > (off_t)sizeof (transfer_buffer) ?
		    sizeof (transfer_buffer) : (size_t)(size - offset);
		ssize_t n = read(fd, transfer_buffer, length);
		if (n < 0 && errno == EINTR)
			continue;
		if (n <= 0)
			return (n < 0 ? errno : EIO);
		for (size_t done = 0; done < (size_t)n;) {
			size_t written;
			int error = zfs_fskit_remote_write(remote, obj, offset,
			    (size_t)n - done, transfer_buffer + done, &written);
			if (error != 0)
				return (error);
			if (written == 0)
				return (EIO);
			done += written;
			offset += written;
		}
	}
	return (0);
}

static void
put_file(zfs_fskit_remote_t *remote, uint64_t root, const char *path,
    const char *name)
{
	if (zfs_fskit_remote_readonly(remote))
		errc(1, EROFS, "create pool file");

	int fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK);
	if (fd < 0)
		err(1, "open local source");
	struct stat before;
	if (fstat(fd, &before) != 0)
		err(1, "stat local source");
	if (!S_ISREG(before.st_mode) || before.st_size < 0)
		errx(1, "local source must be a regular file");

	uint64_t obj;
	int error = zfs_fskit_remote_create(remote, root, name, S_IFREG | 0600,
	    0, 0, &obj);
	if (error == EEXIST)
		errc(1, error, "create pool file");
	const char *action = "create pool file";
	if (error == 0) {
		action = "upload file";
		error = upload(remote, obj, fd, before.st_size);
	}
	if (error == 0) {
		struct stat after;
		action = "check local source after upload";
		if (fstat(fd, &after) != 0) {
			error = errno;
		} else if (before.st_size != after.st_size ||
		    before.st_mtimespec.tv_sec != after.st_mtimespec.tv_sec ||
		    before.st_mtimespec.tv_nsec != after.st_mtimespec.tv_nsec ||
		    before.st_ctimespec.tv_sec != after.st_ctimespec.tv_sec ||
		    before.st_ctimespec.tv_nsec != after.st_ctimespec.tv_nsec) {
			action = "local source changed during upload";
			error = EIO;
		}
	}
	if (close(fd) != 0 && error == 0) {
		action = "close local source";
		error = errno;
	}
	if (error == 0) {
		action = "sync pool";
		error = zfs_fskit_remote_sync(remote);
	}
	if (error != 0) {
		warnc(error, "%s", action);
		errx(1, "the new pool file may be incomplete");
	}
}

static int
download(zfs_fskit_remote_t *remote, uint64_t obj, int fd, off_t size)
{
	for (off_t offset = 0; offset < size;) {
		size_t length = size - offset > (off_t)sizeof (transfer_buffer) ?
		    sizeof (transfer_buffer) : (size_t)(size - offset);
		size_t actual;
		int error = zfs_fskit_remote_read(remote, obj, offset, length,
		    transfer_buffer, &actual);
		if (error != 0)
			return (error);
		if (actual == 0)
			return (EIO);
		for (size_t done = 0; done < actual;) {
			ssize_t n = write(fd, transfer_buffer + done, actual - done);
			if (n < 0 && errno == EINTR)
				continue;
			if (n <= 0)
				return (n < 0 ? errno : EIO);
			done += n;
		}
		offset += actual;
	}
	return (0);
}

static void
get_file(zfs_fskit_remote_t *remote, uint64_t root, const char *name,
    const char *path)
{
	uint64_t obj;
	int error = zfs_fskit_remote_lookup(remote, root, name, &obj);
	if (error != 0)
		errc(1, error, "find pool file");
	zfs_item_attrs_t attr;
	error = zfs_fskit_remote_getattr(remote, obj, &attr);
	if (error != 0)
		errc(1, error, "stat pool file");
	if (!S_ISREG(attr.mode))
		errx(1, "pool source must be a regular file");
	if (attr.size > INT64_MAX)
		errc(1, EFBIG, "read pool file");

	int fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY, 0600);
	if (fd < 0)
		err(1, "create local destination");
	const char *action = "download file";
	error = download(remote, obj, fd, (off_t)attr.size);
	if (error == 0) {
		int status;
		do {
			status = fsync(fd);
		} while (status < 0 && errno == EINTR);
		if (status < 0) {
			action = "sync local destination";
			error = errno;
		}
	}
	if (close(fd) != 0 && error == 0) {
		action = "close local destination";
		error = errno;
	}
	if (error != 0) {
		warnc(error, "%s", action);
		errx(1, "the new local destination may be incomplete");
	}
}

int
main(int argc, char **argv)
{
	const char *operation = argc > 1 ? argv[1] : "";
	bool list = argc == 3 && strcmp(operation, "ls") == 0;
	bool put = argc == 5 && strcmp(operation, "put") == 0;
	bool get = argc == 5 && strcmp(operation, "get") == 0;
	if (!list && !put && !get) {
		fputs("usage: zfs-fskit-files ls POOL\n"
		    "       zfs-fskit-files put POOL LOCAL_SOURCE NAME\n"
		    "       zfs-fskit-files get POOL NAME LOCAL_TARGET\n", stderr);
		return (2);
	}
	if (!list) {
		int error = validate_name(put ? argv[4] : argv[3]);
		if (error != 0)
			errc(1, error, "invalid pool file name");
	}

	const char *pool = argv[2];
	uint64_t guid;
	int error = zfs_fskit_remote_probe(pool, &guid);
	if (error != 0)
		errc(1, error, "probe pool service");
	zfs_fskit_remote_t *remote;
	error = zfs_fskit_remote_open(pool, guid, &remote);
	if (error != 0)
		errc(1, error, "open pool service");
	uint64_t root;
	error = zfs_fskit_remote_root_obj(remote, &root);
	if (error != 0)
		errc(1, error, "get pool root directory");

	if (put)
		put_file(remote, root, argv[3], argv[4]);
	else if (get)
		get_file(remote, root, argv[3], argv[4]);
	else if ((error = list_files(remote, root)) != 0)
		errc(1, error, "list pool files");
	zfs_fskit_remote_close(remote);
	return (0);
}
