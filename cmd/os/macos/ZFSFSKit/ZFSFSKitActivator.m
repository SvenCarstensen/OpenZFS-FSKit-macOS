// SPDX-License-Identifier: CDDL-1.0

#import <AppKit/AppKit.h>
#import <CoreServices/CoreServices.h>
#import <FSKit/FSKit.h>
#import <Security/SecTask.h>
#include <errno.h>
#include <os/log.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>
#include "fskit_client.h"

#ifndef FSKIT_APP_GROUP
#define FSKIT_APP_GROUP "group.org.openzfsonosx.fskit"
#endif

#import "VolumeLabel.h"
#import "MountURL.h"
#include "RuntimeProbe.h"

static NSString *const defaultModuleID = @"org.openzfsonosx.filesystems.zfs.fsext";
static NSString *const mountEntitlement = @"com.apple.developer.fskit.mount";
static NSString *const appGroup = @FSKIT_APP_GROUP;
static NSString *const extensionSettingsPath = @"System Settings → General → Login Items & Extensions → By Category → File System Extensions";
static const NSUInteger imageCount = 4;
static const NSUInteger logLimit = 4096;

static NSString *
module_id(NSBundle *bundle)
{
	NSString *identifier = bundle.bundleIdentifier;
	return (identifier != nil ? [identifier stringByAppendingString:@".fsext"] :
	    defaultModuleID);
}

static NSURL *
helper_url(NSBundle *bundle)
{
	return ([bundle.bundleURL URLByAppendingPathComponent:
	    @"Contents/Helpers/zfs-fskit-pool.app/Contents/MacOS/zfs-fskit-pool"]);
}

