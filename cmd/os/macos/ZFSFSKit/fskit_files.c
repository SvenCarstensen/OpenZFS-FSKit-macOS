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
#include <sys/attr.h>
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
#define MAC_RENAME_BLOCKING_FLAGS (UF_IMMUTABLE | UF_APPEND)
#define MAC_PERMISSION_FLAGS (UF_NODUMP | UF_HIDDEN | MAC_RENAME_BLOCKING_FLAGS)
#define MAC_PERMISSION_VERSION 1

enum {
	MAC_ACL, MAC_FINDER_INFO, MAC_RESOURCE_FORK, MAC_PERMISSIONS,
	MAC_VALUE_COUNT
};

/*
 * The v1 record starts with five big-endian words. The remaining bytes
 * contain the canonical legacy ACL, with no trailing bytes for ACL absence.
 */
enum {
	MAC_PERMISSION_VERSION_WORD, MAC_PERMISSION_UID, MAC_PERMISSION_GID,
	MAC_PERMISSION_MODE, MAC_PERMISSION_FLAGS_WORD, MAC_PERMISSION_WORDS
};

#define MAC_PERMISSION_HEADER (MAC_PERMISSION_WORDS * sizeof (uint32_t))

static const struct {
	const char *name;
	size_t limit;
} mac_keys[MAC_VALUE_COUNT] = {
	[MAC_ACL] = { ZFS_FSKIT_ACL_BACKUP, MAC_ACL_MAX },
	[MAC_FINDER_INFO] = { XATTR_FINDERINFO_NAME, 32 },
	[MAC_RESOURCE_FORK] = { ZFS_FSKIT_RESOURCE_FORK,
	    ZFS_FSKIT_RESOURCE_FORK_MAX },
	[MAC_PERMISSIONS] = { ZFS_FSKIT_PERMISSIONS_BACKUP,
	    MAC_PERMISSION_HEADER + MAC_ACL_MAX },
};

typedef struct mac_value {
	void *data;	/* NULL means absent */
	size_t size;
} mac_value_t;

typedef struct mac_permissions {
	uint32_t uid, gid, mode, flags;
} mac_permissions_t;

static void
free_mac_values(mac_value_t values[MAC_VALUE_COUNT])
{
	for (size_t i = 0; i < MAC_VALUE_COUNT; i++)
		free(values[i].data);
}

