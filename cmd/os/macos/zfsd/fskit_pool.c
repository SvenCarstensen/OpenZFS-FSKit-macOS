/* SPDX-License-Identifier: CDDL-1.0 */

#define	FSKIT_NO_POSIX_WRAPPER
#include <sys/zfs_context.h>
#include <sys/dmu_objset.h>
#include <sys/dmu_tx.h>
#include <sys/dsl_dataset.h>
#include <sys/dsl_pool.h>
#include <sys/dsl_scan.h>
#include <sys/sa.h>
#include <sys/spa.h>
#include <sys/spa_impl.h>
#include <sys/txg.h>
#include <sys/vdev.h>
#include <sys/vdev_impl.h>
#include <sys/zap.h>
#include <sys/zfs_znode.h>
#include <sys/zfs_sa.h>
#include <libzpool.h>
#include <libzutil.h>
#include <zfs_namecheck.h>
#include <sys/file.h>

#include "fskit_pool.h"
#include "../ZFSFSKit/zfs_fskit.h"

_Static_assert(FSKIT_POOL_VDEVS == ZFS_FSKIT_DISK_VDEVS,
    "disk pool and writable bridge must use the same member limit");

typedef struct fskit_pool_file {
	char path[MAXPATHLEN];
	int fd;
	dev_t device;
	ino_t inode;
	boolean_t vdev_open;
	boolean_t read_only;
	boolean_t disk;
	dev_t raw_device;
	uint64_t bytes;
	uint32_t block_size;
} fskit_pool_file_t;

/* A directory can never be admitted to the file descriptor registry. */
static const char missing_path[] = ZFS_FSKIT_DISK_MISSING_PATH;
/* A valid label path which is deliberately never admitted to the registry. */
static const char rebuild_missing_path[] = ZFS_FSKIT_DISK_REBUILD_MISSING_PATH;
static const char lab_pool_comment[] = "openzfs-fskit-lab-v1";

/* Control calls serialize separately from the I/O workers opening vdevs. */
static pthread_mutex_t pool_lock = PTHREAD_MUTEX_INITIALIZER;
extern boolean_t spa_mode_readable_spacemaps;
static pthread_mutex_t files_lock = PTHREAD_MUTEX_INITIALIZER;
static fskit_pool_file_t files[FSKIT_POOL_VDEVS + 1];
static size_t file_count;
static size_t replaced;
static char pool_name[ZFS_MAX_DATASET_NAME_LEN];
static boolean_t initialized;
static boolean_t recovery_pending;
static boolean_t pool_read_only;
static boolean_t disk_writes_allowed;
static uint64_t disk_pool_guid, disk_top_guid, disk_missing_guid;
static zfs_fskit_disk_topology_t disk_topology;
static zfs_fskit_disk_t disk_manifest[FSKIT_POOL_VDEVS];

static const struct {
	const char *argument;
	const char *name;
} disk_layouts[] = {
	{ "mirror", "MIRROR" },
	{ "raidz1", "RAIDZ1" },
	{ "raidz2", "RAIDZ2" },
	{ "raidz3", "RAIDZ3" }
};

static void create_zpl(objset_t *, nvlist_t *, dmu_tx_t *);
static int wait_for_replacement(const char *, const char *, const char *);
static int check_disk_io_errors(const char *, boolean_t);

static int
open_pinned_vdev(const char *path, int flags, int *fd)
{
	int error = ENOENT;

	if (flags & (O_CREAT | O_TRUNC | O_APPEND))
		return (EACCES);
	if (strcmp(path, missing_path) == 0 || strcmp(path, rebuild_missing_path) == 0)
		return (ENOENT);

	pthread_mutex_lock(&files_lock);
	for (size_t i = 0; i < file_count; i++) {
		if (files[i].vdev_open && strcmp(path, files[i].path) == 0) {
			if ((flags & O_ACCMODE) != O_RDONLY &&
			    (files[i].read_only ||
			    (files[i].disk && !disk_writes_allowed))) {
				error = EROFS;
				break;
			}
			if (files[i].disk) {
				dev_t device;
				error = zfs_fskit_disk_identity(path, files[i].fd,
				    &device);
				if (error == 0 && device != files[i].raw_device)
					error = ENXIO;
				if (error != 0)
					break;
			}
			*fd = fcntl(files[i].fd, F_DUPFD_CLOEXEC, 0);
			error = *fd < 0 ? errno : 0;
			break;
		}
	}
	pthread_mutex_unlock(&files_lock);
	return (error);
}

/*
 * Reserve all bytes before publishing the file to the pool. Sparse backing
 * files are useful in tests, but a full backing volume can stall pool I/O.
 * Fail closed on file systems without persistent preallocation.
 */
#ifndef FSKIT_RESERVE_CHUNK
#define	FSKIT_RESERVE_CHUNK	(UINT64_C(16) << 30)
#endif

static int
reserve_space(int fd, uint64_t bytes)
{
	/*
	 * A single nearly volume-sized allocation can exceed APFS's
	 * transaction space budget even on an empty volume. Advance the
	 * logical EOF after each persistent reservation. F_PEOFPOSMODE
	 * appends the next allocation at the physical end of the file.
	 */
	for (uint64_t offset = 0; offset < bytes; ) {
		uint64_t length = MIN(bytes - offset, FSKIT_RESERVE_CHUNK);
		fstore_t store = {
			.fst_flags = F_ALLOCATEALL | F_ALLOCATEPERSIST,
			.fst_posmode = F_PEOFPOSMODE,
			.fst_length = (off_t)length
		};
		if (fcntl(fd, F_PREALLOCATE, &store) == -1)
			return (errno);
		if (store.fst_bytesalloc < (off_t)length)
			return (ENOSPC);
		offset += length;
		if (ftruncate(fd, (off_t)offset))
			return (errno);
	}
	if (fsync(fd))
		return (errno);
	struct stat st;
	if (fstat(fd, &st))
		return (errno);
	return (st.st_size == (off_t)bytes &&
	    st.st_blocks >= (off_t)(bytes / 512) ? 0 : ENOSPC);
}

static int
remember_file(const char *path, boolean_t vdev_open, boolean_t read_only,
    uint64_t new_bytes)
{
	struct stat before, after;
	char canonical[MAXPATHLEN];
	int fd, error;
	int flags = (read_only ? O_RDONLY : O_RDWR) | O_CLOEXEC | O_NONBLOCK;

	if (!path || *path != '/' || !strncmp(path, "/dev/", 5))
		return (EINVAL);
	if (new_bytes) {
		if (read_only || new_bytes < SPA_MINDEVSIZE ||
		    new_bytes > INT64_MAX || (new_bytes & 4095))
			return (EINVAL);
		flags |= O_CREAT | O_EXCL;
	} else {
		if (lstat(path, &before))
			return (errno);
		if (!S_ISREG(before.st_mode) || before.st_nlink != 1 ||
		    before.st_uid != geteuid() || (before.st_mode & 077))
			return (EINVAL);
	}
#ifdef O_NOFOLLOW_ANY
	flags |= O_NOFOLLOW_ANY;
#else
	flags |= O_NOFOLLOW;
#endif
	fd = open(path, flags, 0600);
	if (fd < 0)
		return (errno);
	if (fstat(fd, &after) || !realpath(path, canonical)) {
		error = errno;
		goto fail;
	}
	if (!S_ISREG(after.st_mode) || after.st_nlink != 1 ||
	    after.st_uid != geteuid() || (after.st_mode & 077) ||
	    (!new_bytes && (after.st_dev != before.st_dev ||
	    after.st_ino != before.st_ino))) {
		error = EINVAL;
		goto fail;
	}
	for (size_t i = 0; i < file_count; i++) {
		if (!strcmp(canonical, files[i].path) ||
		    (after.st_dev == files[i].device &&
		    after.st_ino == files[i].inode)) {
			error = EEXIST;
			goto fail;
		}
	}
	if (flock(fd, LOCK_EX | LOCK_NB)) {
		error = errno;
		goto fail;
	}
	if (new_bytes) {
		error = reserve_space(fd, new_bytes);
		if (error)
			goto fail;
	} else if (after.st_size < SPA_MINDEVSIZE) {
		error = EOVERFLOW;
		goto fail;
	}

	pthread_mutex_lock(&files_lock);
	fskit_pool_file_t *file = &files[file_count++];
	*file = (fskit_pool_file_t){ 0 };
	(void) strlcpy(file->path, canonical, sizeof (file->path));
	file->fd = fd;
	file->device = after.st_dev;
	file->inode = after.st_ino;
	file->vdev_open = vdev_open;
	file->read_only = read_only;
	pthread_mutex_unlock(&files_lock);
	return (0);

fail:
	if (new_bytes)
		(void) ftruncate(fd, 0);
	(void) close(fd);
	return (error);
}

static int
remember_disk(const char *path, int source_fd, boolean_t read_only,
    boolean_t vdev_open)
{
	if (strcmp(path, rebuild_missing_path) == 0)
		return (EINVAL);
	int fd = fcntl(source_fd, F_DUPFD_CLOEXEC, 0);
	if (fd < 0)
		return (errno);

	dev_t device;
	uint64_t bytes;
	uint32_t block_size;
	int error = zfs_fskit_disk_identity(path, fd, &device);
	if (error != 0)
		goto fail;

	int flags = fcntl(fd, F_GETFL);
	if (flags < 0) {
		error = errno;
		goto fail;
	}
	if ((flags & O_ACCMODE) != (read_only ? O_RDONLY : O_RDWR) ||
	    (flags & O_APPEND) != 0) {
		error = EACCES;
		goto fail;
	}
	for (size_t i = 0; i < file_count; i++) {
		if (device == files[i].raw_device ||
		    strcmp(path, files[i].path) == 0) {
			error = EEXIST;
			goto fail;
		}
	}
	error = libzpool_disk_geometry(fd, &bytes, &block_size);
	if (error != 0)
		goto fail;
	if (P2ALIGN_TYPED(bytes, sizeof (vdev_label_t), uint64_t) <
	    SPA_MINDEVSIZE) {
		error = EOVERFLOW;
		goto fail;
	}

	pthread_mutex_lock(&files_lock);
	fskit_pool_file_t *file = &files[file_count++];
	*file = (fskit_pool_file_t){
		.fd = fd, .vdev_open = vdev_open, .read_only = read_only,
		.disk = B_TRUE, .raw_device = device, .bytes = bytes,
		.block_size = block_size
	};
	(void) strlcpy(file->path, path, sizeof (file->path));
	pthread_mutex_unlock(&files_lock);
	return (0);

fail:
	(void) close(fd);
	return (error);
}

static void
forget_file(size_t index)
{
	pthread_mutex_lock(&files_lock);
	(void) close(files[index].fd);
	file_count--;
	if (index != file_count)
		files[index] = files[file_count];
	pthread_mutex_unlock(&files_lock);
}

static void
forget_all_files(void)
{
	while (file_count > 0)
		forget_file(file_count - 1);
	pthread_mutex_lock(&files_lock);
	disk_writes_allowed = B_FALSE;
	pthread_mutex_unlock(&files_lock);
	disk_pool_guid = 0;
	disk_top_guid = 0;
	disk_missing_guid = 0;
	disk_topology = (zfs_fskit_disk_topology_t){ 0 };
	memset(disk_manifest, 0, sizeof (disk_manifest));
}

static int
check_blank(int fd)
{
	static const unsigned char zeros[64 * 1024];
	unsigned char data[sizeof (zeros)];
	struct stat st;
	off_t offset = 0;
	boolean_t sparse = B_TRUE;

	if (fstat(fd, &st) != 0)
		return (errno);
	while (offset < st.st_size) {
		off_t end = st.st_size;
		if (sparse) {
			off_t start = lseek(fd, offset, SEEK_DATA);
			if (start < 0 && errno == ENXIO)
				return (0);
			if (start < 0 && (errno == EINVAL || errno == ENOTSUP)) {
				sparse = B_FALSE;
			} else if (start < 0) {
				return (errno);
			} else {
				end = lseek(fd, start, SEEK_HOLE);
				if (end < 0)
					return (errno);
				offset = start;
			}
		}

		while (offset < end) {
			size_t length = MIN(end - offset, sizeof (data));
			ssize_t count = pread(fd, data, length, offset);
			if (count < 0 && errno == EINTR)
				continue;
			if (count <= 0)
				return (count == 0 ? EIO : errno);
			if (memcmp(data, zeros, count) != 0)
				return (EEXIST);
			offset += count;
		}
	}
	return (0);
}

int
fskit_pool_init(void)
{
	int error = 0;

	pthread_mutex_lock(&pool_lock);
	if (!initialized) {
		kernel_set_file_open_hook(open_pinned_vdev);
		kernel_set_zpl_create_hook(create_zpl);
		error = zfs_fskit_init_writable_engine();
		if (error == 0)
			initialized = B_TRUE;
		else {
			kernel_set_zpl_create_hook(NULL);
			kernel_set_file_open_hook(NULL);
		}
	}
	pthread_mutex_unlock(&pool_lock);
	return (error);
}

void
fskit_pool_fini(void)
{
	pthread_mutex_lock(&pool_lock);
	if (initialized && pool_name[0] == '\0') {
		zfs_fskit_fini_writable_engine();
		kernel_set_zpl_create_hook(NULL);
		kernel_set_file_open_hook(NULL);
		initialized = B_FALSE;
	}
	pthread_mutex_unlock(&pool_lock);
}

