// SPDX-License-Identifier: CDDL-1.0
#ifndef ZFS_FSKIT_RPC_H
#define ZFS_FSKIT_RPC_H
#include "zfs_fskit.h"
#include <sys/socket.h>
#include <sys/un.h>

/* Private, local protocol. Both peers must use the same build and ABI.
 * No pointers, file paths, ioctls, packed nvlists or device descriptors. */
#define FSR_VERSION 0x5a460011u
/* CREATE and SET_METADATA carry one zfs_fskit_metadata_t. SYMLINK appends
 * the NUL-terminated target to the same header. No extra round trip may
 * be needed to finish setting attributes on a newly published name. */
#define FSR_MAX_LINK 1024u
#define FSR_MAX_IO (1024u * 1024u)
/* Larger contiguous writes only. Other request limits remain unchanged. */
#define FSR_MAX_WRITE (4u * FSR_MAX_IO)
/* A stream has one body and one cumulative reply, with 4 MiB write chunks. */
#define FSR_MAX_WRITE_STREAM (64u * FSR_MAX_IO)
enum fsr_op {
	FSR_PROBE = 1, FSR_OPEN, FSR_ROOT, FSR_STATFS, FSR_GETATTR, FSR_LOOKUP,
	FSR_READDIR, FSR_READ, FSR_CREATE, FSR_WRITE, FSR_TRUNCATE,
	FSR_UNLINK, FSR_RENAME, FSR_RECLAIM, FSR_SYNC,
	FSR_SYMLINK, FSR_READLINK, FSR_LINK, FSR_READDIR_BATCH,
	FSR_TRUNCATE_GETATTR, FSR_GETXATTR, FSR_LISTXATTR,
	FSR_SETXATTR, FSR_REMOVEXATTR, FSR_WRITE_STREAM, FSR_SET_METADATA,
	FSR_MACL_PROBE, FSR_LIVE_STATUS, FSR_START_SCRUB
};

/* For a mounted client, commit mutations to stable storage before replying.
 * An OPEN reply echoes this flag in value[3]. */
#define FSR_OPEN_SYNC_MUTATIONS 1u
#define FSR_LOOKUP_SIDECAR 1u
#define FSR_READDIR_ATTRS 1u
/* Use the authorized target handle to select unlink vs rmdir. */
#define FSR_UNLINK_BY_HANDLE 2u

typedef struct fsr_request {
	uint32_t version, op, length, flags;
	uint64_t obj, value, target, expected;
	char name[ZFS_FSKIT_NAME_SIZE], other[ZFS_FSKIT_NAME_SIZE];
} fsr_request_t;

typedef struct fsr_reply {
	uint32_t version, error;
	/* RECLAIM sets value[0] to 1 only on a preflight error which
	 * leaves the same handle usable. A lost reply never permits reuse. */
	uint64_t value[4];
	zfs_item_attrs_t attr;
	/* LOOKUP and RENAME also return the stored name here. */
	zfs_dirent_t dirent;
} fsr_reply_t;

bool fsr_name_matches(const char *, const char *);
int fsr_address(struct sockaddr_un *);
int fsr_server_address(struct sockaddr_un *, bool *);
int fsr_check_peer(int);
int fsr_set_volume_timeouts(int);
int fsr_send(int, const void *, size_t);
int fsr_send_frame(int, const void *, size_t, const void *, size_t);
int fsr_recv(int, void *, size_t);

/* READDIR_BATCH keeps the unpacked capacity in request.length. A successful
 * reply reports the packed byte length and entry count in value[0] and [1].
 * Both peers use their existing entry buffer for the packed payload. */
int fsr_readdir_pack(const fsr_request_t *, fsr_reply_t *,
    zfs_readdir_entry_t *, size_t);
int fsr_readdir_check_reply(const fsr_request_t *, const fsr_reply_t *);
int fsr_readdir_unpack(const fsr_request_t *, const fsr_reply_t *,
    zfs_readdir_entry_t *);
#endif
