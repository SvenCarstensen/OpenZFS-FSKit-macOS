// SPDX-License-Identifier: CDDL-1.0
#pragma once

#include <AppleArchive/AppleArchive.h>
#include <errno.h>
#include <stddef.h>
#include <string.h>

/* Apple Archive's public C API exposes ACL blobs outside its Swift overlay. */
static inline int
fskit_archive_acl_matches(const char *dir, const char *path,
    const uint8_t *bytes, size_t length)
{
	AAEntryACLBlob acl = AAEntryACLBlobCreateWithPath(dir, path, 0);
	if (acl == NULL)
		return (0);
	const uint8_t *actual = AAEntryACLBlobGetEncodedData(acl);
	int matched = AAEntryACLBlobGetEncodedSize(acl) == length &&
	    actual != NULL && memcmp(actual, bytes, length) == 0;
	AAEntryACLBlobDestroy(acl);
	return (matched);
}

static inline int
fskit_archive_apply_acl(const char *dir, const char *path,
    const uint8_t *bytes, size_t length)
{
	/* Additional names already share the ACL after the first replay. */
	if (fskit_archive_acl_matches(dir, path, bytes, length))
		return (0);
	AAEntryACLBlob acl = AAEntryACLBlobCreateWithEncodedData(bytes, length);
	if (acl == NULL)
		return (EINVAL);
	errno = 0;
	int status = AAEntryACLBlobApplyToPath(acl, dir, path,
	    AA_FLAG_REPLACE_ATTRIBUTES);
	int error = errno;
	AAEntryACLBlobDestroy(acl);
	if (status != 0)
		return (error != 0 ? error : EIO);
	return (fskit_archive_acl_matches(dir, path, bytes, length) ? 0 :
	    EIO);
}