static int
check_pool(const char *pool)
{
	if (!initialized || pool == NULL || pool_namecheck(pool, NULL, NULL))
		return (EINVAL);
	if (recovery_pending || strcmp(pool, pool_name) != 0)
		return (ENOENT);
	return (0);
}

static nvlist_t *
new_vdev(const char *type)
{
	nvlist_t *vdev = fnvlist_alloc();
	fnvlist_add_string(vdev, ZPOOL_CONFIG_TYPE, type);
	return (vdev);
}

static nvlist_t *
file_vdev(const char *path)
{
	nvlist_t *vdev = new_vdev(VDEV_TYPE_FILE);
	fnvlist_add_string(vdev, ZPOOL_CONFIG_PATH, path);
	return (vdev);
}

static nvlist_t *
pool_props(void)
{
	nvlist_t *props = fnvlist_alloc();

	/* A nonempty altroot keeps the initial default cache path empty. */
	fnvlist_add_string(props, zpool_prop_to_name(ZPOOL_PROP_ALTROOT), "/");
	fnvlist_add_string(props, zpool_prop_to_name(ZPOOL_PROP_CACHEFILE),
	    "none");
	return (props);
}

/* Bootstrap the ZPL while the new objset's root block pointer is a hole. */
static void
create_zpl(objset_t *os, nvlist_t *props, dmu_tx_t *tx)
{
	sa_attr_type_t *attrs;
	sa_handle_t *sa;
	sa_bulk_attr_t bulk[ZPL_END];
	uint64_t version = fnvlist_lookup_uint64(props, ZPL_VERSION_STR);
	uint64_t mode = S_IFDIR | 0755, uid = geteuid(), gid = getegid();
	uint64_t size = 2, links = 2, generation = dmu_tx_get_txg(tx);
	uint64_t flags = ZFS_ARCHIVE | ZFS_AV_MODIFIED | ZFS_ACL_TRIVIAL;
	uint64_t time[2], root, sa_object, unlinked;
	struct timespec now;
	int count = 0;
	uint32_t read_execute = ACE_READ_DATA | ACE_EXECUTE | ACE_READ_ACL |
	    ACE_READ_ATTRIBUTES | ACE_READ_NAMED_ATTRS | ACE_SYNCHRONIZE;
	zfs_ace_hdr_t acl[] = {
		{ ACE_ACCESS_ALLOWED_ACE_TYPE, ACE_OWNER,
		    read_execute | ACE_WRITE_DATA | ACE_APPEND_DATA |
		    ACE_DELETE_CHILD | ACE_WRITE_ATTRIBUTES |
		    ACE_WRITE_NAMED_ATTRS | ACE_WRITE_ACL | ACE_WRITE_OWNER },
		{ ACE_ACCESS_ALLOWED_ACE_TYPE, ACE_GROUP | ACE_IDENTIFIER_GROUP,
		    read_execute },
		{ ACE_ACCESS_ALLOWED_ACE_TYPE, ACE_EVERYONE, read_execute },
	};
	uint64_t acl_count = ARRAY_SIZE(acl);

	VERIFY0(zap_create_claim(os, MASTER_NODE_OBJ, DMU_OT_MASTER_NODE,
	    DMU_OT_NONE, 0, tx));
	sa_object = zap_create(os, DMU_OT_SA_MASTER_NODE, DMU_OT_NONE, 0, tx);
	unlinked = zap_create(os, DMU_OT_UNLINKED_SET, DMU_OT_NONE, 0, tx);
	VERIFY0(zap_add(os, MASTER_NODE_OBJ, ZPL_VERSION_STR,
	    sizeof (version), 1, &version, tx));
	VERIFY0(zap_add(os, MASTER_NODE_OBJ, ZFS_SA_ATTRS,
	    sizeof (sa_object), 1, &sa_object, tx));
	VERIFY0(zap_add(os, MASTER_NODE_OBJ, ZFS_UNLINKED_SET,
	    sizeof (unlinked), 1, &unlinked, tx));
	VERIFY0(sa_setup(os, sa_object, zfs_attr_table, ZPL_END, &attrs));

	root = zap_create_norm(os, 0, DMU_OT_DIRECTORY_CONTENTS, DMU_OT_SA,
	    dmu_bonus_max(), tx);
	VERIFY0(sa_handle_get(os, root, NULL, SA_HDL_PRIVATE, &sa));
	gethrestime(&now);
	time[0] = now.tv_sec;
	time[1] = now.tv_nsec;
#define	ROOT_ATTR(attr, value) \
	SA_ADD_BULK_ATTR(bulk, count, attrs[attr], NULL, \
	    &(value), sizeof (value))
	ROOT_ATTR(ZPL_MODE, mode);
	ROOT_ATTR(ZPL_SIZE, size);
	ROOT_ATTR(ZPL_GEN, generation);
	ROOT_ATTR(ZPL_UID, uid);
	ROOT_ATTR(ZPL_GID, gid);
	ROOT_ATTR(ZPL_PARENT, root);
	ROOT_ATTR(ZPL_FLAGS, flags);
	ROOT_ATTR(ZPL_ATIME, time);
	ROOT_ATTR(ZPL_MTIME, time);
	ROOT_ATTR(ZPL_CTIME, time);
	ROOT_ATTR(ZPL_CRTIME, time);
	ROOT_ATTR(ZPL_LINKS, links);
	ROOT_ATTR(ZPL_DACL_COUNT, acl_count);
	ROOT_ATTR(ZPL_DACL_ACES, acl);
	ROOT_ATTR(ZPL_ADDTIME, time);
#undef ROOT_ATTR
	VERIFY0(sa_replace_all_by_template(sa, bulk, count, tx));
	sa_handle_destroy(sa);
	VERIFY0(zap_add(os, MASTER_NODE_OBJ, ZFS_ROOT_OBJ,
	    sizeof (root), 1, &root, tx));
}

static int
create_pool(const char *pool, nvlist_t *props, boolean_t reserved)
{
	boolean_t disk = files[0].disk;
	size_t count = disk ? disk_topology.count : FSKIT_POOL_VDEVS;
	uint64_t parity = disk ? disk_topology.parity : 1;
	nvlist_t *root = new_vdev(VDEV_TYPE_ROOT);
	nvlist_t *top = new_vdev(parity == 0 ? VDEV_TYPE_MIRROR : VDEV_TYPE_RAIDZ);
	nvlist_t *leaves[FSKIT_POOL_VDEVS];
	nvlist_t *zpl = fnvlist_alloc();
	int error;

	for (size_t i = 0; i < count; i++) {
		if (disk) {
			leaves[i] = new_vdev(VDEV_TYPE_DISK);
			fnvlist_add_string(leaves[i], ZPOOL_CONFIG_PATH, files[i].path);
			fnvlist_add_uint64(leaves[i], ZPOOL_CONFIG_WHOLE_DISK, 0);
		} else {
			leaves[i] = file_vdev(files[i].path);
		}
	}
	/* Match the 4 KiB physical sector or APFS allocation block. */
	if (reserved || disk)
		fnvlist_add_uint64(top, ZPOOL_CONFIG_ASHIFT, ZFS_FSKIT_DISK_ASHIFT);
	if (parity != 0)
		fnvlist_add_uint64(top, ZPOOL_CONFIG_NPARITY, parity);
	fnvlist_add_nvlist_array(top, ZPOOL_CONFIG_CHILDREN,
	    (const nvlist_t *const *)leaves, count);
	fnvlist_add_nvlist_array(root, ZPOOL_CONFIG_CHILDREN,
	    (const nvlist_t *const *)&top, 1);
	for (size_t i = 0; i < count; i++)
		nvlist_free(leaves[i]);
	nvlist_free(top);

	fnvlist_add_uint64(zpl, ZPL_VERSION_STR, ZPL_VERSION);
	fnvlist_add_string(props, zpool_prop_to_name(ZPOOL_PROP_COMMENT),
	    disk ? ZFS_FSKIT_DISK_MARKER : lab_pool_comment);
	if (disk)
		fnvlist_add_string(props, ZFS_FSKIT_DISK_PROPERTY,
		    ZFS_FSKIT_DISK_MARKER);
	error = spa_create(pool, root, props, zpl, NULL);
	nvlist_free(zpl);
	nvlist_free(root);
	return (error);
}

/*
 * ZFS labels contain the top-level vdev rather than the synthetic root.
 * Select the newest matching top-level config and reconstruct the root
 * from the four on-disk leaf GUIDs and the caller's pinned paths.
 */
static int
import_pool(const char *pool, nvlist_t *props,
    nvlist_t *const labels[FSKIT_POOL_VDEVS], size_t label_count,
    uint64_t *missing_guid)
{
	nvlist_t *best = NULL, *raidz, *root, **leaves;
	uint_t leaf_count;
	uint64_t guid = 0, top_guid = 0, best_txg = 0, parities, id;
	uint64_t leaf_guids[FSKIT_POOL_VDEVS];
	const char *type;

	for (size_t i = 0; i < label_count; i++) {
		nvlist_t *label = labels[i];
		const char *name, *comment;
		uint64_t txg, label_guid, label_top_guid, children, state;

		if (label == NULL ||
		    nvlist_lookup_string(label, ZPOOL_CONFIG_POOL_NAME,
		    &name) != 0 || strcmp(name, pool) != 0 ||
		    nvlist_lookup_uint64(label, ZPOOL_CONFIG_POOL_GUID,
		    &label_guid) != 0 || label_guid == 0 ||
		    nvlist_lookup_uint64(label, ZPOOL_CONFIG_TOP_GUID,
		    &label_top_guid) != 0 || label_top_guid == 0 ||
		    nvlist_lookup_uint64(label, ZPOOL_CONFIG_GUID,
		    &leaf_guids[i]) != 0 || leaf_guids[i] == 0 ||
		    nvlist_lookup_uint64(label, ZPOOL_CONFIG_POOL_TXG,
		    &txg) != 0 || txg == 0 ||
		    nvlist_lookup_uint64(label, ZPOOL_CONFIG_VDEV_CHILDREN,
		    &children) != 0 || children != 1 ||
		    nvlist_lookup_uint64(label, ZPOOL_CONFIG_POOL_STATE,
		    &state) != 0 || (state != POOL_STATE_EXPORTED &&
		    state != POOL_STATE_ACTIVE))
			return (EINVAL);
		/* Avoid importing an unrelated pool with the same geometry. */
		if (nvlist_lookup_string(label, ZPOOL_CONFIG_COMMENT,
		    &comment) != 0 || strcmp(comment, lab_pool_comment) != 0)
			return (EPERM);
		if (i == 0) {
			guid = label_guid;
			top_guid = label_top_guid;
		}
		if (guid != label_guid || top_guid != label_top_guid)
			return (EINVAL);
		for (size_t j = 0; j < i; j++) {
			if (leaf_guids[i] == leaf_guids[j])
				return (EINVAL);
		}
		if (txg > best_txg) {
			best = label;
			best_txg = txg;
		}
	}

	if (nvlist_lookup_nvlist(best, ZPOOL_CONFIG_VDEV_TREE, &raidz) != 0 ||
	    nvlist_lookup_string(raidz, ZPOOL_CONFIG_TYPE, &type) != 0 ||
	    strcmp(type, VDEV_TYPE_RAIDZ) != 0 ||
	    nvlist_lookup_uint64(raidz, ZPOOL_CONFIG_NPARITY, &parities) != 0 ||
	    parities != 1 ||
	    nvlist_lookup_uint64(raidz, ZPOOL_CONFIG_ID, &id) != 0 || id != 0 ||
	    nvlist_lookup_uint64(raidz, ZPOOL_CONFIG_GUID, &id) != 0 ||
	    id != top_guid ||
	    nvlist_lookup_nvlist_array(raidz, ZPOOL_CONFIG_CHILDREN,
	    &leaves, &leaf_count) != 0 || leaf_count != FSKIT_POOL_VDEVS)
		return (EINVAL);

	unsigned int seen = 0;
	uint64_t missing = 0;
	for (size_t i = 0; i < FSKIT_POOL_VDEVS; i++) {
		uint64_t leaf_guid;
		size_t j;

		if (nvlist_lookup_string(leaves[i], ZPOOL_CONFIG_TYPE,
		    &type) != 0 || strcmp(type, VDEV_TYPE_FILE) != 0 ||
		    nvlist_lookup_uint64(leaves[i], ZPOOL_CONFIG_GUID,
		    &leaf_guid) != 0 ||
		    nvlist_lookup_uint64(leaves[i], ZPOOL_CONFIG_ID,
		    &id) != 0 || id != i ||
		    nvlist_exists(leaves[i], ZPOOL_CONFIG_CHILDREN))
			return (EINVAL);
		for (j = 0; j < label_count && leaf_guids[j] != leaf_guid;
		    j++)
			;
		if (j == label_count) {
			if (missing_guid == NULL || missing != 0 || leaf_guid == 0)
				return (EINVAL);
			missing = leaf_guid;
			fnvlist_add_string(leaves[i], ZPOOL_CONFIG_PATH,
			    missing_path);
			continue;
		}
		if (seen & (1U << j))
			return (EINVAL);
		seen |= 1U << j;
		fnvlist_add_string(leaves[i], ZPOOL_CONFIG_PATH, files[j].path);
	}
	if (missing_guid != NULL) {
		if (missing == 0)
			return (EINVAL);
		*missing_guid = missing;
	}

	root = new_vdev(VDEV_TYPE_ROOT);
	fnvlist_add_uint64(root, ZPOOL_CONFIG_ID, 0);
	fnvlist_add_uint64(root, ZPOOL_CONFIG_GUID, guid);
	fnvlist_add_nvlist_array(root, ZPOOL_CONFIG_CHILDREN,
	    (const nvlist_t *const *)&raidz, 1);
	fnvlist_add_nvlist(best, ZPOOL_CONFIG_VDEV_TREE, root);
	nvlist_free(root);

	char import_name[ZFS_MAX_DATASET_NAME_LEN];
	(void) strlcpy(import_name, pool, sizeof (import_name));
	return (spa_import(import_name, best, props, 0));
}

