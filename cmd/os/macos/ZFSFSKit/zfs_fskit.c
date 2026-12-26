/*
 * Copyright (c) 2025 Jorgen Lundman <lundman@lundman.net>
 *
 * zfs_fskit.c — Pure-C bridge: ZFS engine (libzpool) ↔ FSKit ObjC layer.
 *
 * Uses only plain C types; no ObjC, no FSKit headers.
 * The ObjC extension (ZFSFileSystem.m, ZFSVolume.m) calls these functions.
 *
 * SA attribute lookup pattern follows cmd/zdb/zdb.c:
 *   sa_setup(os, sa_attrs, zfs_attr_table, ZPL_END, &sa_attr_table)
 * which gives us a sa_attr_type_t[] indexed by zpl_attr_t.
 */

#ifdef FSKIT

#include "zfs_fskit.h"

#include <string.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdlib.h>
#include <unistd.h>
#include <stdio.h>
#include <os/log.h>
#include <CoreFoundation/CFString.h>
/* Route C-level messages into the unified log (visible via `log stream`). */
#define	FSKIT_LOG(fmt, ...) \
	os_log(OS_LOG_DEFAULT, "ZFSFSKit: " fmt, ##__VA_ARGS__)

/*
 * zfs_context.h must come first: it includes <sys/types.h> which (via the
 * SPL include path) provides inode_timespec_t required by xvattr.h, which
 * in turn is pulled in by zfs_acl.h → zfs_znode.h → zfs_sa.h.
 * This is the same pattern used by cmd/zdb/zdb.c.
 */
#include <sys/zfs_context.h>

/*
 * Include order matters:
 * - zfs_znode.h pulls in zfs_acl.h which defines zfs_acl_phys_t
 * - zfs_sa.h uses zfs_acl_phys_t in the deprecated znode_phys_t struct
 * - zfs_sa.h must therefore come after zfs_znode.h
 */
#include <sys/zfs_znode.h>
#include <sys/zfs_sa.h>
#include <sys/zfs_project.h>

#include <sys/spa.h>
#include <sys/spa_impl.h>
#include <sys/dbuf.h>
#include <sys/dmu.h>
#include <sys/dmu_objset.h>
#include <sys/dsl_dataset.h>
#include <sys/dsl_pool.h>
#include <sys/dsl_prop.h>
#include <sys/txg.h>
#include <sys/zap.h>
#include <sys/sa.h>
#include <sys/sa_impl.h>
#include <sys/nvpair.h>
#include <sys/fs/zfs.h>
#include <sys/vdev.h>
#include <sys/vdev_file.h>
#include <sys/vdev_impl.h>
#include <libzpool.h>
#include <libzfs.h>
#include <libzutil.h>

/* Serializes namespace transactions, lookups, and write registration. */
static pthread_rwlock_t bridge_lock = PTHREAD_RWLOCK_INITIALIZER;

/* Data I/O, getattr and xattr reads share a lease. Take the stripe first
 * so a reader sees coherent size, timestamps and contents. Namespace,
 * other metadata, explicit volume sync and teardown take the exclusive
 * bridge lease. */
static pthread_mutex_t data_locks[64];
static pthread_once_t data_once = PTHREAD_ONCE_INIT;

static void
init_data_locks(void)
{
	for (size_t i = 0; i < ARRAY_SIZE(data_locks); i++)
		VERIFY0(pthread_mutex_init(&data_locks[i], NULL));
}

static pthread_mutex_t *
data_lock(uint64_t obj)
{
	pthread_once(&data_once, init_data_locks);
	pthread_mutex_t *lock = &data_locks[obj % ARRAY_SIZE(data_locks)];
	pthread_mutex_lock(lock);
	return (lock);
}
static spa_mode_t bridge_mode;

/* libzpool tunable defined in module/zfs/zap.c. */
extern int zap_shrink_enabled;

/* ------------------------------------------------------------------ */
/* Engine initialisation */
/* ------------------------------------------------------------------ */

void
zfs_fskit_init(void)
{
	pthread_rwlock_wrlock(&bridge_lock);
	if (bridge_mode != 0) {
		pthread_rwlock_unlock(&bridge_lock);
		return;
	}
	/*
	 * Read-only mode: the FSKit sandbox provides the block device fd
	 * opened O_RDONLY.  SPA_MODE_WRITE would cause vdev_disk_open to
	 * call open("/dev/fd/<N>", O_RDWR), which the fdesc filesystem
	 * rejects with EINVAL when the underlying fd is read-only.
	 */
	kernel_init(SPA_MODE_READ);
	/*
	 * Enable ZFS internal dprintf tracing when ZFS_DEBUG is set in the
	 * environment.  dprintf_setup dereferences argc, so pass a real int.
	 */
	int fake_argc = 2;
	static char empty_arg[] = "";
	static char debug_arg[] = "debug=on";
	char *fake_argv[] = { empty_arg, debug_arg, NULL };
	dprintf_setup(&fake_argc, fake_argv);
	bridge_mode = SPA_MODE_READ;
	pthread_rwlock_unlock(&bridge_lock);
	fprintf(stderr, "zfs_fskit: ZFS engine initialised (read-only)\n");
}

int
zfs_fskit_init_writable_engine(void)
{
	int error = 0;
	pthread_rwlock_wrlock(&bridge_lock);
	if (bridge_mode == SPA_MODE_READ) {
		error = EBUSY;
	} else if (bridge_mode == 0) {
		/*
		 * fzap_remove() can fail during an optional leaf merge after
		 * removing the key. An assigned DMU transaction cannot abort:
		 * rename/unlink rollback would lose the source name. Keep empty
		 * leaves reusable instead. Only affects this userspace engine.
		 */
		zap_shrink_enabled = B_FALSE;
		bridge_mode = SPA_MODE_READ | SPA_MODE_WRITE;
		kernel_init(bridge_mode);
	}
	pthread_rwlock_unlock(&bridge_lock);
	return (error);
}

/* ------------------------------------------------------------------ */
/* Probe */
/* ------------------------------------------------------------------ */

int
zfs_fskit_probe_bsd(const char *bsdname,
    char *poolname, size_t poolname_len,
    uint64_t *pool_guid)
{
	nvlist_t *config = NULL;
	nvlist_t *nvroot = NULL;
	char devpath[MAXPATHLEN];

	snprintf(devpath, sizeof (devpath), "/dev/%s", bsdname);

	if (nvlist_alloc(&config, NV_UNIQUE_NAME, 0) != 0)
		return (-1);
	if (nvlist_alloc(&nvroot, NV_UNIQUE_NAME, 0) != 0) {
		nvlist_free(config);
		return (-1);
	}

	fnvlist_add_string(nvroot, ZPOOL_CONFIG_TYPE, VDEV_TYPE_DISK);
	fnvlist_add_string(nvroot, ZPOOL_CONFIG_PATH, devpath);
	fnvlist_add_uint64(nvroot, ZPOOL_CONFIG_WHOLE_DISK, 0);

	fnvlist_add_string(config, ZPOOL_CONFIG_POOL_NAME, "(probe)");
	fnvlist_add_uint64(config, ZPOOL_CONFIG_POOL_GUID, 0);
	fnvlist_add_uint64(config, ZPOOL_CONFIG_POOL_STATE,
	    (uint64_t)POOL_STATE_EXPORTED);
	fnvlist_add_nvlist(config, ZPOOL_CONFIG_VDEV_TREE, nvroot);
	nvlist_free(nvroot);

	nvlist_t *result = spa_tryimport(config);
	nvlist_free(config);

	if (result == NULL)
		return (-1);

	const char *name = NULL;
	uint64_t guid = 0;

	(void) nvlist_lookup_string(result, ZPOOL_CONFIG_POOL_NAME, &name);
	(void) nvlist_lookup_uint64(result, ZPOOL_CONFIG_POOL_GUID, &guid);

	if (name == NULL || guid == 0) {
		nvlist_free(result);
		return (-1);
	}

	strlcpy(poolname, name, poolname_len);
	*pool_guid = guid;
	nvlist_free(result);

	return (0);
}

/*
 * zfs_fskit_probe_buf — parse a ZFS vdev label from a raw memory buffer.
 *
 * ZFS vdev label layout (256 KB total per label):
 *   [  0 KB –   8 KB)  vl_pad1     (zeroed)
 *   [  8 KB –  16 KB)  vl_pad2     (zeroed)
 *   [ 16 KB – 128 KB)  vl_vdev_phys — packed nvlist config
 *   [128 KB – 256 KB)  vl_uberblock_ring
 *
 * The packed nvlist at offset VDEV_SKIP_SIZE (16 KB) contains the pool
 * name and GUID we need for the probe result.
 *
 * We try to unpack starting at VDEV_SKIP_SIZE.  If nvlist_unpack succeeds
 * and returns a valid ZPOOL_CONFIG_POOL_NAME + ZPOOL_CONFIG_POOL_GUID, the
 * device is recognised as a ZFS vdev.
 */
#define	ZFS_PROBE_VDEV_PAD	(8 * 1024)		/* VDEV_PAD_SIZE */
#define	ZFS_PROBE_SKIP		(2 * ZFS_PROBE_VDEV_PAD) /* vdev_phys offset */
#define	ZFS_PROBE_PHYS_SIZE	(112 * 1024)		/* vl_vdev_phys size */
#define	ZFS_PROBE_LABEL_SIZE	(256 * 1024)		/* total label size */

int
zfs_fskit_probe_buf(const void *buf, size_t buf_len,
    char *poolname, size_t poolname_len,
    uint64_t *pool_guid)
{
	if (buf_len < ZFS_PROBE_SKIP + 8)
		return (-1);

	const char *nvdata = (const char *)buf + ZFS_PROBE_SKIP;
	size_t nvlen = (buf_len > ZFS_PROBE_SKIP + ZFS_PROBE_PHYS_SIZE)
	    ? ZFS_PROBE_PHYS_SIZE
	    : (buf_len - ZFS_PROBE_SKIP);

	nvlist_t *config = NULL;
	if (nvlist_unpack((char *)nvdata, nvlen, &config, 0) != 0) {
		fprintf(stderr, "zfs_fskit_probe_buf: nvlist_unpack failed "
		    "(not a ZFS label or checksum mismatch)\n");
		return (-1);
	}

	const char *name = NULL;
	uint64_t guid = 0;
	(void) nvlist_lookup_string(config, ZPOOL_CONFIG_POOL_NAME, &name);
	(void) nvlist_lookup_uint64(config, ZPOOL_CONFIG_POOL_GUID, &guid);

	if (name == NULL || guid == 0) {
		fprintf(stderr, "zfs_fskit_probe_buf: label found but no "
		    "pool name/GUID (incomplete label?)\n");
		nvlist_free(config);
		return (-1);
	}

	strlcpy(poolname, name, poolname_len);
	*pool_guid = guid;
	nvlist_free(config);
	fprintf(stderr, "zfs_fskit_probe_buf: found pool '%s' guid %llu\n",
	    poolname, (unsigned long long)guid);
	return (0);
}

/* ------------------------------------------------------------------ */
/* Import / export */
/* ------------------------------------------------------------------ */

static int
import_readonly(const char *poolname, nvlist_t *config, uint64_t flags)
{
	nvlist_t *props = fnvlist_alloc();
	fnvlist_add_uint64(props, zpool_prop_to_name(ZPOOL_PROP_READONLY),
	    B_TRUE);
	int error = spa_import((char *)(uintptr_t)poolname, config, props,
	    flags);
	fnvlist_free(props);
	return (error);
}

int
zfs_fskit_pool_import(const char *poolname, uint64_t pool_guid,
    const char *bsdname)
{
	char devpath[MAXPATHLEN];
	nvlist_t *config = NULL;
	nvlist_t *nvroot = NULL;

	snprintf(devpath, sizeof (devpath), "/dev/%s", bsdname);

	/*
	 * Sandbox smoke-test: try to open the device before calling spa_import.
	 * If this fails with EPERM/EACCES the sandbox profile blocks direct
	 * device access and we need a different import strategy.
	 */
	{
		int fd = open(devpath, O_RDONLY | O_NONBLOCK);
		if (fd < 0) {
			fprintf(stderr, "zfs_fskit_pool_import: open(%s) "
			    "FAILED errno=%d (%s) — sandbox may block device "
			    "access\n", devpath, errno, strerror(errno));
			/*
			 * Don't bail out — let spa_import try anyway;
			 * its error will be more informative.
			 */
		} else {
			fprintf(stderr, "zfs_fskit_pool_import: open(%s) "
			    "OK (fd=%d) — device access allowed\n",
			    devpath, fd);
			close(fd);
		}
	}

	if (nvlist_alloc(&config, NV_UNIQUE_NAME, 0) != 0)
		return (ENOMEM);
	if (nvlist_alloc(&nvroot, NV_UNIQUE_NAME, 0) != 0) {
		nvlist_free(config);
		return (ENOMEM);
	}

	fnvlist_add_string(nvroot, ZPOOL_CONFIG_TYPE, VDEV_TYPE_DISK);
	fnvlist_add_string(nvroot, ZPOOL_CONFIG_PATH, devpath);
	fnvlist_add_uint64(nvroot, ZPOOL_CONFIG_WHOLE_DISK, 0);

	fnvlist_add_string(config, ZPOOL_CONFIG_POOL_NAME, poolname);
	fnvlist_add_uint64(config, ZPOOL_CONFIG_POOL_GUID, pool_guid);
	fnvlist_add_uint64(config, ZPOOL_CONFIG_POOL_STATE,
	    (uint64_t)POOL_STATE_EXPORTED);
	fnvlist_add_nvlist(config, ZPOOL_CONFIG_VDEV_TREE, nvroot);
	nvlist_free(nvroot);

	int rc = import_readonly(poolname, config, 0);
	nvlist_free(config);

	return (rc);
}

/*
 * update_vdev_paths — recursively replace ZPOOL_CONFIG_PATH in disk vdevs.
 *
 * The config from zpool_read_label / vdev labels has the original device
 * paths (e.g. /dev/disk4s1).  We replace every disk-vdev path with our
 * /dev/fd/<N> fdesc path so that spa_import re-uses the already-open fd
 * rather than attempting a new open(2) that the sandbox may deny.
 */
static void
update_vdev_paths(nvlist_t *vdev, const char *fdpath)
{
	const char *type = NULL;
	if (nvlist_lookup_string(vdev, ZPOOL_CONFIG_TYPE, &type) != 0)
		return;

	if (strcmp(type, VDEV_TYPE_DISK) == 0) {
		(void) nvlist_remove_all(vdev, ZPOOL_CONFIG_PATH);
		fnvlist_add_string(vdev, ZPOOL_CONFIG_PATH, fdpath);
		/*
		 * Clear WHOLE_DISK: the raw device is a partition, not a whole
		 * disk — WHOLE_DISK=1 causes ZFS to apply a 4 MiB offset that
		 * skips the vdev labels.
		 */
		(void) nvlist_remove_all(vdev, ZPOOL_CONFIG_WHOLE_DISK);
		fnvlist_add_uint64(vdev, ZPOOL_CONFIG_WHOLE_DISK, 0);
		return;
	}

	/*
	 * File vdevs store the original host path (e.g. /export/pool.img).
	 * Redirect to our pre-opened fd so the pool can be imported regardless
	 * of where the image file lives on this host.
	 */
	if (strcmp(type, VDEV_TYPE_FILE) == 0) {
		(void) nvlist_remove_all(vdev, ZPOOL_CONFIG_PATH);
		fnvlist_add_string(vdev, ZPOOL_CONFIG_PATH, fdpath);
		return;
	}

	nvlist_t **children = NULL;
	uint_t nch = 0;
	if (nvlist_lookup_nvlist_array(vdev, ZPOOL_CONFIG_CHILDREN,
	    &children, &nch) == 0) {
		for (uint_t i = 0; i < nch; i++)
			update_vdev_paths(children[i], fdpath);
	}
	if (nvlist_lookup_nvlist_array(vdev, ZPOOL_CONFIG_L2CACHE,
	    &children, &nch) == 0) {
		for (uint_t i = 0; i < nch; i++)
			update_vdev_paths(children[i], fdpath);
	}
	if (nvlist_lookup_nvlist_array(vdev, ZPOOL_CONFIG_SPARES,
	    &children, &nch) == 0) {
		for (uint_t i = 0; i < nch; i++)
			update_vdev_paths(children[i], fdpath);
	}
}

int
zfs_fskit_pool_import_fd(const char *poolname, uint64_t pool_guid, int devfd)
{
	/*
	 * Sandbox-safe pool import via pre-opened fd.
	 *
	 * Strategy:
	 *  1. dup() FSKit's fd so we own a long-lived copy for vdev I/O.
	 *     The dup is kept open for the lifetime of the imported pool.
	 *
	 *  2. zpool_read_label(devfd) — read the real, COMPLETE vdev config
	 *     directly from the on-disk labels using our pre-opened fd.
	 *     This gives us the full vdev tree with proper GUIDs, IDs, and
	 *     ASIZEs that VDEV_ALLOC_LOAD requires.
	 *
	 *     WHY NOT spa_tryimport WITH A SYNTHETIC CONFIG?
	 *     spa_tryimport calls spa_config_parse with VDEV_ALLOC_LOAD which
	 *     requires ZPOOL_CONFIG_ID and ZPOOL_CONFIG_GUID in EVERY vdev
	 *     entry (vdev.c:847-852).  A hand-built config without those
	 *     fields causes vdev_alloc to return EINVAL, spa_root_vdev stays
	 *     NULL, and spa_tryimport returns NULL.
	 *
	 *  3. Redirect every disk-vdev PATH in the label config to
	 *     /dev/fd/<myfd> so spa_import opens the device via the already-
	 *     open fd rather than by the raw-device path
	 *     (which the App Sandbox may deny).
	 *
	 *  4. spa_import with ZFS_IMPORT_ANY_HOST to handle pools that were
	 *     not cleanly exported (e.g. still held by the IOKit kext).
	 *
	 * Device size:
	 *     DKIOCGETBLOCKCOUNT/SIZE ioctls are blocked by the App Sandbox.
	 *     ZFSFileSystem.m calls fskit_register_device() (libspl) before
	 *     import to populate the path→size registry.  fskit_fstat_blk()
	 *     in libspl resolves any dup'd fd via fcntl(F_GETPATH) and looks
	 *     up the size in that registry when ioctls fail.
	 */

	int fl = fcntl(devfd, F_GETFL);
	FSKIT_LOG("import_fd: FSKit fd %d flags 0x%x (%s)", devfd,
	    fl < 0 ? 0 : fl,
	    (fl < 0) ? "?" :
	    ((fl & O_ACCMODE) == O_RDWR)  ? "O_RDWR" :
	    ((fl & O_ACCMODE) == O_WRONLY) ? "O_WRONLY" : "O_RDONLY");

	/* ---- Step 1: dup the fd ---- */
	int myfd = dup(devfd);
	if (myfd < 0) {
		FSKIT_LOG("import_fd: dup(%d) failed errno=%d", devfd, errno);
		return (errno);
	}
	char fdpath[64];
	snprintf(fdpath, sizeof (fdpath), "/dev/fd/%d", myfd);

	/* ---- Step 2: read real vdev config from on-disk labels ---- */
	nvlist_t *config = NULL;
	int num_labels = 0;
	FSKIT_LOG("import_fd: zpool_read_label on fd %d for pool '%s'",
	    devfd, poolname);
	int err = zpool_read_label(devfd, &config, &num_labels);
	if (err != 0 || config == NULL) {
		FSKIT_LOG("import_fd: zpool_read_label failed: "
		    "err=%d config=%s num_labels=%d",
		    err, config ? "non-NULL" : "NULL", num_labels);
		nvlist_free(config);
		close(myfd);
		return (ENODEV);
	}
	uint64_t label_guid;
	if (nvlist_lookup_uint64(config, ZPOOL_CONFIG_POOL_GUID, &label_guid)
	    != 0 || label_guid != pool_guid) {
		nvlist_free(config);
		close(myfd);
		return (ENODEV);
	}
	FSKIT_LOG("import_fd: zpool_read_label OK: %d label(s)", num_labels);

	/* Log what we found in the label. */
	{
		const char *lbl_name = NULL;
		uint64_t lbl_guid = 0;
		nvlist_t *lbl_tree = NULL;
		const char *root_type = NULL;
		(void) nvlist_lookup_string(config,
		    ZPOOL_CONFIG_POOL_NAME, &lbl_name);
		(void) nvlist_lookup_uint64(config,
		    ZPOOL_CONFIG_POOL_GUID, &lbl_guid);
		if (nvlist_lookup_nvlist(config, ZPOOL_CONFIG_VDEV_TREE,
		    &lbl_tree) == 0)
			(void) nvlist_lookup_string(lbl_tree,
			    ZPOOL_CONFIG_TYPE, &root_type);
		FSKIT_LOG("import_fd: label: name='%s' guid=%llu "
		    "vdev_tree.type='%s'",
		    lbl_name ? lbl_name : "?",
		    (unsigned long long)lbl_guid,
		    root_type ? root_type : "?");
	}

	/*
	 * The macOS kext stores VDEV_TREE with the disk vdev at the top level,
	 * without the standard type="root" wrapper that OpenZFS expects.
	 * spa_config_parse (via VDEV_ALLOC_LOAD) requires the outermost vdev to
	 * have type="root" (vdev.c:867: ops != &vdev_root_ops && root==NULL →
	 * EINVAL).  If the label does not have a root wrapper, synthesize one.
	 *
	 * Root-vdev GUIDs are not checked by vdev_validate() — it returns 0
	 * immediately for non-leaf vdevs — so GUID=1 is a safe placeholder
	 * for the synthesized root.
	 */
	{
		nvlist_t *top_vdev = NULL;
		if (nvlist_lookup_nvlist(config, ZPOOL_CONFIG_VDEV_TREE,
		    &top_vdev) == 0) {
			const char *top_type = NULL;
			(void) nvlist_lookup_string(top_vdev,
			    ZPOOL_CONFIG_TYPE, &top_type);
			if (top_type != NULL &&
			    strcmp(top_type, VDEV_TYPE_ROOT) != 0) {
				/*
				 * The root vdev GUID must equal the pool GUID.
				 * spa_ld_parse_config() ASSERTs:
				 *   spa_guid(spa) == ZPOOL_CONFIG_POOL_GUID
				 * spa_guid() returns the root vdev GUID before
				 * the DSL pool is loaded. Read it first to log.
				 */
				uint64_t pool_guid_val = 0;
				(void) nvlist_lookup_uint64(config,
				    ZPOOL_CONFIG_POOL_GUID, &pool_guid_val);
				FSKIT_LOG("import_fd: vdev_tree.type='%s', "
				    "synthesising root wrapper "
				    "(pool_guid=%llu)",
				    top_type,
				    (unsigned long long)pool_guid_val);
				/* Copy disk vdev; normalise id to 0. */
				nvlist_t *disk_copy = fnvlist_dup(top_vdev);
				(void) nvlist_remove(disk_copy,
				    ZPOOL_CONFIG_ID, DATA_TYPE_UINT64);
				fnvlist_add_uint64(disk_copy,
				    ZPOOL_CONFIG_ID, 0);
				/* Build the root vdev wrapper. */
				nvlist_t *root_vdev = fnvlist_alloc();
				fnvlist_add_string(root_vdev,
				    ZPOOL_CONFIG_TYPE, VDEV_TYPE_ROOT);
				fnvlist_add_uint64(root_vdev,
				    ZPOOL_CONFIG_ID, 0);
				fnvlist_add_uint64(root_vdev,
				    ZPOOL_CONFIG_GUID, pool_guid_val);
				const nvlist_t *children[1] = { disk_copy };
				fnvlist_add_nvlist_array(root_vdev,
				    ZPOOL_CONFIG_CHILDREN,
				    children, 1);
				fnvlist_free(disk_copy);
				/* Replace VDEV_TREE with wrapped version. */
				fnvlist_remove(config, ZPOOL_CONFIG_VDEV_TREE);
				fnvlist_add_nvlist(config,
				    ZPOOL_CONFIG_VDEV_TREE, root_vdev);
				fnvlist_free(root_vdev);
			}
		}
	}

	/*
	 * Override pool state to EXPORTED so spa_import treats it as a pool
	 * that is not currently active on any host.
	 */
	fnvlist_add_uint64(config, ZPOOL_CONFIG_POOL_STATE,
	    (uint64_t)POOL_STATE_EXPORTED);

	/* ---- Step 3: redirect all disk paths to /dev/fd/<myfd> ---- */
	{
		nvlist_t *tree = NULL;
		if (nvlist_lookup_nvlist(config, ZPOOL_CONFIG_VDEV_TREE,
		    &tree) == 0)
			update_vdev_paths(tree, fdpath);
	}

	/* ---- Step 4: spa_import ---- */
	FSKIT_LOG("import_fd: spa_import via %s for pool '%s'",
	    fdpath, poolname);
	int rc = import_readonly(poolname, config, ZFS_IMPORT_ANY_HOST);

	if (rc != 0) {
		nvlist_t *load_info = NULL;
		const char *msg = NULL;
		if (nvlist_lookup_nvlist(config, ZPOOL_CONFIG_LOAD_INFO,
		    &load_info) == 0)
			(void) nvlist_lookup_string(load_info,
			    ZPOOL_CONFIG_LOAD_INFO, &msg);
		FSKIT_LOG("import_fd: spa_import failed rc=%d msg='%s'",
		    rc, msg ? msg : "(none)");
		nvlist_free(config);
		close(myfd);
	} else {
		nvlist_free(config);
		FSKIT_LOG("import_fd: spa_import OK for pool '%s'", poolname);
		/*
		 * Suspend the spa async thread immediately after import.
		 *
		 * spa_import queues SPA_ASYNC_CONFIG_UPDATE (task 32) and
		 * potentially other async tasks.  In SPA_MODE_READ these tasks
		 * hit ASSERT(spa_writeable(spa)) → SIGABRT when the async
		 * thread processes them.  Suspending the thread prevents it
		 * from running; the suspension is never lifted because this
		 * spa lives only as long as the FSKit mount.
		 */
		spa_t *spa = NULL;
		if (spa_open(poolname, &spa, FTAG) == 0) {
			spa_async_suspend(spa);
			spa_close(spa, FTAG);
		}
		/* myfd stays open — ZFS holds it for vdev I/O. */
	}

	return (rc);
}

void
zfs_fskit_pool_export(const char *poolname)
{
	zfs_fskit_disable_test_writes(poolname);
	(void) spa_export(poolname, NULL, B_TRUE /* force */, B_FALSE);
}

/* ------------------------------------------------------------------ */
/* Root object lookup */
/* ------------------------------------------------------------------ */

int
zfs_fskit_root_obj(const char *poolname, uint64_t *root_obj_out)
{
	objset_t *os;
	int error;

	error = dmu_objset_hold(poolname, FTAG, &os);
	if (error != 0) {
		FSKIT_LOG("root_obj: objset_hold('%s') -> %d",
		    poolname, error);
		return (error);
	}

	FSKIT_LOG("root_obj: objset_hold OK type=%d (DMU_OST_ZFS=%d)",
	    dmu_objset_type(os), DMU_OST_ZFS);

	error = zap_lookup(os, MASTER_NODE_OBJ, ZFS_ROOT_OBJ,
	    sizeof (uint64_t), 1, root_obj_out);

	if (error != 0) {
		FSKIT_LOG("root_obj: zap_lookup(MASTER_NODE_OBJ,'%s') -> %d; "
		    "dumping master node ZAP:", ZFS_ROOT_OBJ, error);
		zap_cursor_t zc;
		zap_attribute_t *za = zap_attribute_alloc();
		zap_cursor_init(&zc, os, MASTER_NODE_OBJ);
		int nkeys = 0;
		while (zap_cursor_retrieve(&zc, za) == 0) {
			FSKIT_LOG("root_obj:   key='%s'", za->za_name);
			zap_cursor_advance(&zc);
			nkeys++;
		}
		zap_cursor_fini(&zc);
		zap_attribute_free(za);
		if (nkeys == 0) {
			/* Check whether dnode 1 exists at all. */
			dnode_t *dn = NULL;
			int dnerr = dnode_hold(os, MASTER_NODE_OBJ, FTAG, &dn);
			if (dnerr != 0) {
				FSKIT_LOG("root_obj: dnode_hold(1) -> %d "
				    "(dnode is FREE/unallocated)", dnerr);
			} else {
				FSKIT_LOG("root_obj: dnode1 type=%u "
				    "nlevels=%u ZAP empty",
				    dn->dn_type, dn->dn_nlevels);
				dnode_rele(dn, FTAG);
			}
		}
	} else {
		FSKIT_LOG("root_obj: root_obj=%llu",
		    (unsigned long long)*root_obj_out);
	}

	dmu_objset_rele(os, FTAG);
	return (error);
}

/* ------------------------------------------------------------------ */
/* SA setup / teardown helpers (pattern from cmd/zdb/zdb.c) */
/* ------------------------------------------------------------------ */

typedef struct test_vdev {
	char *path;
	dev_t device;
	ino_t inode;
} test_vdev_t;

typedef struct writable_dataset {
	struct writable_dataset *next;
	char *name;
	uint64_t guid;
	objset_t *os;
	sa_attr_type_t *table;
	uint64_t root_obj;
	uint64_t unlinked_obj;
	volatile uint64_t committed_txg;
	test_vdev_t *vdevs;
	size_t vdev_count;
	uint64_t top_guid;
	zfs_fskit_disk_topology_t disk_topology;
	zfs_fskit_disk_t disks[ZFS_FSKIT_DISK_VDEVS];
	size_t disk_count;
} writable_dataset_t;

static writable_dataset_t *writable_datasets;

/* The bridge lock protects the registration and its owned objset. */
static writable_dataset_t *
find_writable_dataset(const char *pool)
{
	for (writable_dataset_t *ds = writable_datasets; ds != NULL;
	    ds = ds->next) {
		if (strcmp(ds->name, pool) == 0)
			return (ds);
	}
	return (NULL);
}

/*
 * Tag for dmu_objset_hold/rele pairs that span open_dataset_sa and
 * close_dataset_sa.  FTAG (__func__) would differ between the two
 * functions, causing the rrwlock linked-reader tracking to assert in
 * debug builds (ASSERT(!rrl->rr_track_all) in rrw_exit when the hold
 * tag is not found in the reader list).
 */
static const void *const ds_sa_tag = "zfs_fskit_sa";
static pthread_mutex_t ds_sa_setup_lock = PTHREAD_MUTEX_INITIALIZER;

static int
setup_dataset_sa(objset_t *os, sa_attr_type_t **table)
{
	uint64_t version, sa_attrs = 0;
	if (dmu_objset_type(os) != DMU_OST_ZFS)
		return (ENOTSUP);

	int error = zfs_get_zplprop(os, ZFS_PROP_VERSION, &version);
	if (error == 0 && version >= ZPL_VERSION_SA) {
		error = zap_lookup(os, MASTER_NODE_OBJ, ZFS_SA_ATTRS,
		    sizeof (uint64_t), 1, &sa_attrs);
	}
	if (error != 0)
		return (error);
	return (sa_setup(os, sa_attrs, zfs_attr_table, ZPL_END, table));
}

/* Keep the caller's bridge lock on success. A fresh hold also keeps the
 * DSL config lock until close_dataset_sa(). */
static int
open_dataset_sa_locked(const char *poolname, objset_t **osp,
    sa_attr_type_t **table, bool *held)
{
	writable_dataset_t *ds = find_writable_dataset(poolname);
	*held = ds == NULL;
	if (ds != NULL) {
		/* Ownership pins both the objset and its initialized SA table. */
		*osp = ds->os;
		*table = ds->table;
		return (0);
	}

	int error = dmu_objset_hold(poolname, ds_sa_tag, osp);
	if (error == 0) {
		/* zfs_get_zplprop() can lazily initialize the version. */
		pthread_mutex_lock(&ds_sa_setup_lock);
		error = setup_dataset_sa(*osp, table);
		pthread_mutex_unlock(&ds_sa_setup_lock);
		if (error != 0)
			dmu_objset_rele(*osp, ds_sa_tag);
	}
	if (error != 0)
		pthread_rwlock_unlock(&bridge_lock);
	return (error);
}

static int
open_dataset_sa(const char *name, objset_t **os, sa_attr_type_t **table,
    bool *held)
{
	pthread_rwlock_wrlock(&bridge_lock);
	return (open_dataset_sa_locked(name, os, table, held));
}

static void
close_dataset_sa(objset_t *os, bool held)
{
	if (held)
		dmu_objset_rele(os, ds_sa_tag);
	pthread_rwlock_unlock(&bridge_lock);
}

static int
open_item_sa(objset_t *os, uint64_t obj, sa_handle_t **hdl)
{
	dmu_object_info_t info;
	*hdl = NULL;
	int error = dmu_object_info(os, obj, &info);
	if (error == 0 && info.doi_bonus_type != DMU_OT_SA &&
	    info.doi_bonus_type != DMU_OT_ZNODE)
		error = ENOENT;
	if (error == 0)
		error = sa_handle_get(os, obj, NULL, SA_HDL_PRIVATE, hdl);
	if (error != 0 && *hdl != NULL) {
		sa_handle_destroy(*hdl);
		*hdl = NULL;
	}
	return (error);
}

static uint32_t
bsd_flags(uint64_t flags)
{
	uint32_t result = 0;
	if (flags & ZFS_NODUMP)
		result |= UF_NODUMP;
	if (flags & ZFS_IMMUTABLE)
		result |= UF_IMMUTABLE;
	if (flags & ZFS_APPENDONLY)
		result |= UF_APPEND;
	if (flags & ZFS_SIMMUTABLE)
		result |= SF_IMMUTABLE;
	if (flags & ZFS_SAPPENDONLY)
		result |= SF_APPEND;
#ifdef UF_HIDDEN
	if (flags & ZFS_HIDDEN)
		result |= UF_HIDDEN;
#endif
	return (result);
}

static uint64_t
replace_bsd_flags(uint64_t flags, uint32_t writable)
{
	flags &= ~(ZFS_HIDDEN | ZFS_NODUMP | ZFS_IMMUTABLE | ZFS_APPENDONLY);
	if (writable & UF_HIDDEN)
		flags |= ZFS_HIDDEN;
	if (writable & UF_NODUMP)
		flags |= ZFS_NODUMP;
	if (writable & UF_IMMUTABLE)
		flags |= ZFS_IMMUTABLE;
	if (writable & UF_APPEND)
		flags |= ZFS_APPENDONLY;
	return (flags);
}

#define	ZFS_FSKIT_IMMUTABLE	(ZFS_IMMUTABLE | ZFS_SIMMUTABLE)
#define	ZFS_FSKIT_APPENDONLY	(ZFS_APPENDONLY | ZFS_SAPPENDONLY)
#define	ZFS_FSKIT_PROTECTED	(ZFS_FSKIT_IMMUTABLE | ZFS_FSKIT_APPENDONLY)

int
zfs_fskit_statfs(const char *pool, uint64_t *available_bytes,
    uint64_t *used_bytes, uint64_t *available_objects, uint64_t *used_objects)
{
	objset_t *os;
	int error = dmu_objset_hold(pool, FTAG, &os);
	if (error == 0) {
		dmu_objset_space(os, used_bytes, available_bytes,
		    used_objects, available_objects);
		dmu_objset_rele(os, FTAG);
	}
	return (error);
}

int
zfs_fskit_root_compression(const char *pool, uint64_t *uncompressed_bytes,
    uint64_t *compressed_bytes)
{
	if (pool[0] == '\0' || strpbrk(pool, "/@#") != NULL)
		return (EINVAL);

	int error = pthread_rwlock_tryrdlock(&bridge_lock);
	if (error != 0)
		return (error);

	/* The live service owns the root objset. Reuse it to avoid I/O. */
	writable_dataset_t *writable = find_writable_dataset(pool);
	objset_t *os;
	if (writable != NULL)
		os = writable->os;
	else
		error = dmu_objset_hold(pool, FTAG, &os);
	if (error == 0) {
		dsl_dataset_t *ds = dmu_objset_ds(os);
		/* Block accounting updates both counters under ds_lock. */
		if (mutex_tryenter(&ds->ds_lock)) {
			const dsl_dataset_phys_t *phys = dsl_dataset_phys(ds);
			*uncompressed_bytes = phys->ds_uncompressed_bytes;
			*compressed_bytes = phys->ds_compressed_bytes;
			mutex_exit(&ds->ds_lock);
		} else {
			error = EBUSY;
		}
		if (writable == NULL)
			dmu_objset_rele(os, FTAG);
	}
	pthread_rwlock_unlock(&bridge_lock);
	return (error);
}

/* ------------------------------------------------------------------ */
/* Internal: fill zfs_item_attrs_t from an SA handle */
/* ------------------------------------------------------------------ */

static int
fill_attrs_from_sa(sa_handle_t *hdl, uint64_t obj,
    sa_attr_type_t *sa_table, zfs_item_attrs_t *attrs)
{
	uint64_t mode, size, uid, gid, flags, nlink, parent;
	uint64_t atime[2], mtime[2], ctime[2], crtime[2];
	sa_bulk_attr_t bulk[11];
	int count = 0;
#define	GET_ATTR(attr, value) \
	SA_ADD_BULK_ATTR(bulk, count, sa_table[(attr)], NULL, \
	    &(value), sizeof (value))
	GET_ATTR(ZPL_MODE, mode);
	GET_ATTR(ZPL_SIZE, size);
	GET_ATTR(ZPL_UID, uid);
	GET_ATTR(ZPL_GID, gid);
	GET_ATTR(ZPL_FLAGS, flags);
	GET_ATTR(ZPL_LINKS, nlink);
	GET_ATTR(ZPL_ATIME, atime);
	GET_ATTR(ZPL_MTIME, mtime);
	GET_ATTR(ZPL_CTIME, ctime);
	GET_ATTR(ZPL_CRTIME, crtime);
	GET_ATTR(ZPL_PARENT, parent);
#undef GET_ATTR
	int error = sa_bulk_lookup(hdl, bulk, count);
	if (error != 0)
		return (error);

	attrs->mode   = (uint32_t)mode;
	attrs->size   = size;
	attrs->uid    = (uint32_t)uid;
	attrs->gid    = (uint32_t)gid;
	attrs->flags  = bsd_flags(flags);
	attrs->nlink  = (uint32_t)MIN(nlink, UINT32_MAX);
	attrs->obj_id = obj;
	attrs->parent_id = parent;

	attrs->atime.tv_sec  = (time_t)atime[0];
	attrs->atime.tv_nsec = (long)atime[1];
	attrs->mtime.tv_sec  = (time_t)mtime[0];
	attrs->mtime.tv_nsec = (long)mtime[1];
	attrs->ctime.tv_sec  = (time_t)ctime[0];
	attrs->ctime.tv_nsec = (long)ctime[1];
	attrs->btime.tv_sec  = (time_t)crtime[0];
	attrs->btime.tv_nsec = (long)crtime[1];
	return (0);
}

/* ------------------------------------------------------------------ */
/* VFS ops */
/* ------------------------------------------------------------------ */

int
zfs_fskit_getattr(const char *poolname, uint64_t obj,
    zfs_item_attrs_t *attrs)
{
	objset_t *os;
	sa_attr_type_t *table;
	bool held;
	pthread_mutex_t *lock = data_lock(obj);
	pthread_rwlock_rdlock(&bridge_lock);
	int rc = open_dataset_sa_locked(poolname, &os, &table, &held);
	if (rc != 0) {
		pthread_mutex_unlock(lock);
		return (rc);
	}

	sa_handle_t *hdl;
	rc = open_item_sa(os, obj, &hdl);
	if (rc == 0) {
		memset(attrs, 0, sizeof (*attrs));
		rc = fill_attrs_from_sa(hdl, obj, table, attrs);
		sa_handle_destroy(hdl);
	}

	close_dataset_sa(os, held);
	pthread_mutex_unlock(lock);
	return (rc);
}

/*
 * Finder can create a directory using composed UTF-8 and then pass the
 * decomposed path when creating its children. The writable ZPL dataset uses
 * byte keys. Always prefer a literal hit, even on imported datasets where
 * both spellings already exist. Do not fold case, compatibility characters
 * or opaque non-UTF-8 names. Probe at most two additional ZAP keys.
 *
 * The caller holds the bridge lock for the entire lookup or mutation.
 * Return the key itself so a subsequent hold/update/remove uses its bytes.
 */
static int
resolve_dirent(objset_t *os, uint64_t dir, const char *name, uint64_t *value,
    char *resolved)
{
	_Static_assert(ZFS_FSKIT_NAME_SIZE == ZAP_MAXNAMELEN,
	    "The name buffer must hold a complete ZAP key");
	size_t len = strnlen(name, ZFS_FSKIT_NAME_SIZE);
	if (len == ZFS_FSKIT_NAME_SIZE)
		return (ENAMETOOLONG);
	memcpy(resolved, name, len + 1);
	int rc = zap_lookup(os, dir, name, sizeof (*value), 1, value);
	if (rc != ENOENT)
		return (rc);
	const unsigned char *p = (const unsigned char *)name;
	while (*p != 0 && *p < 0x80)
		p++;
	if (*p == 0)
		return (ENOENT);

	CFStringRef text = CFStringCreateWithBytes(kCFAllocatorDefault,
	    (const UInt8 *)name, len, kCFStringEncodingUTF8, false);
	if (text == NULL)
		return (ENOENT);
	CFMutableStringRef form = CFStringCreateMutableCopy(kCFAllocatorDefault,
	    0, text);
	CFRelease(text);
	if (form == NULL)
		return (ENOMEM);

	const CFStringNormalizationForm forms[] = {
		kCFStringNormalizationFormC, kCFStringNormalizationFormD
	};
	for (size_t i = 0; i < ARRAY_SIZE(forms); i++) {
		char key[ZFS_FSKIT_NAME_SIZE];
		CFStringNormalize(form, forms[i]);
		/* Normalization may expand beyond the ZPL component limit. */
		if (!CFStringGetCString(form, key, sizeof (key),
		    kCFStringEncodingUTF8) || !strcmp(key, name) ||
		    !strcmp(key, resolved))
			continue;
		uint64_t candidate;
		int err = zap_lookup(os, dir, key, sizeof (candidate), 1,
		    &candidate);
		if (err == ENOENT)
			continue;
		if (err != 0 || rc == 0) {
			/* Two equivalent keys and no literal hit are ambiguous. */
			rc = err != 0 ? err : EEXIST;
			break;
		}
		*value = candidate;
		(void) strlcpy(resolved, key, ZFS_FSKIT_NAME_SIZE);
		rc = 0;
	}
	CFRelease(form);
	return (rc);
}

int
zfs_fskit_lookup_checked(const char *poolname, uint64_t dir_obj,
    const char *name, uint64_t *child_obj, bool *absent)
{
	char resolved[ZFS_FSKIT_NAME_SIZE];
	return (zfs_fskit_lookup_resolved(poolname, dir_obj, name, child_obj,
	    absent, resolved));
}

int
zfs_fskit_lookup_resolved(const char *poolname, uint64_t dir_obj,
    const char *name, uint64_t *child_obj, bool *absent, char *resolved)
{
	*absent = false;
	objset_t *os;
	sa_attr_type_t *table;
	bool held;
	int rc = open_dataset_sa(poolname, &os, &table, &held);
	if (rc != 0)
		return (rc);

	sa_handle_t *hdl;
	rc = open_item_sa(os, dir_obj, &hdl);
	if (rc == 0) {
		uint64_t mode;
		rc = sa_lookup(hdl, table[ZPL_MODE], &mode, sizeof (mode));
		if (rc == 0 && !S_ISDIR(mode))
			rc = ENOTDIR;
		if (rc == 0 && strcmp(name, ".") == 0) {
			*child_obj = dir_obj;
			(void) strlcpy(resolved, ".", ZFS_FSKIT_NAME_SIZE);
		} else if (rc == 0 && strcmp(name, "..") == 0) {
			(void) strlcpy(resolved, "..", ZFS_FSKIT_NAME_SIZE);
			rc = sa_lookup(hdl, table[ZPL_PARENT], child_obj,
			    sizeof (*child_obj));
		} else if (rc == 0) {
			uint64_t raw_val;
			rc = resolve_dirent(os, dir_obj, name, &raw_val, resolved);
			*absent = rc == ENOENT;
			if (rc == 0)
				*child_obj = ZFS_DIRENT_OBJ(raw_val);
		}
		sa_handle_destroy(hdl);
	}
	close_dataset_sa(os, held);
	return (rc);
}

int
zfs_fskit_lookup(const char *poolname, uint64_t dir_obj,
    const char *name, uint64_t *child_obj)
{
	bool absent;
	return (zfs_fskit_lookup_checked(poolname, dir_obj, name, child_obj,
	    &absent));
}

int
zfs_fskit_read(const char *poolname, uint64_t obj,
    off_t offset, size_t length, void *buf, size_t *actual_out)
{
	*actual_out = 0;
	if (offset < 0)
		return (EINVAL);
	objset_t *os;
	sa_attr_type_t *table;
	bool held;
	pthread_mutex_t *lock = data_lock(obj);
	pthread_rwlock_rdlock(&bridge_lock);
	int rc = open_dataset_sa_locked(poolname, &os, &table, &held);
	if (rc != 0) {
		pthread_mutex_unlock(lock);
		return (rc);
	}

	sa_handle_t *hdl;
	rc = open_item_sa(os, obj, &hdl);
	if (rc == 0) {
		uint64_t mode, size;
		int count = 0;
		sa_bulk_attr_t bulk[2];
		SA_ADD_BULK_ATTR(bulk, count, table[ZPL_MODE], NULL, &mode, 8);
		SA_ADD_BULK_ATTR(bulk, count, table[ZPL_SIZE], NULL, &size, 8);
		rc = sa_bulk_lookup(hdl, bulk, count);
		sa_handle_destroy(hdl);
		if (rc == 0 && !S_ISREG(mode))
			rc = S_ISDIR(mode) ? EISDIR : EINVAL;
		if (rc == 0 && (uint64_t)offset < size && length != 0) {
			length = MIN(length, size - (uint64_t)offset);
			rc = dmu_read(os, obj, (uint64_t)offset, length, buf,
			    DMU_READ_PREFETCH);
			if (rc == 0)
				*actual_out = length;
		}
	}
	close_dataset_sa(os, held);
	pthread_mutex_unlock(lock);
	return (rc);
}

static uint32_t
dirent_mode(uint64_t value)
{
	switch (ZFS_DIRENT_TYPE(value)) {
	case DT_REG: return (S_IFREG);
	case DT_DIR: return (S_IFDIR);
	case DT_LNK: return (S_IFLNK);
	case DT_BLK: return (S_IFBLK);
	case DT_CHR: return (S_IFCHR);
	case DT_FIFO: return (S_IFIFO);
	case DT_SOCK: return (S_IFSOCK);
	default: return (0);
	}
}

static int
read_dirent_attrs(objset_t *os, sa_attr_type_t *table, uint64_t obj,
    uint64_t value, bool with_attrs, zfs_item_attrs_t *attrs)
{
	if (!with_attrs) {
		attrs->mode = dirent_mode(value);
		if (attrs->mode != 0)
			return (0);
	}

	sa_handle_t *hdl;
	int rc = open_item_sa(os, obj, &hdl);
	if (rc == 0) {
		if (with_attrs) {
			rc = fill_attrs_from_sa(hdl, obj, table, attrs);
		} else {
			uint64_t mode;
			rc = sa_lookup(hdl, table[ZPL_MODE], &mode, sizeof (mode));
			if (rc == 0)
				attrs->mode = (uint32_t)(mode & S_IFMT);
		}
		sa_handle_destroy(hdl);
	}
	return (rc == ENOENT ? EIO : rc);
}

int
zfs_fskit_readdir_batch(const char *poolname, uint64_t dir_obj,
    uint64_t cookie, bool with_attrs, zfs_readdir_entry_t *entries,
    size_t capacity, size_t *count)
{
	*count = 0;
	if (capacity == 0)
		return (EINVAL);

	objset_t *os;
	sa_attr_type_t *table;
	bool held;
	int rc = open_dataset_sa(poolname, &os, &table, &held);
	if (rc != 0)
		return (rc);

	zap_attribute_t *za = zap_attribute_long_alloc();
	zap_cursor_t zc;
	zap_cursor_init_serialized(&zc, os, dir_obj, cookie);

	while (*count < capacity) {
		rc = zap_cursor_retrieve(&zc, za);
		if (rc != 0) {
			if (rc == ENOENT)
				rc = 0;
			break;
		}
		zfs_readdir_entry_t *entry = &entries[*count];
		memset(entry, 0, sizeof (*entry));
		uint64_t value = za->za_first_integer;
		entry->dirent.obj_id = ZFS_DIRENT_OBJ(value);
		if (za->za_integer_length != 8 || za->za_num_integers != 1 ||
		    entry->dirent.obj_id == 0 || za->za_name[0] == '\0') {
			rc = EIO;
			break;
		}
		if (strlcpy(entry->dirent.name, za->za_name,
		    sizeof (entry->dirent.name)) >= sizeof (entry->dirent.name)) {
			rc = ENAMETOOLONG;
			break;
		}
		rc = read_dirent_attrs(os, table, entry->dirent.obj_id, value,
		    with_attrs, &entry->attrs);
		if (rc != 0)
			break;
		entry->dirent.is_dir = S_ISDIR(entry->attrs.mode);
		zap_cursor_advance(&zc);
		entry->dirent.next_cookie = zap_cursor_serialize(&zc);
		++*count;
	}

	zap_cursor_fini(&zc);
	zap_attribute_free(za);
	close_dataset_sa(os, held);
	return (rc);
}

int
zfs_fskit_readdir_next(const char *poolname, uint64_t dir_obj,
    uint64_t cookie, zfs_dirent_t *ent, zfs_item_attrs_t *attrs_out)
{
	zfs_readdir_entry_t entry;
	size_t count;
	int rc = zfs_fskit_readdir_batch(poolname, dir_obj, cookie,
	    attrs_out != NULL, &entry, 1, &count);
	if (rc != 0 || count == 0)
		return (rc != 0 ? rc : ENOENT);
	*ent = entry.dirent;
	if (attrs_out != NULL)
		*attrs_out = entry.attrs;
	return (0);
}

static void
free_writable_dataset(writable_dataset_t *ds)
{
	if (ds->os != NULL)
		dmu_objset_disown(ds->os, B_FALSE, ds);
	for (size_t i = 0; i < ds->vdev_count; i++)
		free(ds->vdevs[i].path);
	for (size_t i = 0; i < ds->disk_count; i++) {
		(void) close(ds->disks[i].fd);
		free((char *)ds->disks[i].path);
	}
	free(ds->vdevs);
	free(ds->name);
	free(ds);
}

static int
stat_test_vdev(const char *path, struct stat *st)
{
	if (path[0] != '/' || strncmp(path, "/dev/", 5) == 0)
		return (EPERM);
#ifdef stat
	if (lstat(path, &st->__os) != 0)
		return (errno);
	nlink_t nlink = st->__os.st_nlink;
#else
	if (lstat(path, st) != 0)
		return (errno);
	nlink_t nlink = st->st_nlink;
#endif
	if (!S_ISREG(st->st_mode) || st->st_uid != geteuid() ||
	    nlink != 1 || (st->st_mode & 077) != 0)
		return (EPERM);
	return (0);
}

static bool
test_vdev_in_manifest(const writable_dataset_t *ds, const vdev_t *vdev)
{
	if (vdev == NULL)
		return (false);
	if (vdev->vdev_ops == &vdev_hole_ops)
		return (true);
	if (vdev->vdev_children != 0) {
		for (uint64_t i = 0; i < vdev->vdev_children; i++) {
			if (!test_vdev_in_manifest(ds, vdev->vdev_child[i]))
				return (false);
		}
		return (true);
	}
	if (vdev->vdev_ops != &vdev_file_ops || vdev->vdev_path == NULL)
		return (false);
	for (size_t i = 0; i < ds->vdev_count; i++) {
		const test_vdev_t *file = &ds->vdevs[i];
		if (strcmp(vdev->vdev_path, file->path) == 0) {
			struct stat st;
			return (stat_test_vdev(file->path, &st) == 0 &&
			    st.st_dev == file->device && st.st_ino == file->inode);
		}
	}
	return (false);
}

int
zfs_fskit_disk_identity(const char *path, int fd, dev_t *device)
{
	struct stat node, opened;

	if (!libzpool_disk_path(path))
		return (EINVAL);
#ifdef stat
	if (lstat(path, &node.__os) != 0 || fstat(fd, &opened) != 0)
		return (errno);
	dev_t node_device = node.__os.st_rdev, fd_device = opened.__os.st_rdev;
#else
	if (lstat(path, &node) != 0 || fstat(fd, &opened) != 0)
		return (errno);
	dev_t node_device = node.st_rdev, fd_device = opened.st_rdev;
#endif
	if (!S_ISCHR(node.st_mode) || !S_ISCHR(opened.st_mode) ||
	    node_device != fd_device || node.st_dev != opened.st_dev ||
	    node.st_ino != opened.st_ino)
		return (EPERM);
	*device = fd_device;
	return (0);
}

/* The labels are checked by the pool service before opening the SPA. */
static bool
matches_disk_leaf(vdev_t *leaf, uint64_t id, uint64_t guid, const char *path)
{
	return (leaf != NULL && leaf->vdev_ops == &vdev_disk_ops &&
	    leaf->vdev_children == 0 && leaf->vdev_path != NULL &&
	    !leaf->vdev_islog && !leaf->vdev_isspare && !leaf->vdev_isl2cache &&
	    (leaf->vdev_wholedisk == 0 || leaf->vdev_wholedisk == UINT64_MAX) &&
	    leaf->vdev_id == id && leaf->vdev_guid == guid &&
	    strcmp(leaf->vdev_path, path) == 0);
}

static bool
disk_vdevs_match(spa_t *spa, uint64_t top_guid,
    zfs_fskit_disk_topology_t topology, const zfs_fskit_disk_t *disks,
    uint64_t missing_guid, const char *rebuild_missing_path,
    const zfs_fskit_replacing_t *resume)
{
	vdev_t *root = spa->spa_root_vdev;

	if (!zfs_fskit_disk_topology_valid(topology))
		return (false);
	if (missing_guid != 0 && rebuild_missing_path == NULL &&
	    spa_mode(spa) != SPA_MODE_READ)
		return (false);
	if (root == NULL || root->vdev_ops != &vdev_root_ops || root->vdev_id != 0 ||
	    root->vdev_children != 1 || spa->spa_spares.sav_count != 0 ||
	    spa->spa_l2cache.sav_count != 0 || spa->spa_config_splitting != NULL)
		return (false);
	const vdev_ops_t *ops = topology.parity == 0 ?
	    &vdev_mirror_ops : &vdev_raidz_ops;
	vdev_t *top = root->vdev_child[0];
	if (top == NULL || top->vdev_ops != ops ||
	    top->vdev_id != 0 || top->vdev_guid != top_guid ||
	    top->vdev_ashift != ZFS_FSKIT_DISK_ASHIFT ||
	    vdev_get_nparity(top) != topology.parity ||
	    top->vdev_islog || top->vdev_noalloc || top->vdev_removing ||
	    top->vdev_rz_expanding || top->vdev_alloc_bias != VDEV_BIAS_NONE ||
	    top->vdev_children != topology.count)
		return (false);

	bool missing = false, replacing = false;
	for (size_t i = 0; i < topology.count; i++) {
		vdev_t *leaf = top->vdev_child[i];
		const zfs_fskit_disk_t *disk = &disks[i];

		uint64_t leaf_id = i;
		if (resume && disk->guid == resume->new_leaf) {
			if (replacing || leaf == NULL || leaf->vdev_id != i ||
			    leaf->vdev_guid != resume->parent ||
			    leaf->vdev_ops != &vdev_replacing_ops ||
			    leaf->vdev_children != 2 || leaf->vdev_islog ||
			    leaf->vdev_removing || leaf->vdev_noalloc)
				return (false);
			vdev_t *old = leaf->vdev_child[0];
			if (!matches_disk_leaf(old, 0, resume->old_leaf,
			    ZFS_FSKIT_DISK_REBUILD_MISSING_PATH) ||
			    vdev_readable(old) || vdev_file_is_pinned_disk(old))
				return (false);
			leaf = leaf->vdev_child[1];
			leaf_id = 1;
			replacing = true;
		}
		if (!matches_disk_leaf(leaf, leaf_id, disk->guid, disk->path))
			return (false);
		if (disk->fd == -1) {
			const char *missing_path = rebuild_missing_path != NULL ?
			    rebuild_missing_path : ZFS_FSKIT_DISK_MISSING_PATH;
			if (missing || missing_guid == 0 || disk->guid != missing_guid ||
			    strcmp(disk->path, missing_path) != 0 ||
			    vdev_readable(leaf) || vdev_file_is_pinned_disk(leaf))
				return (false);
			missing = true;
			continue;
		}
		dev_t device;
		if (leaf->vdev_state != VDEV_STATE_HEALTHY || !vdev_readable(leaf) ||
		    !vdev_file_is_pinned_disk(leaf) ||
		    zfs_fskit_disk_identity(disk->path, disk->fd, &device) != 0 ||
		    device != disk->device)
			return (false);
	}
	return (missing == (missing_guid != 0) && replacing == (resume != NULL));
}

static int
check_disk_pool(spa_t *spa, uint64_t guid, uint64_t top_guid,
    zfs_fskit_disk_topology_t topology, const zfs_fskit_disk_t *disks,
    uint64_t missing_guid,
    const char *rebuild_missing_path,
    const zfs_fskit_replacing_t *resume)
{
	spa_config_enter(spa, SCL_CONFIG | SCL_STATE, FTAG, RW_READER);
	bool verified = spa_guid(spa) == guid &&
	    disk_vdevs_match(spa, top_guid, topology, disks, missing_guid,
	    rebuild_missing_path, resume);
	spa_config_exit(spa, SCL_CONFIG | SCL_STATE, FTAG);
	return (verified ? 0 : EPERM);
}

static int
check_disk_pool_mos(const char *pool, uint64_t guid, uint64_t top_guid,
    zfs_fskit_disk_topology_t topology, const zfs_fskit_disk_t *disks,
    uint64_t missing_guid,
    const char *rebuild_missing_path,
    const zfs_fskit_replacing_t *resume)
{
	spa_t *spa;
	int error = spa_open(pool, &spa, FTAG);
	if (error != 0)
		return (error);
	error = check_disk_pool(spa, guid, top_guid, topology, disks, missing_guid,
	    rebuild_missing_path, resume);
	if (error == 0) {
		const char marker[] = ZFS_FSKIT_DISK_MARKER;
		char value[sizeof (marker)] = { 0 };

		/* The MOS property independently confirms the label comment. */
		if (spa->spa_pool_props_object == 0 ||
		    zap_lookup(spa->spa_meta_objset, spa->spa_pool_props_object,
		    ZFS_FSKIT_DISK_PROPERTY, 1, sizeof (value), value) != 0 ||
		    memcmp(value, marker, sizeof (value)) != 0)
			error = EPERM;
	}
	spa_close(spa, FTAG);
	return (error);
}

int
zfs_fskit_check_disk_pool(const char *pool, uint64_t guid, uint64_t top_guid,
    zfs_fskit_disk_topology_t topology, const zfs_fskit_disk_t *disks,
    uint64_t missing_guid)
{
	return (check_disk_pool_mos(pool, guid, top_guid, topology, disks,
	    missing_guid, NULL, NULL));
}

int
zfs_fskit_check_disk_rebuild(const char *pool, uint64_t guid, uint64_t top_guid,
    zfs_fskit_disk_topology_t topology, const zfs_fskit_disk_t *disks,
    uint64_t missing_guid)
{
	if (missing_guid == 0)
		return (EINVAL);
	return (check_disk_pool_mos(pool, guid, top_guid, topology, disks,
	    missing_guid, ZFS_FSKIT_DISK_REBUILD_MISSING_PATH, NULL));
}

int
zfs_fskit_check_disk_resume(const char *pool, uint64_t guid, uint64_t top_guid,
    zfs_fskit_disk_topology_t topology, const zfs_fskit_disk_t *disks,
    const zfs_fskit_replacing_t *resume)
{
	return (check_disk_pool_mos(pool, guid, top_guid, topology, disks,
	    0, NULL, resume));
}

static int
verify_writable_pool(const writable_dataset_t *ds, spa_t *spa)
{
	if (!spa_writeable(spa))
		return (EROFS);
	if (spa_suspended(spa))
		return (EIO);
	if (ds->disk_count != 0)
		return (check_disk_pool(spa, ds->guid, ds->top_guid,
		    ds->disk_topology, ds->disks, 0, NULL, NULL));

	spa_config_enter(spa, SCL_CONFIG | SCL_STATE, FTAG, RW_READER);
	bool verified = spa_guid(spa) == ds->guid &&
	    test_vdev_in_manifest(ds, spa->spa_root_vdev);
	for (int i = 0; verified && i < spa->spa_spares.sav_count; i++)
		verified = test_vdev_in_manifest(ds, spa->spa_spares.sav_vdevs[i]);
	for (int i = 0; verified && i < spa->spa_l2cache.sav_count; i++)
		verified = test_vdev_in_manifest(ds, spa->spa_l2cache.sav_vdevs[i]);
	spa_config_exit(spa, SCL_CONFIG | SCL_STATE, FTAG);
	return (verified ? 0 : EPERM);
}

static int
verify_write_properties(objset_t *os)
{
	uint64_t version, norm, case_mode, utf8only, readonly;
	int error = zfs_get_zplprop(os, ZFS_PROP_VERSION, &version);
	if (error == 0)
		error = zfs_get_zplprop(os, ZFS_PROP_NORMALIZE, &norm);
	if (error == 0)
		error = zfs_get_zplprop(os, ZFS_PROP_CASE, &case_mode);
	if (error == 0)
		error = zfs_get_zplprop(os, ZFS_PROP_UTF8ONLY, &utf8only);
	if (error == 0)
		error = dsl_prop_get_int_ds(dmu_objset_ds(os),
		    zfs_prop_to_name(ZFS_PROP_READONLY), &readonly);
	if (error != 0)
		return (error);
	if (readonly || dmu_objset_is_snapshot(os))
		return (EROFS);
	if (os->os_encrypted || version != ZPL_VERSION_SA || norm != 0 ||
	    case_mode != ZFS_CASE_SENSITIVE || utf8only != 0)
		return (ENOTSUP);
	return (0);
}

static int
enable_writes(const char *pool, uint64_t expected_guid,
    const char *const *vdev_paths, size_t count, uint64_t top_guid,
    zfs_fskit_disk_topology_t topology, const zfs_fskit_disk_t *disks)
{
	if (pool[0] == '\0' || strpbrk(pool, "/@#") != NULL ||
	    expected_guid == 0 || count == 0)
		return (EINVAL);

	pthread_rwlock_wrlock(&bridge_lock);
	int error = 0;
	if (!(bridge_mode & SPA_MODE_WRITE))
		error = EROFS;
	else if (find_writable_dataset(pool) != NULL)
		error = EBUSY;
	if (error != 0) {
		pthread_rwlock_unlock(&bridge_lock);
		return (error);
	}

	writable_dataset_t *ds = calloc(1, sizeof (*ds));
	if (ds == NULL) {
		pthread_rwlock_unlock(&bridge_lock);
		return (ENOMEM);
	}
	ds->guid = expected_guid;
	ds->top_guid = top_guid;
	ds->disk_topology = topology;
	ds->name = strdup(pool);
	if (disks == NULL)
		ds->vdevs = calloc(count, sizeof (*ds->vdevs));
	if (ds->name == NULL || (disks == NULL && ds->vdevs == NULL))
		error = ENOMEM;
	for (size_t i = 0; error == 0 && disks == NULL && i < count; i++) {
		struct stat st;
		error = stat_test_vdev(vdev_paths[i], &st);
		if (error != 0)
			break;
		char *path = strdup(vdev_paths[i]);
		if (path == NULL) {
			error = ENOMEM;
			break;
		}
		ds->vdevs[ds->vdev_count++] = (test_vdev_t) {
			.path = path, .device = st.st_dev, .inode = st.st_ino
		};
	}
	for (size_t i = 0; error == 0 && disks != NULL && i < count; i++) {
		int fd = fcntl(disks[i].fd, F_DUPFD_CLOEXEC, 0);
		if (fd < 0) {
			error = errno;
			break;
		}
		int flags = fcntl(fd, F_GETFL);
		char *path = strdup(disks[i].path);
		ds->disks[ds->disk_count++] = disks[i];
		ds->disks[i].fd = fd;
		ds->disks[i].path = path;
		if (flags < 0 || (flags & O_ACCMODE) != O_RDWR ||
		    (flags & O_APPEND) != 0)
			error = EACCES;
		else if (path == NULL)
			error = ENOMEM;
	}

	spa_t *spa;
	if (error == 0 && (error = spa_open(pool, &spa, ds)) == 0) {
		error = verify_writable_pool(ds, spa);
		spa_close(spa, ds);
	}

	objset_t *os;
	if (error == 0) {
		/*
		 * Own the objset without holding the DSL config lock during
		 * DMU transaction assignment. Skip implicit quota upgrades.
		 */
		error = dmu_objset_own(pool, DMU_OST_ZFS, B_TRUE, B_FALSE,
		    ds, &os);
	}
	if (error == 0) {
		ds->os = os;
		dsl_pool_t *dp = dmu_objset_pool(os);
		dsl_pool_config_enter(dp, FTAG);
		error = verify_write_properties(os);
		if (error == 0)
			error = setup_dataset_sa(os, &ds->table);
		if (error == 0) {
			error = zap_lookup(os, MASTER_NODE_OBJ, ZFS_ROOT_OBJ,
			    sizeof (uint64_t), 1, &ds->root_obj);
		}
		if (error == 0) {
			error = zap_lookup(os, MASTER_NODE_OBJ, ZFS_UNLINKED_SET,
			    sizeof (uint64_t), 1, &ds->unlinked_obj);
		}
		dsl_pool_config_exit(dp, FTAG);
	}
	if (error == 0) {
		ds->next = writable_datasets;
		writable_datasets = ds;
	} else {
		free_writable_dataset(ds);
	}
	pthread_rwlock_unlock(&bridge_lock);
	return (error);
}

int
zfs_fskit_enable_test_writes(const char *pool, uint64_t expected_guid,
    const char *const *vdev_paths, size_t count)
{
	return (enable_writes(pool, expected_guid, vdev_paths, count, 0,
	    (zfs_fskit_disk_topology_t){ 0 }, NULL));
}

int
zfs_fskit_enable_disk_writes(const char *pool, uint64_t guid, uint64_t top_guid,
    zfs_fskit_disk_topology_t topology, const zfs_fskit_disk_t *disks)
{
	int error = zfs_fskit_check_disk_pool(pool, guid, top_guid, topology,
	    disks, 0);
	if (error != 0)
		return (error);
	return (enable_writes(pool, guid, NULL, topology.count, top_guid,
	    topology, disks));
}

void
zfs_fskit_disable_test_writes(const char *pool)
{
	pthread_rwlock_wrlock(&bridge_lock);
	writable_dataset_t **link = &writable_datasets;
	while (*link != NULL && strcmp((*link)->name, pool) != 0)
		link = &(*link)->next;
	if (*link != NULL) {
		writable_dataset_t *ds = *link;
		*link = ds->next;
		free_writable_dataset(ds);
	}
	pthread_rwlock_unlock(&bridge_lock);
}

void
zfs_fskit_fini_writable_engine(void)
{
	pthread_rwlock_wrlock(&bridge_lock);
	if ((bridge_mode & SPA_MODE_WRITE) && writable_datasets == NULL) {
		kernel_fini();
		bridge_mode = 0;
	}
	pthread_rwlock_unlock(&bridge_lock);
}

static int
begin_mutation_locked(const char *pool, writable_dataset_t **ds_out)
{
	writable_dataset_t *ds = find_writable_dataset(pool);
	int error = ds != NULL ? verify_writable_pool(ds, ds->os->os_spa) : EROFS;
	if (error != 0)
		pthread_rwlock_unlock(&bridge_lock);
	else
		*ds_out = ds;
	return (error);
}

static int
begin_mutation(const char *pool, writable_dataset_t **ds_out)
{
	pthread_rwlock_wrlock(&bridge_lock);
	return (begin_mutation_locked(pool, ds_out));
}

typedef struct mutation_item {
	sa_handle_t *hdl;
	uint64_t obj;
	uint64_t mode;
	uint64_t flags;
	uint64_t size;
	uint64_t links;
	uint64_t parent;
} mutation_item_t;

static int
mutation_item_load(writable_dataset_t *ds, mutation_item_t *item, bool xattr)
{
	int count = 0;
	uint64_t mtime[2], ctime[2];
	sa_bulk_attr_t bulk[7];
#define	ITEM_ATTR(attr, field) \
	SA_ADD_BULK_ATTR(bulk, count, ds->table[(attr)], NULL, \
	    &item->field, sizeof (item->field))
	ITEM_ATTR(ZPL_MODE, mode);
	ITEM_ATTR(ZPL_FLAGS, flags);
	ITEM_ATTR(ZPL_SIZE, size);
	ITEM_ATTR(ZPL_LINKS, links);
	ITEM_ATTR(ZPL_PARENT, parent);
#undef ITEM_ATTR
	SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_MTIME], NULL, mtime, 16);
	SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_CTIME], NULL, ctime, 16);
	int error = sa_bulk_lookup(item->hdl, bulk, count);
	if (error == 0 && ((item->flags & ZFS_XATTR) != 0) != xattr)
		error = ENOTSUP;
	return (error);
}

