/*
 * CDDL HEADER START
 *
 * The contents of this file are subject to the terms of the
 * Common Development and Distribution License (the "License").
 *
 * CDDL HEADER END
 */
/*
 * Copyright (c) 2025 Jorgen Lundman <lundman@lundman.net>
 *
 * An FSUnaryFileSystem for read-only block devices and explicitly mounted
 * userspace ZFS pools.
 */

#import <Foundation/Foundation.h>
#import <FSKit/FSKit.h>

/* NSExtensionMain is part of Foundation but has no standalone header
 * on macOS CLI/automake builds.  Forward-declare it directly.
 * (Swift @main / UnaryFileSystemExtension synthesises this for Swift;
 * in ObjC we still need an explicit main() that calls it.)
 */
extern int NSExtensionMain(int argc, char *argv[]);

#include <fcntl.h>
#include <string.h>
#include <sys/syslimits.h>
#include "fskit_client.h"
/* fskit_register_device / fskit_unregister_device from fskit_posix.c */
#include <sys/fskit_posix.h>

#import "ZFSVolume.h"
#import "MountURL.h"
#include "RuntimeProbe.h"

/* ---- ZFSFileSystem ---- */

/*
 * FSManageableResourceMaintenanceOperations is required for all
 * FSUnaryFileSystem implementations that use FSBlockDeviceResource.
 * FSKit will not proceed past the check phase without it.
 *
 * For ZFS, the pool was already imported cleanly via spa_import, so
 * startCheck reports immediate success.  startFormat is not supported.
 */
@interface ZFSFileSystem : FSUnaryFileSystem
    <FSUnaryFileSystemOperations, FSManageableResourceMaintenanceOperations>
@end

@implementation ZFSFileSystem {
	ZFSVolume *_volume;
	NSString *_blockPath;
	NSString *_rawPath;
}

- (instancetype)init
{
	self = [super init];
	if (self)
		zfs_fskit_init();
	return (self);
}