static int
pool_guid(const char *pool, uint64_t *guid)
{
	spa_t *spa;
	int error = spa_open(pool, &spa, FTAG);
	if (error == 0) {
		*guid = spa_guid(spa);
		spa_close(spa, FTAG);
	}
	return (error);
}

static int
enable_writes(const char *pool)
{
	if (files[0].disk)
		return (zfs_fskit_enable_disk_writes(pool, disk_pool_guid,
		    disk_top_guid, disk_topology, disk_manifest));
	const char *paths[ARRAY_SIZE(files)];
	uint64_t guid;
	int error = pool_guid(pool, &guid);

	if (error != 0)
		return (error);
	for (size_t i = 0; i < file_count; i++)
		paths[i] = files[i].path;
	return (zfs_fskit_enable_test_writes(pool, guid, paths, file_count));
}

static int
read_disk_exact(int fd, void *buf, size_t size, uint64_t offset)
{
	ssize_t count;
	do {
		count = pread(fd, buf, size, (off_t)offset);
	} while (count < 0 && errno == EINTR);
	if (count < 0)
		return (errno);
	return (count == (ssize_t)size ? 0 : EIO);
}

static int
check_disk_blank(const fskit_pool_file_t *disk)
{
	static const unsigned char zeros[64 * 1024];
	const uint64_t starts[] = { 0, disk->bytes - VDEV_LABEL_START_SIZE };
	void *buf;
	int error = posix_memalign(&buf, PAGESIZE, sizeof (zeros));
	if (error != 0)
		return (error);

	/* Include all primary and backup label locations and filesystem headers. */
	for (size_t i = 0; i < ARRAY_SIZE(starts) && error == 0; i++) {
		for (uint64_t offset = starts[i];
		    offset < starts[i] + VDEV_LABEL_START_SIZE;
		    offset += sizeof (zeros)) {
			error = read_disk_exact(disk->fd, buf, sizeof (zeros), offset);
			if (error != 0)
				break;
			if (memcmp(buf, zeros, sizeof (zeros)) != 0) {
				error = EEXIST;
				break;
			}
		}
	}
	free(buf);
	return (error);
}

typedef struct disk_label {
	uint64_t pool, top, leaf, txg, state;
	zfs_fskit_disk_topology_t topology;
	uint64_t members[FSKIT_POOL_VDEVS];
	zfs_fskit_replacing_t replacing;
} disk_label_t;

static boolean_t
zero_or_absent(nvlist_t *config, const char *key)
{
	uint64_t value;
	return (!nvlist_exists(config, key) ||
	    (nvlist_lookup_uint64(config, key, &value) == 0 && value == 0));
}

static boolean_t
disk_config_has_aux(nvlist_t *config)
{
	return (nvlist_exists(config, ZPOOL_CONFIG_SPARES) ||
	    nvlist_exists(config, ZPOOL_CONFIG_L2CACHE) ||
	    nvlist_exists(config, ZPOOL_CONFIG_HOLE_ARRAY) ||
	    nvlist_exists(config, ZPOOL_CONFIG_SPLIT) ||
	    nvlist_exists(config, ZPOOL_CONFIG_SPLIT_GUID) ||
	    nvlist_exists(config, ZPOOL_CONFIG_IS_SPARE) ||
	    nvlist_exists(config, ZPOOL_CONFIG_ALLOCATION_BIAS) ||
	    !zero_or_absent(config, ZPOOL_CONFIG_IS_LOG) ||
	    !zero_or_absent(config, ZPOOL_CONFIG_NONALLOCATING) ||
	    !zero_or_absent(config, ZPOOL_CONFIG_REMOVING));
}

static int
decode_disk_topology(nvlist_t *top, zfs_fskit_disk_topology_t *topology,
    nvlist_t ***leaves)
{
	const char *type;
	uint_t count;
	uint64_t parity = 0;

	if (nvlist_lookup_string(top, ZPOOL_CONFIG_TYPE, &type) != 0 ||
	    nvlist_lookup_nvlist_array(top, ZPOOL_CONFIG_CHILDREN, leaves,
	    &count) != 0)
		return (EINVAL);
	if (strcmp(type, VDEV_TYPE_MIRROR) == 0) {
		if (nvlist_exists(top, ZPOOL_CONFIG_NPARITY))
			return (EINVAL);
	} else if (strcmp(type, VDEV_TYPE_RAIDZ) != 0 ||
	    nvlist_lookup_uint64(top, ZPOOL_CONFIG_NPARITY, &parity) != 0 ||
	    parity == 0) {
		return (EINVAL);
	}

	*topology = (zfs_fskit_disk_topology_t){ .count = count, .parity = parity };
	return (zfs_fskit_disk_topology_valid(*topology) ? 0 : EINVAL);
}

static int
decode_disk_leaf(nvlist_t *leaf, size_t index, uint64_t *guid,
    const char *required_path)
{
	const char *type, *path;
	uint64_t id;
	if (nvlist_nvflag(leaf) != NV_UNIQUE_NAME ||
	    disk_config_has_aux(leaf) || nvlist_exists(leaf, ZPOOL_CONFIG_CHILDREN) ||
	    nvlist_exists(leaf, ZPOOL_CONFIG_DEVID) ||
	    nvlist_exists(leaf, ZPOOL_CONFIG_PHYS_PATH) ||
	    !zero_or_absent(leaf, ZPOOL_CONFIG_WHOLE_DISK) ||
	    nvlist_lookup_string(leaf, ZPOOL_CONFIG_TYPE, &type) != 0 ||
	    strcmp(type, VDEV_TYPE_DISK) != 0 ||
	    nvlist_lookup_string(leaf, ZPOOL_CONFIG_PATH, &path) != 0 ||
	    !libzpool_disk_path(path) ||
	    (required_path != NULL && strcmp(path, required_path) != 0) ||
	    nvlist_lookup_uint64(leaf, ZPOOL_CONFIG_ID, &id) != 0 ||
	    id != index || nvlist_lookup_uint64(leaf, ZPOOL_CONFIG_GUID, guid) ||
	    *guid == 0)
		return (EINVAL);
	return (0);
}

/* Never accept a partially assembled tree on the ordinary import path.
 * Only an explicit retry of a rebuild can select this configuration. */
static int
decode_replacing(nvlist_t *node, size_t index, zfs_fskit_replacing_t *r)
{
	nvlist_t **pair;
	uint_t n;
	uint64_t id;
	if (r->parent != 0 || nvlist_nvflag(node) != NV_UNIQUE_NAME ||
	    disk_config_has_aux(node) || nvlist_exists(node, ZPOOL_CONFIG_PATH) ||
	    nvlist_exists(node, ZPOOL_CONFIG_DEVID) ||
	    nvlist_exists(node, ZPOOL_CONFIG_PHYS_PATH) ||
	    nvlist_lookup_uint64(node, ZPOOL_CONFIG_ID, &id) || id != index ||
	    nvlist_lookup_uint64(node, ZPOOL_CONFIG_GUID, &r->parent) ||
	    r->parent == 0 ||
	    nvlist_lookup_nvlist_array(node, ZPOOL_CONFIG_CHILDREN, &pair, &n) ||
	    n != 2 || decode_disk_leaf(pair[0], 0, &r->old_leaf, rebuild_missing_path) ||
	    decode_disk_leaf(pair[1], 1, &r->new_leaf, NULL) ||
	    r->old_leaf == r->parent || r->new_leaf == r->parent ||
	    r->old_leaf == r->new_leaf)
		return (EINVAL);
	return (0);
}

static int
decode_disk_label(const char *pool, nvlist_t *config, disk_label_t *label,
    boolean_t resuming)
{
	const char *name, *comment, *type;
	nvlist_t *top, **leaves;
	uint64_t value;
	boolean_t found = B_FALSE;

	if (nvlist_nvflag(config) != NV_UNIQUE_NAME ||
	    nvlist_lookup_string(config, ZPOOL_CONFIG_POOL_NAME, &name) != 0 ||
	    strcmp(name, pool) != 0 ||
	    nvlist_lookup_string(config, ZPOOL_CONFIG_COMMENT, &comment) != 0 ||
	    strcmp(comment, ZFS_FSKIT_DISK_MARKER) != 0)
		return (EPERM);
	if (disk_config_has_aux(config) || nvlist_exists(config, ZPOOL_LOAD_POLICY) ||
	    nvlist_lookup_uint64(config, ZPOOL_CONFIG_POOL_GUID, &label->pool) != 0 ||
	    label->pool == 0 ||
	    nvlist_lookup_uint64(config, ZPOOL_CONFIG_TOP_GUID, &label->top) != 0 ||
	    label->top == 0 || label->top == label->pool ||
	    nvlist_lookup_uint64(config, ZPOOL_CONFIG_GUID, &label->leaf) != 0 ||
	    label->leaf == 0 ||
	    nvlist_lookup_uint64(config, ZPOOL_CONFIG_POOL_TXG, &label->txg) != 0 ||
	    label->txg == 0 ||
	    nvlist_lookup_uint64(config, ZPOOL_CONFIG_VDEV_CHILDREN, &value) != 0 ||
	    value != 1 ||
	    nvlist_lookup_uint64(config, ZPOOL_CONFIG_POOL_STATE, &label->state) != 0 ||
	    (label->state != POOL_STATE_EXPORTED && label->state != POOL_STATE_ACTIVE))
		return (EINVAL);

	if (nvlist_lookup_nvlist(config, ZPOOL_CONFIG_VDEV_TREE, &top) != 0 ||
	    nvlist_nvflag(top) != NV_UNIQUE_NAME || disk_config_has_aux(top) ||
	    nvlist_exists(top, ZPOOL_CONFIG_RAIDZ_EXPANDING) ||
	    nvlist_lookup_uint64(top, ZPOOL_CONFIG_ID, &value) != 0 || value != 0 ||
	    nvlist_lookup_uint64(top, ZPOOL_CONFIG_GUID, &value) != 0 ||
	    value != label->top ||
	    nvlist_lookup_uint64(top, ZPOOL_CONFIG_ASHIFT, &value) != 0 ||
	    value != ZFS_FSKIT_DISK_ASHIFT ||
	    decode_disk_topology(top, &label->topology, &leaves) != 0)
		return (EINVAL);

	zfs_fskit_replacing_t *r = &label->replacing;
	for (size_t i = 0; i < label->topology.count; i++) {
		uint64_t *guid = &label->members[i];
		if (nvlist_lookup_string(leaves[i], ZPOOL_CONFIG_TYPE, &type))
			return (EINVAL);
		if (resuming && strcmp(type, VDEV_TYPE_REPLACING) == 0) {
			if (decode_replacing(leaves[i], i, r) != 0)
				return (EINVAL);
			*guid = r->new_leaf;
		} else if (decode_disk_leaf(leaves[i], i, guid, NULL) != 0) {
			return (EINVAL);
		}
		if (*guid == label->top || *guid == label->pool)
			return (EINVAL);
		for (size_t j = 0; j < i; j++) {
			if (*guid == label->members[j])
				return (EINVAL);
		}
		found |= *guid == label->leaf;
	}
	if (r->parent != 0) {
		if (r->parent == label->pool || r->parent == label->top ||
		    r->old_leaf == label->pool || r->old_leaf == label->top)
			return (EINVAL);
		for (size_t i = 0; i < label->topology.count; i++) {
			if (label->members[i] == r->parent || label->members[i] == r->old_leaf)
				return (EINVAL);
		}
	}
	return (found ? 0 : EINVAL);
}

typedef struct disk_resume {
	zfs_fskit_replacing_t pair;
	boolean_t detached;
} disk_resume_t;

typedef struct disk_label_group {
	disk_label_t newest;
	nvlist_t *config;
	uint64_t first_txg;
	size_t members;
} disk_label_group_t;

/* A label group must describe a single topology, even on a retry. */
static boolean_t
same_label_tree(const disk_label_t *a, const disk_label_t *b)
{
	return (a->pool == b->pool && a->top == b->top &&
	    a->topology.parity == b->topology.parity &&
	    a->replacing.parent == b->replacing.parent &&
	    a->replacing.old_leaf == b->replacing.old_leaf &&
	    a->replacing.new_leaf == b->replacing.new_leaf &&
	    memcmp(a->members, b->members, sizeof (a->members)) == 0);
}