static BOOL
valid_pool(NSString *pool)
{
	const char *bytes = pool.UTF8String;
	NSUInteger length = [pool lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
	/* Match pool_namecheck() for names sent to the service. */
	return (bytes != NULL && length > 0 && length < 240 &&
	    ((*bytes >= 'a' && *bytes <= 'z') || (*bytes >= 'A' && *bytes <= 'Z')) &&
	    strspn(bytes, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
	    "0123456789-_.: ") == length &&
	    ![@[@"mirror", @"raidz", @"draid"] containsObject:pool]);
}

static NSString *
pool_in_url(NSURL *url)
{
	if (url == nil || [url.absoluteString rangeOfString:@"zfs://localhost/"
	    options:NSAnchoredSearch | NSCaseInsensitiveSearch].location != 0)
		return (nil);
	NSURLComponents *parts = [NSURLComponents componentsWithURL:url
	    resolvingAgainstBaseURL:NO];
	if (!zfs_mount_url_query_valid(parts) || ![parts.path hasPrefix:@"/"])
		return (nil);
	NSString *pool = [parts.path substringFromIndex:1];
	return (valid_pool(pool) ? pool : nil);
}

static NSURL *
resource_url(NSString *pool)
{
	if (!valid_pool(pool))
		return (nil);
	NSURLComponents *parts = [[NSURLComponents alloc] init];
	parts.scheme = @"zfs";
	parts.host = @"localhost";
	parts.path = [@"/" stringByAppendingString:pool];
	return (parts.URL);
}

static NSString *
validate_image_files(NSArray<NSURL *> *urls, BOOL readOnly, NSArray<NSString *> **paths)
{
	NSMutableArray<NSString *> *list = paths != NULL ?
	    [NSMutableArray arrayWithCapacity:urls.count] : nil;
	struct stat files[4];
	for (NSUInteger i = 0; i < urls.count; i++) {
		NSURL *url = urls[i];
		NSString *label = url.path ?: url.absoluteString;
		const char *file = url.isFileURL ? url.fileSystemRepresentation : NULL;
		if (file == NULL || file[0] != '/' ||
		    lstat(file, &files[i]) != 0 || !S_ISREG(files[i].st_mode)) {
			return ([NSString stringWithFormat:@"%@ must be an existing regular image file.",
			    label ?: @"Each selection"]);
		}
		if (access(file, readOnly ? R_OK : R_OK | W_OK) != 0) {
			int error = errno;
			return ([NSString stringWithFormat:@"Cannot %@ %@. %@",
			    readOnly ? @"read" : @"read and write", label, @(strerror(error))]);
		}
		for (NSUInteger j = 0; j < i; j++) {
			if (files[i].st_dev == files[j].st_dev && files[i].st_ino == files[j].st_ino)
				return ([NSString stringWithFormat:@"This image is already selected. %@", label]);
		}
		if (files[i].st_nlink != 1 || files[i].st_uid != geteuid() || (files[i].st_mode & 077)) {
			return ([NSString stringWithFormat:@"%@ must be owned by your account, "
			    "have one link and grant access only to its owner.", label]);
		}
		[list addObject:url.path];
	}
	if (paths != NULL)
		*paths = list;
	return (nil);
}

static NSString *
validate_images(NSArray<NSURL *> *urls, BOOL readOnly, NSArray<NSString *> **paths)
{
	if (urls.count != imageCount)
		return (@"Choose four existing image files.");
	return (validate_image_files(urls, readOnly, paths));
}

static NSString *
add_image_batch(NSArray<NSURL *> *selected, NSArray<NSURL *> *batch, NSArray<NSURL *> **result)
{
	if (batch.count == 0)
		return (@"Choose an existing image file to add.");
	if (selected.count + batch.count > imageCount)
		return (@"The pool accepts four image files. Choose only the remaining files.");
	NSArray<NSURL *> *combined = [selected arrayByAddingObjectsFromArray:batch];
	NSString *problem = validate_image_files(combined, YES, NULL);
	if (problem == nil)
		*result = combined;
	return (problem);
}

static NSDictionary<NSString *, NSString *> *
helper_environment(void)
{
	/* The helper must use its signed App Group. Also avoid inheriting
	 * libzpool tunables, search paths and loader overrides from the shell. */
	return (@{@"PATH": @"/usr/bin:/bin:/usr/sbin:/sbin", @"LC_ALL": @"C"});
}

static NSArray<NSString *> *
helper_arguments(NSString *pool, NSArray<NSString *> *paths, BOOL readOnly)
{
	return ([@[readOnly ? @"serve-ro" : @"serve", pool] arrayByAddingObjectsFromArray:paths]);
}

static NSString *
configuration_error(NSURL **endpoint)
{
	SecTaskRef task = SecTaskCreateFromSelf(kCFAllocatorDefault);
	if (task == NULL)
		return (@"macOS could not read this app’s signing entitlements.");
	id mount = CFBridgingRelease(SecTaskCopyValueForEntitlement(task,
	    (__bridge CFStringRef)mountEntitlement, NULL));
	id groups = CFBridgingRelease(SecTaskCopyValueForEntitlement(task,
	    CFSTR("com.apple.security.application-groups"), NULL));
	CFRelease(task);
	if (![mount isEqual:@YES]) {
		return (@"Use a developer-signed build whose profile authorizes the "
		    "com.apple.developer.fskit.mount entitlement.");
	}
	if (![groups isKindOfClass:NSArray.class] || ![groups containsObject:appGroup]) {
		return ([NSString stringWithFormat:@"Sign the app, its extension and its pool "
		    "helper for the same App Group (%@).", appGroup]);
	}
	NSURL *group = [[NSFileManager defaultManager]
	    containerURLForSecurityApplicationGroupIdentifier:appGroup];
	if (!group.isFileURL)
		return (@"macOS did not grant access to the configured App Group.");
	NSURL *socket = [group URLByAppendingPathComponent:@"zfs/s"];
	const char *path = socket.fileSystemRepresentation;
	if (path == NULL || strlen(path) >= sizeof (((struct sockaddr_un *)0)->sun_path))
		return (@"The App Group socket path is too long for macOS.");
	*endpoint = socket;
	return (nil);
}

static int
verify_service_socket(NSURL *endpoint)
{
	struct stat info;
	NSURL *directory = endpoint.URLByDeletingLastPathComponent;
	if (lstat(directory.fileSystemRepresentation, &info) != 0)
		return (errno);
	if (!S_ISDIR(info.st_mode) || info.st_uid != geteuid() || (info.st_mode & 077))
		return (EACCES);
	if (lstat(endpoint.fileSystemRepresentation, &info) != 0)
		return (errno);
	if (!S_ISSOCK(info.st_mode) || info.st_uid != geteuid() || (info.st_mode & 077))
		return (EACCES);
	return (0);
}

static NSString *
external_service_error(NSURL *endpoint, NSString *pool, BOOL *readOnly)
{
	int error = verify_service_socket(endpoint);
	if (error != 0) {
		return ([NSString stringWithFormat:@"The private App Group socket is unavailable. "
		    "Start the pool service with its default socket. %@.", @(strerror(error))]);
	}
	uint64_t guid;
	bool serviceReadOnly;
	error = zfs_fskit_remote_probe_access(pool.UTF8String, &guid, &serviceReadOnly);
	if (error == ENOENT)
		return ([NSString stringWithFormat:@"Could not find %@ in the running pool service.", pool]);
	if (error != 0) {
		return ([NSString stringWithFormat:@"Could not verify the running pool service. %@.",
		    @(strerror(error))]);
	}
	*readOnly = *readOnly || serviceReadOnly;
	return (nil);
}

static BOOL
mount_available(void)
{
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 270000
	if (@available(macOS 27.0, *))
		return (YES);
#endif
	return (NO);
}

static void
request_mount(FSClient *client, NSURL *url, BOOL readOnly,
    void (^completion)(NSURL *, NSError *))
{
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 270000
	if (@available(macOS 27.0, *)) {
		FSGenericURLResource *resource = [[FSGenericURLResource alloc] initWithURL:url];
		NSArray<NSString *> *options = readOnly ? @[@"-o", @"ro"] : @[];
		[client mountSingleVolumeForResource:resource
		    bundleID:module_id(NSBundle.mainBundle) options:options
		    completionHandler:completion];
		return;
	}
#else
	(void)client;
	(void)url;
	(void)readOnly;
#endif
	completion(nil, [NSError errorWithDomain:NSPOSIXErrorDomain code:ENOTSUP userInfo:nil]);
}

static NSURL *
mount_path(NSURL *url)
{
	NSArray<NSString *> *parts = url.pathComponents;
	if (!url.isFileURL || url.host.length || parts.count != 3 ||
	    ![parts[1] isEqualToString:@"Volumes"] ||
	    [@[@".", @".."] containsObject:parts[2]])
		return (nil);
	return ([NSURL fileURLWithPath:[NSString pathWithComponents:parts] isDirectory:YES]);
}

static BOOL
same_mount(fsid_t lhs, fsid_t rhs)
{
	return (lhs.val[0] == rhs.val[0] && lhs.val[1] == rhs.val[1]);
}

static BOOL
is_pool_mount(const struct statfs *entry, NSString *pool)
{
	if ((entry->f_flags & MNT_ROOTFS) || !(entry->f_flags_ext & MNT_EXT_FSKIT))
		return (NO);
	NSString *source = @(entry->f_mntfromname);
	if ([source containsString:@"://"])
		return ([pool_in_url([NSURL URLWithString:source]) isEqualToString:pool]);
	return (!strcmp(entry->f_fstypename, "zfs") && [source isEqualToString:pool]);
}

/* The mount table provides a stable identity across external rename events.
 * Do not interpret a table lookup failure as a completed unmount. */
static int
find_mount(NSURL *url, NSString *pool, const fsid_t *identity, struct statfs *result)
{
	struct statfs *entries = NULL;
	errno = 0;
	int count = getmntinfo_r_np(&entries, MNT_NOWAIT);
	if (count <= 0) {
		int error = errno == 0 || errno == ENOENT ? EIO : errno;
		free(entries);
		return (error);
	}
	int error = ENOENT;
	for (int i = 0; i < count; i++) {
		struct statfs entry = entries[i];
		if (identity != NULL ? !same_mount(entry.f_fsid, *identity) :
		    strcmp(entry.f_mntonname, url.fileSystemRepresentation) != 0)
			continue;
		if (!is_pool_mount(&entry, pool)) {
			error = EPERM;
			continue;
		}
		*result = entry;
		error = 0;
		break;
	}
	free(entries);
	return (error);
}

static BOOL
matches_mount_point(NSURL *url, const struct statfs *expected)
{
	const char *path = url.fileSystemRepresentation;
	struct statfs current;
	return (statfs(path, &current) == 0 && same_mount(expected->f_fsid, current.f_fsid) &&
	    (current.f_flags_ext & MNT_EXT_FSKIT) && !(current.f_flags & MNT_ROOTFS) &&
	    strcmp(path, current.f_mntonname) == 0 &&
	    strcmp(expected->f_mntfromname, current.f_mntfromname) == 0 &&
	    strcmp(expected->f_fstypename, current.f_fstypename) == 0);
}

/* Finder shows entries in the mounted volumes list under Locations. */
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static BOOL
finder_item_visible(LSSharedFileListItemRef item)
{
	CFTypeRef hidden = LSSharedFileListItemCopyProperty(item, kLSSharedFileListItemHidden);
	if (hidden == NULL)
		return (YES);
	BOOL visible = CFGetTypeID(hidden) == CFBooleanGetTypeID() &&
	    !CFBooleanGetValue((CFBooleanRef)hidden);
	CFRelease(hidden);
	return (visible);
}

typedef NS_ENUM(NSUInteger, FinderMatch) {
	FinderUnrelated, FinderExactVisible, FinderConflict
};

static FinderMatch
finder_item_match(LSSharedFileListItemRef item, NSString *pool, NSString *targetPath)
{
	NSString *name = CFBridgingRelease(LSSharedFileListItemCopyDisplayName(item));
	NSURL *existing = CFBridgingRelease(LSSharedFileListItemCopyResolvedURL(item,
	    kLSSharedFileListNoUserInteraction | kLSSharedFileListDoNotMountVolumes, NULL));
	BOOL local = existing.isFileURL && (existing.host.length == 0 ||
	    [existing.host caseInsensitiveCompare:@"localhost"] == NSOrderedSame);
	NSString *path = existing.isFileURL ? existing.path : nil;
	BOOL sameName = name != nil && [name caseInsensitiveCompare:pool] == NSOrderedSame;
	BOOL samePath = path != nil && [path caseInsensitiveCompare:targetPath] == NSOrderedSame;
	[existing stopAccessingSecurityScopedResource];
	if (!sameName && !samePath)
		return (FinderUnrelated);
	if (local && [name isEqualToString:pool] && [path isEqualToString:targetPath] &&
	    finder_item_visible(item))
		return (FinderExactVisible);
	return (FinderConflict);
}

static BOOL
remove_replaced_finder_item(LSSharedFileListRef list, CFArrayRef before, UInt32 oldID,
    UInt32 newID, NSURL *target, NSString *oldLabel, NSString *pool, const struct statfs *entry)
{
	UInt32 seed;
	CFArrayRef snapshot = LSSharedFileListCopySnapshot(list, &seed);
	if (snapshot == NULL)
		return (NO);
	CFIndex count = CFArrayGetCount(snapshot);
	CFIndex previousCount = CFArrayGetCount(before);
	BOOL consistent = count == previousCount + 1;
	CFIndex previousIndex = 0;
	BOOL sawNew = NO;
	LSSharedFileListItemRef previous = NULL;
	NSString *targetPath = target.path;
	/* Confirm that the only list change is the new entry. Both entries must
	 * still be visible matches. */
	for (CFIndex i = 0; consistent && i < count; i++) {
		LSSharedFileListItemRef item = (LSSharedFileListItemRef)CFArrayGetValueAtIndex(snapshot, i);
		UInt32 identifier = LSSharedFileListItemGetID(item);
		FinderMatch match = finder_item_match(item, pool, targetPath);
		if (identifier == newID) {
			consistent = !sawNew && match == FinderExactVisible;
			sawNew = YES;
			continue;
		}
		if (previousIndex >= previousCount || identifier != LSSharedFileListItemGetID(
		    (LSSharedFileListItemRef)CFArrayGetValueAtIndex(before, previousIndex))) {
			consistent = NO;
			break;
		}
		previousIndex++;
		if (identifier == oldID) {
			consistent = previous == NULL && finder_item_match(item, oldLabel, targetPath) == FinderExactVisible;
			previous = item;
		} else {
			consistent = match == FinderUnrelated;
		}
	}
	BOOL removed = consistent && previousIndex == previousCount && previous != NULL && sawNew &&
	    matches_mount_point(target, entry) && LSSharedFileListGetSeedValue(list) == seed &&
	    LSSharedFileListItemRemove(list, previous) == noErr;
	CFRelease(snapshot);
	return (removed);
}

static BOOL
add_finder_volume_with_history(NSURL *url, NSString *pool, const struct statfs *entry, NSString *historyKey)
{
	if (!valid_pool(pool) || !is_pool_mount(entry, pool))
		return (NO);
	/* Use a fresh URL for the active mount, without the resolved item's
	 * cached resource attributes or bookmark. */
	NSURL *target = [NSURL fileURLWithFileSystemRepresentation:entry->f_mntonname
	    isDirectory:YES relativeToURL:nil];
	NSString *targetPath = target.path;
	if (![targetPath isEqualToString:url.path])
		return (NO);
	/* FSKit keeps zfs://localhost/POOL as the service identity even
	 * when Finder changes the volume's display name. */
	NSString *display = zfs_mounted_volume_name(target.fileSystemRepresentation, entry->f_fsid);
	if (display == nil)
		return (NO);
	pool = display;

	LSSharedFileListRef list = LSSharedFileListCreate(NULL,
	    kLSSharedFileListFavoriteVolumes, NULL);
	if (list == NULL)
		return (NO);
	/* Bookmarks can follow a renamed volume while retaining its old title.
	 * Only replace a title previously verified for this volume and item. */
	NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
	NSDictionary *history = historyKey ? [defaults dictionaryForKey:historyKey] : nil;
	NSString *oldLabel = history[@"label"];
	NSNumber *oldItemID = history[@"itemID"];
	BOOL renamed = zfs_valid_volume_label(oldLabel) && ![oldLabel isEqualToString:pool] &&
	    [oldItemID isKindOfClass:NSNumber.class];
	BOOL updated = NO;
	UInt32 visibleID = 0;
	UInt32 seed;
	CFArrayRef snapshot = LSSharedFileListCopySnapshot(list, &seed);
	if (snapshot != NULL) {
		BOOL blocked = NO;
		LSSharedFileListItemRef refresh = NULL, previous = NULL;
		LSSharedFileListItemRef previousAfter = NULL;
		LSSharedFileListItemRef after = kLSSharedFileListItemLast;
		for (CFIndex i = 0; i < CFArrayGetCount(snapshot); i++) {
			LSSharedFileListItemRef item = (LSSharedFileListItemRef)CFArrayGetValueAtIndex(snapshot, i);
			FinderMatch match = finder_item_match(item, pool, targetPath);
			if (match == FinderUnrelated)
				continue;
			if (match == FinderConflict && renamed && previous == NULL &&
			    LSSharedFileListItemGetID(item) == oldItemID.unsignedIntValue &&
			    finder_item_match(item, oldLabel, targetPath) == FinderExactVisible) {
				previous = item;
				previousAfter = i == 0 ? kLSSharedFileListItemBeforeFirst :
				    (LSSharedFileListItemRef)CFArrayGetValueAtIndex(snapshot, i - 1);
				continue;
			}
			if (refresh != NULL || match != FinderExactVisible) {
				blocked = YES;
				break;
			}
			refresh = item;
			after = i == 0 ? kLSSharedFileListItemBeforeFirst :
			    (LSSharedFileListItemRef)CFArrayGetValueAtIndex(snapshot, i - 1);
		}
		if (!blocked && refresh != NULL && previous != NULL) {
			/* A previous insertion succeeded before its old bookmark was removed. */
			visibleID = LSSharedFileListItemGetID(refresh);
			updated = matches_mount_point(target, entry) && LSSharedFileListGetSeedValue(list) == seed &&
			    LSSharedFileListItemRemove(list, previous) == noErr;
		} else if (!blocked) {
			if (previous != NULL) {
				refresh = previous;
				after = previousAfter;
			}
			UInt32 oldID = refresh != NULL ? LSSharedFileListItemGetID(refresh) : 0;
			IconRef icon = refresh != NULL ? LSSharedFileListItemCopyIconRef(refresh) : NULL;
			if (matches_mount_point(target, entry) && LSSharedFileListGetSeedValue(list) == seed) {
				LSSharedFileListItemRef item = LSSharedFileListInsertItemURL(list, after,
				    (__bridge CFStringRef)pool, icon, (__bridge CFURLRef)target, NULL, NULL);
				if (item != NULL) {
					/* A remounted FSKit volume may get a new item ID. */
					UInt32 newID = LSSharedFileListItemGetID(item);
					visibleID = newID;
					if (finder_item_match(item, pool, targetPath) == FinderExactVisible) {
						updated = refresh == NULL || oldID == newID ||
						    remove_replaced_finder_item(list, snapshot, oldID, newID,
						    target, previous ? oldLabel : pool, pool, entry);
					}
					CFRelease(item);
				}
			}
			if (icon != NULL)
				ReleaseIconRef(icon);
		}
		CFRelease(snapshot);
	}
	CFRelease(list);
	if (updated && historyKey != nil && matches_mount_point(target, entry))
		[defaults setObject:@{@"label":pool, @"itemID":@(visibleID)} forKey:historyKey];
	return (updated);
}

static BOOL
add_finder_volume(NSURL *url, NSString *pool, const struct statfs *entry)
{
	NSString *uuid = nil;
	[url getResourceValue:&uuid forKey:NSURLVolumeUUIDStringKey error:NULL];
	NSUUID *volumeID = uuid ? [[NSUUID alloc] initWithUUIDString:uuid] : nil;
	NSString *key = volumeID ? [@"FSKitFinderItem." stringByAppendingString:volumeID.UUIDString] : nil;
	return (add_finder_volume_with_history(url, pool, entry, key));
}
#pragma clang diagnostic pop

/* Read one line from the specific helper instance after it has started
 * listening on the App Group socket. Output may be split across reads. */
static BOOL
read_helper_output(NSMutableData *partial, NSData *data, NSString *expected,
    NSString **lastLine)
{
	[partial appendData:data];
	BOOL ready = NO;
	while (partial.length != 0) {
		const char *bytes = partial.bytes;
		const char *newline = memchr(bytes, '\n', partial.length);
		if (newline == NULL)
			break;
		NSUInteger length = (NSUInteger)(newline - bytes);
		if (length > 0 && length <= logLimit) {
			NSString *line = [[NSString alloc] initWithBytes:bytes length:length
			    encoding:NSUTF8StringEncoding];
			if (line != nil) {
				*lastLine = line;
				ready |= [line isEqualToString:expected];
			}
		}
		[partial replaceBytesInRange:NSMakeRange(0, length + 1) withBytes:NULL length:0];
	}
	/* Keep an invalid prefix so a long line's tail cannot look like readiness. */
	if (partial.length > logLimit)
		[partial setLength:logLimit + 1];
	return (ready);
}

/* FSClient completion handlers are asynchronous. Pump the main run loop in
 * the command-line modes so completions can be delivered on the main queue. */
static int
wait_for_cli(dispatch_block_t operation, int (^result)(void))
{
	operation();
	while (result() < 0)
		[[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:.05]];
	return (result());
}

static int
complete_mount_cli(NSURL *path, NSError *error, NSString *pool)
{
	if (error != nil) {
		fprintf(stderr, "%s\n", error.localizedDescription.UTF8String);
		return (1);
	}
	if (!path.isFileURL) {
		fprintf(stderr, "FSKit did not return a mount path.\n");
		return (1);
	}
	NSURL *url = mount_path(path);
	struct statfs entry;
	if (url != nil && find_mount(url, pool, NULL, &entry) == 0)
		add_finder_volume(url, pool, &entry);
	printf("%s\n", path.fileSystemRepresentation);
	return (0);
}

static int
refresh_finder_cli(const char *pool_name, const char *path)
{
	if (geteuid() == 0 || geteuid() != getuid()) {
		fputs("Refresh the Finder location as an ordinary user.\n", stderr);
		return (1);
	}
	NSString *pool = [NSString stringWithUTF8String:pool_name];
	NSURL *url = path[0] == '/' ? mount_path([NSURL fileURLWithFileSystemRepresentation:path
	    isDirectory:YES relativeToURL:nil]) : nil;
	const char *local = url.fileSystemRepresentation;
	if (!valid_pool(pool) || local == NULL || strcmp(local, path) != 0) {
		fputs("Expected a pool name and its exact local mount path under /Volumes.\n", stderr);
		return (1);
	}
	struct statfs entry;
	if (find_mount(url, pool, NULL, &entry) != 0) {
		fputs("No matching FSKit pool at the specified mount path.\n", stderr);
		return (1);
	}
	NSString *source = @(entry.f_mntfromname);
	NSString *canonical = resource_url(pool).absoluteString;
	if (![source isEqualToString:canonical] &&
	    ![source hasPrefix:[canonical stringByAppendingString:@"?mount="]] &&
	    (strcmp(entry.f_fstypename, "zfs") != 0 || ![source isEqualToString:pool])) {
		fputs("No matching FSKit pool at the specified mount path.\n", stderr);
		return (1);
	}
	if (!add_finder_volume(url, pool, &entry)) {
		fputs("Could not refresh the Finder location.\n", stderr);
		return (1);
	}
	return (0);
}

static const char *
startup_mount_error_domain(NSError *error)
{
	NSString *domain = error.domain;
	if ([domain isEqualToString:FSKitErrorDomain])
		return ("FSKitErrorDomain");
	if ([domain isEqualToString:NSPOSIXErrorDomain])
		return ("NSPOSIXErrorDomain");
	if ([domain isEqualToString:NSCocoaErrorDomain])
		return ("NSCocoaErrorDomain");
	if ([domain isEqualToString:NSMachErrorDomain])
		return ("NSMachErrorDomain");
	if ([domain isEqualToString:NSOSStatusErrorDomain])
		return ("NSOSStatusErrorDomain");
	if ([domain isEqualToString:NSURLErrorDomain])
		return ("NSURLErrorDomain");
	return ("other");
}

static void
log_startup_mount_error(os_log_t log, NSError *error)
{
	id underlying = error.userInfo[NSUnderlyingErrorKey];
	if ([underlying isKindOfClass:NSError.class]) {
		NSError *cause = underlying;
		os_log_error(log, "FSKit mount failed domain=%{public}s code=%{public}ld "
		    "underlying_domain=%{public}s underlying_code=%{public}ld",
		    startup_mount_error_domain(error), (long)error.code,
		    startup_mount_error_domain(cause), (long)cause.code);
	} else {
		os_log_error(log, "FSKit mount failed domain=%{public}s code=%{public}ld",
		    startup_mount_error_domain(error), (long)error.code);
	}
}

static int
mount_cli(const char *address, BOOL readOnly, BOOL startup)
{
	NSString *string = [NSString stringWithUTF8String:address];
	NSURL *url = string != nil ? [NSURL URLWithString:string encodingInvalidCharacters:NO] : nil;
	NSString *pool = pool_in_url(url);
	if (pool == nil) {
		fprintf(stderr, "Invalid ZFS resource URL. Expected zfs://localhost/<pool>.\n");
		return (1);
	}
	if (!mount_available()) {
		fprintf(stderr, "Mounting a URL requires macOS 27 or later.\n");
		return (1);
	}
	if (geteuid() == 0 || geteuid() != getuid()) {
		fprintf(stderr, "Mount as an ordinary user.\n");
		return (1);
	}
	FSClient *client = FSClient.sharedInstance;
	if (client == nil) {
		fprintf(stderr, "The macOS FSKit service is unavailable.\n");
		return (1);
	}
	__block int status = -1;
	os_log_t startupLog = startup ?
	    os_log_create("org.openzfsonosx.fskit.boot", "activator") : NULL;
	return (wait_for_cli(^{
		/* A pre-login client may not have a usable FSKit bootstrap
		 * context yet. Leave the login agent a chance to take over.
		 * Finder registration belongs to that agent in both cases. */
		if (startup) {
			dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 35 * NSEC_PER_SEC),
			    dispatch_get_main_queue(), ^{
				if (status == -1) {
					os_log_error(startupLog, "FSKit mount timed out code=%{public}d",
					    ETIMEDOUT);
					status = ETIMEDOUT;
				}
			});
		}
		request_mount(client, url, readOnly, ^(NSURL *path, NSError *error) {
			dispatch_async(dispatch_get_main_queue(), ^{
				if (startup) {
					if (error || !path.isFileURL) {
						if (error)
							log_startup_mount_error(startupLog, error);
						else
							os_log_error(startupLog, "FSKit mount returned no file URL");
						status = 1;
						return;
					}
					printf("%s\n", path.fileSystemRepresentation);
					status = 0;
					return;
				}
				status = complete_mount_cli(path, error, pool);
			});
		});
	}, ^int { return (status); }));
}

