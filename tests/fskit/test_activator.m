// SPDX-License-Identifier: CDDL-1.0

#import <CoreServices/CoreServices.h>
#import <FSKit/FSKit.h>
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>
#include "fskit_client.h"

static const char fixture_path[] = "/Volumes/Synthetic Pool";
static struct statfs fixture_mount;
static bool mount_present;
static int mount_table_error;
static const struct statfs *statfs_after_unmount;
static const struct statfs *next_statfs;
static int unmount_error;
static unsigned unmount_requests;
static int external_probe_error;
static unsigned external_probes;
static bool external_read_only;
static NSArray<NSDictionary *> *finder_entries;
static unsigned finder_list_requests;
static unsigned finder_insert_requests;
static unsigned finder_refresh_requests;
static unsigned finder_remove_requests;
static UInt32 finder_seed = 1;
static UInt32 finder_next_id = 1;
static bool finder_list_available = true;
static bool finder_list_changed;
static bool finder_snapshot_fails;
static bool finder_insert_fails;
static bool finder_insert_duplicates;
static NSString *finder_prior_label;
static bool finder_remove_fails;
static void (^finder_after_insert)(NSDictionary *item);

static int
mock_getmntinfo(struct statfs **entries, int flags)
{
	assert(flags == MNT_NOWAIT);
	if (mount_table_error != 0) {
		*entries = NULL;
		errno = mount_table_error;
		return (0);
	}
	*entries = malloc(sizeof (**entries));
	assert(*entries != NULL);
	**entries = mount_present ? fixture_mount : (struct statfs){ .f_flags = MNT_ROOTFS };
	return (1);
}

static int
mock_statfs(const char *path, struct statfs *entry)
{
	assert(strcmp(path, fixture_path) == 0);
	*entry = next_statfs != NULL ? *next_statfs : fixture_mount;
	next_statfs = NULL;
	return (0);
}

static int
mock_unmount(const char *path, int flags)
{
	assert(strcmp(path, fixture_path) == 0);
	assert(flags == (MNT_NOFOLLOW | MNT_NOBLOCK));
	unmount_requests++;
	next_statfs = statfs_after_unmount;
	if (unmount_error == 0)
		mount_present = false;
	errno = unmount_error;
	return (unmount_error == 0 ? 0 : -1);
}