/*
 * Even and odd labels can straddle the attach or detach commit. On an
 * explicit retry require the newer configuration on every pinned member.
 * The only permitted difference is the exact old -> new transition.
 */
static int
select_rebuild_labels(disk_label_group_t *transition, disk_label_group_t *flat,
    uint64_t replacement_guid, size_t count, disk_resume_t *resume)
{
	const disk_label_t *r = &transition->newest;
	const disk_label_t *f = &flat->newest;
	if (!transition->config || r->replacing.new_leaf != replacement_guid)
		return (EPERM);
	resume->pair = r->replacing;
	resume->detached = flat->config && flat->first_txg > r->txg;
	if ((resume->detached ? flat : transition)->members != count)
		return (EINVAL);
	if (flat->config == NULL)
		return (0);
	if ((!resume->detached && f->txg >= transition->first_txg) ||
	    f->pool != r->pool || f->top != r->top ||
	    f->topology.parity != r->topology.parity)
		return (EINVAL);
	for (size_t j = 0; j < count; j++) {
		uint64_t member = r->members[j];
		if (!resume->detached && member == r->replacing.new_leaf)
			member = r->replacing.old_leaf;
		if (f->members[j] != member)
			return (EINVAL);
	}
	return (0);
}

/*
 * Require agreement across all decodable published labels.
 * The SPA verifies label checksums and loads the MOS during read-only import.
 */
static int
read_disk_config_impl(const char *pool, size_t count, const char *absent,
    boolean_t require_exported, nvlist_t **config, disk_resume_t *resume)
{
	vdev_phys_t *phys;
	disk_label_group_t main = { .first_txg = UINT64_MAX };
	disk_label_group_t flat = { .first_txg = UINT64_MAX };
	uint64_t leaf_guids[FSKIT_POOL_VDEVS] = { 0 };
	if (count < 2 || count > FSKIT_POOL_VDEVS ||
	    file_count != count - (absent != NULL))
		return (EINVAL);
	int error = posix_memalign((void **)&phys, PAGESIZE, sizeof (*phys));
	if (error != 0)
		return (error);

	for (size_t i = 0; i < file_count && error == 0; i++) {
		uint64_t size = P2ALIGN_TYPED(files[i].bytes, sizeof (vdev_label_t),
		    uint64_t);
		boolean_t main_seen = B_FALSE, flat_seen = B_FALSE;
		for (int l = 0; l < VDEV_LABELS; l++) {
			uint64_t offset = vdev_label_offset(size, l,
			    offsetof(vdev_label_t, vl_vdev_phys));
			error = read_disk_exact(files[i].fd, phys, sizeof (*phys), offset);
			if (error != 0)
				break;
			if (phys->vp_zbt.zec_magic != ZEC_MAGIC &&
			    phys->vp_zbt.zec_magic != BSWAP_64(ZEC_MAGIC))
				continue;
			nvlist_t *candidate;
			if (nvlist_unpack(phys->vp_nvlist, sizeof (phys->vp_nvlist),
			    &candidate, 0) != 0)
				continue;
			uint64_t txg;
			if (nvlist_lookup_uint64(candidate, ZPOOL_CONFIG_POOL_TXG,
			    &txg) == 0 && txg == 0) {
				/* ZFS writes initial placeholder labels at txg 0. */
				nvlist_free(candidate);
				continue;
			}

			disk_label_t label = { 0 };
			error = decode_disk_label(pool, candidate, &label, resume != NULL);
			if (error == 0 && label.topology.count != count)
				error = EINVAL;
			if (error == 0 && require_exported &&
			    label.state != POOL_STATE_EXPORTED)
				error = EBUSY;
			boolean_t separate = resume != NULL && !label.replacing.parent;
			disk_label_group_t *group = separate ? &flat : &main;
			if (error == 0 && group->config != NULL &&
			    !same_label_tree(&label, &group->newest))
				error = EINVAL;
			if (error == 0 && leaf_guids[i] != 0 &&
			    leaf_guids[i] != label.leaf)
				error = EINVAL;
			if (error != 0) {
				nvlist_free(candidate);
				break;
			}

			leaf_guids[i] = label.leaf;
			if (separate)
				flat_seen = B_TRUE;
			else
				main_seen = B_TRUE;
			group->first_txg = MIN(group->first_txg, label.txg);
			if (label.txg > group->newest.txg) {
				nvlist_free(group->config);
				group->config = candidate;
				group->newest = label;
			} else {
				nvlist_free(candidate);
			}
		}
		main.members += main_seen;
		flat.members += flat_seen;
		if (error == 0 && leaf_guids[i] == 0)
			error = ENOENT;
		for (size_t j = 0; j < i && error == 0; j++) {
			if (leaf_guids[i] == leaf_guids[j])
				error = EINVAL;
		}
	}
	free(phys);
	if (error == 0 && resume != NULL)
		error = absent != NULL ? EINVAL : select_rebuild_labels(&main,
		    &flat, leaf_guids[count - 1], count, resume);
	if (error != 0) {
		nvlist_free(main.config);
		nvlist_free(flat.config);
		return (error);
	}
	boolean_t detached = resume != NULL && resume->detached;
	disk_label_t newest = detached ? flat.newest : main.newest;
	nvlist_t *best = detached ? flat.config : main.config;
	nvlist_free(detached ? main.config : flat.config);
	nvlist_t *top = fnvlist_lookup_nvlist(best, ZPOOL_CONFIG_VDEV_TREE);
	nvlist_t **leaves;
	uint_t leaf_count;
	VERIFY0(nvlist_lookup_nvlist_array(top, ZPOOL_CONFIG_CHILDREN,
	    &leaves, &leaf_count));
	uint64_t missing_guid = 0;
	for (size_t j = 0; j < count; j++) {
		size_t i;
		for (i = 0; i < file_count; i++) {
			if (leaf_guids[i] == newest.members[j])
				break;
		}
		if (i == file_count) {
			if (absent == NULL || missing_guid != 0) {
				nvlist_free(best);
				return (EINVAL);
			}
			missing_guid = newest.members[j];
			disk_manifest[j] = (zfs_fskit_disk_t){
				.path = absent, .fd = -1, .guid = missing_guid
			};
		} else {
			disk_manifest[j] = (zfs_fskit_disk_t){
				.path = files[i].path, .fd = files[i].fd,
				.device = files[i].raw_device, .guid = leaf_guids[i]
			};
		}
		nvlist_t *leaf = leaves[j];
		if (resume && !detached && newest.members[j] == resume->pair.new_leaf) {
			nvlist_t **pair;
			uint_t n;
			VERIFY0(nvlist_lookup_nvlist_array(leaf,
			    ZPOOL_CONFIG_CHILDREN, &pair, &n));
			leaf = pair[1];
		}
		fnvlist_add_string(leaf, ZPOOL_CONFIG_PATH, disk_manifest[j].path);
	}

	nvlist_t *root = new_vdev(VDEV_TYPE_ROOT);
	fnvlist_add_uint64(root, ZPOOL_CONFIG_ID, 0);
	fnvlist_add_uint64(root, ZPOOL_CONFIG_GUID, newest.pool);
	fnvlist_add_nvlist_array(root, ZPOOL_CONFIG_CHILDREN,
	    (const nvlist_t *const *)&top, 1);
	fnvlist_add_nvlist(best, ZPOOL_CONFIG_VDEV_TREE, root);
	nvlist_free(root);
	disk_pool_guid = newest.pool;
	disk_top_guid = newest.top;
	disk_missing_guid = missing_guid;
	disk_topology = newest.topology;
	*config = best;
	return (0);
}

static int
read_disk_config(const char *pool, size_t count, const char *absent,
    boolean_t require_exported, nvlist_t **config)
{
	return (read_disk_config_impl(pool, count, absent, require_exported,
	    config, NULL));
}

static int
check_disk_descriptors(boolean_t flush)
{
	if (!zfs_fskit_disk_topology_valid(disk_topology) ||
	    file_count != disk_topology.count)
		return (EPERM);
	for (size_t i = 0; i < file_count; i++) {
		dev_t device;
		uint64_t bytes;
		uint32_t block_size;
		int error = zfs_fskit_disk_identity(files[i].path, files[i].fd, &device);
		if (error == 0)
			error = libzpool_disk_geometry(files[i].fd, &bytes, &block_size);
		if (error != 0)
			return (error);
		if (device != files[i].raw_device || bytes != files[i].bytes ||
		    block_size != files[i].block_size)
			return (ENXIO);
		error = flush ? libzpool_disk_flush(files[i].fd) : 0;
		if (error != 0)
			return (error);
	}
	return (0);
}

static void
set_disk_writes(boolean_t enabled)
{
	pthread_mutex_lock(&files_lock);
	disk_writes_allowed = enabled;
	pthread_mutex_unlock(&files_lock);
}

static int
permit_disk_writes(void)
{
	if (disk_missing_guid != 0)
		return (EPERM);
	int error = check_disk_descriptors(B_TRUE);
	if (error == 0)
		set_disk_writes(B_TRUE);
	return (error);
}

static int
check_disk_pool(const char *pool)
{
	return (zfs_fskit_check_disk_pool(pool, disk_pool_guid, disk_top_guid,
	    disk_topology, disk_manifest, disk_missing_guid));
}

static int
disk_slots(const char *const paths[FSKIT_POOL_VDEVS],
    const int fds[FSKIT_POOL_VDEVS], boolean_t allow_missing,
    size_t *count, size_t *gaps)
{
	*count = 0;
	*gaps = 0;
	for (size_t i = 0; i < FSKIT_POOL_VDEVS; i++) {
		if (paths[i] != NULL && strcmp(paths[i], ".") == 0) {
			if (fds[i] != -1)
				return (EINVAL);
			continue;
		}
		if (*count != i)
			return (EINVAL);
		if (paths[i] == NULL && fds[i] == -1 && allow_missing)
			(*gaps)++;
		else if (paths[i] == NULL || fds[i] < 0)
			return (EINVAL);
		(*count)++;
	}
	return (*count >= 2 && *gaps <= 1 ? 0 : EINVAL);
}

static int
open_disk_pool(const char *pool, const char *const paths[FSKIT_POOL_VDEVS],
    const int fds[FSKIT_POOL_VDEVS], const char *layout, boolean_t read_only,
    uint64_t expected_guid, boolean_t require_clean)
{
	nvlist_t *config = NULL, *props = NULL;
	boolean_t create = layout != NULL;
	zfs_fskit_disk_topology_t topology = { 0 };
	char import_name[ZFS_MAX_DATASET_NAME_LEN];

	if (!initialized || pool == NULL || pool_namecheck(pool, NULL, NULL) ||
	    paths == NULL || fds == NULL || (create && read_only))
		return (EINVAL);
	if (pool_name[0] != '\0')
		return (strcmp(pool_name, pool) == 0 ? EEXIST : EBUSY);

	size_t gaps;
	int error = disk_slots(paths, fds, read_only, &topology.count, &gaps);
	if (error != 0)
		return (error);
	if (create) {
		for (topology.parity = 0; topology.parity < ARRAY_SIZE(disk_layouts);
		    topology.parity++) {
			if (strcmp(layout, disk_layouts[topology.parity].argument) == 0)
				break;
		}
		if (!zfs_fskit_disk_topology_valid(topology))
			return (EINVAL);
	}

	for (size_t i = 0; i < topology.count; i++) {
		if (paths[i] == NULL)
			continue;
		error = remember_disk(paths[i], fds[i], read_only, B_TRUE);
		if (error == 0 && create)
			error = check_disk_blank(&files[i]);
		if (error != 0)
			goto out;
	}

	props = pool_props();
	if (!create) {
		error = read_disk_config(pool, topology.count,
		    gaps != 0 ? missing_path : NULL, B_FALSE, &config);
		if (error != 0)
			goto out;
		if (expected_guid != 0 && disk_pool_guid != expected_guid) {
			fprintf(stderr, "%s: pool GUID mismatch\n", pool);
			error = EPERM;
			goto out;
		}

		/* The label tree must match the imported MOS before RW import. */
		fnvlist_add_uint64(props, zpool_prop_to_name(ZPOOL_PROP_READONLY),
		    B_TRUE);
		(void) strlcpy(import_name, pool, sizeof (import_name));
		error = spa_import(import_name, config, props, 0);
		if (error != 0)
			goto out;
		(void) strlcpy(pool_name, pool, sizeof (pool_name));
		pool_read_only = B_TRUE;
		error = check_disk_pool(pool);
		if (error == 0 && require_clean)
			error = check_disk_io_errors(pool, B_TRUE);
		if (error == 0 && read_only)
			goto out;

		dmu_buf_user_evict_wait();
		int export_error = spa_export(pool, NULL, B_FALSE, B_FALSE);
		if (export_error == 0) {
			pool_name[0] = '\0';
			pool_read_only = B_FALSE;
		}
		if (error == 0)
			error = export_error;
		if (error != 0)
			goto out;
		fnvlist_remove(props, zpool_prop_to_name(ZPOOL_PROP_READONLY));
		(void) nvlist_remove_all(config, ZPOOL_CONFIG_LOAD_INFO);
	} else {
		disk_topology = topology;
	}

	error = permit_disk_writes();
	if (error != 0)
		goto out;
	error = create ? create_pool(pool, props, B_FALSE) :
	    spa_import(import_name, config, props, 0);
	if (error != 0)
		goto out;

	(void) strlcpy(pool_name, pool, sizeof (pool_name));
	if (create) {
		error = read_disk_config(pool, topology.count, NULL, B_FALSE, &config);
		if (error == 0 && disk_topology.parity != topology.parity)
			error = EIO;
	}
	if (error == 0)
		error = enable_writes(pool);
	if (error == 0 && !create)
		error = zfs_fskit_drain_unlinked(pool);
	if (error != 0) {
		zfs_fskit_disable_test_writes(pool);
		if (spa_export(pool, NULL, B_FALSE, B_FALSE) == 0)
			pool_name[0] = '\0';
	}

out:
	nvlist_free(props);
	nvlist_free(config);
	if (pool_name[0] == '\0')
		forget_all_files();
	return (error);
}

