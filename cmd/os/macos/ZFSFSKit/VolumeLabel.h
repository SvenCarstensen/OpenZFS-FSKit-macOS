/* SPDX-License-Identifier: CDDL-1.0 */
#pragma once
#import <Foundation/Foundation.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

/* The per-user label belongs to the mounted FSKit volume. A Finder request
 * can never change a pool name, select a device or authorize an import. */
static inline BOOL
zfs_valid_volume_label(NSString *value)
{
	if (![value isKindOfClass:NSString.class] || !value.length ||
	    [value lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 255 ||
	    [value hasPrefix:@"."] ||
	    ![value isEqual:[value stringByTrimmingCharactersInSet:
	    NSCharacterSet.whitespaceAndNewlineCharacterSet]])
		return (NO);
	return ([value rangeOfCharacterFromSet:
	    [NSCharacterSet characterSetWithCharactersInString:@"/:"]].location == NSNotFound &&
	    [value rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location == NSNotFound &&
	    [value rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location == NSNotFound);
}

static inline NSURL *
zfs_volume_label_url(uint64_t guid)
{
	if (!guid || !geteuid() || geteuid() != getuid())
		return (nil);
#ifdef FSKIT_APP_GROUP
	NSURL *group = [NSFileManager.defaultManager
	    containerURLForSecurityApplicationGroupIdentifier:@FSKIT_APP_GROUP];
	NSURL *dir = [group URLByAppendingPathComponent:@"zfs" isDirectory:YES];
#elif defined(ZFS_FSKIT_NO_EXTENSION_MAIN)
	NSString *test = NSProcessInfo.processInfo.environment[@"ZFS_FSKIT_TEST_LABELS"];
	NSURL *dir = test.length ? [NSURL fileURLWithPath:test isDirectory:YES] : nil;
#else
	NSURL *dir = nil;
#endif
	struct stat st;
	if (dir == nil || lstat(dir.fileSystemRepresentation, &st) ||
	    !S_ISDIR(st.st_mode) || st.st_uid != geteuid() || (st.st_mode & 077))
		return (nil);
	NSString *file = [NSString stringWithFormat:@"label-%llu.json", guid];
	return ([dir URLByAppendingPathComponent:file isDirectory:NO]);
}

static inline NSDictionary *
zfs_volume_label(NSString *pool, uint64_t guid)
{
	NSURL *url = zfs_volume_label_url(guid);
	if (!url)
		return (nil);
	int fd = open(url.fileSystemRepresentation, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
	if (fd < 0)
		return (nil);
	struct stat st;
	char bytes[2048];
	ssize_t n = -1;
	if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_uid == geteuid() &&
	    st.st_nlink == 1 && st.st_size > 0 && st.st_size <= (off_t)sizeof (bytes))
		n = read(fd, bytes, sizeof (bytes));
	close(fd);
	if (n < 1 || n != st.st_size)
		return (nil);
	NSData *data = [NSData dataWithBytes:bytes length:(NSUInteger)n];
	NSDictionary *value = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
	if (![value isKindOfClass:NSDictionary.class] || ![pool isEqual:value[@"pool"]] ||
	    !zfs_valid_volume_label(value[@"name"]) || ![value[@"change"] isKindOfClass:NSString.class] ||
	    ![[NSUUID alloc] initWithUUIDString:value[@"change"]])
		return (nil);
	return (value);
}