static int
mock_probe_access(const char *pool, uint64_t *guid, bool *readOnly)
{
	assert(strcmp(pool, "Pool") == 0);
	external_probes++;
	*guid = 123;
	*readOnly = external_read_only;
	return (external_probe_error);
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static LSSharedFileListRef
mock_list_create(CFAllocatorRef allocator, CFStringRef type, CFTypeRef options)
{
	assert(allocator == NULL && options == NULL && type == kLSSharedFileListFavoriteVolumes);
	finder_list_requests++;
	return (finder_list_available ? (LSSharedFileListRef)CFRetain(CFSTR("test list")) : NULL);
}

static CFArrayRef
mock_list_snapshot(LSSharedFileListRef list, UInt32 *seed)
{
	assert(list != NULL);
	*seed = finder_seed;
	return (!finder_snapshot_fails ? (CFArrayRef)CFBridgingRetain(finder_entries) : NULL);
}

static UInt32
mock_list_seed(LSSharedFileListRef list)
{
	assert(list != NULL);
	return (finder_seed + (finder_list_changed ? 1 : 0));
}

static UInt32
mock_item_id(LSSharedFileListItemRef item)
{
	NSDictionary *entry = (__bridge NSDictionary *)item;
	return ([entry[@"id"] unsignedIntValue]);
}

static CFStringRef
mock_item_name(LSSharedFileListItemRef item)
{
	NSDictionary *entry = (__bridge NSDictionary *)item;
	return ((CFStringRef)CFBridgingRetain(entry[@"name"]));
}

static CFURLRef
mock_item_url(LSSharedFileListItemRef item, LSSharedFileListResolutionFlags flags, CFErrorRef *error)
{
	assert(flags == (kLSSharedFileListNoUserInteraction | kLSSharedFileListDoNotMountVolumes));
	assert(error == NULL);
	NSDictionary *entry = (__bridge NSDictionary *)item;
	return ((CFURLRef)CFBridgingRetain(entry[@"url"]));
}

static CFTypeRef
mock_item_property(LSSharedFileListItemRef item, CFStringRef property)
{
	assert(CFEqual(property, kLSSharedFileListItemHidden));
	NSDictionary *entry = (__bridge NSDictionary *)item;
	return (CFBridgingRetain(entry[@"hidden"]));
}

static IconRef
mock_item_icon(LSSharedFileListItemRef item)
{
	assert([finder_entries indexOfObjectIdenticalTo:(__bridge NSDictionary *)item] != NSNotFound);
	return (NULL);
}

static LSSharedFileListItemRef
mock_list_insert(LSSharedFileListRef list, LSSharedFileListItemRef after, CFStringRef name,
    IconRef icon, CFURLRef url, CFDictionaryRef properties, CFArrayRef clear)
{
	assert(list != NULL);
	assert(icon == NULL && properties == NULL && clear == NULL);
	assert(CFEqual(name, CFSTR("Pool")));
	NSURL *target = (__bridge NSURL *)url;
	assert(strcmp(target.fileSystemRepresentation, fixture_path) == 0 && target.hasDirectoryPath);
	finder_insert_requests++;
	if (finder_insert_fails)
		return (NULL);
	NSDictionary *added = @{@"name": (__bridge NSString *)name, @"url": target,
	    @"id": @(finder_next_id++)};
	for (NSUInteger i = 0; i < finder_entries.count; i++) {
		NSDictionary *entry = finder_entries[i];
		NSURL *previous = entry[@"url"];
		if (!previous.isFileURL || (previous.host.length != 0 &&
		    [previous.host caseInsensitiveCompare:@"localhost"] != NSOrderedSame) ||
		    ![previous.path isEqualToString:target.path])
			continue;
		assert([entry[@"name"] isEqualToString:(__bridge NSString *)name] ||
		    [entry[@"name"] isEqualToString:finder_prior_label]);
		assert(entry[@"hidden"] == nil || [entry[@"hidden"] isEqual:@NO]);
		assert(target != previous);
		assert(after == (i == 0 ? kLSSharedFileListItemBeforeFirst :
		    (__bridge LSSharedFileListItemRef)finder_entries[i - 1]));
		finder_refresh_requests++;
		if (!finder_insert_duplicates)
			return ((LSSharedFileListItemRef)CFBridgingRetain(entry));
		NSMutableArray *entries = [finder_entries mutableCopy];
		[entries insertObject:added atIndex:i];
		finder_entries = entries;
		finder_seed++;
		if (finder_after_insert != nil)
			finder_after_insert(added);
		return ((LSSharedFileListItemRef)CFBridgingRetain(added));
	}
	assert(after == kLSSharedFileListItemLast);
	finder_entries = [finder_entries arrayByAddingObject:added];
	finder_seed++;
	return ((LSSharedFileListItemRef)CFBridgingRetain(added));
}

static OSStatus
mock_list_remove(LSSharedFileListRef list, LSSharedFileListItemRef item)
{
	assert(list != NULL);
	NSUInteger index = [finder_entries indexOfObjectIdenticalTo:(__bridge NSDictionary *)item];
	assert(index != NSNotFound && finder_entries.count >= 2);
	finder_remove_requests++;
	if (finder_remove_fails)
		return (paramErr);
	NSMutableArray *entries = [finder_entries mutableCopy];
	[entries removeObjectAtIndex:index];
	finder_entries = entries;
	finder_seed++;
	return (noErr);
}
#pragma clang diagnostic pop

#import "VolumeLabel.h"
static NSString *fixture_volume_name = @"Pool";
#define zfs_mounted_volume_name(path, fsid) fixture_volume_name
#define ZFS_FSKIT_ACTIVATOR_TESTING
#define getmntinfo_r_np(entries, flags) mock_getmntinfo(entries, flags)
#define statfs(path, entry) mock_statfs(path, entry)
#define unmount(path, flags) mock_unmount(path, flags)
#define zfs_fskit_remote_probe_access(pool, guid, ro) mock_probe_access(pool, guid, ro)
#define LSSharedFileListCreate mock_list_create
#define LSSharedFileListCopySnapshot mock_list_snapshot
#define LSSharedFileListGetSeedValue mock_list_seed
#define LSSharedFileListItemCopyDisplayName mock_item_name
#define LSSharedFileListItemCopyResolvedURL mock_item_url
#define LSSharedFileListItemCopyProperty mock_item_property
#define LSSharedFileListItemCopyIconRef mock_item_icon
#define LSSharedFileListItemGetID mock_item_id
#define LSSharedFileListItemRemove mock_list_remove
#define LSSharedFileListInsertItemURL mock_list_insert
#include "ZFSFSKitActivator.m"
#undef LSSharedFileListInsertItemURL
#undef LSSharedFileListItemRemove
#undef LSSharedFileListItemGetID
#undef LSSharedFileListItemCopyIconRef
#undef LSSharedFileListItemCopyProperty
#undef LSSharedFileListItemCopyResolvedURL
#undef LSSharedFileListItemCopyDisplayName
#undef LSSharedFileListGetSeedValue
#undef LSSharedFileListCopySnapshot
#undef LSSharedFileListCreate
#undef zfs_fskit_remote_probe_access
#undef unmount
#undef statfs
#undef getmntinfo_r_np
#undef zfs_mounted_volume_name

@interface TestHost : ZFSHost
@property NSUInteger stopRequests;
@property NSUInteger selectionUpdates;
@property NSUInteger diskutilRequests;
@property (copy) NSString *diskutilError;
@property BOOL diskutilRemovesMount;
@end

@implementation TestHost
- (void)updateImageSelection
{
	self.selectionUpdates++;
}

- (void)stopHelperWithStatus:(NSString *)status
{
	self.stopRequests++;
	[super stopHelperWithStatus:status];
}

- (NSString *)diskutilUnmountError:(NSURL *)url
{
	assert(strcmp(url.fileSystemRepresentation, fixture_path) == 0);
	self.diskutilRequests++;
	if (self.diskutilRemovesMount)
		mount_present = false;
	return (self.diskutilError);
}
@end

static void wait_until(BOOL (^condition)(void));

static void
check_urls(void)
{
	assert([pool_in_url(resource_url(@"Test-Pool_1.2: A")) isEqualToString:@"Test-Pool_1.2: A"]);
	assert([pool_in_url([NSURL URLWithString:@"ZFS://LOCALHOST/Tank"]) isEqualToString:@"Tank"]);
	assert([pool_in_url([NSURL URLWithString:@"zfs://localhost/Tank?mount=EB8B2415-849B-4D47-91BD-0634F1F28C39"])
	    isEqualToString:@"Tank"]);
	assert(resource_url(@"1pool") == nil);
	assert(resource_url(@"mirror") == nil);
	assert(resource_url([@"x" stringByPaddingToLength:240 withString:@"z" startingAtIndex:0]) == nil);
	for (NSString *invalid in @[@"zfs://localhost", @"https://localhost/Tank", @"zfs://example.org/Tank",
	    @"zfs://localhost.evil/Tank", @"zfs://localhost:23/Tank", @"zfs://localhost:/Tank",
	    @"zfs://user@localhost/Tank", @"zfs://localhost/Tank?rw", @"zfs://localhost/Tank#part",
	    @"zfs://localhost/Tank?mount=wrong", @"zfs://localhost/Tank?mount=EB8B2415-849B-4D47-91BD-0634F1F28C39&other=1",
	    @"zfs://localhost/Tank/Snapshot", @"zfs://localhost/Tank%2fother", @"zfs://localhost/Tank%00"]) {
		assert(pool_in_url([NSURL URLWithString:invalid]) == nil);
	}
	assert(mount_path([NSURL fileURLWithPath:@"/Volumes/Synthetic Pool"]) != nil);
	assert(mount_path([NSURL fileURLWithPath:@"/Volumes"]) == nil);
	assert(mount_path([NSURL fileURLWithPath:@"/Volumes/Pool/Child"]) == nil);
	assert(mount_path([NSURL fileURLWithPath:@"/System/Library"]) == nil);
	assert(mount_path([NSURL URLWithString:@"file://elsewhere/Volumes/Pool"]) == nil);
}

static void
check_image_batches(NSArray<NSURL *> *images, NSURL *root)
{
	TestHost *host = [[TestHost alloc] init];
	[host setValue:@YES forKey:@"supported"];
	BOOL (^idle)(void) = ^BOOL {
		return ([[host valueForKey:@"state"] unsignedIntegerValue] == HostIdle);
	};
	[host addImages:@[images[0]]];
	wait_until(idle);
	assert([[host valueForKey:@"images"] isEqualToArray:@[images[0]]]);
	assert(host.selectionUpdates == 1);

	[host addImages:@[images[0], images[1]]];
	wait_until(idle);
	assert([[host valueForKey:@"images"] isEqualToArray:@[images[0]]]);
	assert(host.selectionUpdates == 1);
	[host addImages:@[images[1], images[1]]];
	wait_until(idle);
	assert(host.selectionUpdates == 1);

	[host addImages:@[images[1], images[2]]];
	wait_until(idle);
	assert([[host valueForKey:@"images"] isEqualToArray:[images subarrayWithRange:NSMakeRange(0, 3)]]);
	assert(host.selectionUpdates == 2);
	[host addImages:@[images[3], [root URLByAppendingPathComponent:@"extra.img"]]];
	wait_until(idle);
	assert([[host valueForKey:@"images"] count] == 3 && host.selectionUpdates == 2);
	[host addImages:@[images[3]]];
	wait_until(idle);
	assert([[host valueForKey:@"images"] isEqualToArray:images]);
	assert(host.selectionUpdates == 3);

	[host setState:HostMounted status:@""];
	[host clearImages:nil];
	[host addImages:@[images[0]]];
	assert([[host valueForKey:@"images"] isEqualToArray:images]);
	assert(host.selectionUpdates == 3);
	[host setState:HostIdle status:@""];
	[host clearImages:nil];
	assert([[host valueForKey:@"images"] count] == 0 && host.selectionUpdates == 4);
	[host addImages:images];
	wait_until(idle);
	assert([[host valueForKey:@"images"] isEqualToArray:images]);
}

static void
check_images(const char *parent)
{
	NSString *base = [NSString stringWithUTF8String:parent];
	NSString *template = [base stringByAppendingPathComponent:@"activator.XXXXXX"];
	char *directory = strdup(template.fileSystemRepresentation);
	assert(directory != NULL && mkdtemp(directory) == directory);
	NSURL *root = [NSURL fileURLWithFileSystemRepresentation:directory isDirectory:YES relativeToURL:nil];
	NSMutableArray<NSURL *> *images = [NSMutableArray array];
	for (int i = 0; i < 4; i++) {
		NSURL *folder = [root URLByAppendingPathComponent:[NSString stringWithFormat:@"volume %d", i]
		    isDirectory:YES];
		assert(mkdir(folder.fileSystemRepresentation, 0700) == 0);
		NSURL *url = [folder URLByAppendingPathComponent:@"pool image.img"];
		int fd = open(url.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL, 0600);
		assert(fd >= 0 && close(fd) == 0);
		[images addObject:url];
	}
	check_image_batches(images, root);
	NSArray<NSString *> *paths = nil;
	assert(validate_images(images, YES, &paths) == nil && paths.count == 4);
	assert(validate_images(images, NO, &paths) == nil && paths.count == 4);
	assert(validate_images(@[images[0]], YES, &paths) != nil);
	assert(validate_images(@[images[0], images[0], images[2], images[3]], YES, &paths) != nil);
	assert(validate_images(@[root, images[1], images[2], images[3]], YES, &paths) != nil);
	assert(validate_images(@[[root URLByAppendingPathComponent:@"missing"],
	    images[1], images[2], images[3]], YES, &paths) != nil);
	assert(chmod(images[0].fileSystemRepresentation, 0644) == 0);
	assert(validate_images(images, YES, &paths) != nil);
	assert(chmod(images[0].fileSystemRepresentation, 0400) == 0);
	assert(validate_images(images, YES, &paths) == nil);
	assert(validate_images(images, NO, &paths) != nil);
	NSURL *linkURL = [root URLByAppendingPathComponent:@"alias.img"];
	assert(symlink(images[0].fileSystemRepresentation, linkURL.fileSystemRepresentation) == 0);
	assert(validate_images(@[linkURL, images[1], images[2], images[3]], YES, &paths) != nil);
	assert(unlink(linkURL.fileSystemRepresentation) == 0);
	assert(link(images[0].fileSystemRepresentation, linkURL.fileSystemRepresentation) == 0);
	assert(validate_images(@[linkURL, images[1], images[2], images[3]], YES, &paths) != nil);
	assert(unlink(linkURL.fileSystemRepresentation) == 0);
	for (NSURL *image in images) {
		assert(unlink(image.fileSystemRepresentation) == 0);
		assert(rmdir(image.URLByDeletingLastPathComponent.fileSystemRepresentation) == 0);
	}
	assert(rmdir(directory) == 0);
	free(directory);
}

static void
check_helper(void)
{
	NSArray *paths = @[@"/disk 1", @"/disk 2", @"/disk 3", @"/disk 4"];
	assert([helper_arguments(@"Pool", paths, YES) isEqualToArray:
	    (@[@"serve-ro", @"Pool", @"/disk 1", @"/disk 2", @"/disk 3", @"/disk 4"])]);
	assert([helper_arguments(@"Pool", paths, NO).firstObject isEqualToString:@"serve"]);
	assert(setenv("ZFS_FSKIT_SOCKET", "/test-overrides-must-not-be-inherited", 1) == 0);
	assert(helper_environment()[@"ZFS_FSKIT_SOCKET"] == nil);
	assert([helper_url(NSBundle.mainBundle).path hasSuffix:
	    @"Contents/Helpers/zfs-fskit-pool.app/Contents/MacOS/zfs-fskit-pool"]);
	assert([module_id(NSBundle.mainBundle) isEqualToString:defaultModuleID]);

	NSString *expected = @"Serving zfs://localhost/Pool";
	NSMutableData *partial = [NSMutableData data];
	NSString *last = nil;
	assert(!read_helper_output(partial, [@"warning\nServing zfs://" dataUsingEncoding:NSUTF8StringEncoding],
	    expected, &last));
	assert([last isEqualToString:@"warning"]);
	assert(!read_helper_output(partial, [@"localhost/Pool" dataUsingEncoding:NSUTF8StringEncoding],
	    expected, &last));
	assert(read_helper_output(partial, [@"\n" dataUsingEncoding:NSUTF8StringEncoding], expected, &last));
	assert([last isEqualToString:expected] && partial.length == 0);
	assert(!read_helper_output(partial, [@"Serving zfs://localhost/Other\n"
	    dataUsingEncoding:NSUTF8StringEncoding], expected, &last));
	NSString *tooLong = [@"x" stringByPaddingToLength:logLimit + 10 withString:@"x" startingAtIndex:0];
	assert(!read_helper_output(partial, [tooLong dataUsingEncoding:NSUTF8StringEncoding], expected, &last));
	assert(!read_helper_output(partial, [[expected stringByAppendingString:@"\n"]
	    dataUsingEncoding:NSUTF8StringEncoding], expected, &last));
	assert(partial.length == 0);
}

static void
wait_until(BOOL (^condition)(void))
{
	NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5];
	while (!condition() && [deadline timeIntervalSinceNow] > 0)
		[[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:.01]];
	assert(condition());
}