int
fskit_pool_open_disks(const char *pool,
    const char *const paths[FSKIT_POOL_VDEVS],
    const int fds[FSKIT_POOL_VDEVS], int create, int read_only)
{
	pthread_mutex_lock(&pool_lock);
	int error = open_disk_pool(pool, paths, fds, create ? "raidz1" : NULL,
	    read_only != 0, 0, B_FALSE);
	pthread_mutex_unlock(&pool_lock);
	return (error);
}

int
fskit_pool_create_disks_layout(const char *pool,
    const char *const paths[FSKIT_POOL_VDEVS],
    const int fds[FSKIT_POOL_VDEVS], const char *layout)
{
	if (layout == NULL)
		return (EINVAL);
	pthread_mutex_lock(&pool_lock);
	int error = open_disk_pool(pool, paths, fds, layout, B_FALSE, 0, B_FALSE);
	pthread_mutex_unlock(&pool_lock);
	return (error);
}

const char *
fskit_pool_disk_layout(void)
{
	pthread_mutex_lock(&pool_lock);
	const char *layout = NULL;
	if (pool_name[0] != '\0' && !recovery_pending &&
	    zfs_fskit_disk_topology_valid(disk_topology))
		layout = disk_layouts[disk_topology.parity].name;
	pthread_mutex_unlock(&pool_lock);
	return (layout);
}

int
fskit_pool_open_disks_checked(const char *pool,
    const char *const paths[FSKIT_POOL_VDEVS],
    const int fds[FSKIT_POOL_VDEVS], uint64_t expected_guid, int require_clean)
{
	if (expected_guid == 0)
		return (EINVAL);
	pthread_mutex_lock(&pool_lock);
	int error = open_disk_pool(pool, paths, fds, NULL, B_FALSE,
	    expected_guid, require_clean != 0);
	pthread_mutex_unlock(&pool_lock);
	return (error);
}

int
fskit_pool_open_disks_readonly_checked(const char *pool,
    const char *const paths[FSKIT_POOL_VDEVS],
    const int fds[FSKIT_POOL_VDEVS], uint64_t expected_guid)
{
	if (expected_guid == 0)
		return (EINVAL);
	pthread_mutex_lock(&pool_lock);
	int error = open_disk_pool(pool, paths, fds, NULL, B_TRUE,
	    expected_guid, B_FALSE);
	pthread_mutex_unlock(&pool_lock);
	return (error);
}

static int
open_pool(const char *pool, const char *const paths[FSKIT_POOL_VDEVS],
    boolean_t create, boolean_t read_only, uint64_t new_bytes)
{
	nvlist_t *props, *labels[FSKIT_POOL_VDEVS] = { NULL };
	int error = 0;

	if (!initialized || pool == NULL || pool_namecheck(pool, NULL, NULL) ||
	    paths == NULL)
		return (EINVAL);
	if (pool_name[0] != '\0')
		return (strcmp(pool_name, pool) == 0 ? EEXIST : EBUSY);

	for (size_t i = 0; i < FSKIT_POOL_VDEVS; i++) {
		error = remember_file(paths[i], B_TRUE, read_only, new_bytes);
		if (error != 0) {
			/* Nothing has reached spa_create yet. Release only
			 * space on descriptors we created with O_EXCL. */
			if (create && new_bytes) {
				for (size_t j = 0; j < i; j++)
					(void) ftruncate(files[j].fd, 0);
			}
			goto out;
		}
		if (create && new_bytes)
			continue; /* retained descriptor from exclusive creation */
		if (create) {
			error = check_blank(files[i].fd);
			if (error != 0)
				goto out;
		} else if (zpool_read_label(files[i].fd, &labels[i], NULL) != 0) {
			error = EIO;
			goto out;
		}
	}

	props = pool_props();
	if (read_only)
		fnvlist_add_uint64(props, zpool_prop_to_name(ZPOOL_PROP_READONLY),
		    B_TRUE);
	error = create ? create_pool(pool, props, new_bytes != 0) :
	    import_pool(pool, props, labels, FSKIT_POOL_VDEVS, NULL);
	nvlist_free(props);
	if (error == 0) {
		(void) strlcpy(pool_name, pool, sizeof (pool_name));
		pool_read_only = read_only;
		if (read_only)
			goto out;
		error = enable_writes(pool);
		if (error == 0 && !create)
			error = zfs_fskit_drain_unlinked(pool);
		if (error != 0) {
			zfs_fskit_disable_test_writes(pool);
			if (spa_export(pool, NULL, B_FALSE, B_FALSE) == 0)
				pool_name[0] = '\0';
		}
	}

out:
	for (size_t i = 0; i < FSKIT_POOL_VDEVS; i++)
		nvlist_free(labels[i]);
	if (pool_name[0] == '\0')
		forget_all_files();
	return (error);
}

int
fskit_pool_create(const char *pool, const char *const paths[FSKIT_POOL_VDEVS])
{
	pthread_mutex_lock(&pool_lock);
	int error = open_pool(pool, paths, B_TRUE, B_FALSE, 0);
	pthread_mutex_unlock(&pool_lock);
	return (error);
}

int
fskit_pool_import(const char *pool, const char *const paths[FSKIT_POOL_VDEVS])
{
	pthread_mutex_lock(&pool_lock);
	int error = open_pool(pool, paths, B_FALSE, B_FALSE, 0);
	pthread_mutex_unlock(&pool_lock);
	return (error);
}

int
fskit_pool_create_sized(const char *pool,
    const char *const paths[FSKIT_POOL_VDEVS], uint64_t bytes)
{
	if (!bytes)
		return (EINVAL);
	pthread_mutex_lock(&pool_lock);
	int error = open_pool(pool, paths, B_TRUE, B_FALSE, bytes);
	pthread_mutex_unlock(&pool_lock);
	return (error);
}

int
fskit_pool_import_readonly(const char *pool,
    const char *const paths[FSKIT_POOL_VDEVS])
{
	pthread_mutex_lock(&pool_lock);
	int error = open_pool(pool, paths, B_FALSE, B_TRUE, 0);
	pthread_mutex_unlock(&pool_lock);
	return (error);
}

int
fskit_pool_export(const char *pool)
{
	pthread_mutex_lock(&pool_lock);
	int error = check_pool(pool);

	if (recovery_pending && pool != NULL && strcmp(pool, pool_name) == 0)
		error = 0;
	if (error == 0 && !pool_read_only) {
		spa_namespace_enter(FTAG);
		spa_t *spa = spa_lookup(pool);
		/* A suspended pool cannot make export's final TXGs durable. */
		if (spa != NULL && spa_suspended(spa))
			error = ESHUTDOWN;
		spa_namespace_exit(FTAG);
	}
	if (error == 0) {
		/*
		 * Without a sync thread spa_export skips the wait for
		 * asynchronous dataset eviction. Drain queued releases
		 * before it checks the last SPA reference.
		 */
		if (pool_read_only)
			dmu_buf_user_evict_wait();
		else if (!recovery_pending)
			zfs_fskit_disable_test_writes(pool);
		error = spa_export(pool, NULL, B_FALSE, B_FALSE);
		if (error == 0) {
			pool_name[0] = '\0';
			recovery_pending = B_FALSE;
			pool_read_only = B_FALSE;
			forget_all_files();
		} else if ((error == EBUSY || error == EXDEV) &&
		    !recovery_pending && !pool_read_only) {
			/* These refusals leave the pool open and its state intact. */
			(void) enable_writes(pool);
		}
	}
	pthread_mutex_unlock(&pool_lock);
	return (error);
}

boolean_t
fskit_pool_export_suspended(const char *pool)
{
	/* An export can own the namespace. Never wait for its lock or for
	 * spa_lookup() to stop waiting for the export; only confirm suspension. */
	if (!spa_namespace_tryenter(FTAG))
		return (B_FALSE);
	boolean_t suspended = B_FALSE;
	for (spa_t *spa = spa_next(NULL); spa != NULL; spa = spa_next(spa)) {
		if (strcmp(spa_name(spa), pool) == 0) {
			suspended = spa_suspended(spa);
			break;
		}
	}
	spa_namespace_exit(FTAG);
	return (suspended);
}

int
fskit_pool_guid(const char *pool, uint64_t *guid)
{
	if (guid == NULL)
		return (EINVAL);
	pthread_mutex_lock(&pool_lock);
	int error = check_pool(pool);
	if (error == 0)
		error = pool_guid(pool, guid);
	pthread_mutex_unlock(&pool_lock);
	return (error);
}

int
fskit_pool_status(const char *pool, nvlist_t **config)
{
	if (config == NULL)
		return (EINVAL);
	*config = NULL;

	pthread_mutex_lock(&pool_lock);
	int error = check_pool(pool);
	if (error == 0)
		error = spa_get_stats(pool, config, NULL, 0);
	if (error != 0) {
		nvlist_free(*config);
		*config = NULL;
	}
	pthread_mutex_unlock(&pool_lock);
	return (error);
}

int
fskit_pool_snapshot(const char *pool, const char *snapshot)
{
	char name[ZFS_MAX_DATASET_NAME_LEN];
	int error;

	if (snapshot == NULL ||
	    zfs_component_namecheck(snapshot, NULL, NULL) != 0)
		return (EINVAL);

	pthread_mutex_lock(&pool_lock);
	error = check_pool(pool);
	if (!error && pool_read_only)
		error = EROFS;
	if (!error && files[0].disk)
		error = check_disk_pool(pool);
	if (error == 0 && snprintf(name, sizeof (name), "%s@%s", pool,
	    snapshot) >= (int)sizeof (name))
		error = ENAMETOOLONG;
	if (error == 0) {
		nvlist_t *snaps = fnvlist_alloc();
		fnvlist_add_boolean(snaps, name);
		error = dsl_dataset_snapshot(snaps, NULL, NULL);
		nvlist_free(snaps);
	}
	pthread_mutex_unlock(&pool_lock);
	return (error);
}

int
fskit_pool_scrub(const char *pool)
{
	spa_t *spa;

	pthread_mutex_lock(&pool_lock);
	int error = check_pool(pool);
	if (!error && pool_read_only)
		error = EROFS;
	if (!error && files[0].disk)
		error = check_disk_pool(pool);
	if (error == 0)
		error = spa_open(pool, &spa, FTAG);
	if (error == 0) {
		error = spa_scan(spa, POOL_SCAN_SCRUB);
		/* A scrub can already be in progress after reimport. The caller
		 * still waits for it and checks the final scan result. */
		if (error == EBUSY && files[0].disk) {
			pool_scan_stat_t scan;
			if (spa_scan_get_stats(spa, &scan) == 0 &&
			    scan.pss_func == POOL_SCAN_SCRUB &&
			    scan.pss_state == DSS_SCANNING &&
			    scan.pss_pass_scrub_pause == 0 && scan.pss_errors == 0)
				error = 0;
		}
		spa_close(spa, FTAG);
	}
	pthread_mutex_unlock(&pool_lock);
	return (error);
}

static int
raidz_leaves(nvlist_t *config, nvlist_t ***leaves)
{
	nvlist_t *root, **top;
	const char *type;
	uint_t top_count, leaf_count;
	uint64_t parity;

	if (nvlist_lookup_nvlist(config, ZPOOL_CONFIG_VDEV_TREE, &root) != 0 ||
	    nvlist_lookup_nvlist_array(root, ZPOOL_CONFIG_CHILDREN, &top,
	    &top_count) != 0 || top_count != 1 ||
	    nvlist_lookup_string(top[0], ZPOOL_CONFIG_TYPE, &type) != 0 ||
	    strcmp(type, VDEV_TYPE_RAIDZ) != 0 ||
	    nvlist_lookup_uint64(top[0], ZPOOL_CONFIG_NPARITY, &parity) != 0 ||
	    parity != 1 ||
	    nvlist_lookup_nvlist_array(top[0], ZPOOL_CONFIG_CHILDREN, leaves,
	    &leaf_count) != 0 || leaf_count != FSKIT_POOL_VDEVS)
		return (EINVAL);
	return (0);
}

static int
file_leaf_info(nvlist_t *leaf, const char **path, uint64_t *state)
{
	const char *type;
	uint64_t *stats;
	uint_t nstats;

	if (nvlist_lookup_string(leaf, ZPOOL_CONFIG_PATH, path) != 0 ||
	    nvlist_lookup_string(leaf, ZPOOL_CONFIG_TYPE, &type) != 0 ||
	    strcmp(type, VDEV_TYPE_FILE) != 0 ||
	    nvlist_lookup_uint64_array(leaf, ZPOOL_CONFIG_VDEV_STATS,
	    &stats, &nstats) != 0 ||
	    nstats <= offsetof(vdev_stat_t, vs_state) / sizeof (uint64_t))
		return (EINVAL);
	*state = ((const vdev_stat_t *)stats)->vs_state;
	return (0);
}

