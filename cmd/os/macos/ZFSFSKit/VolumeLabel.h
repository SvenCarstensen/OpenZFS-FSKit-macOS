/* SPDX-License-Identifier: CDDL-1.0 */
#pragma once
#import <Foundation/Foundation.h>
#include <fcntl.h>
#include <stddef.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/mount.h>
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

/* Disk Arbitration can retain the original mount point while FSKit reports
 * a new volume name. Read the name from the verified mount itself. */
static inline NSString *
zfs_mounted_volume_name(const char *path, fsid_t expected)
{
	int fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY);
	if (fd < 0)
		return (nil);
	struct statfs fs;
	struct attrlist request = { .bitmapcount = ATTR_BIT_MAP_COUNT,
	    .volattr = ATTR_VOL_INFO | ATTR_VOL_NAME };
	struct {
		uint32_t size;
		attrreference_t name;
		char storage[1024];
	} result = {0};
	BOOL ok = fstatfs(fd, &fs) == 0 &&
	    memcmp(&fs.f_fsid, &expected, sizeof (expected)) == 0 &&
	    strcmp(path, fs.f_mntonname) == 0 &&
	    fgetattrlist(fd, &request, &result, sizeof (result), 0) == 0;
	close(fd);
	if (!ok || result.size > sizeof (result) ||
	    result.name.attr_dataoffset < (int32_t)sizeof (attrreference_t))
		return (nil);
	size_t offset = offsetof(typeof(result), name) + (size_t)result.name.attr_dataoffset;
	size_t length = result.name.attr_length;
	if (offset > result.size || length < 2 || length > result.size - offset)
		return (nil);
	const char *bytes = (const char *)&result + offset;
	if (bytes[length - 1] != '\0')
		return (nil);
	NSString *label = [[NSString alloc] initWithBytes:bytes length:length - 1
	    encoding:NSUTF8StringEncoding];
	return (zfs_valid_volume_label(label) ? label : nil);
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