static int
mutation_item_open(writable_dataset_t *ds, uint64_t obj, mutation_item_t *item)
{
	item->obj = obj;
	int error = open_item_sa(ds->os, obj, &item->hdl);
	return (error != 0 ? error : mutation_item_load(ds, item, false));
}

static void
mutation_item_close(mutation_item_t *item)
{
	if (item->hdl != NULL) {
		sa_handle_destroy(item->hdl);
		item->hdl = NULL;
	}
}

static int
mutation_dir_open(writable_dataset_t *ds, uint64_t obj, mutation_item_t *item)
{
	int error = mutation_item_open(ds, obj, item);
	if (error == 0 && !S_ISDIR(item->mode))
		error = ENOTDIR;
	if (error == 0 && (item->size < item->links || item->links < 2))
		error = item->links == 0 ? ENOENT : EIO;
	if (error == 0 && (item->flags & (ZFS_FSKIT_IMMUTABLE | ZFS_READONLY)))
		error = EPERM;
	return (error);
}

static int
check_sticky_directory(writable_dataset_t *ds, const mutation_item_t *dir,
    const mutation_item_t *entry)
{
	uid_t caller = geteuid();
	if (!(dir->mode & S_ISVTX) || caller == 0)
		return (0);
	uint64_t owner;
	int error = sa_lookup(dir->hdl, ds->table[ZPL_UID], &owner,
	    sizeof (owner));
	if (error != 0 || caller == owner)
		return (error);
	error = sa_lookup(entry->hdl, ds->table[ZPL_UID], &owner,
	    sizeof (owner));
	return (error != 0 ? error : caller == owner ? 0 : EPERM);
}