static int
attach_replacement(const char *pool, uint64_t guid, size_t replacement)
{
	spa_t *spa;
	int error = spa_open(pool, &spa, FTAG);

	if (error == 0) {
		nvlist_t *root = new_vdev(VDEV_TYPE_ROOT);
		fskit_pool_file_t *file = &files[replacement];
		nvlist_t *leaf;
		if (file->disk) {
			leaf = new_vdev(VDEV_TYPE_DISK);
			fnvlist_add_string(leaf, ZPOOL_CONFIG_PATH, file->path);
			fnvlist_add_uint64(leaf, ZPOOL_CONFIG_WHOLE_DISK, 0);
		} else {
			leaf = file_vdev(file->path);
		}
		fnvlist_add_nvlist_array(root, ZPOOL_CONFIG_CHILDREN,
		    (const nvlist_t *const *)&leaf, 1);
		error = spa_vdev_attach(spa, guid, root, B_TRUE, B_FALSE);
		nvlist_free(leaf);
		nvlist_free(root);
		spa_close(spa, FTAG);
	}
	return (error);
}

static int
replace_vdev(const char *pool, const char *old_path, size_t replacement)
{
	nvlist_t *config = NULL, **leaves;
	uint64_t guid = 0;
	int error = spa_get_stats(pool, &config, NULL, 0);

	if (error == 0)
		error = raidz_leaves(config, &leaves);
	if (error != 0)
		goto out;
	for (size_t i = 0; i < FSKIT_POOL_VDEVS; i++) {
		const char *path;
		if (nvlist_lookup_string(leaves[i], ZPOOL_CONFIG_PATH,
		    &path) == 0 && strcmp(path, old_path) == 0) {
			error = nvlist_lookup_uint64(leaves[i], ZPOOL_CONFIG_GUID,
			    &guid);
			break;
		}
	}
	if (error != 0 || guid == 0) {
		error = ENODEV;
		goto out;
	}

	error = attach_replacement(pool, guid, replacement);

out:
	nvlist_free(config);
	return (error);
}

int
fskit_pool_replace(const char *pool, const char *old_path, const char *new_path)
{
	return (fskit_pool_replace_sized(pool, old_path, new_path, 0));
}

int
fskit_pool_replace_sized(const char *pool, const char *old_path,
    const char *new_path, uint64_t bytes)
{
	char canonical[MAXPATHLEN];
	size_t index;
	int error, register_error;

	if (old_path == NULL || old_path[0] != '/')
		return (EINVAL);

	pthread_mutex_lock(&pool_lock);
	error = check_pool(pool);
	if (!error && pool_read_only)
		error = EROFS;
	if (!error && files[0].disk)
		error = ENOTSUP;
	if (error != 0)
		goto out;
	if (file_count != FSKIT_POOL_VDEVS) {
		error = EBUSY;
		goto out;
	}
	const char *old = realpath(old_path, canonical);
	if (old == NULL)
		old = old_path;
	for (index = 0; index < file_count; index++) {
		if (strcmp(old, files[index].path) == 0)
			break;
	}
	if (index == file_count) {
		error = ENODEV;
		goto out;
	}

	error = remember_file(new_path, B_TRUE, B_FALSE, bytes);
	if (error != 0)
		goto out;
	error = bytes ? 0 : check_blank(files[FSKIT_POOL_VDEVS].fd);
	if (error != 0) {
		forget_file(FSKIT_POOL_VDEVS);
		goto out;
	}

	zfs_fskit_disable_test_writes(pool);
	error = replace_vdev(pool, files[index].path, FSKIT_POOL_VDEVS);
	if (error == 0)
		replaced = index;
	else
		forget_file(FSKIT_POOL_VDEVS);

	register_error = enable_writes(pool);
	if (error == 0)
		error = register_error;

out:
	pthread_mutex_unlock(&pool_lock);
	return (error);
}

static int
verify_scan(const char *pool, pool_scan_func_t expected)
{
	spa_t *spa;
	pool_scan_stat_t scan;
	int error = spa_open(pool, &spa, FTAG);
	if (error != 0)
		return (error);
	error = spa_suspended(spa) ? EIO : spa_scan_get_stats(spa, &scan);
	spa_close(spa, FTAG);
	if (error != 0)
		return (error);
	if (scan.pss_func != expected)
		return (ENOENT);
	if (scan.pss_errors != 0)
		return (EIO);
	if (scan.pss_state == DSS_CANCELED)
		return (ECANCELED);
	if (scan.pss_state != DSS_FINISHED)
		return (EBUSY);
	return (0);
}

static int
verify_replacement(const char *pool, const char *old_path,
    const char *new_path)
{
	nvlist_t *config = NULL, **leaves;
	int error = spa_get_stats(pool, &config, NULL, 0);

	if (error == 0)
		error = raidz_leaves(config, &leaves);
	if (error != 0)
		goto out;

	boolean_t found = B_FALSE;
	for (size_t i = 0; i < FSKIT_POOL_VDEVS; i++) {
		const char *path;
		uint64_t state;

		if (file_leaf_info(leaves[i], &path, &state) != 0 ||
		    strcmp(path, old_path) == 0 || state != VDEV_STATE_HEALTHY) {
			error = EIO;
			goto out;
		}
		found |= strcmp(path, new_path) == 0;
	}
	if (!found)
		error = EIO;

out:
	nvlist_free(config);
	return (error);
}

static int
verify_recovery_sources(const char *pool, uint64_t missing_guid,
    size_t surviving)
{
	nvlist_t *config = NULL, *root, **leaves;
	unsigned int seen = 0;
	boolean_t found_missing = B_FALSE;
	int error = spa_get_stats(pool, &config, NULL, 0);

	if (error == 0)
		error = raidz_leaves(config, &leaves);
	if (error != 0)
		goto out;
	root = fnvlist_lookup_nvlist(config, ZPOOL_CONFIG_VDEV_TREE);
	if (nvlist_exists(root, ZPOOL_CONFIG_SPARES) ||
	    nvlist_exists(root, ZPOOL_CONFIG_L2CACHE)) {
		error = EINVAL;
		goto out;
	}

	for (size_t i = 0; i < FSKIT_POOL_VDEVS; i++) {
		const char *path;
		uint64_t state, guid;
		size_t j;

		error = file_leaf_info(leaves[i], &path, &state);
		if (error != 0)
			goto out;
		error = nvlist_lookup_uint64(leaves[i], ZPOOL_CONFIG_GUID, &guid);
		if (error != 0)
			goto out;
		if (guid == missing_guid) {
			if (found_missing || strcmp(path, missing_path) != 0 ||
			    (state != VDEV_STATE_CANT_OPEN &&
			    state != VDEV_STATE_OFFLINE &&
			    state != VDEV_STATE_REMOVED)) {
				error = EINVAL;
				goto out;
			}
			found_missing = B_TRUE;
			continue;
		}
		for (j = 0; j < surviving && strcmp(path, files[j].path) != 0; j++)
			;
		if (j == surviving || (seen & (1U << j)) ||
		    state != VDEV_STATE_HEALTHY) {
			error = EINVAL;
			goto out;
		}
		seen |= 1U << j;
	}
	if (!found_missing || seen != (1U << surviving) - 1)
		error = EINVAL;

out:
	nvlist_free(config);
	return (error);
}

int
fskit_pool_recover(const char *pool, const char *const paths[FSKIT_POOL_VDEVS],
    const char *new_path)
{
	return (fskit_pool_recover_sized(pool, paths, new_path, 0));
}

int
fskit_pool_recover_sized(const char *pool,
    const char *const paths[FSKIT_POOL_VDEVS], const char *new_path,
    uint64_t bytes)
{
	nvlist_t *labels[FSKIT_POOL_VDEVS] = { NULL };
	size_t surviving = FSKIT_POOL_VDEVS - 1, missing = 0;
	uint64_t missing_guid;
	boolean_t release_reservation = B_FALSE;
	int error = 0;

	if (pool == NULL || pool_namecheck(pool, NULL, NULL) || paths == NULL)
		return (EINVAL);
	for (size_t i = 0; i < FSKIT_POOL_VDEVS; i++)
		missing += paths[i] == NULL;
	if (missing != 1)
		return (EINVAL);

	pthread_mutex_lock(&pool_lock);
	if (!initialized) {
		error = EINVAL;
		goto out;
	}
	if (pool_name[0] != '\0') {
		error = EBUSY;
		goto out;
	}

	for (size_t i = 0; i < FSKIT_POOL_VDEVS; i++) {
		if (paths[i] == NULL)
			continue;
		size_t index = file_count;
		error = remember_file(paths[i], B_TRUE, B_FALSE, 0);
		if (error != 0)
			goto out;
		if (zpool_read_label(files[index].fd, &labels[index], NULL) != 0) {
			error = EIO;
			goto out;
		}
	}
	error = remember_file(new_path, B_FALSE, B_FALSE, bytes);
	release_reservation = error == 0 && bytes != 0;
	if (error == 0)
		error = bytes ? 0 : check_blank(files[surviving].fd);
	if (error != 0)
		goto out;

	nvlist_t *props = pool_props();
	error = import_pool(pool, props, labels, surviving, &missing_guid);
	nvlist_free(props);
	if (error != 0)
		goto out;

	(void) strlcpy(pool_name, pool, sizeof (pool_name));
	recovery_pending = B_TRUE;
	error = verify_recovery_sources(pool, missing_guid, surviving);
	if (error == 0) {
		pthread_mutex_lock(&files_lock);
		release_reservation = B_FALSE;
		files[surviving].vdev_open = B_TRUE;
		pthread_mutex_unlock(&files_lock);
		error = attach_replacement(pool, missing_guid, surviving);
	}
	if (error == 0)
		error = wait_for_replacement(pool, missing_path,
		    files[surviving].path);

	int export_error = spa_export(pool, NULL, B_FALSE, B_FALSE);
	if (export_error == 0) {
		pool_name[0] = '\0';
		recovery_pending = B_FALSE;
	}
	if (error == 0)
		error = export_error;

out:
	if (release_reservation)
		(void) ftruncate(files[surviving].fd, 0);
	for (size_t i = 0; i < FSKIT_POOL_VDEVS; i++)
		nvlist_free(labels[i]);
	if (pool_name[0] == '\0')
		forget_all_files();
	pthread_mutex_unlock(&pool_lock);
	return (error);
}

static int
wait_for_scan(const char *pool, boolean_t scrub)
{
	boolean_t waited;
	int error = spa_wait(pool, scrub ? ZPOOL_WAIT_SCRUB :
	    ZPOOL_WAIT_RESILVER, &waited);
	if (error == 0)
		error = verify_scan(pool, scrub ? POOL_SCAN_SCRUB :
		    POOL_SCAN_RESILVER);
	return (error);
}

static int
wait_for_replacement(const char *pool, const char *old_path,
    const char *new_path)
{
	boolean_t waited;
	int error = wait_for_scan(pool, B_FALSE);

	/* The scan can finish before the old leaf is detached. */
	if (error == 0)
		error = spa_wait(pool, ZPOOL_WAIT_REPLACE, &waited);
	if (error == 0)
		error = verify_replacement(pool, old_path, new_path);
	return (error);
}

static int
disk_maintenance_args(const char *pool,
    const char *const paths[FSKIT_POOL_VDEVS],
    const int fds[FSKIT_POOL_VDEVS], uint64_t expected_guid, size_t *count)
{
	if (!initialized || pool == NULL || pool_namecheck(pool, NULL, NULL) ||
	    paths == NULL || fds == NULL || expected_guid == 0)
		return (EINVAL);
	if (pool_name[0] != '\0')
		return (EBUSY);
	size_t gaps;
	return (disk_slots(paths, fds, B_FALSE, count, &gaps));
}

static int
disk_maintenance_import(const char *pool, nvlist_t *config,
    boolean_t read_only)
{
	nvlist_t *props = pool_props();
	char name[ZFS_MAX_DATASET_NAME_LEN];
	if (read_only)
		fnvlist_add_uint64(props, zpool_prop_to_name(ZPOOL_PROP_READONLY),
		    B_TRUE);
	(void) nvlist_remove_all(config, ZPOOL_CONFIG_LOAD_INFO);
	(void) strlcpy(name, pool, sizeof (name));
	int error = spa_import(name, config, props, 0);
	nvlist_free(props);
	if (error == 0) {
		(void) strlcpy(pool_name, pool, sizeof (pool_name));
		pool_read_only = read_only;
		recovery_pending = B_TRUE;
	}
	return (error);
}

static int
disk_maintenance_import_healthy(const char *pool, nvlist_t *config,
    boolean_t read_only)
{
	int error = disk_maintenance_import(pool, config, read_only);
	if (error == 0)
		error = check_disk_pool(pool);
	if (error == 0)
		error = check_disk_io_errors(pool, B_TRUE);
	if (error == 0)
		error = check_disk_descriptors(B_FALSE);
	return (error);
}