/* A generic URL selects only the pool name. The service endpoint is fixed. */
static NSString *
pool_from_resource(FSResource *resource, BOOL *runtime_probe)
{
	*runtime_probe = NO;
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 260000
	if (@available(macOS 26.0, *)) {
		if (![resource isKindOfClass:[FSGenericURLResource class]])
			return (nil);
		NSURL *url = ((FSGenericURLResource *)resource).url;
		NSURLComponents *parts = [NSURLComponents componentsWithURL:url
		    resolvingAgainstBaseURL:NO];
		if (parts.scheme == nil || parts.host == nil ||
		    [parts.scheme caseInsensitiveCompare:@"zfs"] != NSOrderedSame ||
		    [parts.host caseInsensitiveCompare:@"localhost"] != NSOrderedSame ||
		    parts.port != nil || parts.user != nil || parts.password != nil ||
		    parts.fragment != nil || ![parts.path hasPrefix:@"/"])
			return (nil);
		NSString *pool = [parts.path substringFromIndex:1];
		const char *bytes = pool.UTF8String;
		if ([parts.percentEncodedQuery isEqualToString:@FSKIT_RUNTIME_PROBE_QUERY]) {
			*runtime_probe = fskit_runtime_probe_name(bytes);
			return (*runtime_probe ? pool : nil);
		}
		if (!zfs_mount_url_query_valid(parts))
			return (nil);
		NSUInteger length = [pool lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
		if (bytes == NULL || length == 0 || length >= 256 ||
		    !((*bytes >= 'a' && *bytes <= 'z') || (*bytes >= 'A' && *bytes <= 'Z')) ||
		    strspn(bytes, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
		    "0123456789-_.: ") != length)
			return (nil);
		return (pool);
	}
#endif
	return (nil);
}

static FSProbeResult *
probe_result(NSString *pool, uint64_t guid)
{
	if (pool == nil || guid == 0)
		return ([FSProbeResult notRecognizedProbeResult]);
	FSContainerIdentifier *cid = [[FSContainerIdentifier alloc]
	    initWithUUID:ZFSPoolUUID(guid)];
	return ([FSProbeResult usableProbeResultWithName:pool containerID:cid]);
}

/* Read the first two vdev labels through the FSKit block resource. */
static int
probe_block(FSBlockDeviceResource *block, char pool[256], uint64_t *guid)
{
	const size_t labelSize = 256 * 1024;
	void *label = malloc(labelSize);
	if (label == NULL)
		return (ENOMEM);
	int rc = ENODEV;
	for (off_t i = 0; i < 2; i++) {
		NSError *readError = nil;
		size_t got = [block readInto:label startingAt:i * (off_t)labelSize
		    length:labelSize error:&readError];
		if (readError == nil && got == labelSize &&
		    zfs_fskit_probe_buf(label, got, pool, 256, guid) == 0) {
			rc = 0;
			break;
		}
	}
	free(label);
	return (rc);
}

- (void)probeResource:(FSResource *)resource
         replyHandler:(void (^)(FSProbeResult *_Nullable result,
                                NSError *_Nullable error))reply
{
	if (![resource isKindOfClass:[FSBlockDeviceResource class]]) {
		BOOL runtime_probe;
		NSString *pool = pool_from_resource(resource, &runtime_probe);
		uint64_t guid = 0;
		int rc = pool == nil ? ENODEV :
		    zfs_fskit_remote_probe(pool.UTF8String, &guid);
		if (runtime_probe) {
			reply([FSProbeResult notRecognizedProbeResult], nil);
			return;
		}
		if (rc != 0 && rc != ENODEV && rc != ENOENT) {
			reply(nil, fs_errorForPOSIXError(rc));
			return;
		}
		NSString *label = ZFSVolumeDisplayName(pool, guid);
		reply(probe_result(label ?: pool, guid), nil);
		return;
	}

	char pool[256] = {0};
	uint64_t guid = 0;
	int rc = probe_block((FSBlockDeviceResource *)resource, pool, &guid);
	if (rc != 0 && rc != ENODEV) {
		reply(nil, fs_errorForPOSIXError(rc));
		return;
	}
	NSString *name = rc == 0 ? [NSString stringWithUTF8String:pool] : nil;
	reply(probe_result(name, guid), nil);
}

- (void)loadResource:(FSResource *)resource options:(FSTaskOptions *)options
        replyHandler:(void (^)(FSVolume *, NSError *))reply
{
	@synchronized (self) {
		if (_volume != nil) {
			reply(nil, fs_errorForPOSIXError(EBUSY));
			return;
		}
		int rc = [resource isKindOfClass:[FSBlockDeviceResource class]] ?
		    [self loadBlock:(FSBlockDeviceResource *)resource] :
		    [self loadURL:resource options:options];
		if (rc != 0) {
			NSError *error = fs_errorForPOSIXError(rc);
			self.containerStatus = [FSContainerStatus blockedWithStatus:error];
			reply(nil, error);
			return;
		}
		/* FSKit expects a valid container state before the reply. */
		self.containerStatus = [FSContainerStatus ready];
		reply(_volume, nil);
	}
}

- (int)loadURL:(FSResource *)resource options:(FSTaskOptions *)options
{
	BOOL runtime_probe;
	NSString *pool = pool_from_resource(resource, &runtime_probe);
	if (pool == nil)
		return (EINVAL);
	uint64_t guid = 0;
	int rc = zfs_fskit_remote_probe(pool.UTF8String, &guid);
	if (runtime_probe)
		return (ENODEV);
	if (rc != 0)
		return (rc);
	if (guid == 0)
		return (EIO);
	zfs_fskit_remote_t *remote = NULL;
	rc = zfs_fskit_remote_open_mount(pool.UTF8String, guid, &remote);
	if (rc != 0)
		return (rc);
	if (remote == NULL)
		return (EIO);
	_volume = [[ZFSVolume alloc] initWithPoolName:pool poolGUID:guid remote:remote
	    readOnly:ZFSReadOnlyMountRequested(options)];
	return (_volume == nil ? ENOMEM : 0);
}

- (void)unregisterBlockPaths
{
	if (_rawPath != nil)
		fskit_unregister_device(_rawPath.UTF8String);
	if (_blockPath != nil && ![_blockPath isEqualToString:_rawPath])
		fskit_unregister_device(_blockPath.UTF8String);
	_blockPath = nil;
	_rawPath = nil;
}

- (int)loadBlock:(FSBlockDeviceResource *)block
{
	char pool[256] = {0};
	uint64_t guid = 0;
	int rc = probe_block(block, pool, &guid);
	if (rc != 0)
		return (rc);
	NSString *poolName = [NSString stringWithUTF8String:pool];
	NSString *bsdName = block.BSDName;
	if (poolName == nil || guid == 0 || bsdName.length == 0)
		return (EINVAL);
	NSString *blockPath = [@"/dev/" stringByAppendingString:bsdName];
	NSString *rawPath = [bsdName hasPrefix:@"disk"] ?
	    [@"/dev/r" stringByAppendingString:bsdName] : blockPath;
	const char *blockName = blockPath.UTF8String;
	const char *rawName = rawPath.UTF8String;
	int devfd = -1;
	/* Reuse the pre-opened FSKit device descriptor when available. */
	for (int fd = 3; fd < 512; fd++) {
		char path[PATH_MAX];
		if (fcntl(fd, F_GETPATH, path) == 0 &&
		    (strcmp(path, blockName) == 0 || strcmp(path, rawName) == 0)) {
			devfd = fd;
			break;
		}
	}
	if (devfd >= 0) {
		uint64_t blockSize = block.blockSize;
		if (blockSize == 0 || block.blockCount > UINT64_MAX / blockSize)
			return (EINVAL);
		uint64_t bytes = block.blockCount * blockSize;
		/* Supply capacity while the sandbox blocks disk ioctls. */
		fskit_register_device(rawName, bytes);
		if (![blockPath isEqualToString:rawPath])
			fskit_register_device(blockName, bytes);
		_blockPath = blockPath;
		_rawPath = rawPath;
		rc = zfs_fskit_pool_import_fd(pool, guid, devfd);
	} else {
		rc = zfs_fskit_pool_import(pool, guid, bsdName.UTF8String);
	}
	if (rc == 0) {
		_volume = [[ZFSVolume alloc] initWithPoolName:poolName poolGUID:guid];
		if (_volume != nil)
			return (0);
		zfs_fskit_pool_export(pool);
		rc = ENOMEM;
	}
	[self unregisterBlockPaths];
	return (rc);
}

/* ---- FSManageableResourceMaintenanceOperations ---- */

/*
 * startCheckWithTask:options:error: — ZFS pools are self-verifying;
 * if spa_import succeeded, the pool is consistent.  Report immediate
 * success so FSKit can proceed to activateWithOptions: → mount.
 */
- (NSProgress * _Nullable)startCheckWithTask:(FSTask *)task
                                     options:(FSTaskOptions *)options
                                       error:(NSError **)error
{
	NSLog(@"ZFSFileSystem: startCheck: ZFS pool is self-consistent "
	    "(pool imported OK) — reporting immediate pass");
	NSProgress *progress = [[NSProgress alloc] initWithParent:nil
	                                                 userInfo:nil];
	progress.totalUnitCount = 1;
	progress.completedUnitCount = 1;

	/* Give FSKit the returned progress before notifying task completion. */
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_MSEC),
	    dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		NSLog(@"ZFSFileSystem: startCheck: didCompleteWithError:nil");
		[task didCompleteWithError:nil];
	});
	return (progress);
}