#ifndef ZFS_FSKIT_ACTIVATOR_TESTING
/* Ask FSKit to open a transient resource. The module sends its probe
 * to the private service socket and refuses to publish a volume. */
static int
probe_module_cli(FSClient *client, const char *challenge)
{
	if (!mount_available() || !client || !getuid() || geteuid() != getuid() ||
	    !fskit_runtime_probe_name(challenge))
		return (1);
	NSURL *extensionURL = [NSBundle.mainBundle.bundleURL URLByAppendingPathComponent:
	    @"Contents/Extensions/ZFSFSKit.appex"];
	NSBundle *extension = [NSBundle bundleWithURL:extensionURL];
	NSDictionary *attributes = [extension objectForInfoDictionaryKey:@"EXAppExtensionAttributes"];
	NSArray *schemes = attributes[@"FSSupportedSchemes"];
	if (![schemes isKindOfClass:NSArray.class] || schemes.count != 1 ||
	    ![@[@"zfs", @"zfslab"] containsObject:schemes.firstObject])
		return (1);
	NSURLComponents *parts = [[NSURLComponents alloc] init];
	parts.scheme = schemes.firstObject;
	parts.host = @"localhost";
	parts.path = [@"/" stringByAppendingString:@(challenge)];
	parts.percentEncodedQuery = @FSKIT_RUNTIME_PROBE_QUERY;
	NSURL *url = parts.URL;
	if (!url)
		return (1);
	__block int status = -1;
	return (wait_for_cli(^{
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC),
		    dispatch_get_main_queue(), ^{
				if (status == -1)
					status = ETIMEDOUT;
			});
		request_mount(client, url, YES, ^(NSURL *path, NSError *error) {
			dispatch_async(dispatch_get_main_queue(), ^{
				/* Success here means none of our volumes was mounted.
				 * The probe helper verifies the sending task while it is alive. */
				if (status == -1)
					status = path == nil && error != nil ? 0 : 1;
			});
		});
	}, ^int { return (status); }));
}