/* Preserve the primary error and retain pinned descriptors on export failure. */
static int
disk_maintenance_export(const char *pool, int error)
{
	if (pool_name[0] == '\0')
		return (error);
	if (pool_read_only)
		dmu_buf_user_evict_wait();
	int export_error = spa_export(pool, NULL, B_FALSE, B_FALSE);
	if (export_error == 0) {
		pool_name[0] = '\0';
		pool_read_only = B_FALSE;
		recovery_pending = B_FALSE;
		set_disk_writes(B_FALSE);
	} else {
		fprintf(stderr, "%s: export failed: %s\n", pool,
		    strerror(export_error));
	}
	return (error != 0 ? error : export_error);
}

static int
check_disk_rebuild_sources(const char *pool)
{
	return (zfs_fskit_check_disk_rebuild(pool, disk_pool_guid, disk_top_guid,
	    disk_topology, disk_manifest, disk_missing_guid));
}

/* Report measured scan counts and require a scan started after our request. */
static int
wait_disk_rebuild_scan(const char *pool, pool_scan_func_t expected,
    uint64_t before_txg)
{
	spa_t *spa;
	int error = spa_open(pool, &spa, FTAG);
	if (error != 0)
		return (error);
	dsl_pool_t *dp = spa_get_dsl(spa);
	const char *name = expected == POOL_SCAN_RESILVER ? "resilver" : "scrub";
	hrtime_t report_at = 0;
	/* On import the async worker can dequeue a resilver before its
	 * first scan transaction is observable. Bound this startup gap. */
	hrtime_t start_deadline = gethrtime() + SEC2NSEC(15);
	for (;;) {
		pool_scan_stat_t scan;
		if (spa_suspended(spa)) {
			error = EIO;
			break;
		}
		error = spa_scan_get_stats(spa, &scan);
		if (error == 0 && scan.pss_func == expected &&
		    dp->dp_scan->scn_phys.scn_max_txg > before_txg) {
			if (scan.pss_errors != 0) {
				error = EIO;
				break;
			}
			if (scan.pss_state == DSS_CANCELED) {
				error = ECANCELED;
				break;
			}
			hrtime_t now = gethrtime();
			if (now >= report_at || scan.pss_state == DSS_FINISHED) {
				fprintf(stderr, "%s: %s: %llu of %llu bytes examined, "
				    "%llu bytes %s\n", pool, name,
				    (u_longlong_t)scan.pss_examined,
				    (u_longlong_t)scan.pss_to_examine,
				    (u_longlong_t)scan.pss_processed,
				    expected == POOL_SCAN_RESILVER ? "resilvered" : "repaired");
				report_at = now + SEC2NSEC(5);
			}
			if (scan.pss_state == DSS_FINISHED)
				break;
			if (scan.pss_state != DSS_SCANNING) {
				error = EIO;
				break;
			}
		} else if (expected != POOL_SCAN_RESILVER ||
		    (!dsl_scan_resilver_scheduled(dp) && gethrtime() >= start_deadline)) {
			error = ENOENT;
			break;
		}
		(void) usleep(250000);
	}
	spa_close(spa, FTAG);
	return (error);
}

/*
 * A crash can persist the finished scan before the asynchronous detach.
 * Ask OpenZFS to recheck the DTLs, never force a detach. Bound the wait
 * for the wrapping vdev to disappear, not the resilver itself.
 */
static int
finish_disk_replacement(const char *pool)
{
	spa_t *spa;
	int error = spa_open(pool, &spa, FTAG);
	if (error != 0)
		return (error);
	hrtime_t deadline = gethrtime() + SEC2NSEC(120);
	boolean_t requested = B_FALSE;
	for (;;) {
		if (spa_suspended(spa)) {
			error = EIO;
			break;
		}
		spa_config_enter(spa, SCL_CONFIG | SCL_STATE, FTAG, RW_READER);
		boolean_t pending = vdev_replace_in_progress(spa->spa_root_vdev);
		spa_config_exit(spa, SCL_CONFIG | SCL_STATE, FTAG);
		if (!pending)
			break;
		if (gethrtime() >= deadline) {
			error = ETIMEDOUT;
			break;
		}
		if (!requested) {
			spa_async_request(spa, SPA_ASYNC_RESILVER_DONE);
			txg_kick(spa_get_dsl(spa), spa_last_synced_txg(spa) + 2);
			requested = B_TRUE;
		}
		(void) usleep(250000);
	}
	spa_close(spa, FTAG);
	return (error);
}

static int
disk_stats_leaves(nvlist_t *config, nvlist_t ***leaves)
{
	nvlist_t *root, **top;
	uint_t count;
	uint64_t guid;
	zfs_fskit_disk_topology_t topology;

	if (nvlist_lookup_nvlist(config, ZPOOL_CONFIG_VDEV_TREE, &root) != 0 ||
	    nvlist_lookup_nvlist_array(root, ZPOOL_CONFIG_CHILDREN, &top,
	    &count) != 0 || count != 1 ||
	    nvlist_lookup_uint64(top[0], ZPOOL_CONFIG_GUID, &guid) != 0 ||
	    guid != disk_top_guid ||
	    decode_disk_topology(top[0], &topology, leaves) != 0 ||
	    topology.count != disk_topology.count ||
	    topology.parity != disk_topology.parity)
		return (EINVAL);
	return (0);
}

static int
verify_disk_rebuild_result(const char *pool, size_t replacement)
{
	nvlist_t *config = NULL, **leaves;
	int error = spa_get_stats(pool, &config, NULL, 0);
	if (error == 0)
		error = disk_stats_leaves(config, &leaves);
	for (size_t i = 0; error == 0 && i < disk_topology.count; i++) {
		if (disk_manifest[i].guid != disk_missing_guid)
			continue;
		fskit_pool_file_t *disk = &files[replacement];
		uint64_t guid;
		if (nvlist_lookup_uint64(leaves[i], ZPOOL_CONFIG_GUID, &guid) != 0 ||
		    guid == 0 || guid == disk_missing_guid) {
			error = EIO;
			break;
		}
		disk_manifest[i] = (zfs_fskit_disk_t){
			.path = disk->path, .fd = disk->fd,
			.device = disk->raw_device, .guid = guid
		};
		disk_missing_guid = 0;
		break;
	}
	nvlist_free(config);
	if (error == 0 && disk_missing_guid != 0)
		error = EIO;
	if (error == 0)
		error = check_disk_pool(pool);
	return (error);
}

/*
 * During the initial read-only load RAIDZ can reconstruct a column before
 * the in-progress replacement has populated it. Only the replacing parent
 * may report such mismatches. Require a clean, healthy new device with
 * an outstanding dirty time log before attributing anything to this case.
 */
static int
check_replacement_leaf(const char *pool, const zfs_fskit_replacing_t *resume,
    uint64_t *resilver_txg)
{
	spa_t *spa;
	int error = spa_open(pool, &spa, FTAG);
	if (error != 0)
		return (error);
	spa_config_enter(spa, SCL_CONFIG | SCL_STATE, FTAG, RW_READER);
	vdev_t *leaf = vdev_lookup_by_guid(spa->spa_root_vdev, resume->new_leaf);
	if (spa_mode(spa) != SPA_MODE_READ || leaf == NULL ||
	    leaf->vdev_parent == NULL || leaf->vdev_parent->vdev_guid != resume->parent ||
	    leaf->vdev_parent->vdev_ops != &vdev_replacing_ops) {
		error = EIO;
	} else {
		vdev_stat_t stats;
		vdev_get_stats(leaf, &stats);
		if (stats.vs_state != VDEV_STATE_HEALTHY || stats.vs_read_errors ||
		    stats.vs_write_errors || stats.vs_checksum_errors)
			error = EIO;
		if (!vdev_dtl_empty(leaf, DTL_MISSING)) {
			*resilver_txg = leaf->vdev_resilver_txg;
			if (*resilver_txg == 0)
				error = EIO;
		}
	}
	spa_config_exit(spa, SCL_CONFIG | SCL_STATE, FTAG);
	spa_close(spa, FTAG);
	return (error);
}

static int
check_disk_io_errors_impl(const char *pool, boolean_t require_online,
    uint64_t incomplete_parent)
{
	nvlist_t *config = NULL, **leaves;
	uint64_t count;
	int error = spa_get_stats(pool, &config, NULL, 0);
	if (error == 0 && (nvlist_lookup_uint64(config, ZPOOL_CONFIG_ERRCOUNT,
	    &count) != 0 || count != 0 || nvlist_exists(config, ZPOOL_CONFIG_SUSPENDED))) {
		fprintf(stderr, "%s: unsafe disk pool status or persistent errors\n", pool);
		error = EIO;
	}
	if (error == 0)
		error = disk_stats_leaves(config, &leaves);
	for (size_t i = 0; error == 0 && i < disk_topology.count; i++) {
		uint64_t *stats;
		uint_t nstats;
		if (nvlist_lookup_uint64_array(leaves[i], ZPOOL_CONFIG_VDEV_STATS,
		    &stats, &nstats) != 0 ||
		    nstats <= offsetof(vdev_stat_t, vs_checksum_errors) / sizeof (uint64_t)) {
			error = EIO;
			break;
		}
		const vdev_stat_t *vdev = (const vdev_stat_t *)stats;
		uint64_t guid;
		boolean_t rebuilding = incomplete_parent != 0 &&
		    nvlist_lookup_uint64(leaves[i], ZPOOL_CONFIG_GUID, &guid) == 0 &&
		    guid == incomplete_parent;
		if (rebuilding && vdev->vs_checksum_errors != 0)
			fprintf(stderr, "%s: %llu checksum mismatches on the incomplete "
			    "replacement group, full scrub required\n", pool,
			    (u_longlong_t)vdev->vs_checksum_errors);
		if ((require_online && vdev->vs_state != VDEV_STATE_HEALTHY) ||
		    vdev->vs_read_errors != 0 || vdev->vs_write_errors != 0 ||
		    (vdev->vs_checksum_errors != 0 && !rebuilding)) {
			fprintf(stderr, "%s: member %zu state %llu, read %llu, "
			    "write %llu, checksum %llu\n", pool, i,
			    (u_longlong_t)vdev->vs_state, (u_longlong_t)vdev->vs_read_errors,
			    (u_longlong_t)vdev->vs_write_errors, (u_longlong_t)vdev->vs_checksum_errors);
			error = EIO;
		}
	}
	nvlist_free(config);
	return (error);
}

static int
check_disk_io_errors(const char *pool, boolean_t require_online)
{
	return (check_disk_io_errors_impl(pool, require_online, 0));
}

static int
verify_rebuild_scrub(const char *pool)
{
	spa_t *spa;
	int error = spa_open(pool, &spa, FTAG);
	if (error != 0)
		return (error);
	uint64_t before_txg;
	fprintf(stderr, "%s: starting verification scrub\n", pool);
	before_txg = spa_last_synced_txg(spa);
	error = spa_scan(spa, POOL_SCAN_SCRUB);
	spa_close(spa, FTAG);
	if (error == 0)
		error = wait_disk_rebuild_scan(pool, POOL_SCAN_SCRUB, before_txg);
	if (error == 0)
		error = check_disk_io_errors(pool, B_FALSE);
	return (error);
}

static int
run_disk_rebuild(const char *pool, nvlist_t *config, size_t replacement)
{
	int error = check_disk_descriptors(B_TRUE);
	if (error != 0)
		return (error);
	set_disk_writes(B_TRUE);
	fprintf(stderr, "%s: importing %zu verified sources for rebuild\n",
	    pool, disk_topology.count - 1);
	error = disk_maintenance_import(pool, config, B_FALSE);
	if (error == 0)
		error = check_disk_rebuild_sources(pool);
	if (error == 0)
		error = check_disk_descriptors(B_FALSE);
	if (error == 0)
		error = check_disk_blank(&files[replacement]);
	spa_t *spa;
	if (error == 0)
		error = spa_open(pool, &spa, FTAG);
	if (error != 0)
		return (error);
	uint64_t before_txg = spa_last_synced_txg(spa);
	spa_close(spa, FTAG);

	fprintf(stderr, "%s: attaching the replacement and starting resilver\n", pool);
	pthread_mutex_lock(&files_lock);
	files[replacement].vdev_open = B_TRUE;
	pthread_mutex_unlock(&files_lock);
	error = attach_replacement(pool, disk_missing_guid, replacement);
	if (error == 0)
		error = wait_disk_rebuild_scan(pool, POOL_SCAN_RESILVER, before_txg);
	if (error == 0)
		error = finish_disk_replacement(pool);
	if (error == 0)
		error = verify_disk_rebuild_result(pool, replacement);
	if (error == 0)
		error = check_disk_descriptors(B_FALSE);
	return (error ? error : verify_rebuild_scrub(pool));
}

