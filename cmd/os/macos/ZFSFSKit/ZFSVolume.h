/*
 * Copyright (c) 2025 Jorgen Lundman <lundman@lundman.net>
 */

#pragma once

#import <Foundation/Foundation.h>
#import <FSKit/FSKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef struct zfs_fskit_remote zfs_fskit_remote_t;

/* The two generations of read/write protocols share selectors but have
 * different reply ABIs. Advertise exactly one generation per binary. */
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 270000 && __MAC_OS_X_VERSION_MIN_REQUIRED >= 270000
#define ZFS_FSKIT_HANDLERS 1
@interface ZFSVolume : FSVolume <FSVolumeHandler, FSVolumeReadWriteHandler,
    FSVolumeDataCacheHandler, FSVolumeRenameHandler, FSVolumeXattrHandler>
#else
#define ZFS_FSKIT_HANDLERS 0
@interface ZFSVolume : FSVolume <FSVolumeOperations, FSVolumeReadWriteOperations,
    FSVolumeOpenCloseOperations, FSVolumeRenameOperations, FSVolumeXattrOperations>
#endif

/* A block resource uses the embedded read-only engine. */
- (instancetype)initWithPoolName:(NSString *)poolName poolGUID:(uint64_t)poolGUID;

/* Takes ownership of remote; the URL volume honors a read-only mount option. */
- (instancetype)initWithPoolName:(NSString *)poolName
                        poolGUID:(uint64_t)poolGUID
                          remote:(zfs_fskit_remote_t * _Nullable)remote
                        readOnly:(BOOL)readOnly;

/* Used by both deactivation and resource unload. Idempotent. */
- (int)finishWithForce:(BOOL)force;

@end

#ifdef ZFS_FSKIT_NO_EXTENSION_MAIN
/* Exercise core callbacks directly in the fixtures. This declaration has
 * no implementation and adds no protocol conformance to the extension. */
@interface ZFSVolume (CoreTests) <FSVolumeOperations, FSVolumeOpenCloseOperations,
    FSVolumeRenameOperations, FSVolumeXattrOperations>
- (void)readBytesFromFile:(FSItem *)item offset:(off_t)offset length:(size_t)length
               intoBuffer:(FSMutableFileDataBuffer *)buffer
             replyHandler:(void (^)(size_t, NSError * _Nullable))reply;
- (void)writeBytes:(NSData *)data toFile:(FSItem *)item atOffset:(off_t)offset
      replyHandler:(void (^)(size_t, NSError * _Nullable))reply;
@end
#endif

NSUUID *ZFSPoolUUID(uint64_t poolGUID);
NSString * _Nullable ZFSVolumeDisplayName(NSString *pool, uint64_t guid);
BOOL ZFSReadOnlyMountRequested(FSTaskOptions * _Nullable options);

NS_ASSUME_NONNULL_END