static int
validate_component(const char *name)
{
	if (name[0] == '\0' || strchr(name, '/') != NULL ||
	    strcmp(name, ".") == 0 || strcmp(name, "..") == 0)
		return (EINVAL);
	return (strlen(name) >= ZAP_MAXNAMELEN ? ENAMETOOLONG : 0);
}

static int
expect_dirent(objset_t *os, uint64_t dir, const char *name, uint64_t obj,
    char *resolved)
{
	char scratch[ZFS_FSKIT_NAME_SIZE];
	uint64_t value;
	int error = resolve_dirent(os, dir, name, &value,
	    resolved != NULL ? resolved : scratch);
	if (error == ENOENT)
		return (obj == 0 ? 0 : ENOENT);
	if (error == 0 && ZFS_DIRENT_OBJ(value) != obj)
		return (obj == 0 ? EEXIST : ESTALE);
	return (error);
}

static void
mutation_time(uint64_t timestamp[2])
{
	struct timespec now;
	gethrestime(&now);
	timestamp[0] = (uint64_t)now.tv_sec;
	timestamp[1] = now.tv_nsec;
}

static int
commit_mutation(writable_dataset_t *ds, dmu_tx_t *tx, int error)
{
	uint64_t txg = dmu_tx_get_txg(tx);
	dmu_tx_commit(tx);
	/* Independent data operations can finish in a different TXG order. */
	uint64_t previous = atomic_load_64(&ds->committed_txg);
	while (previous < txg) {
		uint64_t observed = atomic_cas_64(&ds->committed_txg, previous, txg);
		if (observed == previous)
			break;
		previous = observed;
	}
	if (error == 0 && ds->os->os_sync == ZFS_SYNC_ALWAYS) {
		error = txg_wait_synced_flags(dmu_objset_pool(ds->os), txg,
		    TXG_WAIT_SUSPEND);
	}
	return (error);
}

