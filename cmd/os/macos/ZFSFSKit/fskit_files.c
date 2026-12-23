// SPDX-License-Identifier: CDDL-1.0
#define FSKIT_NO_POSIX_WRAPPER
#include <arpa/inet.h>
#include <err.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/acl.h>
#include <sys/stat.h>
#include <sys/xattr.h>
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

#define MAC_ACL_MAX KAUTH_FILESEC_SIZE(ACL_MAX_ENTRIES)

enum { MAC_ACL, MAC_FINDER_INFO, MAC_RESOURCE_FORK, MAC_VALUE_COUNT };

static const struct {
	const char *name;
	size_t limit;
} mac_keys[MAC_VALUE_COUNT] = {
	[MAC_ACL] = { ZFS_FSKIT_ACL_BACKUP, MAC_ACL_MAX },
	[MAC_FINDER_INFO] = { XATTR_FINDERINFO_NAME, 32 },
	[MAC_RESOURCE_FORK] = { ZFS_FSKIT_RESOURCE_FORK,
	    ZFS_FSKIT_RESOURCE_FORK_MAX },
};

typedef struct mac_value {
	void *data;	/* NULL means absent */
	size_t size;
} mac_value_t;

static void
free_mac_values(mac_value_t values[MAC_VALUE_COUNT])
{
	for (size_t i = 0; i < MAC_VALUE_COUNT; i++)
		free(values[i].data);
}

static uint32_t
acl_word(const unsigned char *data, size_t offset)
{
	uint32_t word;
	memcpy(&word, data + offset, sizeof (word));
	return (ntohl(word));
}

/*
 * Apple documents acl_copy_ext() as the portable big-endian form.
 * acl_copy_int() has no size parameter, so check the header and every entry
 * in the external representation before asking libc to import it.
 */
static int
decode_mac_acl(const mac_value_t *backup, acl_t *result)
{
	const unsigned char *data = backup->data;
	*result = NULL;
	if (data == NULL)
		return (0);
	if (backup->size < KAUTH_FILESEC_SIZE(0) ||
	    backup->size > MAC_ACL_MAX ||
	    acl_word(data, offsetof(struct kauth_filesec, fsec_magic)) !=
	    KAUTH_FILESEC_MAGIC)
		return (EINVAL);
	uint32_t count = acl_word(data, offsetof(struct kauth_filesec,
	    fsec_entrycount));
	if (count > ACL_MAX_ENTRIES ||
	    backup->size != KAUTH_FILESEC_SIZE(count))
		return (EINVAL);
	/* Never import an owner or group from this ACL-only backup. */
	guid_t zero = {0};
	if (memcmp(data + offsetof(struct kauth_filesec, fsec_owner),
	    &zero, sizeof (zero)) != 0 ||
	    memcmp(data + offsetof(struct kauth_filesec, fsec_group),
	    &zero, sizeof (zero)) != 0)
		return (EINVAL);
	if ((acl_word(data, offsetof(struct kauth_filesec, fsec_flags)) &
	    ~KAUTH_ACL_NO_INHERIT) != 0)
		return (ENOTSUP);

	const uint32_t known_rights =
	    ACL_READ_DATA | ACL_WRITE_DATA | ACL_EXECUTE | ACL_DELETE |
	    ACL_APPEND_DATA | ACL_DELETE_CHILD | ACL_READ_ATTRIBUTES |
	    ACL_WRITE_ATTRIBUTES | ACL_READ_EXTATTRIBUTES |
	    ACL_WRITE_EXTATTRIBUTES | ACL_READ_SECURITY | ACL_WRITE_SECURITY |
	    ACL_CHANGE_OWNER | ACL_SYNCHRONIZE | KAUTH_ACE_GENERIC_ALL |
	    KAUTH_ACE_GENERIC_EXECUTE | KAUTH_ACE_GENERIC_WRITE |
	    KAUTH_ACE_GENERIC_READ;
	const uint32_t known_flags = KAUTH_ACE_KINDMASK | KAUTH_ACE_INHERITED |
	    KAUTH_ACE_INHERIT_CONTROL_FLAGS;
	for (uint32_t i = 0; i < count; i++) {
		const unsigned char *entry = data + KAUTH_FILESEC_SIZE(i);
		uint32_t flags = acl_word(entry, offsetof(struct kauth_ace,
		    ace_flags));
		uint32_t kind = flags & KAUTH_ACE_KINDMASK;
		uint32_t rights = acl_word(entry, offsetof(struct kauth_ace,
		    ace_rights));
		if ((kind != KAUTH_ACE_PERMIT && kind != KAUTH_ACE_DENY) ||
		    (flags & ~known_flags) != 0 ||
		    (rights & ~known_rights) != 0)
			return (ENOTSUP);
		if (memcmp(entry + offsetof(struct kauth_ace, ace_applicable),
		    &zero, sizeof (zero)) == 0)
			return (EINVAL);
	}

	acl_t acl = acl_copy_int(data);
	if (acl == NULL)
		return (errno);
	uint32_t canonical[MAC_ACL_MAX / sizeof (uint32_t)];
	if (acl_valid(acl) != 0 || acl_size(acl) != (ssize_t)backup->size ||
	    acl_copy_ext(canonical, acl, sizeof (canonical)) !=
	    (ssize_t)backup->size ||
	    memcmp(canonical, data, backup->size) != 0) {
		acl_free(acl);
		return (EINVAL);
	}
	*result = acl;
	return (0);
}

