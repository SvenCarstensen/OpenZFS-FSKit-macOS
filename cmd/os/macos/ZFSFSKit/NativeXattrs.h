// SPDX-License-Identifier: CDDL-1.0
#pragma once

#include <stddef.h>

/* The mounted volume and the copy preflight use the same list. */
static inline const char * _Nullable
fskit_native_xattr_name(size_t index)
{
	static const char *const names[] = {
		"com.apple.FinderInfo",
		"com.apple.ResourceFork",
		"com.apple.metadata:_kMDItemUserTags",
		"com.apple.metadata:kMDItemFinderComment",
		"com.apple.metadata:kMDItemWhereFroms",
		"com.apple.metadata:kMDItemDownloadedDate",
		"com.apple.metadata:kMDItemTextContentLanguage",
		"com.apple.metadata:kMDItemKeywords",
		"com.apple.metadata:kMDItemIsScreenCapture",
		"com.apple.metadata:kMDItemScreenCaptureType",
		"com.apple.metadata:kMDItemScreenCaptureGlobalRect",
		"com.apple.TextEncoding",
		"com.apple.lastuseddate#PS",
		"com.apple.quarantine",
		"com.apple.provenance"
	};
	return (index < sizeof (names) / sizeof (names[0]) ? names[index] : NULL);
}