static void
update_dir(writable_dataset_t *ds, mutation_item_t *dir,
    int size_delta, int links_delta, uint64_t timestamp[2], dmu_tx_t *tx)
{
	uint64_t size = dir->size + size_delta;
	uint64_t links = dir->links + links_delta;
	uint64_t flags = dir->flags | ZFS_ARCHIVE | ZFS_AV_MODIFIED;
	int count = 0;
	sa_bulk_attr_t bulk[5];
	SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_SIZE], NULL, &size, 8);
	SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_LINKS], NULL, &links, 8);
	SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_FLAGS], NULL, &flags, 8);
	SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_MTIME], NULL, timestamp, 16);
	SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_CTIME], NULL, timestamp, 16);
	VERIFY0(sa_bulk_update(dir->hdl, bulk, count, tx));
}

#define	TRIVIAL_ACE_COUNT 6

static void
append_ace(zfs_ace_hdr_t *aces, uint64_t *count, uint16_t type,
    uint16_t flags, uint32_t mask)
{
	if (mask != 0) {
		aces[(*count)++] = (zfs_ace_hdr_t) {
			.z_type = type, .z_flags = flags, .z_access_mask = mask
		};
	}
}

/*
 * Translate POSIX mode to the same owner@/group@/everyone@ ACE ordering
 * as acl_trivial_access_masks() and zfs_acl_chmod().
 */
static uint64_t
trivial_acl(uint64_t mode, zfs_ace_hdr_t aces[TRIVIAL_ACE_COUNT])
{
	const uint32_t rights[] = {
		ACE_EXECUTE,
		ACE_WRITE_DATA | ACE_APPEND_DATA |
		    (S_ISDIR(mode) ? ACE_DELETE_CHILD : 0),
		ACE_READ_DATA
	};
	const uint32_t read_meta = ACE_READ_ACL | ACE_READ_ATTRIBUTES |
	    ACE_READ_NAMED_ATTRS | ACE_SYNCHRONIZE;
	uint32_t masks[3] = {0};
	const uint16_t owner = ACE_OWNER;
	const uint16_t group = ACE_GROUP | ACE_IDENTIFIER_GROUP;
	const uint16_t allow = ACE_ACCESS_ALLOWED_ACE_TYPE;
	const uint16_t deny = ACE_ACCESS_DENIED_ACE_TYPE;
	uint64_t count = 0;

	for (int who = 0; who < 3; who++) {
		for (int permission = 0; permission < 3; permission++) {
			if (mode & (1U << (6 - who * 3 + permission)))
				masks[who] |= rights[permission];
		}
	}
	append_ace(aces, &count, allow, owner, masks[0] & ~masks[1] & masks[2]);
	append_ace(aces, &count, deny, owner, (masks[1] | masks[2]) & ~masks[0]);
	append_ace(aces, &count, deny, group, masks[2] & ~masks[1]);
	append_ace(aces, &count, allow, owner, masks[0] | read_meta |
	    ACE_WRITE_OWNER | ACE_WRITE_ACL | ACE_WRITE_ATTRIBUTES |
	    ACE_WRITE_NAMED_ATTRS);
	append_ace(aces, &count, allow, group, masks[1] | read_meta);
	append_ace(aces, &count, allow, ACE_EVERYONE, masks[2] | read_meta);
	return (count);
}

static int
check_trivial_acl(writable_dataset_t *ds, const mutation_item_t *item,
    size_t *acl_size)
{
	if (!(item->flags & ZFS_ACL_TRIVIAL) || (item->flags &
	    (ZFS_INHERIT_ACE | ZFS_ACL_PROTECTED | ZFS_ACL_DEFAULTED |
	    ZFS_ACL_AUTO_INHERIT)))
		return (ENOTSUP);

	zfs_ace_hdr_t expected[TRIVIAL_ACE_COUNT], stored[TRIVIAL_ACE_COUNT];
	uint64_t stored_count;
	uint64_t expected_count = trivial_acl(item->mode, expected);
	int count = 0;
	sa_bulk_attr_t bulk[2];
	SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_DACL_COUNT], NULL,
	    &stored_count, sizeof (stored_count));
	SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_DACL_ACES], NULL,
	    stored, sizeof (stored));
	int error = sa_bulk_lookup(item->hdl, bulk, count);
	if (error != 0)
		return (error == ENOENT ? ENOTSUP : error);
	*acl_size = expected_count * sizeof (*expected);
	if (bulk[0].sa_size != sizeof (stored_count) ||
	    stored_count != expected_count || bulk[1].sa_size != *acl_size ||
	    memcmp(expected, stored, *acl_size) != 0)
		return (ENOTSUP);
	return (0);
}

static int
check_sa_growth(sa_handle_t *hdl, size_t old_size, size_t size)
{
	if (size > SA_ATTR_MAX_LEN)
		return (EFBIG);
	if (size <= old_size)
		return (0);

	/* Leave room for other SAs and layout headers before any rewrite. */
	dmu_object_info_t info;
	sa_object_info(hdl, &info);
	size_t used = info.doi_bonus_size;
	dmu_buf_t *spill;
	int error = dmu_spill_hold_existing(sa_get_db(hdl), FTAG, &spill);
	if (error == 0) {
		used += spill->db_size;
		dmu_buf_rele(spill, FTAG);
	} else if (error != ENOENT) {
		return (error);
	}
	size_t growth = NV_ALIGN(size) - NV_ALIGN(old_size);
	return (used + growth + 16 <= SPA_OLD_MAXBLOCKSIZE ? 0 : EFBIG);
}

static bool
valid_metadata(const zfs_fskit_metadata_t *change, uint32_t extra_fields)
{
	uint32_t fields = change->fields;
	uint32_t allowed = extra_fields | ZFS_FSKIT_META_ATIME |
	    ZFS_FSKIT_META_MTIME | ZFS_FSKIT_META_BTIME | ZFS_FSKIT_META_FLAGS |
	    ZFS_FSKIT_META_UID | ZFS_FSKIT_META_GID;
	return (!(fields & ~allowed) &&
	    (!(fields & ZFS_FSKIT_META_MODE) ||
	    !(change->mode & ~(0777U | S_ISVTX))) &&
	    (!(fields & ZFS_FSKIT_META_ATIME) ||
	    (change->atime.tv_nsec >= 0 && change->atime.tv_nsec < NANOSEC)) &&
	    (!(fields & ZFS_FSKIT_META_MTIME) ||
	    (change->mtime.tv_nsec >= 0 && change->mtime.tv_nsec < NANOSEC)) &&
	    (!(fields & ZFS_FSKIT_META_BTIME) ||
	    (change->btime.tv_nsec >= 0 && change->btime.tv_nsec < NANOSEC)) &&
	    (!(fields & ZFS_FSKIT_META_FLAGS) ||
	    !(change->flags & ~ZFS_FSKIT_WRITABLE_FLAGS)));
}

static int
check_metadata_identity(const zfs_fskit_metadata_t *change)
{
	if (((change->fields & ZFS_FSKIT_META_UID) && change->uid != geteuid()) ||
	    ((change->fields & ZFS_FSKIT_META_GID) && change->gid != getegid()))
		return (EPERM);
	return (0);
}

static int
check_metadata_protection(const mutation_item_t *item,
    const zfs_fskit_metadata_t *change)
{
	if (item->flags & (ZFS_SIMMUTABLE | ZFS_SAPPENDONLY | ZFS_READONLY))
		return (EPERM);
	uint32_t old_flags = bsd_flags(item->flags);
	uint32_t old_protection = old_flags & ZFS_FSKIT_USER_PROTECTION;
	if (!(change->fields & ZFS_FSKIT_META_FLAGS))
		return (old_protection ? EPERM : 0);
	uint32_t protection = change->flags & ZFS_FSKIT_USER_PROTECTION;
	if (!(protection || old_protection))
		return (0);
	/* An unlock cannot also modify timestamps, mode, owner or other flags,
	 * or change a protected item directly to a different form of lock. */
	if (old_protection && (change->fields != ZFS_FSKIT_META_FLAGS ||
	    (protection & ~old_protection) ||
	    ((old_flags ^ change->flags) & ~ZFS_FSKIT_USER_PROTECTION)))
		return (EPERM);
	if (!S_ISREG(item->mode) && !S_ISDIR(item->mode))
		return (ENOTSUP);
	if (item->links == 0)
		return (ENOENT);
	if (change->fields != ZFS_FSKIT_META_FLAGS)
		return (EPERM);
	return (0);
}

