// SPDX-License-Identifier: CDDL-1.0
#pragma once

#import <Foundation/Foundation.h>

/* Preserve the plain resource URL for manually served pools. Managed mounts
 * carry an attempt ID that is also visible in the kernel mount source. */
static inline BOOL
zfs_mount_url_query_valid(NSURLComponents *parts)
{
	if (parts == nil || parts.fragment != nil)
		return (NO);
	NSString *query = parts.percentEncodedQuery;
	if (query == nil)
		return (YES);
	NSString *prefix = @"mount=";
	if (![query hasPrefix:prefix])
		return (NO);
	NSString *value = [query substringFromIndex:prefix.length];
	NSUUID *attempt = [[NSUUID alloc] initWithUUIDString:value];
	return ([attempt.UUIDString isEqualToString:value]);
}