#endif

static int
list_cli(FSClient *client)
{
	if (client == nil) {
		fprintf(stderr, "The macOS FSKit service is unavailable.\n");
		return (1);
	}
	__block int status = -1;
	return (wait_for_cli(^{
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC),
		    dispatch_get_main_queue(), ^{
			if (status == -1) {
				fprintf(stderr, "Timed out reading FSKit extensions.\n");
				status = 1;
			}
		});
		[client fetchInstalledExtensionsWithCompletionHandler:
		    ^(NSArray<FSModuleIdentity *> *modules, NSError *error) {
			dispatch_async(dispatch_get_main_queue(), ^{
				if (error != nil) {
					fprintf(stderr, "fetchInstalledExtensions failed: %s\n",
					    error.localizedDescription.UTF8String);
				} else if (modules.count == 0) {
					puts("No FSKit modules found.");
				} else {
					printf("Installed FSKit modules (%lu):\n",
					    (unsigned long)modules.count);
					for (FSModuleIdentity *module in modules) {
						printf("  [%s] %s\n        %s\n",
						    module.isEnabled ? "ENABLED " : "DISABLED",
						    module.bundleIdentifier.UTF8String,
						    module.url.absoluteString.UTF8String);
					}
				}
				status = error == nil ? 0 : 1;
			});
		}];
	}, ^int { return (status); }));
}

/* All window and session state is accessed on the main thread. */
typedef NS_ENUM(NSUInteger, HostState) {
	HostIdle, HostChecking, HostStarting, HostMounting, HostMounted,
	HostUnmounting, HostStopping
};

typedef NS_ENUM(NSInteger, PoolSource) {
	PoolSourceImages, PoolSourceService
};

@interface ZFSHost : NSObject <NSApplicationDelegate, NSWindowDelegate, NSTextFieldDelegate>
@end