int
zfs_fskit_set_metadata(const char *pool, uint64_t obj,
    const zfs_fskit_metadata_t *change, zfs_item_attrs_t *attrs)
{
	uint32_t fields = change->fields;
	if (fields == 0 || !valid_metadata(change, ZFS_FSKIT_META_MODE))
		return (EINVAL);
	int error = check_metadata_identity(change);
	if (error != 0)
		return (error);
	bool set_mode = (fields & ZFS_FSKIT_META_MODE) != 0;
	bool set_atime = (fields & ZFS_FSKIT_META_ATIME) != 0;
	bool set_mtime = (fields & ZFS_FSKIT_META_MTIME) != 0;
	bool set_btime = (fields & ZFS_FSKIT_META_BTIME) != 0;
	bool set_flags = (fields & ZFS_FSKIT_META_FLAGS) != 0;
	writable_dataset_t *ds;
	error = begin_mutation(pool, &ds);
	if (error != 0)
		return (error);
	mutation_item_t item = {0};
	error = mutation_item_open(ds, obj, &item);
	if (error != 0)
		goto out;
	/* For symlinks, update the link object's own attributes. */
	if ((!S_ISREG(item.mode) && !S_ISDIR(item.mode) &&
	    !S_ISLNK(item.mode)) ||
	    SA_BONUSTYPE_FROM_DB(sa_get_db(item.hdl)) != DMU_OT_SA) {
		error = ENOTSUP;
		goto out;
	}
	uint64_t uid;
	error = sa_lookup(item.hdl, ds->table[ZPL_UID], &uid, sizeof (uid));
	if (error != 0)
		goto out;
	if (uid != geteuid() || (set_mode &&
	    (item.mode & (S_ISUID | S_ISGID)))) {
		error = EPERM;
		goto out;
	}
	error = check_metadata_protection(&item, change);
	if (error != 0)
		goto out;
	if (set_flags && (bsd_flags(item.flags) & ZFS_FSKIT_WRITABLE_FLAGS) ==
	    change->flags)
		set_flags = false;
	if (set_mode && (change->mode & S_ISVTX) && !S_ISDIR(item.mode)) {
		error = ENOTSUP;
		goto out;
	}

	/* Read the full reply before changing anything, including all times. */
	zfs_item_attrs_t result = {0};
	size_t old_acl_size;
	error = fill_attrs_from_sa(item.hdl, obj, ds->table, &result);
	if (error == 0)
		error = check_trivial_acl(ds, &item, &old_acl_size);
	if (error != 0)
		goto out;

	sa_bulk_attr_t bulk[9];
	int count = 0;
	uint64_t mode, acl_count, atime[2], mtime[2], btime[2], ctime[2];
	uint64_t gid = change->gid;
	bool set_gid = (fields & ZFS_FSKIT_META_GID) && gid != result.gid;
	uint64_t flags = item.flags;
	zfs_ace_hdr_t acl[TRIVIAL_ACE_COUNT];
	bool acl_resize = false;
	if (set_mode) {
		mode = (item.mode & ~(uint64_t)(0777 | S_ISVTX)) | change->mode;
		acl_count = trivial_acl(mode, acl);
		size_t acl_size = acl_count * sizeof (*acl);
		error = check_sa_growth(item.hdl, old_acl_size, acl_size);
		if (error != 0)
			goto out;
		acl_resize = acl_size != old_acl_size;
		/* Do the only update that can change the SA layout first. */
		SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_DACL_ACES], NULL,
		    acl, acl_size);
		SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_DACL_COUNT], NULL,
		    &acl_count, sizeof (acl_count));
		SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_MODE], NULL,
		    &mode, sizeof (mode));
		flags &= ~ZFS_NO_EXECS_DENIED;
		if ((mode & 0111) == 0111)
			flags |= ZFS_NO_EXECS_DENIED;
		result.mode = (uint32_t)mode;
	} else if (set_gid && S_ISREG(item.mode) &&
	    (item.mode & (S_ISUID | S_ISGID))) {
		mode = item.mode & ~(uint64_t)(S_ISUID | S_ISGID);
		SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_MODE], NULL,
		    &mode, sizeof (mode));
		result.mode = (uint32_t)mode;
	}
	if (set_gid) {
		SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_GID], NULL,
		    &gid, sizeof (gid));
		result.gid = (uint32_t)gid;
	}
	if (set_flags) {
		flags = replace_bsd_flags(flags, change->flags);
		result.flags = bsd_flags(flags);
	}
	if (set_mode || set_flags) {
		SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_FLAGS], NULL,
		    &flags, sizeof (flags));
	}
	if (set_atime) {
		atime[0] = (uint64_t)change->atime.tv_sec;
		atime[1] = (uint64_t)change->atime.tv_nsec;
		SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_ATIME], NULL,
		    atime, sizeof (atime));
		result.atime = change->atime;
	}
	if (set_mtime) {
		mtime[0] = (uint64_t)change->mtime.tv_sec;
		mtime[1] = (uint64_t)change->mtime.tv_nsec;
		SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_MTIME], NULL,
		    mtime, sizeof (mtime));
		result.mtime = change->mtime;
	}
	if (set_btime) {
		btime[0] = (uint64_t)change->btime.tv_sec;
		btime[1] = (uint64_t)change->btime.tv_nsec;
		SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_CRTIME], NULL,
		    btime, sizeof (btime));
		result.btime = change->btime;
	}
	if (count == 0) {
		*attrs = result;
		goto out;
	}
	SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_CTIME], NULL,
	    ctime, sizeof (ctime));
	dmu_tx_t *tx = dmu_tx_create(ds->os);
	dmu_tx_hold_sa(tx, item.hdl, acl_resize);
	error = dmu_tx_assign(tx, DMU_TX_WAIT);
	if (error != 0) {
		dmu_tx_abort(tx);
		goto out;
	}

	mutation_time(ctime);
	error = sa_bulk_update(item.hdl, bulk, count, tx);
	error = commit_mutation(ds, tx, error);
	if (error == 0) {
		result.ctime.tv_sec = (time_t)ctime[0];
		result.ctime.tv_nsec = (long)ctime[1];
		*attrs = result;
	}
out:
	mutation_item_close(&item);
	pthread_rwlock_unlock(&bridge_lock);
	return (error);
}

static int
initialize_created_item(writable_dataset_t *ds, const zfs_item_attrs_t *attrs,
    uint64_t flags, uint64_t projid, const char *target, dmu_tx_t *tx)
{
	sa_handle_t *hdl = NULL;
	int error = sa_handle_get(ds->os, attrs->obj_id, NULL, SA_HDL_PRIVATE,
	    &hdl);
	if (error == 0) {
		uint64_t gen = dmu_tx_get_txg(tx);
		uint64_t mode = attrs->mode, size = attrs->size;
		uint64_t uid = attrs->uid, gid = attrs->gid;
		uint64_t links = attrs->nlink, parent = attrs->parent_id;
		uint64_t atime[2] = { attrs->atime.tv_sec, attrs->atime.tv_nsec };
		uint64_t mtime[2] = { attrs->mtime.tv_sec, attrs->mtime.tv_nsec };
		uint64_t ctime[2] = { attrs->ctime.tv_sec, attrs->ctime.tv_nsec };
		uint64_t btime[2] = { attrs->btime.tv_sec, attrs->btime.tv_nsec };
		zfs_ace_hdr_t aces[TRIVIAL_ACE_COUNT];
		uint64_t ace_count = trivial_acl(mode, aces);
		sa_bulk_attr_t bulk[16];
		int count = 0;
#define	NEW_ATTR(attr, address, length) \
	SA_ADD_BULK_ATTR(bulk, count, ds->table[(attr)], NULL, address, length)
		NEW_ATTR(ZPL_MODE, &mode, 8);
		NEW_ATTR(ZPL_SIZE, &size, 8);
		NEW_ATTR(ZPL_GEN, &gen, 8);
		NEW_ATTR(ZPL_UID, &uid, 8);
		NEW_ATTR(ZPL_GID, &gid, 8);
		NEW_ATTR(ZPL_PARENT, &parent, 8);
		NEW_ATTR(ZPL_FLAGS, &flags, 8);
		NEW_ATTR(ZPL_ATIME, atime, sizeof (atime));
		NEW_ATTR(ZPL_MTIME, mtime, sizeof (mtime));
		NEW_ATTR(ZPL_CTIME, ctime, sizeof (ctime));
		NEW_ATTR(ZPL_CRTIME, btime, sizeof (btime));
		NEW_ATTR(ZPL_LINKS, &links, 8);
		if (flags & ZFS_PROJID)
			NEW_ATTR(ZPL_PROJID, &projid, 8);
		NEW_ATTR(ZPL_DACL_COUNT, &ace_count, 8);
		NEW_ATTR(ZPL_DACL_ACES, aces, ace_count * sizeof (*aces));
		if (target != NULL) {
			/* The SA stores bytes only, without the trailing NUL. */
			NEW_ATTR(ZPL_SYMLINK, (void *)(uintptr_t)target,
			    attrs->size);
		}
#undef NEW_ATTR
		error = sa_replace_all_by_template(hdl, bulk, count, tx);
	}
	if (hdl != NULL)
		sa_handle_destroy(hdl);
	return (error);
}

static int
create_item(const char *pool, uint64_t parent, const char *name,
    uint32_t mode, uint32_t uid, uint32_t gid, const char *target,
    size_t target_size, const zfs_fskit_metadata_t *initial, uint64_t *obj_out,
    zfs_item_attrs_t *snapshot)
{
	*obj_out = 0;
	const zfs_fskit_metadata_t defaults = {0};
	if (initial == NULL)
		initial = &defaults;
	if (!valid_metadata(initial, S_ISLNK(mode) ? ZFS_FSKIT_META_MODE : 0))
		return (EINVAL);
	/* A client must finish populating the object before it adds a lock. */
	if ((initial->fields & ZFS_FSKIT_META_FLAGS) &&
	    (initial->flags & ZFS_FSKIT_USER_PROTECTION))
		return (ENOTSUP);
	int error = check_metadata_identity(initial);
	if (error != 0)
		return (error);
	uint32_t fields = initial->fields;
	if (fields & ZFS_FSKIT_META_MODE)
		mode = S_IFLNK | initial->mode;
	if (fields & ZFS_FSKIT_META_UID)
		uid = initial->uid;
	if (fields & ZFS_FSKIT_META_GID)
		gid = initial->gid;
	bool is_dir = S_ISDIR(mode);
	if (!is_dir && (mode & S_ISVTX))
		return (ENOTSUP);
	error = validate_component(name);
	if (error != 0)
		return (error);

	writable_dataset_t *ds;
	error = begin_mutation(pool, &ds);
	if (error != 0)
		return (error);
	mutation_item_t dir = {0};
	error = mutation_dir_open(ds, parent, &dir);
	if (error != 0)
		goto out;
	if (parent == ds->root_obj && strcmp(name, ".zfs") == 0) {
		error = EEXIST;
		goto out;
	}
	error = expect_dirent(ds->os, parent, name, 0, NULL);
	if (error != 0)
		goto out;
	if (dir.flags & ZFS_INHERIT_ACE) {
		error = ENOTSUP;
		goto out;
	}

	uint64_t flags = ZFS_ARCHIVE | ZFS_AV_MODIFIED | ZFS_ACL_TRIVIAL;
	if (fields & ZFS_FSKIT_META_FLAGS)
		flags = replace_bsd_flags(flags, initial->flags);
	uint64_t projid = ZFS_DEFAULT_PROJID;
	if (is_dir || S_ISREG(mode)) {
		if (dmu_objset_projectquota_enabled(ds->os))
			flags |= ZFS_PROJID;
		if (dir.flags & ZFS_PROJINHERIT) {
			error = sa_lookup(dir.hdl, ds->table[ZPL_PROJID],
			    &projid, 8);
			if (error != 0)
				goto out;
			flags |= ZFS_PROJINHERIT | ZFS_PROJID;
		}
	}
	if (dir.mode & S_ISGID) {
		uint64_t parent_gid;
		error = sa_lookup(dir.hdl, ds->table[ZPL_GID], &parent_gid, 8);
		if (error != 0)
			goto out;
		if (parent_gid > UINT32_MAX) {
			error = ENOTSUP;
			goto out;
		}
		if ((fields & ZFS_FSKIT_META_GID) && gid != parent_gid) {
			error = EPERM;
			goto out;
		}
		gid = (uint32_t)parent_gid;
		if (is_dir)
			mode |= S_ISGID;
	}

	dmu_tx_t *tx = dmu_tx_create(ds->os);
	dmu_tx_hold_sa(tx, dir.hdl, B_FALSE);
	dmu_tx_hold_zap(tx, parent, B_TRUE, name);
	dmu_tx_hold_sa_create(tx, ZFS_SA_BASE_ATTR_SIZE + sizeof (projid) +
	    sizeof (uint64_t) + TRIVIAL_ACE_COUNT * sizeof (zfs_ace_hdr_t) +
	    target_size);
	dmu_tx_hold_bonus(tx, DMU_NEW_OBJECT);
	if (is_dir)
		dmu_tx_hold_zap(tx, DMU_NEW_OBJECT, B_TRUE, NULL);
	error = dmu_tx_assign(tx, DMU_TX_WAIT);
	if (error != 0) {
		dmu_tx_abort(tx);
		goto out;
	}

	int dnodesize = dmu_objset_dnodesize(ds->os);
	if (dnodesize == 0)
		dnodesize = DNODE_MIN_SIZE;
	int bonus = DN_BONUS_SIZE(dnodesize);
	uint64_t obj;
	if (is_dir) {
		obj = zap_create_norm_dnsize(ds->os, 0, DMU_OT_DIRECTORY_CONTENTS,
		    DMU_OT_SA, bonus, dnodesize, tx);
	} else {
		obj = dmu_object_alloc_dnsize(ds->os, DMU_OT_PLAIN_FILE_CONTENTS,
		    0, DMU_OT_SA, bonus, dnodesize, tx);
	}
	uint64_t timestamp[2];
	mutation_time(timestamp);
	struct timespec now = { .tv_sec = (time_t)timestamp[0],
	    .tv_nsec = (long)timestamp[1] };
	zfs_item_attrs_t created = {
		.obj_id = obj, .parent_id = parent, .mode = mode,
		.uid = uid, .gid = gid, .flags = bsd_flags(flags),
		.size = is_dir ? 2 : target_size,
		.nlink = is_dir ? 2 : 1,
		.atime = (fields & ZFS_FSKIT_META_ATIME) ? initial->atime : now,
		.mtime = (fields & ZFS_FSKIT_META_MTIME) ? initial->mtime : now,
		.btime = (fields & ZFS_FSKIT_META_BTIME) ? initial->btime : now,
		.ctime = now,
	};
	error = initialize_created_item(ds, &created, flags, projid, target, tx);
	if (error == 0) {
		uint64_t dirent = ((uint64_t)IFTODT(mode) << 60) | obj;
		error = zap_add(ds->os, parent, name, 8, 1, &dirent, tx);
	}
	if (error == 0)
		update_dir(ds, &dir, 1, is_dir, timestamp, tx);
	else
		VERIFY0(dmu_object_free(ds->os, obj, tx));
	error = commit_mutation(ds, tx, error);
	if (error == 0) {
		*obj_out = obj;
		/* These are the exact SA values used above, including the final
		 * inherited GID/mode. Publish only after successful commit. */
		if (snapshot != NULL)
			*snapshot = created;
	}
out:
	mutation_item_close(&dir);
	pthread_rwlock_unlock(&bridge_lock);
	return (error);
}

int
zfs_fskit_create(const char *pool, uint64_t parent, const char *name,
    uint32_t mode, uint32_t uid, uint32_t gid, uint64_t *obj_out)
{
	return (zfs_fskit_create_attrs(pool, parent, name, mode, uid, gid,
	    NULL, obj_out, NULL));
}

int
zfs_fskit_create_attrs(const char *pool, uint64_t parent, const char *name,
    uint32_t mode, uint32_t uid, uint32_t gid,
    const zfs_fskit_metadata_t *initial, uint64_t *obj_out,
    zfs_item_attrs_t *snapshot)
{
	if (mode & ~(S_IFMT | ALLPERMS) ||
	    (!S_ISDIR(mode) && !S_ISREG(mode))) {
		*obj_out = 0;
		return (EINVAL);
	}
	return (create_item(pool, parent, name, mode, uid, gid, NULL, 0,
	    initial, obj_out, snapshot));
}

int
zfs_fskit_symlink(const char *pool, uint64_t parent, const char *name,
    const char *target, uint32_t uid, uint32_t gid, uint64_t *obj_out)
{
	return (zfs_fskit_symlink_attrs(pool, parent, name, target, uid, gid,
	    NULL, obj_out, NULL));
}

int
zfs_fskit_symlink_attrs(const char *pool, uint64_t parent, const char *name,
    const char *target, uint32_t uid, uint32_t gid,
    const zfs_fskit_metadata_t *initial, uint64_t *obj_out,
    zfs_item_attrs_t *snapshot)
{
	size_t length = strnlen(target, MAXPATHLEN);
	if (length == 0 || length == MAXPATHLEN) {
		*obj_out = 0;
		return (length == 0 ? EINVAL : ENAMETOOLONG);
	}
	return (create_item(pool, parent, name, S_IFLNK | 0777, uid, gid,
	    target, length, initial, obj_out, snapshot));
}

int
zfs_fskit_readlink(const char *pool, uint64_t obj, char *target, size_t capacity)
{
	objset_t *os;
	sa_attr_type_t *table;
	bool held;
	int error = open_dataset_sa(pool, &os, &table, &held);
	if (error != 0)
		return (error);

	sa_handle_t *hdl = NULL;
	error = open_item_sa(os, obj, &hdl);
	uint64_t mode, size;
	if (error == 0)
		error = sa_lookup(hdl, table[ZPL_MODE], &mode, sizeof (mode));
	if (error == 0 && !S_ISLNK(mode))
		error = EINVAL;
	if (error == 0)
		error = sa_lookup(hdl, table[ZPL_SIZE], &size, sizeof (size));
	if (error == 0 && size >= capacity)
		error = ERANGE;
	if (error == 0) {
		dmu_buf_t *db = sa_get_db(hdl);
		dmu_object_info_t info;
		dmu_object_info_from_db(db, &info);
		if (info.doi_bonus_type == DMU_OT_SA) {
			int sa_len;
			error = sa_size(hdl, table[ZPL_SYMLINK], &sa_len);
			if (error == 0 && size != (uint64_t)sa_len)
				error = EIO;
			if (error == 0)
				error = sa_lookup(hdl, table[ZPL_SYMLINK], target,
				    sa_len);
		} else if (db->db_size >= ZFS_OLD_ZNODE_PHYS_SIZE &&
		    size <= db->db_size - ZFS_OLD_ZNODE_PHYS_SIZE) {
			memcpy(target, (char *)db->db_data + ZFS_OLD_ZNODE_PHYS_SIZE,
			    size);
		} else {
			error = dmu_read(os, obj, 0, size, target, DMU_READ_PREFETCH);
		}
		if (error == 0)
			target[size] = '\0';
	}
	if (hdl != NULL)
		sa_handle_destroy(hdl);
	close_dataset_sa(os, held);
	return (error);
}

static int
check_file_data(const mutation_item_t *item)
{
	if (!S_ISREG(item->mode))
		return (S_ISDIR(item->mode) ? EISDIR : EINVAL);
	if (item->flags & (ZFS_FSKIT_IMMUTABLE | ZFS_READONLY))
		return (EPERM);
	return (0);
}

static void
update_file_data(writable_dataset_t *ds, const mutation_item_t *item,
    uint64_t size, dmu_tx_t *tx)
{
	uint64_t ts[2];
	mutation_time(ts);
	uint64_t flags = item->flags | ZFS_ARCHIVE | ZFS_AV_MODIFIED;
	uint64_t mode = item->mode & ~(S_ISUID | S_ISGID);
	sa_bulk_attr_t bulk[5];
	int count = 0;
	SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_SIZE], NULL, &size, 8);
	SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_FLAGS], NULL, &flags, 8);
	SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_MODE], NULL, &mode, 8);
	SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_MTIME], NULL, ts, 16);
	SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_CTIME], NULL, ts, 16);
	VERIFY0(sa_bulk_update(item->hdl, bulk, count, tx));
}

static uint32_t
file_block_size(const mutation_item_t *item)
{
	uint32_t size;
	u_longlong_t blocks;
	dmu_object_size_from_db(sa_get_db(item->hdl), &size, &blocks);
	return (size);
}

/* A single data block can grow as the file extends, as in the ZPL. */
static uint64_t
file_block_growth(writable_dataset_t *ds, const mutation_item_t *item,
    uint64_t end)
{
	if (end <= item->size)
		return (0);
	uint32_t current = file_block_size(item);
	if (end <= current || item->size > current)
		return (0);

	uint64_t limit = ds->os->os_recordsize;
	/* A lower recordsize can leave a non-power-of-two block in use. */
	if (current > limit && !ISP2(current))
		limit = 1ULL << highbit64(current);
	if (limit <= current)
		return (0);
	return (MIN(limit, P2ROUNDUP(end, SPA_MINBLOCKSIZE)));
}

static void
hold_file_block_growth(dmu_tx_t *tx, uint64_t obj, uint64_t size)
{
	if (size != 0) {
		/* Check block zero for I/O errors before the resize reads it. */
		dmu_tx_hold_write(tx, obj, 0, 1);
		dmu_tx_hold_space(tx, size);
	}
}

static int
grow_file_block(writable_dataset_t *ds, const mutation_item_t *item,
    uint64_t size, dmu_tx_t *tx)
{
	if (size == 0)
		return (0);
	int error = dmu_object_set_blocksize(ds->os, item->obj, size, 0, tx);
	/* DMU can continue with the old geometry when it is a power of two. */
	if (error == ENOTSUP && ISP2(file_block_size(item)))
		return (0);
	return (error);
}

int
zfs_fskit_write(const char *pool, uint64_t obj, off_t offset, size_t length,
    const void *buf, size_t *actual)
{
	*actual = 0;
	if (offset < 0)
		return (EINVAL);
	if (length > INT64_MAX - (uint64_t)offset)
		return (EFBIG);
	writable_dataset_t *ds;
	pthread_mutex_t *lock = data_lock(obj);
	pthread_rwlock_rdlock(&bridge_lock);
	int error = begin_mutation_locked(pool, &ds);
	if (error != 0) {
		pthread_mutex_unlock(lock);
		return (error);
	}

	mutation_item_t item = {0};
	error = mutation_item_open(ds, obj, &item);
	if (error == 0)
		error = check_file_data(&item);
	if (error == 0 && (item.flags & ZFS_FSKIT_APPENDONLY) &&
	    (uint64_t)offset != item.size)
		error = EPERM;
	uint64_t growth = error == 0 && length != 0 ?
	    file_block_growth(ds, &item, (uint64_t)offset + length) : 0;
	while (error == 0 && *actual < length) {
		uint64_t start = (uint64_t)offset + *actual;
		size_t chunk = MIN(length - *actual, DMU_MAX_ACCESS / 2);
		dmu_tx_t *tx = dmu_tx_create(ds->os);
		dmu_tx_hold_write(tx, obj, start, (int)chunk);
		dmu_tx_hold_sa(tx, item.hdl, B_FALSE);
		hold_file_block_growth(tx, obj, growth);
		error = dmu_tx_assign(tx, DMU_TX_WAIT);
		if (error != 0) {
			dmu_tx_abort(tx);
			break;
		}
		error = grow_file_block(ds, &item, growth, tx);
		if (error != 0) {
			error = commit_mutation(ds, tx, error);
			break;
		}
		growth = 0;
		dmu_write(ds->os, obj, start, chunk,
		    (const char *)buf + *actual, tx, 0);
		item.size = MAX(item.size, start + chunk);
		update_file_data(ds, &item, item.size, tx);
		*actual += chunk;
		error = commit_mutation(ds, tx, 0);
	}
	mutation_item_close(&item);
	pthread_rwlock_unlock(&bridge_lock);
	pthread_mutex_unlock(lock);
	return (error);
}