static int
read_local_acl(int fd, mac_value_t *backup)
{
	acl_t acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED);
	if (acl == NULL)
		return (errno == ENOENT ? 0 : errno);
	ssize_t size = acl_size(acl);
	int error = 0;
	if (size < 0) {
		error = errno;
	} else if ((size_t)size > MAC_ACL_MAX) {
		error = E2BIG;
	} else if ((size_t)size < KAUTH_FILESEC_SIZE(0)) {
		error = EINVAL;
	} else {
		backup->size = (size_t)size;
		backup->data = malloc((size_t)size);
		if (backup->data == NULL)
			error = ENOMEM;
		else if (acl_copy_ext(backup->data, acl, size) != size)
			error = EIO;
	}
	acl_free(acl);
	return (error);
}

static int
read_mac_xattrs(zfs_fskit_remote_t *remote, uint64_t obj, int fd,
    mac_value_t values[MAC_VALUE_COUNT])
{
	for (size_t i = remote != NULL ? MAC_ACL : MAC_FINDER_INFO;
	    i < MAC_VALUE_COUNT; i++) {
		const char *name = mac_keys[i].name;
		size_t size = 0;
		int error;
		if (remote != NULL) {
			error = zfs_fskit_remote_getxattr(remote, obj, name,
			    NULL, &size);
		} else {
			ssize_t length = fgetxattr(fd, name, NULL, 0, 0, 0);
			error = length < 0 ? errno : 0;
			if (error == 0)
				size = (size_t)length;
		}
		if (error == ENOATTR)
			continue;
		if (error != 0)
			return (error);
		if (size > mac_keys[i].limit)
			return (E2BIG);
		if (i == MAC_FINDER_INFO && size != mac_keys[i].limit)
			return (EINVAL);
		void *data = malloc(size == 0 ? 1 : size);
		if (data == NULL)
			return (ENOMEM);
		values[i] = (mac_value_t){ .data = data, .size = size };
		if (remote != NULL) {
			size_t actual = size;
			error = zfs_fskit_remote_getxattr(remote, obj, name,
			    data, &actual);
			if (error != 0)
				return (error);
			if (actual != size)
				return (EIO);
		} else {
			ssize_t actual = fgetxattr(fd, name, data, size, 0, 0);
			if (actual < 0)
				return (errno);
			if ((size_t)actual != size)
				return (EIO);
		}
	}
	return (0);
}

static int
check_mac_value(const mac_value_t *source, int error, size_t actual)
{
	if (source->data == NULL && error == ENOATTR)
		return (0);
	if (error != 0)
		return (error);
	return (source->data != NULL && actual == source->size &&
	    memcmp(source->data, transfer_buffer, actual) == 0 ? 0 : EIO);
}

static int
write_pool_mac_metadata(zfs_fskit_remote_t *remote, uint64_t obj,
    const mac_value_t values[MAC_VALUE_COUNT])
{
	for (size_t i = 0; i < MAC_VALUE_COUNT; i++) {
		const char *name = mac_keys[i].name;
		const mac_value_t *value = &values[i];
		int error;
		if (value->data != NULL) {
			error = zfs_fskit_remote_setxattr(remote, obj, name,
			    value->data, value->size, ZFS_FSKIT_XATTR_CREATE);
			if (error != 0)
				return (error);
		}
		size_t actual = sizeof (transfer_buffer);
		error = zfs_fskit_remote_getxattr(remote, obj, name,
		    transfer_buffer, &actual);
		error = check_mac_value(value, error, actual);
		if (error != 0)
			return (error);
	}
	return (0);
}

static int
check_mac_destination_mode(int fd)
{
	struct stat attrs;
	if (fstat(fd, &attrs) != 0)
		return (errno);
	if (!S_ISREG(attrs.st_mode) || (attrs.st_mode & ALLPERMS & ~0600) != 0 ||
	    attrs.st_uid != geteuid())
		return (EPERM);
	return (0);
}