/* Re-read the same complete pool on the same pinned members. */
static int
read_same_disk_tree(const char *pool, boolean_t require_exported,
    nvlist_t **config, const disk_resume_t *resume)
{
	zfs_fskit_disk_t expected[FSKIT_POOL_VDEVS];
	memcpy(expected, disk_manifest, sizeof (expected));
	uint64_t expected_guid = disk_pool_guid, expected_top = disk_top_guid;
	zfs_fskit_disk_topology_t topology = disk_topology;
	disk_resume_t next = { 0 };
	int error = check_disk_descriptors(B_FALSE);
	if (error == 0)
		error = read_disk_config_impl(pool, topology.count, NULL, require_exported,
		    config, resume ? &next : NULL);
	if (!error && resume && (next.detached != resume->detached ||
	    next.pair.parent != resume->pair.parent ||
	    next.pair.old_leaf != resume->pair.old_leaf ||
	    next.pair.new_leaf != resume->pair.new_leaf))
		error = EIO;
	if (error == 0 && (disk_pool_guid != expected_guid ||
	    disk_top_guid != expected_top || disk_topology.parity != topology.parity))
		error = EIO;
	for (size_t i = 0; error == 0 && i < topology.count; i++) {
		if (disk_manifest[i].guid != expected[i].guid ||
		    disk_manifest[i].fd != expected[i].fd ||
		    disk_manifest[i].device != expected[i].device)
			error = EIO;
	}
	return (error);
}

static int
read_disk_config_same_members(const char *pool, boolean_t require_exported,
    nvlist_t **config)
{
	return (read_same_disk_tree(pool, require_exported, config, NULL));
}

/* The read-only import must have validated the original MOS and the
 * replacement before we enable any writes. Use only its existing DTL,
 * never re-attach the candidate or start a second replacement. */
static int
resume_disk_rebuild(const char *pool, const disk_resume_t *resume,
    uint64_t resilver_txg)
{
	nvlist_t *config = NULL;
	int error = check_disk_descriptors(B_TRUE);
	if (error == 0)
		error = read_same_disk_tree(pool, B_FALSE, &config, resume);
	if (error == 0) {
		set_disk_writes(B_TRUE);
		error = resume->detached ?
		    disk_maintenance_import_healthy(pool, config, B_FALSE) :
		    disk_maintenance_import(pool, config, B_FALSE);
	}
	nvlist_free(config);
	if (error != 0)
		return (error);
	if (resume->detached)
		return (verify_rebuild_scrub(pool));
	fprintf(stderr, "%s: resuming interrupted resilver\n", pool);
	/* The completed scan of an earlier replacement is not evidence
	 * that this new leaf has been rebuilt. */
	error = wait_disk_rebuild_scan(pool, POOL_SCAN_RESILVER,
	    resilver_txg == 0 ? 0 : resilver_txg - 1);
	if (error == 0)
		error = finish_disk_replacement(pool);
	if (error == 0)
		error = check_disk_pool(pool);
	if (error == 0)
		error = check_disk_descriptors(B_FALSE);
	return (error ? error : verify_rebuild_scrub(pool));
}

static int
verify_disk_rebuild_reimport(const char *pool)
{
	nvlist_t *config = NULL;
	int error = read_disk_config_same_members(pool, B_FALSE, &config);
	if (error == 0)
		error = disk_maintenance_import(pool, config, B_TRUE);
	nvlist_free(config);
	if (error == 0)
		error = check_disk_pool(pool);
	if (error == 0)
		error = verify_scan(pool, POOL_SCAN_SCRUB);
	if (error == 0)
		error = check_disk_io_errors(pool, B_FALSE);
	return (disk_maintenance_export(pool, error));
}

static int
rebuild_disks(const char *pool, const char *const paths[FSKIT_POOL_VDEVS],
    const int fds[FSKIT_POOL_VDEVS], unsigned int target,
    uint64_t expected_guid, uint64_t minimum_bytes, boolean_t plan)
{
	if (target >= FSKIT_POOL_VDEVS || minimum_bytes < SPA_MINDEVSIZE ||
	    minimum_bytes > INT64_MAX)
		return (EINVAL);
	pthread_mutex_lock(&pool_lock);
	size_t count;
	int error = disk_maintenance_args(pool, paths, fds, expected_guid, &count);
	if (error == 0 && target >= count)
		error = EINVAL;
	if (error != 0) {
		pthread_mutex_unlock(&pool_lock);
		return (error);
	}

	nvlist_t *config = NULL;
	const size_t replacement = count - 1;
	for (size_t i = 0; error == 0 && i < count; i++) {
		if (i != target)
			error = remember_disk(paths[i], fds[i], plan, B_TRUE);
	}
	disk_resume_t prior = { 0 };
	boolean_t resuming = B_FALSE;
	if (error == 0) {
		error = read_disk_config(pool, count, rebuild_missing_path, B_FALSE,
		    &config);
		if (error == EINVAL) {
			/* A transition is not a normal missing-device topology.
			 * Require all members to name the same replacement pair. */
			resuming = B_TRUE;
			error = remember_disk(paths[target], fds[target], plan, B_TRUE);
			if (error == 0)
				error = read_disk_config_impl(pool, count, NULL,
				    B_FALSE, &config, &prior);
		}
	}
	if (error == 0 && (disk_pool_guid != expected_guid ||
	    (disk_missing_guid == 0) != resuming))
		error = EPERM;
	if (error == 0 && !resuming)
		error = remember_disk(paths[target], fds[target], plan, B_FALSE);
	if (error == 0 && files[replacement].bytes < minimum_bytes)
		error = EOVERFLOW;
	if (error == 0 && !resuming)
		error = check_disk_blank(&files[replacement]);
	if (error == 0)
		error = check_disk_descriptors(B_FALSE);
	if (error == 0) {
		fprintf(stderr, "%s: checking labels and on-disk configuration read-only\n",
		    pool);
		/* Read-only libzpool skips loading the DTL by default. Have
		 * spa_activate snapshot this setting only for the resume check.
		 * This service serializes all imports under pool_lock. */
		boolean_t saved = spa_mode_readable_spacemaps;
		if (resuming)
			spa_mode_readable_spacemaps = B_TRUE;
		error = disk_maintenance_import(pool, config, B_TRUE);
		spa_mode_readable_spacemaps = saved;
		if (error != 0)
			fprintf(stderr, "%s: read-only rebuild import failed: %s\n",
			    pool, strerror(error));
	}
	if (error == 0) {
		if (!resuming)
			error = check_disk_rebuild_sources(pool);
		else if (prior.detached)
			error = check_disk_pool(pool);
		else
			error = zfs_fskit_check_disk_resume(pool, disk_pool_guid,
			    disk_top_guid, disk_topology, disk_manifest, &prior.pair);
	}
	if (error == 0)
		error = check_disk_descriptors(B_FALSE);
	uint64_t resilver_txg = 0;
	if (error == 0 && resuming && !prior.detached)
		error = check_replacement_leaf(pool, &prior.pair, &resilver_txg);
	if (error == 0)
		error = check_disk_io_errors_impl(pool, prior.detached,
		    resilver_txg != 0 ? prior.pair.parent : 0);
	error = disk_maintenance_export(pool, error);

	if (error == 0 && !plan) {
		error = resuming ? resume_disk_rebuild(pool, &prior, resilver_txg) :
		    run_disk_rebuild(pool, config, replacement);
		if (pool_name[0] != '\0')
			fprintf(stderr, "%s: %s\n", pool, error == 0 ?
			    "exporting after rebuild and scrub" : "exporting after rebuild failure");
		error = disk_maintenance_export(pool, error);
		if (error == 0) {
			fprintf(stderr, "%s: verifying %zu healthy disks by read-only reimport\n",
			    pool, count);
			error = verify_disk_rebuild_reimport(pool);
		}
	}
	nvlist_free(config);
	if (pool_name[0] == '\0')
		forget_all_files();
	pthread_mutex_unlock(&pool_lock);
	return (error);
}

int
fskit_pool_check_rebuild_disks(const char *pool,
    const char *const paths[FSKIT_POOL_VDEVS],
    const int fds[FSKIT_POOL_VDEVS], unsigned int target,
    uint64_t expected_guid, uint64_t minimum_bytes)
{
	return (rebuild_disks(pool, paths, fds, target, expected_guid,
	    minimum_bytes, B_TRUE));
}

int
fskit_pool_rebuild_disks(const char *pool,
    const char *const paths[FSKIT_POOL_VDEVS],
    const int fds[FSKIT_POOL_VDEVS], unsigned int target,
    uint64_t expected_guid, uint64_t minimum_bytes)
{
	return (rebuild_disks(pool, paths, fds, target, expected_guid,
	    minimum_bytes, B_FALSE));
}

int
fskit_pool_rename_disks(const char *pool,
    const char *const paths[FSKIT_POOL_VDEVS],
    const int fds[FSKIT_POOL_VDEVS], uint64_t expected_guid, const char *new_name)
{
	pthread_mutex_lock(&pool_lock);
	size_t count;
	int error = disk_maintenance_args(pool, paths, fds, expected_guid, &count);
	if (error == 0 && (new_name == NULL ||
	    pool_namecheck(new_name, NULL, NULL) != 0 || strcmp(pool, new_name) == 0))
		error = EINVAL;
	if (error != 0) {
		pthread_mutex_unlock(&pool_lock);
		return (error);
	}

	nvlist_t *config = NULL;
	for (size_t i = 0; error == 0 && i < count; i++)
		error = remember_disk(paths[i], fds[i], B_FALSE, B_TRUE);
	if (error == 0)
		error = read_disk_config(pool, count, NULL, B_TRUE, &config);
	if (error == 0 && disk_pool_guid != expected_guid)
		error = EPERM;
	if (error == 0)
		error = check_disk_descriptors(B_TRUE);
	nvlist_free(config);
	config = NULL;
	if (error == 0)
		error = read_disk_config_same_members(pool, B_TRUE, &config);
	if (error == 0)
		error = disk_maintenance_import_healthy(pool, config, B_TRUE);
	error = disk_maintenance_export(pool, error);

	if (error == 0)
		error = check_disk_descriptors(B_FALSE);
	if (error != 0)
		goto out;

	/* Native rename on import uses the original exported config. */
	set_disk_writes(B_TRUE);
	error = disk_maintenance_import_healthy(new_name, config, B_FALSE);
	error = disk_maintenance_export(new_name, error);
	if (error != 0)
		goto out;

	nvlist_free(config);
	config = NULL;
	error = read_disk_config_same_members(new_name, B_TRUE, &config);
	if (error == 0)
		error = disk_maintenance_import_healthy(new_name, config, B_TRUE);
	error = disk_maintenance_export(new_name, error);

out:
	nvlist_free(config);
	if (pool_name[0] == '\0')
		forget_all_files();
	pthread_mutex_unlock(&pool_lock);
	return (error);
}

int
fskit_pool_destroy_disks(const char *pool,
    const char *const paths[FSKIT_POOL_VDEVS],
    const int fds[FSKIT_POOL_VDEVS], uint64_t expected_guid)
{
	pthread_mutex_lock(&pool_lock);
	size_t count;
	int error = disk_maintenance_args(pool, paths, fds, expected_guid, &count);
	if (error != 0) {
		pthread_mutex_unlock(&pool_lock);
		return (error);
	}

	nvlist_t *config = NULL;
	for (size_t i = 0; error == 0 && i < count; i++)
		error = remember_disk(paths[i], fds[i], B_FALSE, B_TRUE);
	if (error == 0)
		error = read_disk_config(pool, count, NULL, B_TRUE, &config);
	if (error == 0 && disk_pool_guid != expected_guid)
		error = EPERM;
	if (error == 0)
		error = check_disk_descriptors(B_FALSE);
	if (error == 0)
		error = disk_maintenance_import(pool, config, B_TRUE);
	if (error == 0)
		error = check_disk_pool(pool);
	if (error == 0)
		error = check_disk_io_errors(pool, B_FALSE);
	error = disk_maintenance_export(pool, error);

	if (error == 0)
		error = check_disk_descriptors(B_TRUE);
	nvlist_free(config);
	config = NULL;
	if (error == 0)
		error = read_disk_config_same_members(pool, B_TRUE, &config);
	if (error == 0) {
		set_disk_writes(B_TRUE);
		error = disk_maintenance_import(pool, config, B_FALSE);
	}
	if (error == 0)
		error = check_disk_pool(pool);
	if (error == 0)
		error = check_disk_io_errors(pool, B_FALSE);
	if (error == 0)
		error = check_disk_descriptors(B_FALSE);
	if (error == 0) {
		fprintf(stderr, "%s: destroying the verified pool on %zu disks\n",
		    pool, count);
		error = spa_destroy(pool);
		if (error == 0) {
			pool_name[0] = '\0';
			recovery_pending = B_FALSE;
		}
	}
	error = disk_maintenance_export(pool, error);
	nvlist_free(config);
	if (pool_name[0] == '\0')
		forget_all_files();
	pthread_mutex_unlock(&pool_lock);
	return (error);
}

int
fskit_pool_wait(const char *pool, zpool_wait_activity_t activity)
{
	if (activity != ZPOOL_WAIT_SCRUB && activity != ZPOOL_WAIT_RESILVER &&
	    activity != ZPOOL_WAIT_REPLACE)
		return (EINVAL);

	pthread_mutex_lock(&pool_lock);
	int error = check_pool(pool);
	if (error == 0) {
		boolean_t scrub = activity == ZPOOL_WAIT_SCRUB;
		if (!scrub && file_count > FSKIT_POOL_VDEVS) {
			error = wait_for_replacement(pool, files[replaced].path,
			    files[FSKIT_POOL_VDEVS].path);
			if (error == 0)
				forget_file(replaced);
		} else {
			error = wait_for_scan(pool, scrub);
		}
	}
	pthread_mutex_unlock(&pool_lock);
	return (error);
}