static int
truncate_file_data(writable_dataset_t *ds, const mutation_item_t *item,
    uint64_t size)
{
	int error = check_file_data(item);
	if (error == 0 && (item->flags & ZFS_FSKIT_APPENDONLY))
		error = EPERM;
	if (error == 0 && size != item->size) {
		uint64_t growth = file_block_growth(ds, item, size);
		dmu_tx_t *tx = dmu_tx_create(ds->os);
		dmu_tx_hold_sa(tx, item->hdl, B_FALSE);
		hold_file_block_growth(tx, item->obj, growth);
		if (size < item->size) {
			dmu_tx_hold_free(tx, item->obj, size, DMU_OBJECT_END);
			dmu_tx_mark_netfree(tx);
		}
		error = dmu_tx_assign(tx, DMU_TX_WAIT);
		if (error != 0) {
			dmu_tx_abort(tx);
		} else {
			if (size < item->size) {
				error = dmu_free_range(ds->os, item->obj, size,
				    DMU_OBJECT_END, tx);
			} else {
				error = grow_file_block(ds, item, growth, tx);
			}
			if (error == 0)
				update_file_data(ds, item, size, tx);
			error = commit_mutation(ds, tx, error);
		}
	}
	return (error);
}

int
zfs_fskit_truncate(const char *pool, uint64_t obj, uint64_t size)
{
	if (size > INT64_MAX)
		return (EFBIG);
	writable_dataset_t *ds;
	int error = begin_mutation(pool, &ds);
	if (error != 0)
		return (error);
	mutation_item_t item = {0};
	error = mutation_item_open(ds, obj, &item);
	if (error == 0)
		error = truncate_file_data(ds, &item, size);
	mutation_item_close(&item);
	pthread_rwlock_unlock(&bridge_lock);
	return (error);
}

int
zfs_fskit_truncate_getattr(const char *pool, uint64_t obj, uint64_t size,
    zfs_item_attrs_t *attrs, bool *consumed)
{
	*consumed = false;
	objset_t *os;
	sa_attr_type_t *table;
	bool held;
	pthread_mutex_t *lock = data_lock(obj);
	int error = open_dataset_sa(pool, &os, &table, &held);
	if (error != 0) {
		pthread_mutex_unlock(lock);
		return (error);
	}

	mutation_item_t item = { .obj = obj };
	error = open_item_sa(os, obj, &item.hdl);
	if (error == 0) {
		memset(attrs, 0, sizeof (*attrs));
		error = fill_attrs_from_sa(item.hdl, obj, table, attrs);
	}
	if (error != 0 || !S_ISREG(attrs->mode))
		goto out;
	if (size > INT64_MAX) {
		error = EFBIG;
		goto out;
	}

	/* A fresh read-only hold has the DSL lock. Only the owned objset
	 * is authorized to assign a transaction here. */
	writable_dataset_t *ds = find_writable_dataset(pool);
	error = ds == NULL ? EROFS : verify_writable_pool(ds, ds->os->os_spa);
	if (error == 0)
		error = mutation_item_load(ds, &item, false);
	if (error == 0)
		error = truncate_file_data(ds, &item, size);
	if (error == 0) {
		*consumed = true;
		error = fill_attrs_from_sa(item.hdl, obj, table, attrs);
	}
out:
	mutation_item_close(&item);
	close_dataset_sa(os, held);
	pthread_mutex_unlock(lock);
	return (error);
}

#define	XATTR_MAC_PREFIX	"macos:"
#define	XATTR_MAC_PREFIX_LEN	(sizeof (XATTR_MAC_PREFIX) - 1)
#define	XATTR_FINDER_INFO	"com.apple.FinderInfo"
#define	RESOURCE_FORK_KEY	XATTR_MAC_PREFIX ZFS_FSKIT_RESOURCE_FORK

typedef struct resource_fork {
	mutation_item_t dir;
	mutation_item_t file;
	const char *key;
	uint64_t entries;
} resource_fork_t;

static int
xattr_legacy_lookup(objset_t *os, uint64_t directory, const char *name,
    uint64_t *obj)
{
	if (directory == 0)
		return (ENOATTR);
	uint64_t value;
	int error = zap_lookup(os, directory, name, 8, 1, &value);
	if (error == ENOENT)
		return (ENOATTR);
	if (error != 0)
		return (error);
	*obj = ZFS_DIRENT_OBJ(value);
	return (*obj != 0 ? 0 : EIO);
}

static int
open_xattr_tree_item(writable_dataset_t *ds, uint64_t obj,
    uint64_t parent, bool directory, mutation_item_t *item)
{
	item->obj = obj;
	int error = open_item_sa(ds->os, obj, &item->hdl);
	if (error != 0)
		return (error == ENOENT ? EIO : error);
	error = mutation_item_load(ds, item, true);
	dmu_object_info_t info;
	sa_object_info(item->hdl, &info);
	if (error == 0 && (obj == parent || item->parent != parent ||
	    (directory ? !S_ISDIR(item->mode) ||
	    info.doi_type != DMU_OT_DIRECTORY_CONTENTS : !S_ISREG(item->mode) ||
	    info.doi_type != DMU_OT_PLAIN_FILE_CONTENTS)))
		error = ENOTSUP;
	return (error == ENOENT ? EIO : error);
}

static int
check_xattr_tree_item(writable_dataset_t *ds, const mutation_item_t *item,
    uint64_t links)
{
	if (item->links != links || !(item->flags & ZFS_ACL_TRIVIAL) ||
	    item->flags & (ZFS_FSKIT_PROTECTED | ZFS_READONLY |
	    ZFS_NOUNLINK | ZFS_INHERIT_ACE | ZFS_AV_QUARANTINED |
	    ZFS_ACL_PROTECTED | ZFS_ACL_DEFAULTED | ZFS_ACL_AUTO_INHERIT) ||
	    SA_BONUSTYPE_FROM_DB(sa_get_db(item->hdl)) != DMU_OT_SA)
		return (ENOTSUP);
	uint64_t nested;
	int error = sa_lookup(item->hdl, ds->table[ZPL_XATTR], &nested, 8);
	if (error == 0 && nested != 0)
		return (ENOTSUP);
	if (error != 0 && error != ENOENT)
		return (error);
	int size;
	error = sa_size(item->hdl, ds->table[ZPL_DXATTR], &size);
	return (error == ENOENT ? 0 : (error == 0 ? ENOTSUP : error));
}

static void
resource_fork_close(resource_fork_t *fork)
{
	mutation_item_close(&fork->file);
	mutation_item_close(&fork->dir);
}

static int
resource_fork_open(writable_dataset_t *ds, uint64_t owner, uint64_t dir,
    resource_fork_t *fork)
{
	fork->key = RESOURCE_FORK_KEY;
	if (dir == 0)
		return (0);
	int error = open_xattr_tree_item(ds, dir, owner, true, &fork->dir);
	if (error == 0)
		error = check_xattr_tree_item(ds, &fork->dir, 2);
	if (error == 0)
		error = zap_count(ds->os, dir, &fork->entries);
	if (error != 0)
		return (error);
	if (fork->dir.size < 2 || fork->dir.size - 2 != fork->entries)
		return (ENOTSUP);

	uint64_t obj, compat_obj;
	int canonical = xattr_legacy_lookup(ds->os, dir, RESOURCE_FORK_KEY,
	    &obj);
	int compat = xattr_legacy_lookup(ds->os, dir, ZFS_FSKIT_RESOURCE_FORK,
	    &compat_obj);
	if (canonical != 0 && canonical != ENOATTR)
		return (canonical);
	if (compat != 0 && compat != ENOATTR)
		return (compat);
	if (canonical == 0 && compat == 0)
		return (ENOTSUP);
	if (canonical == ENOATTR) {
		if (compat == ENOATTR)
			return (0);
		obj = compat_obj;
		fork->key = ZFS_FSKIT_RESOURCE_FORK;
	}
	error = open_xattr_tree_item(ds, obj, dir, false, &fork->file);
	if (error == 0)
		error = check_xattr_tree_item(ds, &fork->file, 1);
	return (error);
}

/* A final unlink can reclaim a native fork tree with no other attributes. */
static int
reclaim_fork_open(writable_dataset_t *ds, const mutation_item_t *item,
    resource_fork_t *fork)
{
	uint64_t xattr;
	int error = sa_lookup(item->hdl, ds->table[ZPL_XATTR], &xattr, 8);
	if (error == ENOENT || (error == 0 && xattr == 0))
		return (0);
	if (error != 0)
		return (error);
	if (!S_ISREG(item->mode))
		return (ENOTSUP);
	error = resource_fork_open(ds, item->obj, xattr, fork);
	if (error == 0 && (fork->entries != (uint64_t)(fork->file.obj != 0) ||
	    fork->file.size > ZFS_FSKIT_RESOURCE_FORK_MAX))
		error = ENOTSUP;
	return (error);
}

static int
check_removal(writable_dataset_t *ds, const mutation_item_t *item,
    bool is_dir)
{
	if (is_dir != S_ISDIR(item->mode))
		return (is_dir ? ENOTDIR : EISDIR);
	if (item->obj == ds->root_obj || item->flags &
	    (ZFS_FSKIT_PROTECTED | ZFS_NOUNLINK | ZFS_READONLY))
		return (EPERM);
	if (item->links <= (uint64_t)is_dir)
		return (EIO);
	if (is_dir) {
		uint64_t entries;
		int error = zap_count(ds->os, item->obj, &entries);
		if (error != 0)
			return (error);
		if (entries != 0)
			return (ENOTEMPTY);
		if (item->links != 2 || item->size != 2)
			return (EIO);
	}
	if (is_dir || item->links == 1) {
		resource_fork_t fork = {0};
		int error = reclaim_fork_open(ds, item, &fork);
		resource_fork_close(&fork);
		return (error);
	}
	return (0);
}

static void
update_namespace_item(writable_dataset_t *ds, mutation_item_t *item,
    uint64_t links, uint64_t parent, uint64_t timestamp[2], dmu_tx_t *tx)
{
	int count = 0;
	sa_bulk_attr_t bulk[3];
	SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_LINKS], NULL, &links, 8);
	SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_PARENT], NULL, &parent, 8);
	SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_CTIME], NULL, timestamp, 16);
	VERIFY0(sa_bulk_update(item->hdl, bulk, count, tx));
}

static int
check_destination_project(writable_dataset_t *ds, const mutation_item_t *dir,
    const mutation_item_t *item)
{
	if (!(dir->flags & ZFS_PROJINHERIT))
		return (0);
	uint64_t dir_project, item_project = ZFS_DEFAULT_PROJID;
	int error = sa_lookup(dir->hdl, ds->table[ZPL_PROJID], &dir_project, 8);
	if (error == 0 && (item->flags & ZFS_PROJID))
		error = sa_lookup(item->hdl, ds->table[ZPL_PROJID], &item_project, 8);
	if (error == 0 && dir_project != item_project)
		error = EXDEV;
	return (error);
}

int
zfs_fskit_link(const char *pool, uint64_t obj, uint64_t parent,
    const char *name)
{
	int error = validate_component(name);
	if (error != 0)
		return (error);
	writable_dataset_t *ds;
	error = begin_mutation(pool, &ds);
	if (error != 0)
		return (error);
	mutation_item_t dir = {0}, item = {0};
	error = mutation_dir_open(ds, parent, &dir);
	if (error != 0)
		goto out;
	if (parent == ds->root_obj && strcmp(name, ".zfs") == 0) {
		error = EEXIST;
		goto out;
	}
	error = expect_dirent(ds->os, parent, name, 0, NULL);
	if (error == 0)
		error = mutation_item_open(ds, obj, &item);
	if (error != 0)
		goto out;
	if (S_ISDIR(item.mode) ||
	    (item.flags & ZFS_FSKIT_PROTECTED)) {
		error = EPERM;
		goto out;
	}
	if (item.links == 0 || item.links >= UINT32_MAX) {
		error = item.links == 0 ? ENOENT : EMLINK;
		goto out;
	}
	uint64_t shares;
	error = zap_lookup(ds->os, MASTER_NODE_OBJ, ZFS_SHARES_DIR, 8, 1, &shares);
	if (error == 0 && item.parent == shares) {
		error = EPERM;
		goto out;
	}
	if (error != 0 && error != ENOENT)
		goto out;
	error = check_destination_project(ds, &dir, &item);
	if (error != 0)
		goto out;
	dmu_tx_t *tx = dmu_tx_create(ds->os);
	dmu_tx_hold_sa(tx, dir.hdl, B_FALSE);
	dmu_tx_hold_sa(tx, item.hdl, B_FALSE);
	dmu_tx_hold_zap(tx, parent, B_TRUE, name);
	error = dmu_tx_assign(tx, DMU_TX_WAIT);
	if (error != 0) {
		dmu_tx_abort(tx);
		goto out;
	}
	uint64_t value = ((uint64_t)IFTODT(item.mode) << 60) | obj;
	error = zap_add(ds->os, parent, name, 8, 1, &value, tx);
	if (error == 0) {
		uint64_t timestamp[2];
		mutation_time(timestamp);
		update_namespace_item(ds, &item, item.links + 1, parent,
		    timestamp, tx);
		update_dir(ds, &dir, 1, 0, timestamp, tx);
	}
	error = commit_mutation(ds, tx, error);
out:
	mutation_item_close(&item);
	mutation_item_close(&dir);
	pthread_rwlock_unlock(&bridge_lock);
	return (error);
}

int
zfs_fskit_unlink(const char *pool, uint64_t parent, const char *name,
    uint64_t expected_obj, bool is_dir)
{
	int error = validate_component(name);
	if (error != 0 || expected_obj == 0)
		return (error != 0 ? error : EINVAL);

	writable_dataset_t *ds;
	error = begin_mutation(pool, &ds);
	if (error != 0)
		return (error);
	mutation_item_t dir = {0}, item = {0};
	error = mutation_dir_open(ds, parent, &dir);
	if (error == 0 && (dir.flags & ZFS_FSKIT_APPENDONLY))
		error = EPERM;
	char stored[ZFS_FSKIT_NAME_SIZE];
	if (error == 0) {
		error = expect_dirent(ds->os, parent, name, expected_obj, stored);
		name = stored;
	}
	if (error == 0)
		error = mutation_item_open(ds, expected_obj, &item);
	if (error == 0)
		error = check_sticky_directory(ds, &dir, &item);
	if (error == 0)
		error = check_removal(ds, &item, is_dir);
	if (error == 0 && dir.size == 2)
		error = EIO;
	if (error == 0 && is_dir && (dir.links <= 2 || item.parent != parent))
		error = EIO;
	if (error != 0)
		goto out;

	uint64_t links = is_dir ? 0 : item.links - 1;
	dmu_tx_t *tx = dmu_tx_create(ds->os);
	dmu_tx_hold_sa(tx, dir.hdl, B_FALSE);
	dmu_tx_hold_sa(tx, item.hdl, B_FALSE);
	dmu_tx_hold_zap(tx, parent, B_FALSE, name);
	if (links == 0)
		dmu_tx_hold_zap(tx, ds->unlinked_obj, B_TRUE, NULL);
	dmu_tx_mark_netfree(tx);
	error = dmu_tx_assign(tx, DMU_TX_WAIT);
	if (error != 0) {
		dmu_tx_abort(tx);
		goto out;
	}

	if (links == 0)
		error = zap_add_int(ds->os, ds->unlinked_obj, item.obj, tx);
	if (error == 0) {
		error = zap_remove(ds->os, parent, name, tx);
		if (error != 0 && links == 0) {
			VERIFY0(zap_remove_int(ds->os, ds->unlinked_obj,
			    item.obj, tx));
		}
	}
	if (error == 0) {
		uint64_t timestamp[2];
		mutation_time(timestamp);
		update_namespace_item(ds, &item, links, item.parent, timestamp, tx);
		update_dir(ds, &dir, -1, -(int)is_dir, timestamp, tx);
	}
	error = commit_mutation(ds, tx, error);
out:
	mutation_item_close(&item);
	mutation_item_close(&dir);
	pthread_rwlock_unlock(&bridge_lock);
	return (error);
}

static int
check_rename_ancestry(writable_dataset_t *ds, uint64_t moving,
    uint64_t ancestor)
{
	uint64_t checkpoint = ancestor;
	uint64_t span = 1, steps = 0;
	while (ancestor != ds->root_obj) {
		if (ancestor == moving)
			return (EINVAL);
		mutation_item_t item = {0};
		int error = mutation_item_open(ds, ancestor, &item);
		if (error == 0 && (!S_ISDIR(item.mode) || item.links == 0))
			error = EIO;
		mutation_item_close(&item);
		if (error != 0)
			return (error);
		ancestor = item.parent;
		if (ancestor == checkpoint)
			return (EIO);
		if (++steps == span) {
			checkpoint = ancestor;
			span *= 2;
			steps = 0;
		}
	}
	return (0);
}

int
zfs_fskit_rename(const char *pool,
    uint64_t src_parent, const char *src_name, uint64_t src_obj,
    uint64_t dst_parent, const char *dst_name, uint64_t dst_obj, bool replace)
{
	char resolved[ZFS_FSKIT_NAME_SIZE];
	return (zfs_fskit_rename_resolved(pool, src_parent, src_name, src_obj,
	    dst_parent, dst_name, dst_obj, replace, resolved));
}