static int
write_local_mac_metadata(int fd, const mac_value_t values[MAC_VALUE_COUNT],
    acl_t acl)
{
	for (size_t i = MAC_FINDER_INFO; i < MAC_VALUE_COUNT; i++) {
		const char *name = mac_keys[i].name;
		const mac_value_t *value = &values[i];
		if (value->data != NULL &&
		    fsetxattr(fd, name, value->data, value->size, 0,
		    XATTR_CREATE) != 0)
			return (errno);
		ssize_t actual = fgetxattr(fd, name, transfer_buffer,
		    sizeof (transfer_buffer), 0, 0);
		int error = check_mac_value(value, actual < 0 ? errno : 0,
		    actual < 0 ? 0 : (size_t)actual);
		if (error != 0)
			return (error);
	}
	/* The ACL may grant access to data or deny access to xattrs. */
	if (acl != NULL && acl_set_fd_np(fd, acl, ACL_TYPE_EXTENDED) != 0)
		return (errno);
	mac_value_t readback = {0};
	int error = check_mac_destination_mode(fd);
	if (error == 0)
		error = read_local_acl(fd, &readback);
	const mac_value_t *source = &values[MAC_ACL];
	if (error == 0 && (readback.size != source->size ||
	    (readback.data == NULL) != (source->data == NULL) ||
	    (source->data != NULL &&
	    memcmp(readback.data, source->data, source->size) != 0)))
		error = EIO;
	free(readback.data);
	return (error);
}

static int
create_mac_destination(const char *path)
{
	/* Suppress inheritance atomically, before another user can open it. */
	filesec_t security = filesec_init();
	if (security == NULL)
		return (-1);
	acl_t empty = acl_init(0);
	mode_t mode = 0600;
	acl_flagset_t flags;
	int fd = -1;
	if (empty != NULL &&
	    acl_get_flagset_np(empty, &flags) == 0 &&
	    acl_add_flag_np(flags, ACL_FLAG_NO_INHERIT) == 0 &&
	    filesec_set_property(security, FILESEC_ACL, &empty) == 0 &&
	    filesec_set_property(security, FILESEC_MODE, &mode) == 0)
		fd = openx_np(path, O_WRONLY | O_CREAT | O_EXCL |
		    O_NOFOLLOW_ANY | O_CLOEXEC, security);
	int error = errno;
	if (empty != NULL)
		acl_free(empty);
	filesec_free(security);
	errno = error;
	return (fd);
}

static int
check_mac_destination(int fd)
{
	mac_value_t acl = {0};
	int error = check_mac_destination_mode(fd);
	if (error == 0)
		error = read_local_acl(fd, &acl);
	if (acl.data != NULL && error == 0)
		error = EPERM;
	free(acl.data);
	return (error);
}

static bool
same_time(struct timespec a, struct timespec b)
{
	return (a.tv_sec == b.tv_sec && a.tv_nsec == b.tv_nsec);
}