@implementation ZFSHost {
	NSWindow *_window;
	NSTextField *_poolField;
	NSPopUpButton *_source;
	NSStackView *_sourceDetails;
	NSStackView *_imageSection;
	NSTextField *_serviceHelp;
	NSTextField *_imageCountLabel;
	NSStackView *_imagePaths;
	NSTextField *_statusLabel;
	NSButton *_choose;
	NSButton *_clearImages;
	NSButton *_readOnly;
	NSButton *_mount;
	NSButton *_reveal;
	NSButton *_unmount;
	NSButton *_extensionSettings;
	NSProgressIndicator *_progress;
	NSArray<NSURL *> *_images;
	HostState _state;
	NSTask *_task;
	NSFileHandle *_output;
	NSMutableData *_partial;
	NSString *_lastLine;
	NSString *_stopMessage;
	NSString *_pool;
	NSURL *_mountURL;
	NSTimer *_mountWatch;
	fsid_t _mountID;
	BOOL _hasMountID;
	BOOL _addFinderLocation;
	BOOL _helperExited;
	BOOL _outputEnded;
	BOOL _quitRequested;
	BOOL _supported;
	PoolSource _poolSource;
	BOOL _externalSession;
	NSUInteger _requestNumber;
}

- (void)updateControls
{
	BOOL idle = _state == HostIdle;
	BOOL chooseImages = idle && _supported && _poolSource == PoolSourceImages;
	_source.enabled = idle && _supported;
	_choose.enabled = chooseImages && _images.count < imageCount;
	_clearImages.enabled = chooseImages && _images.count > 0;
	_poolField.enabled = idle && _supported;
	_readOnly.enabled = idle && _supported;
	_mount.enabled = idle && _supported && valid_pool(_poolField.stringValue) &&
	    (_poolSource == PoolSourceService || _images.count == imageCount);
	_reveal.enabled = _state == HostMounted && _hasMountID && _mountURL != nil;
	_unmount.enabled = _reveal.enabled;
	_extensionSettings.enabled = idle && _supported;
	BOOL busy = !idle && _state != HostMounted;
	if (busy)
		[_progress startAnimation:nil];
	else
		[_progress stopAnimation:nil];
}

- (void)updateSourceDetails
{
	NSView *details = _poolSource == PoolSourceService ? _serviceHelp : _imageSection;
	NSView *current = _sourceDetails.arrangedSubviews.firstObject;
	if (details == current)
		return;
	if (current != nil) {
		[_sourceDetails removeArrangedSubview:current];
		[current removeFromSuperview];
	}
	[_sourceDetails addArrangedSubview:details];
	[details.widthAnchor constraintEqualToAnchor:_sourceDetails.widthAnchor].active = YES;
}

- (void)sourceChanged:(id)sender
{
	(void)sender;
	if (_state != HostIdle || !_supported)
		return;
	PoolSource source = _source.indexOfSelectedItem;
	if (source == _poolSource)
		return;
	_poolSource = source;
	_readOnly.state = NSControlStateValueOn;
	[self updateSourceDetails];
	[self setState:HostIdle status:@""];
}

- (void)updateImageSelection
{
	_imageCountLabel.stringValue = [NSString stringWithFormat:@"%lu of %lu images selected",
	    (unsigned long)_images.count, (unsigned long)imageCount];
	for (NSView *row in _imagePaths.arrangedSubviews) {
		[_imagePaths removeArrangedSubview:row];
		[row removeFromSuperview];
	}
	for (NSURL *image in _images) {
		NSTextField *row = [NSTextField labelWithString:image.path];
		row.lineBreakMode = NSLineBreakByTruncatingMiddle;
		row.usesSingleLineMode = YES;
		row.selectable = YES;
		row.toolTip = image.path;
		[_imagePaths addArrangedSubview:row];
		[row.widthAnchor constraintEqualToAnchor:_imagePaths.widthAnchor].active = YES;
	}
}

- (void)setState:(HostState)state status:(NSString *)status
{
	_state = state;
	_statusLabel.stringValue = status;
	[self updateControls];
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification
{
	(void)notification;
	[NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
	NSMenu *main = [[NSMenu alloc] init];
	NSMenuItem *app = [[NSMenuItem alloc] init];
	[main addItem:app];
	app.submenu = [[NSMenu alloc] initWithTitle:@"OpenZFS FSKit"];
	[app.submenu addItemWithTitle:@"Quit OpenZFS FSKit" action:@selector(terminate:)
	    keyEquivalent:@"q"];
	NSApp.mainMenu = main;

	_window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 680, 420)
	    styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
	    NSWindowStyleMaskMiniaturizable backing:NSBackingStoreBuffered defer:NO];
	_window.title = @"OpenZFS FSKit";
	_window.delegate = self;
	_window.releasedWhenClosed = NO;
	[_window center];

	_poolField = [NSTextField textFieldWithString:@""];
	_poolField.placeholderString = @"Name of the existing pool";
	_poolField.delegate = self;
	_source = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
	[_source addItemsWithTitles:@[@"Image files", @"Running pool service"]];
	_source.target = self;
	_source.action = @selector(sourceChanged:);
	_serviceHelp = [NSTextField wrappingLabelWithString:@"Start the pool separately with "
	    "zfs-fskit-disks and its default App Group socket. Stop it from the terminal when you are done. "
	    "A read-only service always mounts read-only."];
	_serviceHelp.maximumNumberOfLines = 4;
	_choose = [NSButton buttonWithTitle:@"Add Image Files…" target:self action:@selector(chooseImages:)];
	_clearImages = [NSButton buttonWithTitle:@"Clear Selection" target:self action:@selector(clearImages:)];
	_imageCountLabel = [NSTextField labelWithString:@""];
	_imageCountLabel.textColor = NSColor.secondaryLabelColor;
	_imagePaths = [NSStackView stackViewWithViews:@[]];
	_imagePaths.orientation = NSUserInterfaceLayoutOrientationVertical;
	_imagePaths.alignment = NSLayoutAttributeLeading;
	_imagePaths.spacing = 4;
	_readOnly = [NSButton checkboxWithTitle:@"Read-only" target:nil action:NULL];
	_readOnly.state = NSControlStateValueOn;
	_mount = [NSButton buttonWithTitle:@"Mount" target:self action:@selector(mount:)];
	_reveal = [NSButton buttonWithTitle:@"Show in Finder" target:self action:@selector(reveal:)];
	_unmount = [NSButton buttonWithTitle:@"Unmount" target:self action:@selector(unmount:)];
	_extensionSettings = [NSButton buttonWithTitle:@"File System Extension Settings…"
	    target:self action:@selector(openExtensionSettings:)];
	_mount.keyEquivalent = @"\r";
	_statusLabel = [NSTextField wrappingLabelWithString:@""];
	_statusLabel.maximumNumberOfLines = 5;
	_statusLabel.selectable = YES;
	_progress = [[NSProgressIndicator alloc] init];
	_progress.style = NSProgressIndicatorStyleSpinning;
	_progress.controlSize = NSControlSizeSmall;
	_progress.displayedWhenStopped = NO;

	NSStackView *selection = [NSStackView stackViewWithViews:@[_choose, _clearImages, _imageCountLabel]];
	selection.orientation = NSUserInterfaceLayoutOrientationHorizontal;
	selection.alignment = NSLayoutAttributeCenterY;
	selection.spacing = 10;
	_imageSection = [NSStackView stackViewWithViews:@[selection, _imagePaths]];
	_imageSection.orientation = NSUserInterfaceLayoutOrientationVertical;
	_imageSection.alignment = NSLayoutAttributeLeading;
	_imageSection.spacing = 12;
	[_imagePaths.widthAnchor constraintEqualToAnchor:_imageSection.widthAnchor].active = YES;
	_sourceDetails = [NSStackView stackViewWithViews:@[]];
	_sourceDetails.orientation = NSUserInterfaceLayoutOrientationVertical;
	_sourceDetails.alignment = NSLayoutAttributeLeading;
	NSStackView *sourceRow = [NSStackView stackViewWithViews:@[[NSTextField labelWithString:@"Pool source"], _source]];
	sourceRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
	sourceRow.alignment = NSLayoutAttributeCenterY;
	sourceRow.spacing = 10;
	NSStackView *buttons = [NSStackView stackViewWithViews:@[
	    _mount, _reveal, _unmount, _extensionSettings, _progress]];
	buttons.orientation = NSUserInterfaceLayoutOrientationHorizontal;
	buttons.alignment = NSLayoutAttributeCenterY;
	buttons.spacing = 10;
	NSStackView *stack = [NSStackView stackViewWithViews:@[
	    sourceRow, [NSTextField labelWithString:@"Pool name"], _poolField,
	    _sourceDetails, _readOnly, buttons, _statusLabel]];
	stack.orientation = NSUserInterfaceLayoutOrientationVertical;
	stack.alignment = NSLayoutAttributeLeading;
	stack.spacing = 12;
	stack.translatesAutoresizingMaskIntoConstraints = NO;
	NSView *content = _window.contentView;
	[content addSubview:stack];
	[NSLayoutConstraint activateConstraints:@[
	    [stack.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:24],
	    [stack.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-24],
	    [stack.topAnchor constraintEqualToAnchor:content.topAnchor constant:24],
	    [_poolField.widthAnchor constraintEqualToConstant:310],
	    [_sourceDetails.widthAnchor constraintEqualToAnchor:stack.widthAnchor],
	    [_statusLabel.widthAnchor constraintEqualToAnchor:stack.widthAnchor],
	    [_progress.widthAnchor constraintEqualToConstant:16]]];

	_supported = mount_available() && geteuid() != 0 && getuid() == geteuid();
	NSString *status = _supported ? @"Add the pool’s four images from their folders or volumes." :
	    @"Mounting pools requires macOS 27 or later and a standard user session.";
	[self updateSourceDetails];
	[self updateImageSelection];
	[self setState:HostIdle status:status];
	[_window makeKeyAndOrderFront:nil];
	[NSApp activate];

#ifndef ZFS_FSKIT_ACTIVATOR_TESTING
	NSFileManager *files = NSFileManager.defaultManager;
	NSURL *installed = [files.homeDirectoryForCurrentUser.URLByResolvingSymlinksInPath
	    URLByAppendingPathComponent:@"Applications/ZFSFSKit.app" isDirectory:YES];
	NSURL *bundle = NSBundle.mainBundle.bundleURL.URLByResolvingSymlinksInPath;
	if ([bundle.path isEqualToString:installed.path]) {
		NSURL *menu = [installed URLByAppendingPathComponent:
		    @"Contents/Helpers/OpenZFSMenu.app" isDirectory:YES];
		BOOL isDirectory = NO;
		if ([files fileExistsAtPath:menu.path isDirectory:&isDirectory] &&
		    isDirectory && [menu.path isEqualToString:menu.URLByResolvingSymlinksInPath.path]) {
			NSWorkspace *workspace = NSWorkspace.sharedWorkspace;
			for (NSRunningApplication *application in workspace.runningApplications) {
				if (!application.terminated &&
				    [application.bundleURL.URLByResolvingSymlinksInPath.path isEqualToString:menu.path])
					return;
			}
			NSWorkspaceOpenConfiguration *configuration = [NSWorkspaceOpenConfiguration configuration];
			configuration.activates = NO;
			configuration.addsToRecentItems = NO;
			configuration.promptsUserIfNeeded = NO;
			configuration.allowsRunningApplicationSubstitution = NO;
			[workspace openApplicationAtURL:menu configuration:configuration completionHandler:nil];
		}
	}
#endif
}

