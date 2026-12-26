/* SPDX-License-Identifier: CDDL-1.0 */
#ifndef FSKIT_DISKS_H
#define FSKIT_DISKS_H
#include <stdbool.h>
#include <stdint.h>
#include <sys/types.h>
#include <uuid/uuid.h>

#define FSKIT_DISKS 4
typedef struct fskit_disk {
	char path[64];
	uint64_t partition;
	uint64_t parent;
	dev_t device;
	int fd;
	bool omitted;
	bool unused;
} fskit_disk_t;

typedef struct fskit_rebuild {
	unsigned int target;
	uuid_t old_uuid;
	uint64_t expected_guid;
	uint64_t minimum_bytes;
} fskit_rebuild_t;

typedef struct fskit_disk_create {
	const char *operation;
	const char *confirmed_operation;
	const char *layout;
	int minimum_members;
} fskit_disk_create_t;

const fskit_disk_create_t *fskit_disk_create_request(const char *operation,
    bool confirmed);
/* Count members (including "-"), or return zero for invalid "." padding. */
int fskit_disk_member_count(char *const *refs);
bool fskit_disk_valid_pool_name(const char *pool);
int fskit_disk_parse_selection(char *const *refs, bool read_only,
    const uuid_t absent, uuid_t *ids, unsigned int *selected);
int fskit_disk_parse_rebuild(const char *pool, char *const *extra,
    fskit_rebuild_t *rebuild);
int fskit_disk_parse_pool_guid(const char *pool, const char *value,
    uint64_t *guid);
int fskit_disk_parse_rename(const char *pool, const char *value,
    const char *new_name, uint64_t *guid);
int fskit_disk_protect_write(void);

/* Resolve UUIDs in the live IORegistry. Pad selections of fewer than four
 * members with ".". For read-only requests, one member may be omitted with
 * "-". When absent is supplied, all member UUIDs must resolve and absent
 * must not occur anywhere in the IOService plane. */
int fskit_disk_resolve(char *const *refs, bool image, bool opened,
    bool read_only, const uuid_t absent, fskit_disk_t *set);
int fskit_disk_check(const fskit_disk_t *media, int fd, bool read_only);
int fskit_disk_claim(const fskit_disk_t *);
void fskit_disk_release(void);
#endif