static void
check_pool_appledouble(zfs_fskit_remote_t *remote, uint64_t root,
    const char *name)
{
	char companion[ZFS_FSKIT_NAME_SIZE] = "._";
	if (strlcpy(companion + 2, name, sizeof (companion) - 2) >=
	    sizeof (companion) - 2)
		return;

	uint64_t obj;
	zfs_item_attrs_t attrs;
	bool absent;
	int error = zfs_fskit_remote_lookup_attrs(remote, root, companion,
	    &obj, &attrs, &absent);
	if (error == 0)
		errx(1, "pool AppleDouble companion already exists");
	if (error != ENOENT || !absent)
		errc(1, error, "check pool AppleDouble companion");
}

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
    const char *name, bool mac)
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

	mac_value_t values[MAC_VALUE_COUNT] = {0};
	if (mac) {
		check_pool_appledouble(remote, root, name);
		acl_t acl;
		int error = read_local_acl(fd, &values[MAC_ACL]);
		if (error == 0) {
			error = decode_mac_acl(&values[MAC_ACL], &acl);
			if (error == 0 && acl != NULL)
				acl_free(acl);
		}
		if (error == 0)
			error = read_mac_xattrs(NULL, 0, fd, values);
		if (error != 0)
			errc(1, error, "read local macOS metadata");
	}
	uint64_t obj = 0;
	int error = zfs_fskit_remote_create(remote, root, name, S_IFREG | 0600,
	    0, 0, &obj);
	if (error == EEXIST)
		errc(1, error, "create pool file");
	bool created = error == 0;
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
		    !same_time(before.st_mtimespec, after.st_mtimespec) ||
		    !same_time(before.st_ctimespec, after.st_ctimespec)) {
			action = "local source changed during upload";
			error = EIO;
		}
	}
	if (close(fd) != 0 && error == 0) {
		action = "close local source";
		error = errno;
	}
	if (mac && error == 0) {
		action = "save and verify pool macOS metadata";
		error = write_pool_mac_metadata(remote, obj, values);
	}
	free_mac_values(values);
	if (error == 0) {
		action = "sync pool";
		error = zfs_fskit_remote_sync(remote);
	}
	if (error != 0) {
		warnc(error, "%s", action);
		if (mac && created) {
			int cleanup = zfs_fskit_remote_remove(remote, root, name,
			    obj);
			if (cleanup == 0)
				cleanup = zfs_fskit_remote_reclaim(remote, obj);
			if (cleanup == 0)
				cleanup = zfs_fskit_remote_sync(remote);
			if (cleanup == 0)
				exit(1);
			warnc(cleanup, "roll back the new pool file");
		}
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
    const char *path, bool mac)
{
	uint64_t obj;
	zfs_item_attrs_t attr = {0};
	char resolved[ZFS_FSKIT_NAME_SIZE];
	bool absent;
	int error;
	if (mac) {
		error = zfs_fskit_remote_lookup_resolved(remote, root, name,
		    &obj, &attr, &absent, resolved, NULL);
	} else {
		error = zfs_fskit_remote_lookup(remote, root, name, &obj);
	}
	if (error != 0)
		errc(1, error, "find pool file");
	if (attr.obj_id == 0) {
		error = zfs_fskit_remote_getattr(remote, obj, &attr);
		if (error != 0)
			errc(1, error, "stat pool file");
	}
	if (!S_ISREG(attr.mode))
		errx(1, "pool source must be a regular file");
	if (attr.size > INT64_MAX)
		errc(1, EFBIG, "read pool file");

	mac_value_t values[MAC_VALUE_COUNT] = {0};
	acl_t acl = NULL;
	if (mac) {
		check_pool_appledouble(remote, root, resolved);
		error = read_mac_xattrs(remote, obj, -1, values);
		if (error == 0)
			error = decode_mac_acl(&values[MAC_ACL], &acl);
		if (error != 0)
			errc(1, error, "read pool macOS metadata");
	}
	int fd = mac ? create_mac_destination(path) :
	    open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY, 0600);
	if (fd < 0)
		err(1, "create local destination");
	const char *action = "download file";
	if (mac) {
		action = "check local destination permissions";
		error = check_mac_destination(fd);
	}
	if (error == 0) {
		action = "download file";
		error = download(remote, obj, fd, (off_t)attr.size);
	}
	if (mac && error == 0) {
		zfs_item_attrs_t after;
		action = "check pool source after download";
		error = zfs_fskit_remote_getattr(remote, obj, &after);
		if (error == 0 && (attr.size != after.size ||
		    !same_time(attr.mtime, after.mtime) ||
		    !same_time(attr.ctime, after.ctime))) {
			action = "pool source changed during download";
			error = EIO;
		}
	}
	if (mac && error == 0) {
		action = "restore and verify local macOS metadata";
		error = write_local_mac_metadata(fd, values, acl);
	}
	free_mac_values(values);
	if (acl != NULL)
		acl_free(acl);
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
	bool put_mac = argc == 5 && strcmp(operation, "put-mac") == 0;
	bool get_mac = argc == 5 && strcmp(operation, "get-mac") == 0;
	bool put = (argc == 5 && strcmp(operation, "put") == 0) || put_mac;
	bool get = (argc == 5 && strcmp(operation, "get") == 0) || get_mac;
	if (!list && !put && !get) {
		fputs("usage: zfs-fskit-files ls POOL\n"
		    "       zfs-fskit-files put POOL LOCAL_SOURCE NAME\n"
		    "       zfs-fskit-files get POOL NAME LOCAL_TARGET\n"
		    "       zfs-fskit-files put-mac POOL LOCAL_SOURCE NAME\n"
		    "       zfs-fskit-files get-mac POOL NAME LOCAL_TARGET\n"
		    "put-mac stores FinderInfo, the resource fork, and an ACL "
		    "backup.\n"
		    "get-mac applies the saved native ACL, including access "
		    "grants.\n", stderr);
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
		put_file(remote, root, argv[3], argv[4], put_mac);
	else if (get)
		get_file(remote, root, argv[3], argv[4], get_mac);
	else if ((error = list_files(remote, root)) != 0)
		errc(1, error, "list pool files");
	zfs_fskit_remote_close(remote);
	return (0);
}