- (void)controlTextDidChange:(NSNotification *)notification
{
	(void)notification;
	[self updateControls];
}

- (void)openExtensionSettings:(id)sender
{
	(void)sender;
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 270000
	if (@available(macOS 27.0, *)) {
		if ([FSClient.sharedInstance openFileSystemExtensionsSettings])
			return;
	}
#endif
	_statusLabel.stringValue = [NSString stringWithFormat:@"Open %@.", extensionSettingsPath];
}

- (void)chooseImages:(id)sender
{
	(void)sender;
	if (_state != HostIdle || !_supported || _poolSource != PoolSourceImages || _images.count >= imageCount)
		return;
	NSUInteger remaining = imageCount - _images.count;
	NSOpenPanel *panel = [NSOpenPanel openPanel];
	panel.prompt = @"Add";
	panel.message = remaining == 1 ? @"Choose the last image file for this pool." :
	    [NSString stringWithFormat:@"Choose up to %lu images. You can add files from other locations afterward.",
	    (unsigned long)remaining];
	panel.canChooseFiles = YES;
	panel.canChooseDirectories = NO;
	panel.allowsMultipleSelection = remaining > 1;
	panel.resolvesAliases = NO;
	[panel beginSheetModalForWindow:_window completionHandler:^(NSModalResponse result) {
		if (result == NSModalResponseOK)
			[self addImages:panel.URLs];
	}];
}

- (void)addImages:(NSArray<NSURL *> *)batch
{
	if (_state != HostIdle || !_supported || _poolSource != PoolSourceImages)
		return;
	NSArray<NSURL *> *selected = _images ?: @[];
	NSUInteger request = ++_requestNumber;
	[self setState:HostChecking status:@"Checking the selected image files…"];
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		NSArray<NSURL *> *combined = nil;
		NSString *problem = add_image_batch(selected, batch, &combined);
		dispatch_async(dispatch_get_main_queue(), ^{
			if (self->_state != HostChecking || request != self->_requestNumber)
				return;
			if (problem != nil) {
				[self setState:HostIdle status:problem];
				return;
			}
			self->_images = combined;
			[self updateImageSelection];
			NSString *status = combined.count != imageCount ? @"Add the remaining image files." : @"";
			[self setState:HostIdle status:status];
		});
	});
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC),
	    dispatch_get_main_queue(), ^{
		if (self->_state == HostChecking && request == self->_requestNumber)
			[self setState:HostIdle status:@"Timed out checking the selected image files."];
	});
}

- (void)clearImages:(id)sender
{
	(void)sender;
	if (_state != HostIdle || !_supported || _poolSource != PoolSourceImages)
		return;
	_images = nil;
	[self updateImageSelection];
	[self setState:HostIdle status:@"Add the pool’s four images from their folders or volumes."];
}

- (void)mount:(id)sender
{
	(void)sender;
	if (_state != HostIdle || !_supported)
		return;
	BOOL external = _poolSource == PoolSourceService;
	NSString *pool = _poolField.stringValue;
	NSURL *resource = resource_url(pool);
	if (resource == nil || (!external && _images.count != imageCount)) {
		_statusLabel.stringValue = external ? @"Enter the name of the running pool." :
		    @"Enter a valid pool name and select its four image files.";
		return;
	}
	if (_readOnly.state != NSControlStateValueOn) {
		NSAlert *alert = [[NSAlert alloc] init];
		alert.messageText = @"Mount with write access?";
		alert.informativeText = external ? @"Applications can change the pool if the running service "
		    "allows writes. A read-only service will mount read-only." :
		    @"ZFS and applications using the volume can change the four image files.";
		[alert addButtonWithTitle:external ? @"Request Write Access" : @"Mount with Write Access"];
		[alert addButtonWithTitle:@"Cancel"];
		[alert beginSheetModalForWindow:_window completionHandler:^(NSModalResponse answer) {
			if (answer == NSAlertFirstButtonReturn)
				[self prepareMount:resource pool:pool readOnly:NO external:external];
		}];
		return;
	}
	[self prepareMount:resource pool:pool readOnly:YES external:external];
}

- (void)prepareMount:(NSURL *)resource pool:(NSString *)pool readOnly:(BOOL)readOnly external:(BOOL)external
{
	if (_state != HostIdle)
		return;
	[self setState:HostChecking status:external ? @"Checking app signing and the running pool service…" :
	    @"Checking app signing and the selected files…"];
	NSUInteger request = ++_requestNumber;
	NSArray<NSURL *> *images = _images;
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		NSArray<NSString *> *paths = nil;
		NSURL *endpoint = nil;
		NSString *problem = configuration_error(&endpoint);
		BOOL mountReadOnly = readOnly;
		if (problem == nil) {
			if (external) {
				problem = external_service_error(endpoint, pool, &mountReadOnly);
			} else {
				problem = validate_images(images, readOnly, &paths);
				if (problem == nil && ![[NSFileManager defaultManager]
				    isExecutableFileAtPath:helper_url(NSBundle.mainBundle).path])
					problem = @"The pool helper is missing. Use the complete OpenZFS FSKit app bundle.";
			}
		}
		dispatch_async(dispatch_get_main_queue(), ^{
			if (self->_state != HostChecking || request != self->_requestNumber)
				return;
			if (problem != nil) {
				[self setState:HostIdle status:problem];
				return;
			}
			[self checkExtensionFor:resource pool:pool paths:paths readOnly:mountReadOnly external:external];
		});
	});
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC),
	    dispatch_get_main_queue(), ^{
		if (self->_state == HostChecking && request == self->_requestNumber)
			[self setState:HostIdle status:external ?
			    @"Timed out checking the pool service or FSKit extension." :
			    @"Timed out checking the images or FSKit extension."];
	});
}