/*
 * startFormatWithTask:options:error: — creating a new pool is not
 * supported via FSKit (use zpool create instead).
 */
- (NSProgress * _Nullable)startFormatWithTask:(FSTask *)task
                                      options:(FSTaskOptions *)options
                                        error:(NSError **)error
{
	NSLog(@"ZFSFileSystem: startFormat: not supported");
	if (error)
		*error = fs_errorForPOSIXError(ENOTSUP);
	return (nil);
}

- (void)unloadResource:(FSResource *)resource
               options:(FSTaskOptions *)options
          replyHandler:(void (^)(NSError *))reply
{
	@synchronized (self) {
		int rc = [_volume finishWithForce:NO];
		if (rc != 0) {
			reply(fs_errorForPOSIXError(rc));
			return;
		}
		[self unregisterBlockPaths];
		_volume = nil;
		self.containerStatus = [FSContainerStatus notReadyWithStatus:
		    fs_errorForPOSIXError(ENODEV)];
		reply(nil);
	}
}

@end

/* ---- Extension entry point ---- */

/*
 * NSExtensionMain() is the correct entry point for all NSExtension /
 * ExtensionKit extensions (confirmed by nm on Apple's own FSKit agents).
 * It reads EXExtensionPrincipalClass from Info.plist, instantiates
 * ZFSFileSystem, registers it with the FSKit framework, then runs the
 * XPC service event loop indefinitely.  Do NOT manually instantiate the
 * principal class here — NSExtensionMain owns that lifecycle.
 *
 * Our old hand-rolled main() exited immediately, so fskitd would get a
 * dead XPC connection and never call probeResource:.
 */
#ifndef ZFS_FSKIT_NO_EXTENSION_MAIN
int
main(int argc, char *argv[])
{
	return (NSExtensionMain(argc, argv));
}
#endif