int
zfs_fskit_rename_resolved(const char *pool,
    uint64_t src_parent, const char *src_name, uint64_t src_obj,
    uint64_t dst_parent, const char *dst_name, uint64_t dst_obj, bool replace,
    char *resolved)
{
	int error = validate_component(src_name);
	if (error == 0)
		error = validate_component(dst_name);
	if (error != 0 || src_obj == 0)
		return (error != 0 ? error : EINVAL);
	writable_dataset_t *ds;
	error = begin_mutation(pool, &ds);
	if (error != 0)
		return (error);

	bool same_dir = src_parent == dst_parent;
	mutation_item_t from = {0}, to = {0}, moving = {0}, target = {0};
	mutation_item_t *dest_dir = same_dir ? &from : &to;
	error = mutation_dir_open(ds, src_parent, &from);
	char stored[ZFS_FSKIT_NAME_SIZE];
	if (error == 0) {
		error = expect_dirent(ds->os, src_parent, src_name, src_obj,
		    stored);
		src_name = stored;
	}
	if (error == 0 && !same_dir)
		error = mutation_dir_open(ds, dst_parent, &to);
	if (error != 0)
		goto out;
	if (dst_parent == ds->root_obj && strcmp(dst_name, ".zfs") == 0) {
		error = EEXIST;
		goto out;
	}
	uint64_t existing;
	error = resolve_dirent(ds->os, dst_parent, dst_name, &existing, resolved);
	if (error == ENOENT && dst_obj == 0) {
		error = 0;
	} else if (error == 0) {
		/* A different spelling of the same entry is a no-op. */
		if (same_dir && !strcmp(src_name, resolved)) {
			error = dst_obj == 0 || dst_obj == src_obj ? 0 : ESTALE;
			goto out;
		}
		if (ZFS_DIRENT_OBJ(existing) != dst_obj)
			error = dst_obj == 0 ? EEXIST : ESTALE;
	}
	if (error != 0 || dst_obj == src_obj)
		goto out;
	dst_name = resolved;
	if (from.size == 2 || (dst_obj != 0 && dest_dir->size == 2)) {
		error = EIO;
		goto out;
	}
	if (dst_obj != 0 && !replace) {
		error = EEXIST;
		goto out;
	}
	if ((from.flags & ZFS_FSKIT_APPENDONLY) ||
	    (dst_obj != 0 && (dest_dir->flags & ZFS_FSKIT_APPENDONLY))) {
		error = EPERM;
		goto out;
	}

	error = mutation_item_open(ds, src_obj, &moving);
	if (error == 0)
		error = check_sticky_directory(ds, &from, &moving);
	if (error != 0)
		goto out;
	bool is_dir = S_ISDIR(moving.mode);
	if (moving.obj == ds->root_obj || moving.flags &
	    (ZFS_FSKIT_PROTECTED | ZFS_NOUNLINK | ZFS_READONLY)) {
		error = EPERM;
		goto out;
	}
	error = check_destination_project(ds, dest_dir, &moving);
	if (error != 0)
		goto out;
	if (is_dir) {
		if (moving.parent != src_parent || from.links <= 2) {
			error = EIO;
			goto out;
		}
		error = check_rename_ancestry(ds, src_obj, dst_parent);
		if (error != 0)
			goto out;
	}

	uint64_t old_dirent = 0;
	uint64_t target_links = 0;
	if (dst_obj != 0) {
		error = mutation_item_open(ds, dst_obj, &target);
		if (error == 0)
			error = check_sticky_directory(ds, dest_dir, &target);
		if (error == 0 && is_dir != S_ISDIR(target.mode))
			error = is_dir ? ENOTDIR : EISDIR;
		if (error == 0)
			error = check_removal(ds, &target, is_dir);
		if (error == 0 && is_dir && (dest_dir->links <= 2 ||
		    target.parent != dst_parent))
			error = EIO;
		if (error == 0) {
			error = zap_lookup(ds->os, dst_parent, dst_name,
			    sizeof (old_dirent), 1, &old_dirent);
		}
		if (error != 0)
			goto out;
		target_links = is_dir ? 0 : target.links - 1;
	}

	bool queue_target = dst_obj != 0 && target_links == 0;
	dmu_tx_t *tx = dmu_tx_create(ds->os);
	dmu_tx_hold_sa(tx, from.hdl, B_FALSE);
	if (!same_dir)
		dmu_tx_hold_sa(tx, to.hdl, B_FALSE);
	dmu_tx_hold_sa(tx, moving.hdl, B_FALSE);
	if (dst_obj != 0)
		dmu_tx_hold_sa(tx, target.hdl, B_FALSE);
	dmu_tx_hold_zap(tx, src_parent, B_FALSE, src_name);
	dmu_tx_hold_zap(tx, dst_parent, B_TRUE, dst_name);
	if (queue_target)
		dmu_tx_hold_zap(tx, ds->unlinked_obj, B_TRUE, NULL);
	error = dmu_tx_assign(tx, DMU_TX_WAIT);
	if (error != 0) {
		dmu_tx_abort(tx);
		goto out;
	}

	if (queue_target) {
		error = zap_add_int(ds->os, ds->unlinked_obj, dst_obj, tx);
		if (error != 0)
			goto commit;
	}
	uint64_t value = ((uint64_t)IFTODT(moving.mode) << 60) | src_obj;
	error = zap_update(ds->os, dst_parent, dst_name, 8, 1, &value, tx);
	if (error == 0) {
		error = zap_remove(ds->os, src_parent, src_name, tx);
		if (error != 0 && dst_obj == 0)
			VERIFY0(zap_remove(ds->os, dst_parent, dst_name, tx));
		if (error != 0 && dst_obj != 0) {
			VERIFY0(zap_update(ds->os, dst_parent, dst_name,
			    8, 1, &old_dirent, tx));
		}
	}
	if (error != 0) {
		if (queue_target)
			VERIFY0(zap_remove_int(ds->os, ds->unlinked_obj, dst_obj, tx));
		goto commit;
	}
	uint64_t timestamp[2];
	mutation_time(timestamp);
	if (dst_obj != 0)
		update_namespace_item(ds, &target, target_links, target.parent,
		    timestamp, tx);
	update_namespace_item(ds, &moving, moving.links, dst_parent,
	    timestamp, tx);
	if (same_dir) {
		update_dir(ds, &from, -(dst_obj != 0),
		    -(is_dir && dst_obj != 0), timestamp, tx);
	} else {
		update_dir(ds, &from, -1, -(int)is_dir, timestamp, tx);
		update_dir(ds, &to, dst_obj == 0, is_dir && dst_obj == 0,
		    timestamp, tx);
	}
commit:
	error = commit_mutation(ds, tx, error);
out:
	mutation_item_close(&target);
	mutation_item_close(&moving);
	mutation_item_close(&to);
	mutation_item_close(&from);
	pthread_rwlock_unlock(&bridge_lock);
	return (error);
}

static int
reclaim_unlinked(writable_dataset_t *ds, uint64_t obj)
{
	mutation_item_t item = {0};
	resource_fork_t fork = {0};
	int error = mutation_item_open(ds, obj, &item);
	if (error == 0 && item.links != 0)
		error = EIO;
	if (error == 0 && (item.flags & ZFS_FSKIT_PROTECTED))
		error = EPERM;
	if (error == 0)
		error = reclaim_fork_open(ds, &item, &fork);
	resource_fork_close(&fork);
	mutation_item_close(&item);
	if (error != 0)
		return (error);

	/* Free large traversals in bounded transactions before deleting the dnode. */
	error = dmu_free_long_range(ds->os, obj, 0, DMU_OBJECT_END);
	if (error != 0)
		return (error);
	dmu_tx_t *tx = dmu_tx_create(ds->os);
	dmu_tx_hold_zap(tx, ds->unlinked_obj, B_FALSE, NULL);
	dmu_tx_hold_bonus(tx, obj);
	dmu_tx_hold_free(tx, obj, 0, DMU_OBJECT_END);
	if (fork.dir.obj != 0)
		dmu_tx_hold_free(tx, fork.dir.obj, 0, DMU_OBJECT_END);
	if (fork.file.obj != 0)
		dmu_tx_hold_free(tx, fork.file.obj, 0, DMU_OBJECT_END);
	dmu_tx_mark_netfree(tx);
	error = dmu_tx_assign(tx, DMU_TX_WAIT);
	if (error != 0) {
		dmu_tx_abort(tx);
		return (error);
	}
	error = zap_remove_int(ds->os, ds->unlinked_obj, obj, tx);
	if (error == 0) {
		if (fork.file.obj != 0)
			VERIFY0(dmu_object_free(ds->os, fork.file.obj, tx));
		if (fork.dir.obj != 0)
			VERIFY0(dmu_object_free(ds->os, fork.dir.obj, tx));
		VERIFY0(dmu_object_free(ds->os, obj, tx));
	}
	return (commit_mutation(ds, tx, error));
}

int
zfs_fskit_reclaim(const char *pool, uint64_t obj)
{
	writable_dataset_t *ds;
	int error = begin_mutation(pool, &ds);
	if (error != 0)
		return (error);
	error = zap_lookup_int(ds->os, ds->unlinked_obj, obj);
	if (error == 0)
		error = reclaim_unlinked(ds, obj);
	else if (error == ENOENT)
		error = 0;
	pthread_rwlock_unlock(&bridge_lock);
	return (error);
}

int
zfs_fskit_drain_unlinked(const char *pool)
{
	writable_dataset_t *ds;
	int error = begin_mutation(pool, &ds);
	if (error != 0)
		return (error);

	zap_attribute_t *entry = zap_attribute_alloc();
	uint64_t pending;
	error = zap_count(ds->os, ds->unlinked_obj, &pending);
	for (uint64_t i = 0; error == 0 && i < pending; i++) {
		zap_cursor_t cursor;
		zap_cursor_init(&cursor, ds->os, ds->unlinked_obj);
		error = zap_cursor_retrieve(&cursor, entry);
		zap_cursor_fini(&cursor);
		if (error != 0)
			break;
		uint64_t obj = entry->za_first_integer;
		char key[17];
		(void) snprintf(key, sizeof (key), "%llx",
		    (unsigned long long)obj);
		if (entry->za_integer_length != 8 || entry->za_num_integers != 1 ||
		    strcmp(key, entry->za_name) != 0) {
			error = EIO;
			break;
		}
		error = reclaim_unlinked(ds, obj);
	}
	if (error == 0) {
		error = zap_count(ds->os, ds->unlinked_obj, &pending);
		if (error == 0 && pending != 0)
			error = EIO;
	}
	zap_attribute_free(entry);
	pthread_rwlock_unlock(&bridge_lock);
	return (error);
}

typedef struct fskit_xattrs {
	sa_handle_t *hdl;
	nvlist_t *values;
	uint64_t legacy_dir;
	uint64_t mode;
	uint64_t flags;
	uint64_t uid;
	uint64_t gid;
	size_t packed_size;
} fskit_xattrs_t;

static bool
xattr_has_prefix(const char *name, const char *prefix)
{
	return (strncmp(name, prefix, strlen(prefix)) == 0);
}

static int
xattr_validate_name(const char *name)
{
	if (name == NULL || name[0] == '\0')
		return (EINVAL);
	if (strnlen(name, ZFS_FSKIT_XATTR_NAME_MAX + 1) >
	    ZFS_FSKIT_XATTR_NAME_MAX)
		return (ENAMETOOLONG);
	if (strchr(name, '/') != NULL || strcmp(name, ".") == 0 ||
	    strcmp(name, "..") == 0)
		return (EINVAL);
	if (xattr_has_prefix(name, XATTR_MAC_PREFIX) ||
	    xattr_has_prefix(name, "com.apple.system.") ||
	    xattr_has_prefix(name, "security.") ||
	    xattr_has_prefix(name, "system.") ||
	    xattr_has_prefix(name, "trusted."))
		return (EPERM);
	return (0);
}

static int
xattr_mode_access(uint64_t mode, uint64_t uid, uint64_t gid, bool write)
{
	uid_t euid = geteuid();
	if (euid == 0)
		return (0);
	unsigned int shift = 0;
	if (uid == euid) {
		shift = 6;
	} else if (gid == getegid()) {
		shift = 3;
	} else {
		int count = getgroups(0, NULL);
		if (count < 0)
			return (errno);
		gid_t *groups = count > 0 ? calloc((size_t)count,
		    sizeof (*groups)) : NULL;
		if (count > 0 && groups == NULL)
			return (ENOMEM);
		int actual = count > 0 ? getgroups(count, groups) : 0;
		int error = actual < 0 ? errno : 0;
		for (int i = 0; i < actual; i++) {
			if (gid == groups[i]) {
				shift = 3;
				break;
			}
		}
		free(groups);
		if (error != 0)
			return (error);
	}
	return ((mode & ((write ? S_IWOTH : S_IROTH) << shift)) ?
	    0 : EACCES);
}

static uint32_t
xattr_xdr_word(const unsigned char *data)
{
	return (((uint32_t)data[0] << 24) | ((uint32_t)data[1] << 16) |
	    ((uint32_t)data[2] << 8) | data[3]);
}

/*
 * ZPL_DXATTR contains an XDR nvlist of byte arrays (zfs_sa_set_xattr()).
 * The generic decoder accepts arbitrary nvpair types and does not check the
 * encoded pair length. Check the flat DXATTR format before invoking it.
 */
static int
xattr_unpack(char *packed, size_t length, nvlist_t **values)
{
	const unsigned char *data = (const unsigned char *)packed;
	if (length < 20 || data[0] != NV_ENCODE_XDR || data[1] > 1 ||
	    data[2] != 0 || data[3] != 0 ||
	    xattr_xdr_word(data + 4) != NV_VERSION ||
	    xattr_xdr_word(data + 8) != NV_UNIQUE_NAME)
		return (EIO);

	size_t remaining = length - 12;
	size_t count = 0;
	data += 12;
	while (remaining > 8) {
		if (remaining < 20)
			return (EIO);
		size_t encoded_size = xattr_xdr_word(data);
		size_t decoded_size = xattr_xdr_word(data + 4);
		size_t name_size = xattr_xdr_word(data + 8);
		if (name_size == 0 || name_size >= INT16_MAX ||
		    name_size > remaining - 20)
			return (EIO);
		size_t value_offset = 20 + NV_ALIGN4(name_size);
		if (value_offset > encoded_size || encoded_size > remaining ||
		    memchr(data + 12, '\0', name_size) != NULL ||
		    xattr_xdr_word(data + value_offset - 8) != DATA_TYPE_BYTE_ARRAY)
			return (EIO);
		size_t value_size = xattr_xdr_word(data + value_offset - 4);
		if (value_size > remaining - value_offset ||
		    encoded_size != value_offset + NV_ALIGN4(value_size) ||
		    decoded_size != NV_ALIGN(sizeof (nvpair_t) + name_size + 1) +
		    NV_ALIGN(value_size))
			return (EIO);
		data += encoded_size;
		remaining -= encoded_size;
		count++;
	}
	if (remaining != 8 || xattr_xdr_word(data) != 0 ||
	    xattr_xdr_word(data + 4) != 0)
		return (EIO);

	int error = nvlist_unpack(packed, length, values, KM_SLEEP);
	if (error != 0)
		return (error == ENOMEM ? error : EIO);

	nvlist_t *seen;
	error = nvlist_alloc(&seen, NV_UNIQUE_NAME, KM_SLEEP);
	if (error != 0)
		return (error);
	size_t decoded_count = 0;
	for (nvpair_t *pair = nvlist_next_nvpair(*values, NULL); pair != NULL;
	    pair = nvlist_next_nvpair(*values, pair)) {
		const char *name = nvpair_name(pair);
		if (nvlist_lookup_boolean(seen, name) == 0) {
			error = EIO;
			break;
		}
		error = nvlist_add_boolean(seen, name);
		if (error != 0)
			break;
		decoded_count++;
	}
	nvlist_free(seen);
	return (error != 0 ? error : (count == decoded_count ? 0 : EIO));
}

static int
xattr_legacy_item(objset_t *os, sa_attr_type_t *table, uint64_t obj,
    uint64_t parent, bool directory, uint64_t *size)
{
	sa_handle_t *hdl;
	int error = open_item_sa(os, obj, &hdl);
	if (error != 0)
		return (error == ENOENT ? EIO : error);
	uint64_t mode, flags, stored_parent;
	sa_bulk_attr_t bulk[4];
	int count = 0;
	SA_ADD_BULK_ATTR(bulk, count, table[ZPL_MODE], NULL, &mode, 8);
	SA_ADD_BULK_ATTR(bulk, count, table[ZPL_FLAGS], NULL, &flags, 8);
	SA_ADD_BULK_ATTR(bulk, count, table[ZPL_PARENT], NULL, &stored_parent, 8);
	SA_ADD_BULK_ATTR(bulk, count, table[ZPL_SIZE], NULL, size, 8);
	error = sa_bulk_lookup(hdl, bulk, count);
	dmu_object_info_t info;
	sa_object_info(hdl, &info);
	sa_handle_destroy(hdl);
	if (error == 0 && (stored_parent != parent || !(flags & ZFS_XATTR) ||
	    (directory ? !S_ISDIR(mode) ||
	    info.doi_type != DMU_OT_DIRECTORY_CONTENTS : !S_ISREG(mode) ||
	    info.doi_type != DMU_OT_PLAIN_FILE_CONTENTS)))
		error = EIO;
	return (error == ENOENT ? EIO : error);
}

static int
xattr_open(objset_t *os, sa_attr_type_t *table, uint64_t obj,
    bool write, bool config_held, bool resource_fork, fskit_xattrs_t *attrs)
{
	uint64_t property;
	const char *propname = zfs_prop_to_name(ZFS_PROP_XATTR);
	dsl_pool_t *dp = dmu_objset_pool(os);
	if (!config_held)
		dsl_pool_config_enter(dp, FTAG);
	int error = dsl_prop_get_int_ds(dmu_objset_ds(os), propname, &property);
	if (!config_held)
		dsl_pool_config_exit(dp, FTAG);
	if (error != 0)
		return (error);
	if (property == ZFS_XATTR_OFF ||
	    (write && !resource_fork && property != ZFS_XATTR_SA))
		return (ENOTSUP);

	error = open_item_sa(os, obj, &attrs->hdl);
	if (error != 0)
		return (error);
	sa_bulk_attr_t bulk[4];
	int count = 0;
	SA_ADD_BULK_ATTR(bulk, count, table[ZPL_MODE], NULL, &attrs->mode, 8);
	SA_ADD_BULK_ATTR(bulk, count, table[ZPL_FLAGS], NULL, &attrs->flags, 8);
	SA_ADD_BULK_ATTR(bulk, count, table[ZPL_UID], NULL, &attrs->uid, 8);
	SA_ADD_BULK_ATTR(bulk, count, table[ZPL_GID], NULL, &attrs->gid, 8);
	error = sa_bulk_lookup(attrs->hdl, bulk, count);
	if (error != 0)
		return (error);
	if ((attrs->flags & ZFS_XATTR) != 0)
		return (ENOTSUP);
	if (resource_fork && !S_ISREG(attrs->mode))
		return (EPERM);
	if (write && (attrs->flags &
	    (ZFS_FSKIT_PROTECTED | ZFS_READONLY)))
		return (EPERM);
	/*
	 * The service authenticates a single uid. Only trivial ACLs can be
	 * authorized using that uid and its POSIX groups and mode bits.
	 */
	if (!(attrs->flags & ZFS_ACL_TRIVIAL) && geteuid() != 0)
		return (EACCES);
	error = xattr_mode_access(attrs->mode, attrs->uid, attrs->gid, write);
	if (error != 0)
		return (error);

	error = sa_lookup(attrs->hdl, table[ZPL_XATTR], &attrs->legacy_dir, 8);
	if (error != 0 && error != ENOENT)
		return (error);
	if (attrs->legacy_dir != 0) {
		uint64_t size;
		error = xattr_legacy_item(os, table, attrs->legacy_dir, obj,
		    true, &size);
		if (error != 0)
			return (error);
	}

	if (SA_BONUSTYPE_FROM_DB(sa_get_db(attrs->hdl)) != DMU_OT_SA)
		return (write ? ENOTSUP :
		    nvlist_alloc(&attrs->values, NV_UNIQUE_NAME, KM_SLEEP));
	int encoded_size;
	error = sa_size(attrs->hdl, table[ZPL_DXATTR], &encoded_size);
	if (error == ENOENT)
		return (nvlist_alloc(&attrs->values, NV_UNIQUE_NAME, KM_SLEEP));
	if (error != 0)
		return (error);
	if (encoded_size <= 0 || encoded_size > SA_ATTR_MAX_LEN)
		return (EIO);
	char *packed = malloc((size_t)encoded_size);
	if (packed == NULL)
		return (ENOMEM);
	error = sa_lookup(attrs->hdl, table[ZPL_DXATTR], packed, encoded_size);
	if (error == 0) {
		attrs->packed_size = encoded_size;
		error = xattr_unpack(packed, encoded_size, &attrs->values);
	}
	free(packed);
	return (error);
}

static void
xattr_close(fskit_xattrs_t *attrs)
{
	nvlist_free(attrs->values);
	if (attrs->hdl != NULL)
		sa_handle_destroy(attrs->hdl);
}

static int
xattr_read_value(objset_t *os, sa_attr_type_t *table, fskit_xattrs_t *attrs,
    const char *name, void *value, size_t *size, size_t limit)
{
	uchar_t *bytes;
	uint_t length;
	int error = nvlist_lookup_byte_array(attrs->values, name, &bytes,
	    &length);
	size_t capacity = value == NULL ? 0 : *size;
	if (error == 0) {
		*size = length;
		if (value != NULL && capacity < length)
			return (ERANGE);
		if (value != NULL && length != 0)
			memcpy(value, bytes, length);
		return (0);
	}
	if (error != ENOENT)
		return (error);

	uint64_t obj, legacy_size;
	error = xattr_legacy_lookup(os, attrs->legacy_dir, name, &obj);
	if (error == 0)
		error = xattr_legacy_item(os, table, obj, attrs->legacy_dir,
		    false, &legacy_size);
	if (error != 0)
		return (error);
	if (legacy_size > limit)
		return (EFBIG);
	*size = (size_t)legacy_size;
	if (value == NULL || legacy_size == 0)
		return (0);
	if (capacity < legacy_size)
		return (ERANGE);
	return (dmu_read(os, obj, 0, legacy_size, value, DMU_READ_PREFETCH));
}

int
zfs_fskit_getxattr(const char *pool, uint64_t obj, const char *name,
    void *value, size_t *size)
{
	int error = xattr_validate_name(name);
	if (error != 0)
		return (error);
	if (size == NULL)
		return (EINVAL);

	objset_t *os;
	sa_attr_type_t *table;
	bool held;
	pthread_mutex_t *lock = data_lock(obj);
	pthread_rwlock_rdlock(&bridge_lock);
	error = open_dataset_sa_locked(pool, &os, &table, &held);
	if (error != 0) {
		pthread_mutex_unlock(lock);
		return (error);
	}
	fskit_xattrs_t attrs = {0};
	bool resource_fork = strcmp(name, ZFS_FSKIT_RESOURCE_FORK) == 0;
	size_t limit = zfs_fskit_xattr_limit(name);
	error = xattr_open(os, table, obj, false, held, resource_fork, &attrs);
	if (error == 0) {
		char key[XATTR_MAC_PREFIX_LEN + ZFS_FSKIT_XATTR_NAME_MAX + 1];
		(void) snprintf(key, sizeof (key), XATTR_MAC_PREFIX "%s", name);
		error = xattr_read_value(os, table, &attrs, key, value, size, limit);
		if (error == ENOATTR)
			error = xattr_read_value(os, table, &attrs, name, value, size,
			    limit);
	}
	xattr_close(&attrs);
	close_dataset_sa(os, held);
	pthread_mutex_unlock(lock);
	return (error);
}