static uint32_t
read_be32(const unsigned char *data, size_t offset)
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
	    read_be32(data, offsetof(struct kauth_filesec, fsec_magic)) !=
	    KAUTH_FILESEC_MAGIC)
		return (EINVAL);
	uint32_t count = read_be32(data, offsetof(struct kauth_filesec,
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
	if ((read_be32(data, offsetof(struct kauth_filesec, fsec_flags)) &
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
		uint32_t flags = read_be32(entry, offsetof(struct kauth_ace,
		    ace_flags));
		uint32_t kind = flags & KAUTH_ACE_KINDMASK;
		uint32_t rights = read_be32(entry, offsetof(struct kauth_ace,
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
validate_mac_permissions(const mac_permissions_t *permissions)
{
	if (permissions->uid == (uid_t)-1 || permissions->gid == (gid_t)-1 ||
	    (permissions->mode & ~(uint32_t)ALLPERMS) != 0)
		return (EINVAL);
	/* A backup supplied by someone else must never install set-ID code. */
	if ((permissions->mode & (S_ISUID | S_ISGID)) != 0 ||
	    (permissions->flags & ~(uint32_t)MAC_PERMISSION_FLAGS) != 0)
		return (ENOTSUP);
	return (0);
}

static int
encode_mac_permissions(const struct stat *attrs,
    mac_value_t values[MAC_VALUE_COUNT])
{
	mac_permissions_t permissions = { attrs->st_uid, attrs->st_gid,
	    attrs->st_mode & ALLPERMS, attrs->st_flags };
	int error = validate_mac_permissions(&permissions);
	if (error != 0)
		return (error);
	const mac_value_t *acl = &values[MAC_ACL];
	const uint32_t header[MAC_PERMISSION_WORDS] = {
		htonl(MAC_PERMISSION_VERSION), htonl(permissions.uid),
		htonl(permissions.gid), htonl(permissions.mode),
		htonl(permissions.flags),
	};
	size_t size = sizeof (header) + acl->size;
	unsigned char *data = malloc(size);
	if (data == NULL)
		return (ENOMEM);
	memcpy(data, header, sizeof (header));
	if (acl->data != NULL)
		memcpy(data + sizeof (header), acl->data, acl->size);
	values[MAC_PERMISSIONS] = (mac_value_t){ .data = data, .size = size };
	return (0);
}

static int
decode_mac_permissions(const mac_value_t values[MAC_VALUE_COUNT],
    mac_permissions_t *permissions)
{
	const mac_value_t *record = &values[MAC_PERMISSIONS];
	const mac_value_t *acl = &values[MAC_ACL];
	if (record->data == NULL)
		return (ENOATTR);
	if (record->size < MAC_PERMISSION_HEADER)
		return (EINVAL);
	const unsigned char *data = record->data;
	if (read_be32(data, MAC_PERMISSION_VERSION_WORD * sizeof (uint32_t)) !=
	    MAC_PERMISSION_VERSION)
		return (ENOTSUP);
	/*
	 * The preceding legacy ACL decode validated these bytes, including
	 * entry order. An absent ACL has no bytes in either record.
	 */
	if (record->size - MAC_PERMISSION_HEADER != acl->size ||
	    (acl->data != NULL &&
	    memcmp(data + MAC_PERMISSION_HEADER, acl->data, acl->size) != 0))
		return (EINVAL);
	*permissions = (mac_permissions_t){
		.uid = read_be32(data, MAC_PERMISSION_UID * sizeof (uint32_t)),
		.gid = read_be32(data, MAC_PERMISSION_GID * sizeof (uint32_t)),
		.mode = read_be32(data, MAC_PERMISSION_MODE * sizeof (uint32_t)),
		.flags = read_be32(data, MAC_PERMISSION_FLAGS_WORD *
		    sizeof (uint32_t)),
	};
	return (validate_mac_permissions(permissions));
}

static int
read_mac_xattrs(zfs_fskit_remote_t *remote, uint64_t obj, int fd,
    mac_value_t values[MAC_VALUE_COUNT], bool full)
{
	for (size_t i = remote != NULL ? MAC_ACL : MAC_FINDER_INFO;
	    i < (full ? MAC_VALUE_COUNT : MAC_PERMISSIONS); i++) {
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
check_local_mac_xattrs(int fd, const mac_value_t values[MAC_VALUE_COUNT])
{
	for (size_t i = MAC_FINDER_INFO; i < MAC_PERMISSIONS; i++) {
		const char *name = mac_keys[i].name;
		const mac_value_t *value = &values[i];
		ssize_t actual = fgetxattr(fd, name, transfer_buffer,
		    sizeof (transfer_buffer), 0, 0);
		int error = check_mac_value(value, actual < 0 ? errno : 0,
		    actual < 0 ? 0 : (size_t)actual);
		if (error != 0)
			return (error);
	}
	return (0);
}

static int
write_local_mac_xattrs(int fd, const mac_value_t values[MAC_VALUE_COUNT])
{
	for (size_t i = MAC_FINDER_INFO; i < MAC_PERMISSIONS; i++) {
		const mac_value_t *value = &values[i];
		if (value->data != NULL && fsetxattr(fd, mac_keys[i].name,
		    value->data, value->size, 0, XATTR_CREATE) != 0)
			return (errno);
	}
	return (check_local_mac_xattrs(fd, values));
}

static int
check_local_acl(int fd, const mac_value_t *source)
{
	mac_value_t readback = {0};
	int error = read_local_acl(fd, &readback);
	if (error == 0 && (readback.size != source->size ||
	    (readback.data == NULL) != (source->data == NULL) ||
	    (source->data != NULL &&
	    memcmp(readback.data, source->data, source->size) != 0)))
		error = EIO;
	free(readback.data);
	return (error);
}

static int
set_local_mac_permissions(int fd, const mac_permissions_t *permissions,
    acl_t acl)
{
	struct stat before;
	if (fstat(fd, &before) != 0)
		return (errno);
	/*
	 * Darwin takes these fields in attribute-bit order, with their
	 * native alignment. Issue one security update so an ACL and mode
	 * never temporarily grant more access than the saved combination.
	 */
	struct attrlist request = {
		.bitmapcount = ATTR_BIT_MAP_COUNT,
		.commonattr = ATTR_CMN_ACCESSMASK | ATTR_CMN_FLAGS |
		    ATTR_CMN_EXTENDED_SECURITY,
	};
	uint32_t buffer[4 + sizeof (attrreference_t) / sizeof (uint32_t) +
	    MAC_ACL_MAX / sizeof (uint32_t)];
	size_t count = 0;
	if (before.st_uid != permissions->uid) {
		request.commonattr |= ATTR_CMN_OWNERID;
		buffer[count++] = permissions->uid;
	}
	if (before.st_gid != permissions->gid) {
		request.commonattr |= ATTR_CMN_GRPID;
		buffer[count++] = permissions->gid;
	}
	buffer[count++] = permissions->mode;
	buffer[count++] = permissions->flags;
	uint32_t *acl_data = buffer + count +
	    sizeof (attrreference_t) / sizeof (uint32_t);
	size_t acl_size = KAUTH_FILESEC_SIZE(0);
	if (acl != NULL) {
		ssize_t copied = acl_copy_ext_native(acl_data, acl, MAC_ACL_MAX);
		if (copied < 0)
			return (errno);
		acl_size = (size_t)copied;
	} else {
		struct kauth_filesec empty = { .fsec_magic = KAUTH_FILESEC_MAGIC };
		empty.fsec_entrycount = KAUTH_FILESEC_NOACL;
		memcpy(acl_data, &empty, acl_size);
	}
	const attrreference_t reference = {
		.attr_dataoffset = sizeof (reference),
		.attr_length = (uint32_t)acl_size,
	};
	memcpy(buffer + count, &reference, sizeof (reference));
	if (fsetattrlist(fd, &request, buffer, count * sizeof (uint32_t) +
	    sizeof (reference) + acl_size, 0) != 0)
		return (errno);
	return (0);
}

static int
check_local_mac_permissions(int fd, const mac_permissions_t *permissions,
    const mac_value_t *acl)
{
	struct stat attrs;
	if (fstat(fd, &attrs) != 0)
		return (errno);
	if (!S_ISREG(attrs.st_mode) || attrs.st_uid != permissions->uid ||
	    attrs.st_gid != permissions->gid ||
	    (attrs.st_mode & ALLPERMS) != permissions->mode ||
	    attrs.st_flags != permissions->flags)
		return (EIO);
	return (check_local_acl(fd, acl));
}

static filesec_t
create_noinherit_security(mode_t mode)
{
	/* Suppress inheritance atomically, before another user can open it. */
	filesec_t security = filesec_init();
	if (security == NULL)
		return (NULL);
	acl_t empty = acl_init(0);
	acl_flagset_t flags;
	bool valid = empty != NULL &&
	    acl_get_flagset_np(empty, &flags) == 0 &&
	    acl_add_flag_np(flags, ACL_FLAG_NO_INHERIT) == 0 &&
	    filesec_set_property(security, FILESEC_ACL, &empty) == 0 &&
	    filesec_set_property(security, FILESEC_MODE, &mode) == 0;
	int error = errno;
	if (empty != NULL)
		acl_free(empty);
	if (!valid) {
		filesec_free(security);
		errno = error;
		return (NULL);
	}
	return (security);
}

static int
create_mac_destination(const char *path)
{
	filesec_t security = create_noinherit_security(0600);
	if (security == NULL)
		return (-1);
	int fd = openx_np(path, O_WRONLY | O_CREAT | O_EXCL |
	    O_NOFOLLOW_ANY | O_CLOEXEC, security);
	int error = errno;
	filesec_free(security);
	errno = error;
	return (fd);
}

static int
check_mac_destination(int fd)
{
	int error = check_mac_destination_mode(fd);
	const mac_value_t empty = {0};
	return (error != 0 ? error : check_local_acl(fd, &empty));
}

typedef struct mac_stage {
	int parent_fd, dir_fd;
	const char *target;
	char dirname[64];
	bool published;
} mac_stage_t;

static int
create_mac_stage(const char *path, mac_stage_t *stage, int *fd)
{
	char *parent = NULL;
	const char *slash = strrchr(path, '/');
	stage->target = slash == NULL ? path : slash + 1;
	if (*stage->target == '\0' || strcmp(stage->target, ".") == 0 ||
	    strcmp(stage->target, "..") == 0)
		return (EINVAL);
	if (slash != NULL && slash != path) {
		parent = strndup(path, (size_t)(slash - path));
		if (parent == NULL)
			return (ENOMEM);
	}
	stage->parent_fd = open(parent != NULL ? parent :
	    slash != NULL ? "/" : ".", O_SEARCH | O_NOFOLLOW_ANY | O_CLOEXEC);
	int error = errno;
	free(parent);
	if (stage->parent_fd < 0)
		return (error);
	struct stat attrs;
	if (fstatat(stage->parent_fd, stage->target, &attrs,
	    AT_SYMLINK_NOFOLLOW) == 0)
		return (EEXIST);
	if (errno != ENOENT)
		return (errno);

	filesec_t security = create_noinherit_security(0700);
	if (security == NULL)
		return (errno);
	/*
	 * mkdirx_np atomically suppresses ACL inheritance and has no
	 * dirfd variant. This standalone CLI can use the pinned parent
	 * as its working directory for the rest of the subcommand.
	 */
	error = fchdir(stage->parent_fd) != 0 ? errno : 0;
	if (error == 0) {
		char dirname[sizeof (stage->dirname)];
		(void) snprintf(dirname, sizeof (dirname),
		    ".zfs-fskit-restore-%08x%08x%08x", arc4random(),
		    arc4random(), arc4random());
		if (mkdirx_np(dirname, security) != 0)
			error = errno;
		else
			(void) strlcpy(stage->dirname, dirname, sizeof (stage->dirname));
	}
	filesec_free(security);
	if (error != 0)
		return (error);

	stage->dir_fd = openat(stage->parent_fd, stage->dirname,
	    O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC);
	if (stage->dir_fd < 0)
		return (errno);
	if (fstat(stage->dir_fd, &attrs) != 0)
		return (errno);
	if ((attrs.st_mode & ALLPERMS) != 0700 || attrs.st_uid != geteuid())
		return (EPERM);
	const mac_value_t empty = {0};
	error = check_local_acl(stage->dir_fd, &empty);
	if (error != 0)
		return (error);
	*fd = openat(stage->dir_fd, "file", O_WRONLY | O_CREAT | O_EXCL |
	    O_NOFOLLOW_ANY | O_CLOEXEC, 0600);
	return (*fd < 0 ? errno : 0);
}

static int
publish_mac_stage(mac_stage_t *stage)
{
	if (renameatx_np(stage->dir_fd, "file", stage->parent_fd,
	    stage->target, RENAME_EXCL | RENAME_NOFOLLOW_ANY) != 0)
		return (errno);
	stage->published = true;
	return (0);
}

static int
sync_file(int fd)
{
	int status;
	do {
		status = fsync(fd);
	} while (status < 0 && errno == EINTR);
	return (status < 0 ? errno : 0);
}

static int
clear_mac_lock_flags(int fd)
{
	struct stat attrs;
	if (fstat(fd, &attrs) != 0)
		return (errno);
	if ((attrs.st_flags & MAC_RENAME_BLOCKING_FLAGS) != 0 &&
	    fchflags(fd, attrs.st_flags & ~MAC_RENAME_BLOCKING_FLAGS) != 0)
		return (errno);
	return (0);
}

static int
restrict_mac_destination(int fd, const mac_permissions_t *restricted)
{
	const mac_value_t empty = {0};
	int error = clear_mac_lock_flags(fd);
	if (error == 0)
		error = set_local_mac_permissions(fd, restricted, NULL);
	if (error == 0)
		error = check_local_mac_permissions(fd, restricted, &empty);
	return (error);
}

static int
restore_mac_permissions(mac_stage_t *stage, int fd,
    const mac_permissions_t *permissions,
    const mac_value_t values[MAC_VALUE_COUNT], acl_t acl)
{
	struct stat initial;
	if (fstat(fd, &initial) != 0)
		return (errno);
	int error = set_local_mac_permissions(fd, permissions, acl);
	if (error == 0)
		error = check_local_mac_permissions(fd, permissions, &values[MAC_ACL]);
	if (error == 0)
		error = check_local_mac_xattrs(fd, values);
	if (error == 0)
		error = sync_file(fd);
	if (error != 0)
		return (error);
	if ((permissions->flags & MAC_RENAME_BLOCKING_FLAGS) == 0) {
		error = publish_mac_stage(stage);
		if (error != EACCES && error != EPERM)
			return (error);
	}
	/*
	 * Immutable and append-only flags or a delete-denying ACL can prevent
	 * rename. Publish a restrictive inode in that case, then install the
	 * permissions already verified in private in one native request.
	 */
	const mac_permissions_t restricted = { initial.st_uid, initial.st_gid,
	    0600, initial.st_flags & ~MAC_RENAME_BLOCKING_FLAGS };
	error = restrict_mac_destination(fd, &restricted);
	if (error == 0)
		error = publish_mac_stage(stage);
	if (error == 0)
		error = set_local_mac_permissions(fd, permissions, acl);
	if (error == 0)
		error = check_local_mac_permissions(fd, permissions, &values[MAC_ACL]);
	if (error == 0)
		error = check_local_mac_xattrs(fd, values);
	if (error == 0)
		error = sync_file(fd);
	if (error != 0 && stage->published) {
		int cleanup = restrict_mac_destination(fd, &restricted);
		if (cleanup != 0)
			warnc(cleanup, "restrict permissions on the published file");
	}
	return (error);
}

static void
clean_mac_stage(mac_stage_t *stage, int fd, bool failed)
{
	if (fd >= 0 && failed && !stage->published) {
		int error = clear_mac_lock_flags(fd);
		if (error != 0)
			warnc(error, "clear flags on staged file");
		if (unlinkat(stage->dir_fd, "file", 0) != 0) {
			error = errno;
			struct stat attrs;
			if ((error == EACCES || error == EPERM) &&
			    fstat(fd, &attrs) == 0) {
				const mac_permissions_t restricted = { attrs.st_uid,
				    attrs.st_gid, 0600,
				    attrs.st_flags & ~MAC_RENAME_BLOCKING_FLAGS };
				if (restrict_mac_destination(fd, &restricted) == 0 &&
				    unlinkat(stage->dir_fd, "file", 0) == 0)
					error = 0;
			}
			if (error != 0)
				warnc(error, "remove staged file");
		}
	}
	if (stage->dir_fd >= 0)
		(void) close(stage->dir_fd);
	if (stage->dirname[0] != '\0' &&
	    unlinkat(stage->parent_fd, stage->dirname, AT_REMOVEDIR) != 0)
		warn("remove staging directory %s", stage->dirname);
	if (stage->parent_fd >= 0)
		(void) close(stage->parent_fd);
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
    const char *name, bool mac, bool full)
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
			error = read_mac_xattrs(NULL, 0, fd, values, false);
		if (error != 0)
			errc(1, error, "read local macOS metadata");
		error = encode_mac_permissions(&before, values);
		if (error == ENOTSUP && !full)
			warnc(error, "skip full macOS permissions");
		else if (error != 0)
			errc(1, error, "read local macOS permissions");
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
		    !same_time(before.st_ctimespec, after.st_ctimespec) ||
		    (mac && (before.st_uid != after.st_uid ||
		    before.st_gid != after.st_gid || before.st_mode != after.st_mode ||
		    before.st_flags != after.st_flags))) {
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
    const char *path, bool mac, bool full)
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
	mac_permissions_t permissions = {0};
	if (mac) {
		check_pool_appledouble(remote, root, resolved);
		error = read_mac_xattrs(remote, obj, -1, values, full);
		if (error == 0)
			error = decode_mac_acl(&values[MAC_ACL], &acl);
		if (error != 0)
			errc(1, error, "read pool macOS metadata");
		if (full) {
			error = decode_mac_permissions(values, &permissions);
			if (error != 0)
				errc(1, error, "read pool macOS permissions");
		}
	}
	mac_stage_t stage = { .parent_fd = -1, .dir_fd = -1 };
	int fd = -1;
	if (full) {
		error = create_mac_stage(path, &stage, &fd);
		if (error != 0) {
			clean_mac_stage(&stage, fd, true);
			errc(1, error, "stage local destination");
		}
	} else {
		fd = mac ? create_mac_destination(path) :
		    open(path, O_WRONLY | O_CREAT | O_EXCL |
		    O_NOFOLLOW_ANY, 0600);
		if (fd < 0)
			err(1, "create local destination");
	}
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
		error = write_local_mac_xattrs(fd, values);
	}
	if (mac && error == 0) {
		action = "sync local data before restoring permissions";
		error = sync_file(fd);
	}
	if (mac && error == 0) {
		action = "restore and verify local macOS permissions";
		if (full) {
			error = restore_mac_permissions(&stage, fd, &permissions,
			    values, acl);
		} else {
			if (acl != NULL &&
			    acl_set_fd_np(fd, acl, ACL_TYPE_EXTENDED) != 0)
				error = errno;
			if (error == 0)
				error = check_mac_destination_mode(fd);
			if (error == 0)
				error = check_local_acl(fd, &values[MAC_ACL]);
		}
	}
	free_mac_values(values);
	if (acl != NULL)
		acl_free(acl);
	if (!full && error == 0) {
		action = "sync local destination";
		error = sync_file(fd);
	}
	if (full)
		clean_mac_stage(&stage, fd, error != 0);
	if (close(fd) != 0 && error == 0) {
		action = "close local destination";
		error = errno;
	}
	if (error != 0) {
		if (full && !stage.published)
			errc(1, error, "%s", action);
		warnc(error, "%s", action);
		if (full)
			errx(1, "full restore failed after publishing the file");
		errx(1, "the new local destination may be incomplete");
	}
}

int
main(int argc, char **argv)
{
	const char *operation = argc > 1 ? argv[1] : "";
	bool list = argc == 3 && strcmp(operation, "ls") == 0;
	bool put_full = argc == 5 && strcmp(operation, "put-mac-full") == 0;
	bool get_full = argc == 5 && strcmp(operation, "get-mac-full") == 0;
	bool put_mac = put_full || (argc == 5 && strcmp(operation, "put-mac") == 0);
	bool get_mac = get_full || (argc == 5 && strcmp(operation, "get-mac") == 0);
	bool put = (argc == 5 && strcmp(operation, "put") == 0) || put_mac;
	bool get = (argc == 5 && strcmp(operation, "get") == 0) || get_mac;
	if (!list && !put && !get) {
		fputs("usage: zfs-fskit-files ls POOL\n"
		    "       zfs-fskit-files put POOL LOCAL_SOURCE NAME\n"
		    "       zfs-fskit-files get POOL NAME LOCAL_TARGET\n"
		    "       zfs-fskit-files put-mac POOL LOCAL_SOURCE NAME\n"
		    "       zfs-fskit-files get-mac POOL NAME LOCAL_TARGET\n"
		    "       zfs-fskit-files put-mac-full POOL LOCAL_SOURCE NAME\n"
		    "       zfs-fskit-files get-mac-full POOL NAME LOCAL_TARGET\n"
		    "put-mac stores FinderInfo, the resource fork, the native "
		    "ACL, and supported permissions.\n"
		    "get-mac applies the saved native ACL, including access "
		    "grants, to a mode-0600 file.\n"
		    "The -full modes require exact native owner, group, mode, "
		    "ACL, and supported BSD flags.\n", stderr);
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
		put_file(remote, root, argv[3], argv[4], put_mac, put_full);
	else if (get)
		get_file(remote, root, argv[3], argv[4], get_mac, get_full);
	else if ((error = list_files(remote, root)) != 0)
		errc(1, error, "list pool files");
	zfs_fskit_remote_close(remote);
	return (0);
}