- (void)checkExtensionFor:(NSURL *)resource pool:(NSString *)pool
                    paths:(NSArray<NSString *> *)paths readOnly:(BOOL)readOnly external:(BOOL)external
{
	FSClient *client = FSClient.sharedInstance;
	if (client == nil) {
		[self setState:HostIdle status:@"The macOS FSKit service is unavailable."];
		return;
	}
	NSUInteger request = _requestNumber;
	[client fetchInstalledExtensionsWithCompletionHandler:
	    ^(NSArray<FSModuleIdentity *> *modules, NSError *error) {
		dispatch_async(dispatch_get_main_queue(), ^{
			if (self->_state != HostChecking || request != self->_requestNumber)
				return;
			if (error != nil) {
				[self setState:HostIdle status:[NSString stringWithFormat:
				    @"Could not check the FSKit extension. %@", error.localizedDescription]];
				return;
			}
			NSString *identifier = module_id(NSBundle.mainBundle);
			for (FSModuleIdentity *module in modules) {
				if (module.isEnabled && [module.bundleIdentifier isEqualToString:identifier]) {
					self->_externalSession = external;
					if (external) {
						self->_pool = pool;
						[self submitMount:resource readOnly:readOnly];
					} else {
						[self startHelperFor:resource pool:pool paths:paths readOnly:readOnly];
					}
					return;
				}
			}
			[self setState:HostIdle status:[NSString stringWithFormat:
			    @"Enable OpenZFS Filesystem Extension in %@.", extensionSettingsPath]];
		});
	}];
}

- (void)startHelperFor:(NSURL *)resource pool:(NSString *)pool
                 paths:(NSArray<NSString *> *)paths readOnly:(BOOL)readOnly
{
	NSTask *task = [[NSTask alloc] init];
	task.executableURL = helper_url(NSBundle.mainBundle);
	task.arguments = helper_arguments(pool, paths, readOnly);
	task.environment = helper_environment();
	task.currentDirectoryURL = [NSURL fileURLWithPath:@"/" isDirectory:YES];
	NSPipe *pipe = [NSPipe pipe];
	task.standardOutput = pipe;
	task.standardError = pipe;
	task.standardInput = NSFileHandle.fileHandleWithNullDevice;
	__weak ZFSHost *weakSelf = self;
	task.terminationHandler = ^(NSTask *exited) {
		dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf helperExited:exited]; });
	};
	NSError *error = nil;
	if (![task launchAndReturnError:&error]) {
		[self setState:HostIdle status:[NSString stringWithFormat:
		    @"Could not start the pool helper. %@", error.localizedDescription]];
		return;
	}
	[pipe.fileHandleForWriting closeFile];
	_task = task;
	_pool = pool;
	_output = pipe.fileHandleForReading;
	_partial = [NSMutableData data];
	_lastLine = nil;
	_helperExited = NO;
	_outputEnded = NO;
	[self setState:HostStarting status:@"Importing the pool…"];
	NSString *expected = [@"Serving zfs://localhost/" stringByAppendingString:pool];
	_output.readabilityHandler = ^(NSFileHandle *handle) {
		NSData *data = handle.availableData;
		if (data.length == 0)
			handle.readabilityHandler = nil;
		dispatch_async(dispatch_get_main_queue(), ^{
			[weakSelf helperOutput:data handle:handle expected:expected resource:resource readOnly:readOnly];
		});
	};
	NSUInteger request = _requestNumber;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 45 * NSEC_PER_SEC),
	    dispatch_get_main_queue(), ^{
		if (self->_state == HostStarting && request == self->_requestNumber)
			[self stopHelperWithStatus:@"The pool helper did not become ready in time."];
	});
}

- (void)helperOutput:(NSData *)data handle:(NSFileHandle *)handle
            expected:(NSString *)expected resource:(NSURL *)resource readOnly:(BOOL)readOnly
{
	if (handle != _output)
		return;
	if (!data.length) {
		_outputEnded = YES;
		[self finishHelperIfExited];
		return;
	}
	NSString *last = _lastLine;
	BOOL ready = read_helper_output(_partial, data, expected, &last);
	_lastLine = last;
	if (_state != HostStarting || !ready || !_task.running)
		return;
	[self submitMount:resource readOnly:readOnly];
}

- (void)submitMount:(NSURL *)resource readOnly:(BOOL)readOnly
{
	[self setState:HostMounting status:readOnly ? @"Mounting read-only through FSKit…" :
	    @"Mounting through FSKit…"];
	NSUInteger request = _requestNumber;
	request_mount(FSClient.sharedInstance, resource, readOnly, ^(NSURL *path, NSError *error) {
		dispatch_async(dispatch_get_main_queue(), ^{
			[self mountCompleted:path error:error];
		});
	});
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 45 * NSEC_PER_SEC),
	    dispatch_get_main_queue(), ^{
		if (self->_state == HostMounting && request == self->_requestNumber)
			self->_statusLabel.stringValue = @"Waiting for FSKit to report the mount result.";
	});
}

- (void)mountCompleted:(NSURL *)path error:(NSError *)error
{
	if (_state != HostMounting)
		return;
	if (error != nil && path == nil) {
		[self endMountWithStatus:[NSString stringWithFormat:
		    @"FSKit could not mount the pool. %@", error.localizedDescription]];
		return;
	}
	_mountURL = mount_path(path);
	_addFinderLocation = error == nil;
	[self setState:HostMounted status:@"Waiting to verify the mount point reported by FSKit…"];
	[self refreshMount:nil];
	if (_state == HostMounted && _mountURL != nil) {
		_mountWatch = [NSTimer scheduledTimerWithTimeInterval:2 target:self
		    selector:@selector(refreshMount:) userInfo:nil repeats:YES];
		NSUInteger request = _requestNumber;
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC),
		    dispatch_get_main_queue(), ^{
			if (self->_state == HostMounted && !self->_hasMountID && request == self->_requestNumber)
				self->_statusLabel.stringValue = @"The FSKit mount point could not be verified. "
				    "Check whether the volume appears in Finder.";
		});
	}
	if (_mountURL == nil && _state == HostMounted)
		_statusLabel.stringValue = @"FSKit did not return a usable mount point. "
		    "Check whether the volume appears in Finder.";
}

- (void)refreshMount:(NSTimer *)timer
{
	(void)timer;
	if (_state != HostMounted || _mountURL == nil)
		return;
	struct statfs entry;
	int error = find_mount(_mountURL, _pool, _hasMountID ? &_mountID : NULL, &entry);
	if (error == ENOENT && _hasMountID) {
		[self endMountWithStatus:@"Volume unmounted."];
		return;
	}
	if (error != 0)
		return;
	NSURL *url = mount_path([NSURL fileURLWithFileSystemRepresentation:entry.f_mntonname
	    isDirectory:YES relativeToURL:nil]);
	if (url == nil)
		return;
	if (!_hasMountID || ![url isEqual:_mountURL]) {
		_mountID = entry.f_fsid;
		_hasMountID = YES;
		_mountURL = url;
		_statusLabel.stringValue = [NSString stringWithFormat:@"Mounted %@at %@",
		    (entry.f_flags & MNT_RDONLY) ? @"read-only " : @"", url.path];
		[self updateControls];
	}
	if (_addFinderLocation) {
		_addFinderLocation = NO;
		add_finder_volume(url, _pool, &entry);
	}
}

- (void)reveal:(id)sender
{
	(void)sender;
	[self refreshMount:nil];
	if (_state != HostMounted || !_hasMountID || _mountURL == nil)
		return;
	if (![NSWorkspace.sharedWorkspace openURL:_mountURL])
		_statusLabel.stringValue = @"Finder could not open the volume.";
}