static int
xattr_list_add(nvlist_t *names, const char *key, size_t *length)
{
	const char *name = xattr_has_prefix(key, XATTR_MAC_PREFIX) ?
	    key + XATTR_MAC_PREFIX_LEN : key;
	if (xattr_validate_name(name) != 0 ||
	    nvlist_lookup_boolean(names, name) == 0)
		return (0);
	size_t stride = strlen(name) + 1;
	if (stride > ZFS_FSKIT_XATTR_MAX - *length)
		return (E2BIG);
	*length += stride;
	return (nvlist_add_boolean(names, name));
}

static int
xattr_list_legacy(objset_t *os, uint64_t dir, nvlist_t *names, size_t *length)
{
	zap_cursor_t cursor;
	/* Read the full stored name before applying the xattr name limit. */
	zap_attribute_t *entry = zap_attribute_long_alloc();
	zap_cursor_init(&cursor, os, dir);
	int error;
	while ((error = zap_cursor_retrieve(&cursor, entry)) == 0) {
		if (entry->za_integer_length != 8 || entry->za_num_integers != 1 ||
		    ZFS_DIRENT_OBJ(entry->za_first_integer) == 0) {
			error = EIO;
			break;
		}
		error = xattr_list_add(names, entry->za_name, length);
		if (error != 0)
			break;
		zap_cursor_advance(&cursor);
	}
	zap_cursor_fini(&cursor);
	zap_attribute_free(entry);
	return (error == ENOENT ? 0 : error);
}

int
zfs_fskit_listxattr(const char *pool, uint64_t obj, void *names, size_t *size)
{
	if (size == NULL)
		return (EINVAL);
	objset_t *os;
	sa_attr_type_t *table;
	bool held;
	pthread_mutex_t *lock = data_lock(obj);
	pthread_rwlock_rdlock(&bridge_lock);
	int error = open_dataset_sa_locked(pool, &os, &table, &held);
	if (error != 0) {
		pthread_mutex_unlock(lock);
		return (error);
	}
	fskit_xattrs_t attrs = {0};
	nvlist_t *visible = NULL;
	size_t length = 0;
	error = xattr_open(os, table, obj, false, held, false, &attrs);
	if (error == 0)
		error = nvlist_alloc(&visible, NV_UNIQUE_NAME, KM_SLEEP);
	if (error == 0) {
		for (nvpair_t *pair = nvlist_next_nvpair(attrs.values, NULL);
		    pair != NULL && error == 0;
		    pair = nvlist_next_nvpair(attrs.values, pair)) {
			error = xattr_list_add(visible, nvpair_name(pair), &length);
		}
	}
	if (error == 0 && attrs.legacy_dir != 0)
		error = xattr_list_legacy(os, attrs.legacy_dir, visible, &length);
	if (error == 0) {
		if (names != NULL && *size < length) {
			error = ERANGE;
		} else if (names != NULL) {
			char *out = names;
			for (nvpair_t *pair = nvlist_next_nvpair(visible, NULL);
			    pair != NULL; pair = nvlist_next_nvpair(visible, pair)) {
				const char *name = nvpair_name(pair);
				size_t stride = strlen(name) + 1;
				memcpy(out, name, stride);
				out += stride;
			}
		}
		*size = length;
	}
	nvlist_free(visible);
	xattr_close(&attrs);
	close_dataset_sa(os, held);
	pthread_mutex_unlock(lock);
	return (error);
}

static int
xattr_store(writable_dataset_t *ds, fskit_xattrs_t *attrs, bool remove)
{
	size_t size;
	int error = nvlist_size(attrs->values, &size, NV_ENCODE_XDR);
	if (error == 0)
		error = check_sa_growth(attrs->hdl, attrs->packed_size, size);
	if (error != 0)
		return (error);
	char *packed = malloc(size);
	if (packed == NULL)
		return (ENOMEM);
	error = nvlist_pack(attrs->values, &packed, &size, NV_ENCODE_XDR,
	    KM_SLEEP);
	if (error == 0) {
		dmu_tx_t *tx = dmu_tx_create(ds->os);
		dmu_tx_hold_sa(tx, attrs->hdl, B_TRUE);
		if (remove)
			dmu_tx_mark_netfree(tx);
		error = dmu_tx_assign(tx, DMU_TX_WAIT);
		if (error != 0) {
			dmu_tx_abort(tx);
		} else {
			int count = 0;
			uint64_t ctime[2];
			sa_bulk_attr_t bulk[2];
			mutation_time(ctime);
			SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_DXATTR],
			    NULL, packed, size);
			SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_CTIME],
			    NULL, ctime, sizeof (ctime));
			error = sa_bulk_update(attrs->hdl, bulk, count, tx);
			error = commit_mutation(ds, tx, error);
		}
	}
	free(packed);
	return (error);
}

static int
create_xattr_tree_item(writable_dataset_t *ds, const fskit_xattrs_t *attrs,
    uint64_t parent, bool directory, uint64_t size, uint64_t projid,
    struct timespec now, dmu_tx_t *tx, uint64_t *obj)
{
	int dnodesize = dmu_objset_dnodesize(ds->os);
	if (dnodesize == 0)
		dnodesize = DNODE_MIN_SIZE;
	int bonus = DN_BONUS_SIZE(dnodesize);
	if (directory) {
		*obj = zap_create_norm_dnsize(ds->os, 0, DMU_OT_DIRECTORY_CONTENTS,
		    DMU_OT_SA, bonus, dnodesize, tx);
	} else {
		uint64_t blocksize = MIN(ds->os->os_recordsize,
		    P2ROUNDUP(size, SPA_MINBLOCKSIZE));
		*obj = dmu_object_alloc_dnsize(ds->os, DMU_OT_PLAIN_FILE_CONTENTS,
		    blocksize, DMU_OT_SA, bonus, dnodesize, tx);
	}
	zfs_item_attrs_t created = {
		.obj_id = *obj, .parent_id = parent,
		.mode = directory ? S_IFDIR | S_ISVTX | 0777 : S_IFREG | 0644,
		.uid = attrs->uid, .gid = attrs->gid,
		.size = directory ? 3 : size, .nlink = directory ? 2 : 1,
		.atime = now, .mtime = now, .ctime = now, .btime = now,
	};
	uint64_t flags = ZFS_XATTR | ZFS_ARCHIVE | ZFS_AV_MODIFIED |
	    ZFS_ACL_TRIVIAL | (attrs->flags & (ZFS_PROJID | ZFS_PROJINHERIT));
	if (dmu_objset_projectquota_enabled(ds->os))
		flags |= ZFS_PROJID;
	return (initialize_created_item(ds, &created, flags, projid, NULL, tx));
}

static void
hold_new_xattr_item(dmu_tx_t *tx)
{
	dmu_tx_hold_sa_create(tx, ZFS_SA_BASE_ATTR_SIZE + sizeof (uint64_t) * 2 +
	    TRIVIAL_ACE_COUNT * sizeof (zfs_ace_hdr_t));
}

/* Acquire the complete block range before modifying any bytes. The entire
 * final block belongs to this write, including zero padding past EOF. */
static int
resource_fork_write(objset_t *os, uint64_t obj, const void *value, size_t size,
    dmu_tx_t *tx)
{
	if (size == 0)
		return (0);
	dmu_buf_t **buffers;
	int count;
	int error = dmu_buf_hold_array(os, obj, 0, size, B_FALSE, FTAG,
	    &count, &buffers, DMU_READ_NO_PREFETCH);
	if (error != 0)
		return (error);
	const unsigned char *data = value;
	for (int i = 0; i < count; i++) {
		dmu_buf_t *block = buffers[i];
		size_t length = MIN(size, block->db_size);
		dmu_buf_will_fill(block, tx, B_FALSE);
		memcpy(block->db_data, data, length);
		memset((char *)block->db_data + length, 0, block->db_size - length);
		(void) dmu_buf_fill_done(block, tx, B_FALSE);
		data += length;
		size -= length;
	}
	dmu_buf_rele_array(buffers, count, FTAG);
	return (0);
}

static int
resource_fork_create(writable_dataset_t *ds, uint64_t owner,
    fskit_xattrs_t *attrs, resource_fork_t *fork, const void *value,
    size_t size)
{
	if (attrs->uid > UINT32_MAX || attrs->gid > UINT32_MAX)
		return (ENOTSUP);
	uint64_t projid = ZFS_DEFAULT_PROJID;
	int error;
	if (attrs->flags & ZFS_PROJID) {
		error = sa_lookup(attrs->hdl, ds->table[ZPL_PROJID], &projid, 8);
		if (error != 0)
			return (error);
	}
	bool new_dir = fork->dir.obj == 0;
	if (new_dir) {
		int pointer_size;
		error = sa_size(attrs->hdl, ds->table[ZPL_XATTR], &pointer_size);
		if (error == ENOENT)
			error = check_sa_growth(attrs->hdl, 0, sizeof (uint64_t));
		if (error != 0)
			return (error);
	}

	dmu_tx_t *tx = dmu_tx_create(ds->os);
	dmu_tx_hold_sa(tx, attrs->hdl, new_dir);
	dmu_tx_hold_zap(tx, new_dir ? DMU_NEW_OBJECT : fork->dir.obj,
	    B_TRUE, fork->key);
	hold_new_xattr_item(tx);
	if (size != 0)
		dmu_tx_hold_write(tx, DMU_NEW_OBJECT, 0, size);
	if (new_dir)
		hold_new_xattr_item(tx);
	else
		dmu_tx_hold_sa(tx, fork->dir.hdl, B_FALSE);
	error = dmu_tx_assign(tx, DMU_TX_WAIT);
	if (error != 0) {
		dmu_tx_abort(tx);
		return (error);
	}

	uint64_t timestamp[2];
	mutation_time(timestamp);
	struct timespec now = { .tv_sec = (time_t)timestamp[0],
	    .tv_nsec = (long)timestamp[1] };
	uint64_t dir = fork->dir.obj, file = 0;
	if (new_dir)
		error = create_xattr_tree_item(ds, attrs, owner, true, 0, projid,
		    now, tx, &dir);
	if (error == 0)
		error = create_xattr_tree_item(ds, attrs, dir, false, size, projid,
		    now, tx, &file);
	if (error == 0)
		error = resource_fork_write(ds->os, file, value, size, tx);
	if (error == 0) {
		uint64_t dirent = ((uint64_t)DT_REG << 60) | file;
		error = zap_add(ds->os, dir, fork->key, 8, 1, &dirent, tx);
	}
	if (error == 0 && new_dir)
		error = sa_update(attrs->hdl, ds->table[ZPL_XATTR], &dir, 8, tx);
	if (error == 0) {
		if (!new_dir)
			update_dir(ds, &fork->dir, 1, 0, timestamp, tx);
		VERIFY0(sa_update(attrs->hdl, ds->table[ZPL_CTIME], timestamp,
		    sizeof (timestamp), tx));
	} else {
		if (file != 0)
			VERIFY0(dmu_object_free(ds->os, file, tx));
		if (new_dir && dir != 0)
			VERIFY0(dmu_object_free(ds->os, dir, tx));
	}
	return (commit_mutation(ds, tx, error));
}

static int
resource_fork_replace(writable_dataset_t *ds, fskit_xattrs_t *attrs,
    mutation_item_t *file, const void *value, size_t size)
{
	if (file->size > ZFS_FSKIT_RESOURCE_FORK_MAX)
		return (EFBIG);
	bool shrink = size < file->size;
	uint64_t free_from = shrink ? roundup(size, file_block_size(file)) : 0;
	uint64_t growth = file_block_growth(ds, file, size);
	dmu_tx_t *tx = dmu_tx_create(ds->os);
	if (size != 0)
		dmu_tx_hold_write(tx, file->obj, 0, size);
	dmu_tx_hold_sa(tx, attrs->hdl, B_FALSE);
	dmu_tx_hold_sa(tx, file->hdl, B_FALSE);
	hold_file_block_growth(tx, file->obj, growth);
	if (shrink)
		dmu_tx_hold_free(tx, file->obj, free_from, DMU_OBJECT_END);
	if (shrink && size == 0)
		dmu_tx_mark_netfree(tx);
	int error = dmu_tx_assign(tx, DMU_TX_WAIT);
	if (error != 0) {
		dmu_tx_abort(tx);
	} else {
		error = grow_file_block(ds, file, growth, tx);
		if (error == 0)
			error = resource_fork_write(ds->os, file->obj, value, size, tx);
		if (error == 0) {
			if (shrink) {
				VERIFY0(dmu_free_range(ds->os, file->obj, free_from,
				    DMU_OBJECT_END, tx));
			}
			uint64_t ts[2], length = size;
			mutation_time(ts);
			sa_bulk_attr_t bulk[3];
			int count = 0;
			SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_SIZE], NULL,
			    &length, 8);
			SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_MTIME], NULL,
			    ts, sizeof (ts));
			SA_ADD_BULK_ATTR(bulk, count, ds->table[ZPL_CTIME], NULL,
			    ts, sizeof (ts));
			VERIFY0(sa_bulk_update(file->hdl, bulk, count, tx));
			VERIFY0(sa_update(attrs->hdl, ds->table[ZPL_CTIME], ts,
			    sizeof (ts), tx));
		}
		error = commit_mutation(ds, tx, error);
	}
	return (error);
}

static int
resource_fork_remove(writable_dataset_t *ds, fskit_xattrs_t *attrs,
    resource_fork_t *fork)
{
	if (fork->file.size > ZFS_FSKIT_RESOURCE_FORK_MAX)
		return (EFBIG);
	bool last = fork->entries == 1;
	dmu_tx_t *tx = dmu_tx_create(ds->os);
	dmu_tx_hold_sa(tx, attrs->hdl, B_FALSE);
	dmu_tx_hold_free(tx, fork->file.obj, 0, DMU_OBJECT_END);
	if (last) {
		dmu_tx_hold_free(tx, fork->dir.obj, 0, DMU_OBJECT_END);
	} else {
		dmu_tx_hold_sa(tx, fork->dir.hdl, B_FALSE);
		dmu_tx_hold_zap(tx, fork->dir.obj, B_FALSE, fork->key);
	}
	dmu_tx_mark_netfree(tx);
	int error = dmu_tx_assign(tx, DMU_TX_WAIT);
	if (error != 0) {
		dmu_tx_abort(tx);
		return (error);
	}
	uint64_t timestamp[2];
	mutation_time(timestamp);
	if (last) {
		uint64_t zero = 0;
		error = sa_update(attrs->hdl, ds->table[ZPL_XATTR], &zero, 8, tx);
	} else {
		error = zap_remove(ds->os, fork->dir.obj, fork->key, tx);
	}
	if (error == 0) {
		mutation_item_close(&fork->file);
		VERIFY0(dmu_object_free(ds->os, fork->file.obj, tx));
		if (last) {
			mutation_item_close(&fork->dir);
			VERIFY0(dmu_object_free(ds->os, fork->dir.obj, tx));
		} else {
			update_dir(ds, &fork->dir, -1, 0, timestamp, tx);
		}
		VERIFY0(sa_update(attrs->hdl, ds->table[ZPL_CTIME], timestamp,
		    sizeof (timestamp), tx));
	}
	return (commit_mutation(ds, tx, error));
}

static int
resource_fork_change(writable_dataset_t *ds, uint64_t owner,
    fskit_xattrs_t *attrs, const void *value, size_t size, bool remove)
{
	resource_fork_t fork = {0};
	int error = resource_fork_open(ds, owner, attrs->legacy_dir, &fork);
	uint64_t ctime[2];
	if (error == 0)
		error = sa_lookup(attrs->hdl, ds->table[ZPL_CTIME], ctime,
		    sizeof (ctime));
	if (error == 0) {
		if (fork.file.obj == 0) {
			error = resource_fork_create(ds, owner, attrs, &fork, value,
			    size);
		} else if (remove) {
			error = resource_fork_remove(ds, attrs, &fork);
		} else {
			error = resource_fork_replace(ds, attrs, &fork.file, value, size);
		}
	}
	resource_fork_close(&fork);
	return (error);
}

static int
xattr_change(const char *pool, uint64_t obj, const char *name,
    const void *value, size_t size, uint32_t flags, bool remove)
{
	int error = xattr_validate_name(name);
	if (error != 0)
		return (error);
	if ((flags != 0 && flags != ZFS_FSKIT_XATTR_CREATE &&
	    flags != ZFS_FSKIT_XATTR_REPLACE) || (value == NULL && size != 0))
		return (EINVAL);
	if (size > zfs_fskit_xattr_limit(name))
		return (EFBIG);
	if (!remove && strcmp(name, XATTR_FINDER_INFO) == 0 && size != 32)
		return (ERANGE);

	writable_dataset_t *ds;
	error = begin_mutation(pool, &ds);
	if (error != 0)
		return (error);
	fskit_xattrs_t attrs = {0};
	bool resource_fork = strcmp(name, ZFS_FSKIT_RESOURCE_FORK) == 0;
	error = xattr_open(ds->os, ds->table, obj, true, false, resource_fork,
	    &attrs);
	if (error != 0)
		goto out;

	char key[XATTR_MAC_PREFIX_LEN + ZFS_FSKIT_XATTR_NAME_MAX + 1];
	(void) snprintf(key, sizeof (key), XATTR_MAC_PREFIX "%s", name);
	bool canonical = nvlist_exists(attrs.values, key);
	bool unprefixed = nvlist_exists(attrs.values, name);
	uint64_t legacy_obj;
	int legacy = xattr_legacy_lookup(ds->os, attrs.legacy_dir, key, &legacy_obj);
	if (legacy == ENOATTR) {
		legacy = xattr_legacy_lookup(ds->os, attrs.legacy_dir, name,
		    &legacy_obj);
	}
	if (legacy != 0 && legacy != ENOATTR) {
		error = legacy;
	} else if (flags == ZFS_FSKIT_XATTR_CREATE &&
	    (canonical || unprefixed || legacy == 0)) {
		error = EEXIST;
	} else if (resource_fork && !canonical && !unprefixed) {
		error = legacy == ENOATTR &&
		    (remove || flags == ZFS_FSKIT_XATTR_REPLACE) ? ENOATTR :
		    resource_fork_change(ds, obj, &attrs, value, size, remove);
	} else if (legacy == 0 || (remove && canonical && unprefixed)) {
		error = ENOTSUP;
	} else if (!canonical && !unprefixed &&
	    (remove || flags == ZFS_FSKIT_XATTR_REPLACE)) {
		error = ENOATTR;
	} else if (!remove && resource_fork) {
		/* Keep existing inline data if its source differs from the ZPL. */
		error = ENOTSUP;
	} else {
		const char *stored = unprefixed && !canonical ? name : key;
		error = remove ? nvlist_remove(attrs.values, stored,
		    DATA_TYPE_BYTE_ARRAY) : nvlist_add_byte_array(attrs.values,
		    stored, (const uchar_t *)value, (uint_t)size);
		if (error == 0)
			error = xattr_store(ds, &attrs, remove);
	}
out:
	xattr_close(&attrs);
	pthread_rwlock_unlock(&bridge_lock);
	return (error);
}

int
zfs_fskit_setxattr(const char *pool, uint64_t obj, const char *name,
    const void *value, size_t size, uint32_t flags)
{
	return (xattr_change(pool, obj, name, value, size, flags, false));
}

int
zfs_fskit_removexattr(const char *pool, uint64_t obj, const char *name)
{
	return (xattr_change(pool, obj, name, NULL, 0, 0, true));
}

int
zfs_fskit_sync_committed(const char *pool)
{
	if (pool == NULL || pool[0] == '\0')
		return (EINVAL);
	pthread_rwlock_rdlock(&bridge_lock);
	writable_dataset_t *ds = find_writable_dataset(pool);
	int error = ds == NULL ? EROFS : 0;
	if (ds != NULL) {
		uint64_t txg = atomic_load_64(&ds->committed_txg);
		/* The operations are already committed under this registration.
		 * Wait for their TXG, leaving concurrent data I/O able to run. */
		if (txg != 0)
			error = txg_wait_synced_flags(dmu_objset_pool(ds->os), txg,
			    TXG_WAIT_SUSPEND);
	}
	pthread_rwlock_unlock(&bridge_lock);
	return (error);
}

int
zfs_fskit_sync(const char *pool)
{
	if (pool == NULL || pool[0] == '\0')
		return (EINVAL);
	pthread_rwlock_wrlock(&bridge_lock);
	writable_dataset_t *ds = find_writable_dataset(pool);
	/* Read-only sessions handle sync at the RPC boundary. A writer must
	 * never acknowledge a barrier without a live, writable dataset. */
	int error = EROFS;
	if (ds != NULL) {
		error = verify_writable_pool(ds, ds->os->os_spa);
		if (error == 0) {
			error = txg_wait_synced_flags(dmu_objset_pool(ds->os), 0,
			    TXG_WAIT_SUSPEND);
		}
	}
	pthread_rwlock_unlock(&bridge_lock);
	return (error);
}

#endif /* FSKIT */
