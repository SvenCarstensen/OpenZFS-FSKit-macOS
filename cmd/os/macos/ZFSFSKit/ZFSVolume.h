/*
 * Copyright (c) 2025 Jorgen Lundman <lundman@lundman.net>
 */

#pragma once

#import <Foundation/Foundation.h>
#import <FSKit/FSKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef struct zfs_fskit_remote zfs_fskit_remote_t;

@interface ZFSVolume : FSVolume <FSVolumeOperations, FSVolumeReadWriteOperations,
    FSVolumeOpenCloseOperations, FSVolumeRenameOperations, FSVolumeXattrOperations>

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

NSUUID *ZFSPoolUUID(uint64_t poolGUID);
NSString * _Nullable ZFSVolumeDisplayName(NSString *pool, uint64_t guid);
BOOL ZFSReadOnlyMountRequested(FSTaskOptions * _Nullable options);

NS_ASSUME_NONNULL_END