static void
check_external_service(const char *parent)
{
	NSString *base = [NSString stringWithUTF8String:parent];
	NSString *template = [base stringByAppendingPathComponent:@"u.XXXXXX"];
	char *directory = strdup(template.fileSystemRepresentation);
	assert(directory != NULL && mkdtemp(directory) == directory);
	NSURL *root = [NSURL fileURLWithFileSystemRepresentation:directory isDirectory:YES relativeToURL:nil];
	NSURL *endpoint = [root URLByAppendingPathComponent:@"s"];
	const char *path = endpoint.fileSystemRepresentation;
	BOOL readOnly = NO;
	assert(external_service_error(endpoint, @"Pool", &readOnly) != nil && external_probes == 0);
	assert(symlink("missing", path) == 0);
	assert(verify_service_socket(endpoint) == EACCES);
	assert(unlink(path) == 0);

	/* Bind a relative name so long build paths cannot exceed sun_path. */
	struct sockaddr_un address = {.sun_family = AF_UNIX, .sun_len = sizeof (address), .sun_path = "s"};
	int cwd = open(".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
	int socketDirectory = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
	assert(cwd >= 0 && socketDirectory >= 0);
	int fd = socket(AF_UNIX, SOCK_STREAM, 0);
	assert(fd >= 0);
	assert(fchdir(socketDirectory) == 0);
	mode_t previous = umask(077);
	assert(bind(fd, (struct sockaddr *)&address, sizeof (address)) == 0);
	(void)umask(previous);
	assert(fchdir(cwd) == 0);
	assert(close(socketDirectory) == 0 && close(cwd) == 0);
	assert(verify_service_socket(endpoint) == 0);
	assert(chmod(directory, 0755) == 0);
	assert(verify_service_socket(endpoint) == EACCES);
	assert(chmod(directory, 0700) == 0);
	assert(chmod(path, 0777) == 0);
	assert(verify_service_socket(endpoint) == EACCES);
	assert(chmod(path, 0700) == 0);

	external_probe_error = ENOENT;
	assert(external_service_error(endpoint, @"Pool", &readOnly) != nil && external_probes == 1);
	external_probe_error = EPROTO;
	assert(external_service_error(endpoint, @"Pool", &readOnly) != nil && external_probes == 2);
	external_probe_error = 0;
	assert(external_service_error(endpoint, @"Pool", &readOnly) == nil && !readOnly);
	readOnly = YES;
	assert(external_service_error(endpoint, @"Pool", &readOnly) == nil && readOnly);
	readOnly = NO;
	external_read_only = true;
	assert(external_service_error(endpoint, @"Pool", &readOnly) == nil && readOnly);

	assert(close(fd) == 0);
	assert(unlink(path) == 0);
	assert(rmdir(directory) == 0);
	free(directory);
}

static void
check_mount_lifecycle(void)
{
	strlcpy(fixture_mount.f_mntonname, fixture_path, sizeof (fixture_mount.f_mntonname));
	strlcpy(fixture_mount.f_mntfromname, "zfs://localhost/Pool", sizeof (fixture_mount.f_mntfromname));
	strlcpy(fixture_mount.f_fstypename, "zfs", sizeof (fixture_mount.f_fstypename));
	fixture_mount.f_fsid.val[0] = 123;
	assert(!is_pool_mount(&fixture_mount, @"Pool"));
	fixture_mount.f_flags_ext = MNT_EXT_FSKIT;
	assert(is_pool_mount(&fixture_mount, @"Pool") && !is_pool_mount(&fixture_mount, @"Other"));
	struct statfs device = fixture_mount;
	strlcpy(device.f_mntfromname, "/dev/disk1", sizeof (device.f_mntfromname));
	assert(!is_pool_mount(&device, @"Pool"));

	TestHost *host = [[TestHost alloc] init];
	NSURL *url = [NSURL fileURLWithPath:@(fixture_path)];
	[host setValue:@"Pool" forKey:@"pool"];
	[host setState:HostMounting status:@""];
	assert([host applicationShouldTerminate:(id)host] == NSTerminateCancel);
	assert(host.stopRequests == 0);
	[host mountCompleted:url error:nil];
	assert(![[host valueForKey:@"hasMountID"] boolValue] && finder_list_requests == 0);
	mount_present = true;
	[host refreshMount:nil];
	assert([[host valueForKey:@"hasMountID"] boolValue]);
	assert(finder_list_requests == 1 && finder_insert_requests == 1);
	[host refreshMount:nil];
	assert(finder_list_requests == 1);
	assert(host.stopRequests == 0);
	unmount_error = EBUSY;
	[host unmount:nil];
	wait_until(^BOOL { return ([[host valueForKey:@"state"] unsignedIntegerValue] == HostMounted); });
	assert(unmount_requests == 1 && host.diskutilRequests == 0 && host.stopRequests == 0);
	unmount_error = 0;
	[host unmount:nil];
	wait_until(^BOOL { return (host.stopRequests == 1); });
	assert(unmount_requests == 2);

	[host setState:HostMounting status:@""];
	[host mountCompleted:[NSURL fileURLWithPath:@"/System/Library"] error:nil];
	assert(![[host valueForKey:@"hasMountID"] boolValue]);
	assert([host applicationShouldTerminate:(id)host] == NSTerminateCancel);
	assert(host.stopRequests == 1);
	[host setState:HostMounting status:@""];
	[host mountCompleted:nil error:[NSError errorWithDomain:NSPOSIXErrorDomain code:EPERM userInfo:nil]];
	assert(host.stopRequests == 2);
	assert(finder_list_requests == 1);

	[host setValue:@"Pool" forKey:@"pool"];
	[host setValue:@YES forKey:@"externalSession"];
	[host setState:HostMounting status:@""];
	mount_present = true;
	[host mountCompleted:url error:[NSError errorWithDomain:NSPOSIXErrorDomain code:EPERM userInfo:nil]];
	assert([[host valueForKey:@"hasMountID"] boolValue] && finder_list_requests == 1);
	mount_present = false;
	[host refreshMount:nil];

	/* Confirmed mounts, rejected mounts and external unmounts only change
	 * host state when the service belongs to somebody else. */
	[host setValue:@"Pool" forKey:@"pool"];
	[host setValue:@YES forKey:@"externalSession"];
	[host setState:HostMounting status:@""];
	mount_present = true;
	[host mountCompleted:url error:nil];
	assert([[host valueForKey:@"hasMountID"] boolValue]);
	assert([host applicationShouldTerminate:(id)host] == NSTerminateLater);
	wait_until(^BOOL { return ([[host valueForKey:@"state"] unsignedIntegerValue] == HostIdle); });
	assert(unmount_requests == 3 && host.stopRequests == 2);
	assert(![[host valueForKey:@"externalSession"] boolValue]);

	[host setValue:@"Pool" forKey:@"pool"];
	[host setValue:@YES forKey:@"externalSession"];
	[host setState:HostMounting status:@""];
	mount_present = true;
	[host mountCompleted:url error:nil];
	fixture_mount.f_fsid.val[0]++;
	[host refreshMount:nil];
	assert([[host valueForKey:@"state"] unsignedIntegerValue] == HostIdle);
	assert(unmount_requests == 3 && host.stopRequests == 2);

	[host setValue:@YES forKey:@"externalSession"];
	[host setState:HostMounting status:@""];
	[host mountCompleted:nil error:[NSError errorWithDomain:NSPOSIXErrorDomain code:EBUSY userInfo:nil]];
	assert(host.stopRequests == 2);
	assert(![[host valueForKey:@"externalSession"] boolValue]);
}

static void
check_unmount_fallback(void)
{
	TestHost *host = [[TestHost alloc] init];
	NSURL *url = [NSURL fileURLWithPath:@(fixture_path)];
	mount_present = true;
	[host setValue:@"Pool" forKey:@"pool"];
	[host setState:HostMounting status:@""];
	[host mountCompleted:url error:nil];
	assert([[host valueForKey:@"hasMountID"] boolValue]);
	BOOL (^mounted)(void) = ^BOOL {
		return ([[host valueForKey:@"state"] unsignedIntegerValue] == HostMounted);
	};

	unmount_error = EPERM;
	host.diskutilError = @"Simulated diskutil failure.";
	[host unmount:nil];
	wait_until(mounted);
	assert(host.diskutilRequests == 1 && host.stopRequests == 0);

	/* A successful command is insufficient while the original FSID remains. */
	host.diskutilError = nil;
	[host unmount:nil];
	wait_until(mounted);
	assert(host.diskutilRequests == 2 && host.stopRequests == 0);

	/* Changes after unmount(2) fails must prevent the path-based attempt. */
	struct statfs changed[] = { fixture_mount, fixture_mount, fixture_mount, fixture_mount };
	changed[0].f_fsid.val[1]++;
	strlcpy(changed[1].f_mntfromname, "zfs://localhost/%50ool", sizeof (changed[1].f_mntfromname));
	changed[2].f_flags_ext = 0;
	strlcpy(changed[3].f_mntonname, "/Volumes/Other", sizeof (changed[3].f_mntonname));
	for (size_t i = 0; i < sizeof (changed) / sizeof (changed[0]); i++) {
		statfs_after_unmount = &changed[i];
		[host unmount:nil];
		wait_until(mounted);
		assert(host.diskutilRequests == 2 && host.stopRequests == 0);
	}
	statfs_after_unmount = NULL;

	/* A failed mount-table query never proves the FSID disappeared. */
	struct statfs found;
	mount_table_error = ENOENT;
	assert(find_mount(url, @"Pool", &fixture_mount.f_fsid, &found) == EIO);
	mount_table_error = 0;

	unmount_error = EACCES;
	host.diskutilRemovesMount = YES;
	[host unmount:nil];
	wait_until(^BOOL { return (host.stopRequests == 1); });
	assert(host.diskutilRequests == 3 && !mount_present);
}

static void
check_mount_cli_output(NSURL *url, NSString *pool)
{
	int output[2];
	assert(fflush(stdout) == 0 && pipe(output) == 0);
	int saved = dup(STDOUT_FILENO);
	assert(saved >= 0 && dup2(output[1], STDOUT_FILENO) == STDOUT_FILENO);
	assert(close(output[1]) == 0);
	assert(complete_mount_cli(url, nil, pool) == 0);
	assert(fflush(stdout) == 0 && dup2(saved, STDOUT_FILENO) == STDOUT_FILENO);
	assert(close(saved) == 0);
	char bytes[sizeof (fixture_path) + 1] = {0};
	assert(read(output[0], bytes, sizeof (bytes)) == sizeof (fixture_path));
	assert(close(output[0]) == 0);
	assert(strcmp(bytes, [@(fixture_path) stringByAppendingString:@"\n"].UTF8String) == 0);
}

static void
check_finder_locations(void)
{
	NSURL *url = [NSURL fileURLWithPath:@(fixture_path) isDirectory:YES];
	finder_list_requests = 0;
	finder_insert_requests = 0;
	finder_refresh_requests = 0;
	finder_entries = @[];
	check_mount_cli_output(url, @"Pool");
	assert(finder_list_requests == 0);
	mount_present = true;
	check_mount_cli_output(url, @"Other");
	assert(finder_list_requests == 0);

	/* An unresolved volume with another name does not prevent an insertion. */
	NSDictionary *unrelated = @{@"name": @"Unrelated"};
	finder_entries = @[unrelated];
	check_mount_cli_output(url, @"Pool");
	assert(finder_insert_requests == 1 && finder_refresh_requests == 0 && finder_entries.count == 2);
	NSArray *original = finder_entries;
	check_mount_cli_output(url, @"Pool");
	assert(finder_insert_requests == 2 && finder_refresh_requests == 1 && finder_entries == original);

	/* Refresh a first-position localhost entry with an explicit visible flag. */
	NSDictionary *matching = @{@"name": @"Pool", @"url": url};
	finder_entries = @[@{@"name": @"Pool",
	    @"url": [NSURL URLWithString:@"file://localhost/Volumes/Synthetic%20Pool/"],
	    @"hidden": @NO}, unrelated];
	original = finder_entries;
	check_mount_cli_output(url, @"Pool");
	assert(finder_insert_requests == 3 && finder_refresh_requests == 2 && finder_entries == original);

	/* Preserve different labels, paths, hidden entries and ambiguous matches. */
	NSArray *protected = @[
	    @[@{@"name": @"Existing label", @"url": url}],
	    @[@{@"name": @"Pool", @"url": [NSURL fileURLWithPath:@"/Volumes/Other"]}],
	    @[@{@"name": @"Pool", @"url": [NSURL fileURLWithPath:@"/Volumes/synthetic pool"]}],
	    @[@{@"name": @"Pool", @"url": [NSURL URLWithString:@"file://elsewhere/Volumes/Synthetic%20Pool/"]}],
	    @[@{@"name": @"Remote", @"url": [NSURL URLWithString:@"file://elsewhere/Volumes/Synthetic%20Pool/"]}],
	    @[@{@"name": @"POOL", @"url": url}],
	    @[@{@"name": @"Pool"}],
	    @[@{@"name": @"Pool", @"url": url, @"hidden": @YES}],
	    @[@{@"name": @"Pool", @"url": url, @"hidden": @"unknown"}],
	    @[matching, matching],
	    @[matching, @{@"name": @"Existing label", @"url": url}],
	];
	for (NSArray *items in protected) {
		finder_entries = items;
		check_mount_cli_output(url, @"Pool");
		assert(finder_insert_requests == 3 && finder_entries == items);
	}

	finder_entries = @[matching];
	original = finder_entries;
	struct statfs replaced = fixture_mount;
	replaced.f_fsid.val[1]++;
	next_statfs = &replaced;
	check_mount_cli_output(url, @"Pool");
	assert(finder_insert_requests == 3 && finder_entries == original);
	finder_list_changed = true;
	check_mount_cli_output(url, @"Pool");
	assert(finder_insert_requests == 3 && finder_entries == original);
	finder_list_changed = false;

	finder_entries = nil;
	check_mount_cli_output(url, @"Pool");
	assert(finder_insert_requests == 3);
	finder_entries = @[];
	finder_list_available = false;
	check_mount_cli_output(url, @"Pool");
	assert(finder_insert_requests == 3);
	finder_list_available = true;
	finder_insert_fails = true;
	check_mount_cli_output(url, @"Pool");
	assert(finder_insert_requests == 4 && finder_entries.count == 0);
	finder_entries = original;
	check_mount_cli_output(url, @"Pool");
	assert(finder_insert_requests == 5 && finder_refresh_requests == 2 && finder_entries == original);
	finder_insert_fails = false;
}

static void
check_refresh_finder_cli(void)
{
	NSURL *url = [NSURL fileURLWithPath:@(fixture_path) isDirectory:YES];
	finder_entries = @[@{@"name": @"Pool", @"url": url}];
	mount_present = true;
	struct statfs original = fixture_mount;
	unsigned changes = finder_insert_requests;
	assert(refresh_finder_cli("Pool", fixture_path) == 0);
	changes++;
	assert(finder_insert_requests == changes && finder_entries.count == 1);

	assert(refresh_finder_cli("Pool", "/Volumes/Synthetic Pool/") == 1);
	assert(refresh_finder_cli("Pool", "/Volumes/../Volumes/Synthetic Pool") == 1);
	assert(refresh_finder_cli("Pool", "Volumes/Synthetic Pool") == 1);
	assert(refresh_finder_cli("Pool", "/tmp/Synthetic Pool") == 1);
	assert(refresh_finder_cli("Pool", "/Volumes/Other") == 1);
	assert(refresh_finder_cli("Other", fixture_path) == 1);
	assert(refresh_finder_cli("Invalid/Pool", fixture_path) == 1);
	assert(finder_insert_requests == changes);

	strlcpy(fixture_mount.f_mntfromname, "zfs://localhost/%50ool", sizeof (fixture_mount.f_mntfromname));
	assert(refresh_finder_cli("Pool", fixture_path) == 1);
	assert(finder_insert_requests == changes);
	strlcpy(fixture_mount.f_mntfromname, "zfs://localhost/Pool?mount=EB8B2415-849B-4D47-91BD-0634F1F28C39",
	    sizeof (fixture_mount.f_mntfromname));
	assert(refresh_finder_cli("Pool", fixture_path) == 0);
	changes++;
	assert(finder_insert_requests == changes && finder_entries.count == 1);
	strlcpy(fixture_mount.f_mntfromname, "Pool", sizeof (fixture_mount.f_mntfromname));
	assert(refresh_finder_cli("Pool", fixture_path) == 0);
	changes++;
	assert(finder_insert_requests == changes);
	fixture_mount.f_flags_ext = 0;
	assert(refresh_finder_cli("Pool", fixture_path) == 1);
	fixture_mount = original;

	struct statfs replaced = original;
	replaced.f_fsid.val[1]++;
	next_statfs = &replaced;
	assert(refresh_finder_cli("Pool", fixture_path) == 1);
	strlcpy(replaced.f_mntfromname, "zfs://localhost/Other", sizeof (replaced.f_mntfromname));
	replaced.f_fsid = original.f_fsid;
	next_statfs = &replaced;
	assert(refresh_finder_cli("Pool", fixture_path) == 1);
	assert(finder_insert_requests == changes);
}

static void
check_finder_duplicate_refresh(void)
{
	NSURL *url = [NSURL fileURLWithPath:@(fixture_path) isDirectory:YES];
	NSDictionary *first = @{@"id": @1001, @"name": @"Unrelated"};
	NSDictionary *old = @{@"id": @1002, @"name": @"Pool", @"url": url};
	NSDictionary *last = @{@"id": @1003, @"name": @"Another"};
	NSArray *original = @[first, old, last];
	finder_entries = original;
	mount_present = true;
	struct statfs mounted = fixture_mount;
	unsigned removed = finder_remove_requests;

	/* macOS 27 can return a new ID at the same path on every refresh. */
	finder_insert_duplicates = true;
	assert(refresh_finder_cli("Pool", fixture_path) == 0);
	removed++;
	assert(finder_remove_requests == removed && finder_entries.count == original.count);
	assert(finder_entries[0] == first && finder_entries[2] == last);
	NSDictionary *replacement = finder_entries[1];
	assert(![replacement[@"id"] isEqual:old[@"id"]] && [replacement[@"url"] isEqual:url]);
	assert(refresh_finder_cli("Pool", fixture_path) == 0);
	removed++;
	assert(finder_remove_requests == removed && finder_entries.count == original.count);
	assert(finder_entries[0] == first && finder_entries[2] == last &&
	    ![finder_entries[1][@"id"] isEqual:replacement[@"id"]]);

	finder_entries = original;
	finder_insert_fails = true;
	assert(!add_finder_volume(url, @"Pool", &mounted));
	assert(finder_remove_requests == removed && finder_entries == original);
	finder_insert_fails = false;

	NSArray *races = @[
	    ^(NSDictionary *item) {
		    (void)item;
		    finder_entries = original;
		    finder_seed++;
	    },
	    ^(NSDictionary *item) {
		    NSDictionary *third = @{@"id": @1004, @"name": @"Pool", @"url": item[@"url"]};
		    finder_entries = [finder_entries arrayByAddingObject:third];
		    finder_seed++;
	    },
	    ^(NSDictionary *item) {
		    NSDictionary *hidden = @{@"id": item[@"id"], @"name": @"Pool",
		        @"url": item[@"url"], @"hidden": @YES};
		    finder_entries = @[first, hidden, old, last];
		    finder_seed++;
	    },
	    ^(NSDictionary *item) {
		    NSDictionary *unresolved = @{@"id": item[@"id"], @"name": @"Pool"};
		    finder_entries = @[first, unresolved, old, last];
		    finder_seed++;
	    },
	    ^(NSDictionary *item) {
		    finder_entries = @[last, item, old, first];
		    finder_seed++;
	    },
	    ^(NSDictionary *item) {
		    (void)item;
		    finder_list_changed = true;
	    },
	    ^(NSDictionary *item) {
		    (void)item;
		    finder_snapshot_fails = true;
	    },
	    ^(NSDictionary *item) {
		    (void)item;
		    fixture_mount.f_fsid.val[1]++;
	    },
	];
	for (void (^interfere)(NSDictionary *) in races) {
		finder_entries = original;
		finder_after_insert = interfere;
		assert(!add_finder_volume(url, @"Pool", &mounted));
		assert(finder_remove_requests == removed &&
		    [finder_entries indexOfObjectIdenticalTo:old] != NSNotFound);
		finder_list_changed = false;
		finder_snapshot_fails = false;
		fixture_mount = mounted;
	}
	finder_after_insert = nil;

	finder_entries = original;
	finder_remove_fails = true;
	assert(!add_finder_volume(url, @"Pool", &mounted));
	assert(finder_remove_requests == removed + 1 &&
	    [finder_entries indexOfObjectIdenticalTo:old] != NSNotFound);
	finder_remove_fails = false;
	finder_insert_duplicates = false;
}

/* After a pool rename the bookmark resolves to the new mount, but retains
 * the old display name. Only a previously verified item can be retitled. */
static void
check_renamed_finder_location(void)
{
	NSURL *url = [NSURL fileURLWithPath:@(fixture_path) isDirectory:YES];
	NSString *key = [@"FSKitFinderTest." stringByAppendingString:NSUUID.UUID.UUIDString];
	NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
	NSDictionary *before = @{@"id":@901, @"name":@"Unrelated"};
	NSDictionary *old = @{@"id":@902, @"name":@"OldPool", @"url":url};
	NSDictionary *after = @{@"id":@903, @"name":@"Another"};
	NSArray *original = @[before, old, after];
	struct statfs mounted = fixture_mount;
	mount_present = true;
	finder_entries = original;
	finder_insert_duplicates = true;
	finder_prior_label = @"OldPool";
	@try {
		/* Failure to read the live volume name cannot change the sidebar. */
		fixture_volume_name = nil;
		assert(!add_finder_volume_with_history(url, @"Pool", &mounted, key));
		assert(finder_entries == original);
		fixture_volume_name = @"Pool";
		/* No history, another item ID, and a user-hidden bookmark must survive. */
		assert(!add_finder_volume_with_history(url, @"Pool", &mounted, key));
		[defaults setObject:@{@"label":@"OldPool", @"itemID":@904} forKey:key];
		assert(!add_finder_volume_with_history(url, @"Pool", &mounted, key));
		assert(finder_entries == original);
		[defaults setObject:@{@"label":@"OldPool", @"itemID":@902} forKey:key];
		finder_entries = @[before, @{@"id":@902, @"name":@"OldPool", @"url":url, @"hidden":@YES}, after];
		assert(!add_finder_volume_with_history(url, @"Pool", &mounted, key));
		assert(finder_entries.count == 3);

		finder_entries = original;
		finder_remove_fails = true;
		assert(!add_finder_volume_with_history(url, @"Pool", &mounted, key));
		assert(finder_entries.count == 4 && [[defaults dictionaryForKey:key][@"itemID"] unsignedIntValue] == 902);
		finder_remove_fails = false;
		/* Finish without inserting a third entry. */
		unsigned inserted = finder_insert_requests;
		assert(add_finder_volume_with_history(url, @"Pool", &mounted, key));
		assert(finder_entries.count == 3 && finder_entries[0] == before && finder_entries[2] == after);
		assert([finder_entries[1][@"name"] isEqualToString:@"Pool"] && finder_insert_requests == inserted);
		assert([[defaults dictionaryForKey:key][@"itemID"] isEqual:finder_entries[1][@"id"]]);
		assert([[defaults dictionaryForKey:key][@"label"] isEqual:@"Pool"]);
	} @finally {
		[defaults removeObjectForKey:key];
		finder_remove_fails = false;
		finder_insert_duplicates = false;
		finder_prior_label = nil;
	}
}

int
main(int argc, char **argv)
{
	@autoreleasepool {
		(void)mount_cli;
		(void)list_cli;
		assert(argc == 2);
		check_urls();
		check_images(argv[1]);
		check_helper();
		check_external_service(argv[1]);
		finder_entries = @[];
		check_mount_lifecycle();
		check_unmount_fallback();
		check_finder_locations();
		check_refresh_finder_cli();
		check_finder_duplicate_refresh();
		check_renamed_finder_location();
		puts("FSKit activator validation, mocked mount lifecycle and Finder locations passed");
		return (0);
	}
}