- (NSString *)diskutilUnmountError:(NSURL *)url
{
	NSTask *task = [[NSTask alloc] init];
	task.executableURL = [NSURL fileURLWithPath:@"/usr/sbin/diskutil"];
	task.arguments = @[@"unmount", url.path];
	task.environment = helper_environment();
	task.currentDirectoryURL = [NSURL fileURLWithPath:@"/" isDirectory:YES];
	task.standardInput = NSFileHandle.fileHandleWithNullDevice;
	task.standardOutput = NSFileHandle.fileHandleWithNullDevice;
	task.standardError = NSFileHandle.fileHandleWithNullDevice;
	NSError *error;
	if (![task launchAndReturnError:&error])
		return (error.localizedDescription ?: @"Could not start diskutil.");
	[task waitUntilExit];
	if (task.terminationReason == NSTaskTerminationReasonExit && task.terminationStatus == 0)
		return (nil);
	return (@"diskutil could not unmount the volume. Close files on the volume and try again.");
}

- (void)unmount:(id)sender
{
	(void)sender;
	if (_state != HostMounted || !_hasMountID || _mountURL == nil)
		return;
	[self setState:HostUnmounting status:@"Unmounting the volume…"];
	NSURL *path = _mountURL;
	NSString *pool = _pool;
	fsid_t identity = _mountID;
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		struct statfs entry;
		int error = find_mount(path, pool, &identity, &entry);
		NSString *diskutilError = nil;
		if (error == 0) {
			NSURL *url = mount_path([NSURL fileURLWithFileSystemRepresentation:entry.f_mntonname
			    isDirectory:YES relativeToURL:nil]);
			if (url == nil)
				error = EPERM;
			else if (!matches_mount_point(url, &entry))
				error = EAGAIN;
			else if (unmount(url.fileSystemRepresentation, MNT_NOFOLLOW | MNT_NOBLOCK) != 0) {
				error = errno;
				if (error == EPERM || error == EACCES) {
					if (!matches_mount_point(url, &entry)) {
						error = EAGAIN;
					} else {
						diskutilError = [self diskutilUnmountError:url];
						error = diskutilError == nil ? 0 : EIO;
					}
				}
				if (error == ENOENT)
					error = EAGAIN;
			}
		}
		if (error == 0) {
			error = find_mount(path, pool, &identity, &entry);
			if (error == 0)
				error = EBUSY;
		}
		dispatch_async(dispatch_get_main_queue(), ^{
			if (error == ENOENT) {
				[self endMountWithStatus:@"Volume unmounted."];
			} else {
				NSString *hint = error == EBUSY ? @" Close files on the volume and try again." : @"";
				NSString *reason = diskutilError ?: [NSString stringWithFormat:@"%@.%@",
				    @(strerror(error)), hint];
				[self setState:HostMounted status:[NSString stringWithFormat:
				    @"Could not unmount the volume. %@", reason]];
				[self completeQuit:NO];
			}
		});
	});
}

- (void)endMountWithStatus:(NSString *)status
{
	[_mountWatch invalidate];
	_mountWatch = nil;
	_hasMountID = NO;
	_addFinderLocation = NO;
	_mountURL = nil;
	_pool = nil;
	if (_externalSession) {
		_externalSession = NO;
		[self setState:HostIdle status:status];
		[self completeQuit:YES];
		return;
	}
	[self stopHelperWithStatus:status];
}

- (void)stopHelperWithStatus:(NSString *)status
{
	_stopMessage = status;
	[self setState:HostStopping status:@"Waiting for the pool helper to export the pool…"];
	if (_task.running)
		[_task terminate];
	else if (_task == nil) {
		[self setState:HostIdle status:status];
		[self completeQuit:YES];
		return;
	}
	NSUInteger request = _requestNumber;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC),
	    dispatch_get_main_queue(), ^{
		if (self->_state == HostStopping && request == self->_requestNumber)
			self->_statusLabel.stringValue = @"Waiting for the pool helper to finish. "
			    "It remains available while a volume is using it.";
	});
	[self finishHelperIfExited];
}

- (void)helperExited:(NSTask *)task
{
	if (task != _task)
		return;
	_helperExited = YES;
	[self finishHelperIfExited];
}

- (void)finishHelperIfExited
{
	if (!_helperExited || !_outputEnded || _task == nil)
		return;
	BOOL stopping = _state == HostStopping;
	int exitStatus = _task.terminationStatus;
	NSString *last = _lastLine;
	NSString *detail = last != nil && ![last hasPrefix:@"Serving zfs://localhost/"] ? last :
	    [NSString stringWithFormat:@"Exit status %d.", exitStatus];
	[_output closeFile];
	_output = nil;
	_task = nil;
	if (stopping) {
		NSString *result = exitStatus == 0 ? _stopMessage : [NSString stringWithFormat:
		    @"%@ The pool helper reported an error. %@", _stopMessage, detail];
		_stopMessage = nil;
		[self setState:HostIdle status:result];
		[self completeQuit:exitStatus == 0];
	} else if (_state == HostStarting) {
		[self setState:HostIdle status:[NSString stringWithFormat:
		    @"The pool helper exited before it was ready. %@", detail]];
	} else {
		_statusLabel.stringValue = [NSString stringWithFormat:
		    @"The pool helper exited unexpectedly. %@", detail];
	}
}

- (void)completeQuit:(BOOL)allow
{
	if (_quitRequested) {
		_quitRequested = NO;
		[NSApp replyToApplicationShouldTerminate:allow];
	}
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)application
{
	(void)application;
	switch (_state) {
	case HostIdle:
	case HostChecking:
		return (NSTerminateNow);
	case HostStarting:
		_quitRequested = YES;
		[self stopHelperWithStatus:@"Pool helper stopped."];
		return (NSTerminateLater);
	case HostMounting:
		_statusLabel.stringValue = @"Wait for FSKit to finish mounting before quitting.";
		return (NSTerminateCancel);
	case HostMounted:
		if (!_hasMountID) {
			_statusLabel.stringValue = @"The mount point could not be verified. "
			    "Check whether the volume appears in Finder.";
			return (NSTerminateCancel);
		}
		_quitRequested = YES;
		[self unmount:nil];
		return (NSTerminateLater);
	case HostUnmounting:
	case HostStopping:
		_quitRequested = YES;
		return (NSTerminateLater);
	}
}

- (BOOL)windowShouldClose:(NSWindow *)window
{
	(void)window;
	[NSApp terminate:nil];
	return (NO);
}
@end

#ifndef ZFS_FSKIT_ACTIVATOR_TESTING
int
main(int argc, char *argv[])
{
	@autoreleasepool {
		if (argc == 1) {
			NSApplication *app = NSApplication.sharedApplication;
			__attribute__((objc_precise_lifetime)) ZFSHost *host = [[ZFSHost alloc] init];
			app.delegate = host;
			[app run];
			return (0);
		}
		if (argc == 4 && !strcmp(argv[1], "volume-label")) {
			NSString *pool = [NSString stringWithUTF8String:argv[2]];
			errno = 0;
			uint64_t guid = strtoull(argv[3], NULL, 10);
			if (!valid_pool(pool) || !guid || errno || *argv[3] == '0' ||
			    strspn(argv[3], "0123456789") != strlen(argv[3]))
				return (1);
			NSDictionary *label = zfs_volume_label(pool, guid);
			NSData *data = [NSJSONSerialization dataWithJSONObject:label ?: @{}
			    options:0 error:NULL];
			if (!data || fwrite(data.bytes, 1, data.length, stdout) != data.length)
				return (1);
			return (0);
		}
		if (argc == 2 && !strcmp(argv[1], "list"))
			return (list_cli(FSClient.sharedInstance));
		if (argc == 3 && !strcmp(argv[1], "probe-runtime"))
			return (probe_module_cli(FSClient.sharedInstance, argv[2]));
		if ((argc == 3 || (argc == 4 && !strcmp(argv[3], "ro"))) &&
		    !strcmp(argv[1], "mount"))
			return (mount_cli(argv[2], argc == 4, NO));
		if (argc == 3 && !strcmp(argv[1], "mount-startup"))
			return (mount_cli(argv[2], NO, YES));
		if (argc == 4 && !strcmp(argv[1], "refresh-finder"))
			return (refresh_finder_cli(argv[2], argv[3]));
		fprintf(stderr, "Usage: %s [list | probe-runtime CHALLENGE | mount zfs://localhost/<pool> [ro] | refresh-finder POOL PATH]\n", argv[0]);
		return (1);
	}
}
#endif
