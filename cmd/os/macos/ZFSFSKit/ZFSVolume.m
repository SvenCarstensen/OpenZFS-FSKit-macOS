/*
 * Copyright (c) 2025 Jorgen Lundman <lundman@lundman.net>
 */

#define FSKIT_NO_POSIX_WRAPPER
#import "ZFSVolume.h"
#import "VolumeLabel.h"
#import "DirectoryRemainder.h"
#import "XattrDiagnostics.h"
#include <errno.h>
#include <limits.h>
#include <os/log.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include "fskit_client.h"

@interface ZFSItem : FSItem
@property (nonatomic) uint64_t object;
@property (nonatomic) uint64_t parent;
@property (nonatomic) FSDirectoryVerifier verifier;
/* Set once on issue. The gate never retains the volume. */
@property (nonatomic, strong) NSObject *attributeGate;
@property (nonatomic) NSUInteger waitingReaders;
@property (nonatomic) BOOL retiring;
/* FSKit keeps open state per object, including through hard-link aliases. */
@property (nonatomic) NSUInteger pendingWritableOpens;
@property (nonatomic) BOOL requiresFinalClose;
@property (nonatomic) NSUInteger deferredAppendWrites;
@property (nonatomic) BOOL hasCompanion;
@property (nonatomic) BOOL hasProvenanceCompanion;
/* A hint for a live existence check, never cached evidence of absence. */
@property (nonatomic, strong) FSFileName *probeName;
@property (nonatomic, strong) NSData *finalAttributes;
@property (nonatomic) int finalAttributeError;
@end

@implementation ZFSItem
@end

@interface ZFSDeferredAppend : NSObject
@property (nonatomic, strong) ZFSItem *item;
@property (nonatomic, strong) dispatch_group_t completion;
@property (nonatomic) size_t length;
@property (nonatomic) int error;
@end

@implementation ZFSDeferredAppend
@end

typedef struct {
	NSTimeInterval started;
	NSTimeInterval lastProgress;
	uint64_t lastEOF;
	int64_t delay;
} ZFSAppendWait;

NSString *
ZFSVolumeDisplayName(NSString *pool, uint64_t guid)
{
	return (zfs_volume_label(pool, guid)[@"name"]);
}

NSUUID *
ZFSPoolUUID(uint64_t poolGUID)
{
	uuid_t uuid = {0};
	memcpy(uuid, &poolGUID, sizeof (poolGUID));
	return ([[NSUUID alloc] initWithUUIDBytes:uuid]);
}

BOOL
ZFSReadOnlyMountRequested(FSTaskOptions *options)
{
	for (NSString *argument in options.taskOptions) {
		if ([argument isEqualToString:@"--rdonly"] ||
		    [argument isEqualToString:@"-r"])
			return (YES);
		NSString *flags = [argument hasPrefix:@"-o"] ?
		    [argument substringFromIndex:2] : argument;
		if ([[flags componentsSeparatedByString:@","] containsObject:@"ro"])
			return (YES);
	}
	return (NO);
}

static NSError *
posix_error(int rc)
{
	return (rc == 0 ? nil : fs_errorForPOSIXError(rc));
}

static const char archive_sync_prefix[] = "org.openzfsonosx.fskit.archive-sync-v1.";

static BOOL
archive_sync_name(NSData *name)
{
	size_t prefix = sizeof (archive_sync_prefix) - 1;
	return (name.length >= prefix &&
	    !memcmp(name.bytes, archive_sync_prefix, prefix));
}

static BOOL
valid_archive_sync_name(NSData *name)
{
	size_t prefix = sizeof (archive_sync_prefix) - 1;
	if (name.length != prefix + 32)
		return (NO);
	const unsigned char *bytes = name.bytes;
	for (size_t i = prefix; i < name.length; i++) {
		unsigned char c = bytes[i];
		if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')))
			return (NO);
	}
	return (YES);
}

/* FSFileName can contain native filename bytes that aren't UTF-8. */
static int
copy_component(FSFileName *name, char dst[NAME_MAX + 1], BOOL lookup)
{
	NSData *data = name.data;
	const void *bytes = data.bytes;
	size_t length = data.length;
	if (length > NAME_MAX)
		return (ENAMETOOLONG);
	if (length == 0 || memchr(bytes, '\0', length) ||
	    memchr(bytes, '/', length))
		return (EINVAL);
	memcpy(dst, bytes, length);
	dst[length] = '\0';
	if (!lookup && (strcmp(dst, ".") == 0 || strcmp(dst, "..") == 0))
		return (EINVAL);
	return (0);
}

static int
prepare_timestamps_and_flags(FSItemSetAttributesRequest *attrs,
    zfs_fskit_metadata_t *change, FSItemAttribute *consumed)
{
	if ([attrs isValid:FSItemAttributeAccessTime]) {
		change->fields |= ZFS_FSKIT_META_ATIME;
		change->atime = attrs.accessTime;
		*consumed |= FSItemAttributeAccessTime;
	}
	if ([attrs isValid:FSItemAttributeModifyTime]) {
		change->fields |= ZFS_FSKIT_META_MTIME;
		change->mtime = attrs.modifyTime;
		*consumed |= FSItemAttributeModifyTime;
	}
	if ([attrs isValid:FSItemAttributeBirthTime]) {
		change->fields |= ZFS_FSKIT_META_BTIME;
		change->btime = attrs.birthTime;
		*consumed |= FSItemAttributeBirthTime;
	}
	if ([attrs isValid:FSItemAttributeFlags]) {
		uint32_t flags = attrs.flags;
		uint32_t writable = flags & ZFS_FSKIT_WRITABLE_FLAGS;
		const uint32_t sourceFlags = UF_COMPRESSED | UF_TRACKED;
		if (flags & ~(ZFS_FSKIT_WRITABLE_FLAGS | sourceFlags))
			return (ENOTSUP);
		/* Compression and document tracking are local to the source. */
		if (flags == 0 || writable != 0) {
			change->fields |= ZFS_FSKIT_META_FLAGS;
			change->flags = writable;
		}
		if (!(flags & sourceFlags))
			*consumed |= FSItemAttributeFlags;
	}
	return (0);
}

static FSItemAttribute
creation_attributes(FSItemSetAttributesRequest *attrs, const zfs_item_attrs_t *raw)
{
	FSItemAttribute consumed = 0;
	if ([attrs isValid:FSItemAttributeUID] && attrs.uid == raw->uid)
		consumed |= FSItemAttributeUID;
	if ([attrs isValid:FSItemAttributeGID] && attrs.gid == raw->gid)
		consumed |= FSItemAttributeGID;
	if ([attrs isValid:FSItemAttributeMode] &&
	    (attrs.mode & ALLPERMS) == (raw->mode & ALLPERMS))
		consumed |= FSItemAttributeMode;
	return (consumed);
}

static FSItemAttribute
prepare_ownership(FSItemSetAttributesRequest *attrs, zfs_fskit_metadata_t *change)
{
	FSItemAttribute consumed = 0;
	if ([attrs isValid:FSItemAttributeUID]) {
		change->fields |= ZFS_FSKIT_META_UID;
		change->uid = attrs.uid;
		consumed |= FSItemAttributeUID;
	}
	if ([attrs isValid:FSItemAttributeGID]) {
		change->fields |= ZFS_FSKIT_META_GID;
		change->gid = attrs.gid;
		consumed |= FSItemAttributeGID;
	}
	return (consumed);
}

static FSItemType
item_type(uint32_t mode)
{
	switch (mode & S_IFMT) {
	case S_IFREG: return (FSItemTypeFile);
	case S_IFDIR: return (FSItemTypeDirectory);
	case S_IFLNK: return (FSItemTypeSymlink);
	case S_IFBLK: return (FSItemTypeBlockDevice);
	case S_IFCHR: return (FSItemTypeCharDevice);
	case S_IFIFO: return (FSItemTypeFIFO);
	case S_IFSOCK: return (FSItemTypeSocket);
	default: return (FSItemTypeUnknown);
	}
}

/* The first cookies belong to FSKit and the synthetic dot entries. */
static const FSDirectoryCookie after_dot = 1;
static const FSDirectoryCookie after_dotdot = 2;

static const NSUInteger metadataCacheLimit = 64;
static const NSTimeInterval metadataCacheLifetime = 1.0;

struct lookup_attributes {
	zfs_item_attrs_t attrs;
	NSTimeInterval expires;
};

@implementation ZFSVolume {
	NSString *_poolName;
	uint64_t _poolGUID;
	zfs_fskit_remote_t *_remote;
	BOOL _isURLVolume;
	BOOL _readOnly;
	BOOL _finished;
	BOOL _nativeProvenance;
	XattrDiagnostics _xattrDiagnostics;
	dispatch_group_t _activeIO;
	NSMutableSet<ZFSDeferredAppend *> *_deferredAppends;
	NSObject *_deferredAppendGate;
	size_t _deferredAppendBytes;
	uint64_t _deferredAppendFailures;
	NSObject *_attributeGate;
	atomic_uint_fast64_t _localStale, _remoteStale, _queuedAttributes;
#if ZFS_FSKIT_HANDLERS
	atomic_uint_fast64_t _lastSpaceUpdate;
#endif
	NSObject *_ioLocks[64];
	ZFSDirectoryRemainder _directoryRemainder;
	uint64_t _root;
	FSDirectoryVerifier _lastVerifier;
	NSMutableDictionary<NSNumber *, ZFSItem *> *_items;
	NSMutableSet<NSNumber *> *_pendingReclaims;
	NSMutableDictionary<NSNumber *, NSData *> *_lookupAttributes;
	NSMutableDictionary<NSArray *, NSNumber *> *_negativeLookups;
}

- (instancetype)initWithPoolName:(NSString *)poolName poolGUID:(uint64_t)poolGUID
{
	return ([self initWithPoolName:poolName poolGUID:poolGUID remote:NULL
	    readOnly:YES]);
}

- (instancetype)initWithPoolName:(NSString *)poolName
                        poolGUID:(uint64_t)poolGUID
                          remote:(zfs_fskit_remote_t *)remote
                        readOnly:(BOOL)readOnly
{
	FSVolumeIdentifier *vid = [[FSVolumeIdentifier alloc]
	    initWithUUID:ZFSPoolUUID(poolGUID)];
	/* FSClient uses the loaded name to create the automatic mount point. */
	self = [super initWithVolumeID:vid
	    volumeName:[FSFileName nameWithString:poolName]];
	if (self) {
		_activeIO = dispatch_group_create();
		_deferredAppends = [[NSMutableSet alloc] init];
		_deferredAppendGate = [NSObject new];
		_attributeGate = [NSObject new];
		for (unsigned i = 0; i < 64; i++)
			_ioLocks[i] = [NSObject new];
		_poolName = [poolName copy];
		_poolGUID = poolGUID;
		_remote = remote;
		_nativeProvenance = remote && zfs_fskit_remote_provenance(remote);
		_isURLVolume = remote != NULL;
		_readOnly = remote == NULL || readOnly ||
		    zfs_fskit_remote_readonly(remote);
		_items = [[NSMutableDictionary alloc] init];
		_pendingReclaims = [[NSMutableSet alloc] init];
		if (remote != NULL) {
			_lookupAttributes = [[NSMutableDictionary alloc] init];
			_negativeLookups = [[NSMutableDictionary alloc] init];
		}
	} else if (remote != NULL) {
		zfs_fskit_remote_close(remote);
	}
	return (self);
}

- (void)dealloc
{
	if (_remote != NULL)
		zfs_fskit_remote_close(_remote);
}

/* File transfers and remote attribute reads pin the volume through _activeIO.
 * They leave the group before a callback and never re-enter the monitor
 * while holding a group lease. Mutations and teardown drain the group
 * under the monitor. */
- (ZFSItem *)itemForObject:(uint64_t)object parent:(uint64_t)parent
                      name:(FSFileName *)name
{
	ZFSItem *item = _items[@(object)];
	if (item == nil) {
		item = [[ZFSItem alloc] init];
		item.attributeGate = _attributeGate;
		item.object = object;
		item.parent = parent;
		item.probeName = name;
		item.verifier = ++_lastVerifier;
		_items[@(object)] = item;
	} else if (item.parent != parent || ![item.probeName.data isEqualToData:name.data]) {
		/* FSKit shares one object across aliases. An uncertain binding
		 * stays uncertain until reclaim, even after another lookup. */
		item.probeName = nil;
	}
	return (item);
}

- (ZFSItem *)liveItem:(FSItem *)item
{
	if (![item isKindOfClass:[ZFSItem class]])
		return (nil);
	ZFSItem *zitem = (ZFSItem *)item;
	return (_items[@(zitem.object)] == zitem ? zitem : nil);
}

- (FSItemID)fileID:(uint64_t)object
{
	return (object == _root ? FSItemIDRootDirectory : (FSItemID)object);
}

- (FSItemAttributes *)attributesFor:(const zfs_item_attrs_t *)raw
                            parent:(uint64_t)parent
{
	FSItemAttributes *attrs = [[FSItemAttributes alloc] init];
	attrs.type = item_type(raw->mode);
	attrs.mode = raw->mode & ALLPERMS;
	attrs.uid = raw->uid;
	attrs.gid = raw->gid;
	attrs.size = raw->size;
	attrs.allocSize = raw->size <= UINT64_MAX - 511 ?
	    (raw->size + 511) & ~(uint64_t)511 : raw->size;
	attrs.flags = raw->flags;
	attrs.linkCount = raw->nlink;
	attrs.fileID = [self fileID:raw->obj_id];
	if (_isURLVolume)
		attrs.supportsLimitedXAttrs = NO;
	if (raw->obj_id == _root)
		attrs.parentID = FSItemIDParentOfRoot;
	else if (S_ISDIR(raw->mode) && raw->parent_id != 0)
		attrs.parentID = [self fileID:raw->parent_id];
	else if (parent != 0)
		attrs.parentID = [self fileID:parent];
	attrs.accessTime = raw->atime;
	attrs.modifyTime = raw->mtime;
	attrs.changeTime = raw->ctime;
	attrs.birthTime = raw->btime;
	return (attrs);
}

- (int)statObject:(uint64_t)object into:(zfs_item_attrs_t *)attrs
{
	return (_remote != NULL ? zfs_fskit_remote_getattr(_remote, object,
	    attrs) : zfs_fskit_getattr(_poolName.UTF8String, object, attrs));
}

- (int)mutationError
{
	if (_finished)
		return (ENODEV);
	return (_readOnly ? EROFS : 0);
}

/* Deferred writeback releases its I/O lease so an earlier page can run.
 * The separate gate accounts for its retained bytes while it waits. */
- (ZFSDeferredAppend *)reserveDeferredAppend:(ZFSItem *)item length:(size_t)length
{
	const size_t maxBytes = 64 * 1024 * 1024;
	@synchronized (_deferredAppendGate) {
		if (_deferredAppends.count >= 16 || length > maxBytes - _deferredAppendBytes) {
			_deferredAppendFailures++;
			return (nil);
		}
		ZFSDeferredAppend *entry = [ZFSDeferredAppend new];
		entry.item = item;
		entry.length = length;
		entry.completion = dispatch_group_create();
		dispatch_group_enter(entry.completion);
		[_deferredAppends addObject:entry];
		_deferredAppendBytes += length;
		item.deferredAppendWrites++;
		return (entry);
	}
}

- (void)completeDeferredAppend:(ZFSDeferredAppend *)entry error:(int)error
{
	@synchronized (_deferredAppendGate) {
		entry.error = error;
		if (error != 0)
			_deferredAppendFailures++;
		entry.item.deferredAppendWrites--;
		_deferredAppendBytes -= entry.length;
		[_deferredAppends removeObject:entry];
		dispatch_group_leave(entry.completion);
	}
}

- (NSArray<ZFSDeferredAppend *> *)deferredAppendSnapshot:(uint64_t *)failures
{
	@synchronized (_deferredAppendGate) {
		*failures = _deferredAppendFailures;
		return (_deferredAppends.allObjects);
	}
}

- (BOOL)hasDeferredAppends
{
	@synchronized (_deferredAppendGate) {
		return (_deferredAppends.count != 0);
	}
}

- (uint64_t)deferredAppendFailures
{
	@synchronized (_deferredAppendGate) {
		return (_deferredAppendFailures);
	}
}

- (BOOL)hasDeferredAppend:(ZFSItem *)item
{
	@synchronized (_deferredAppendGate) {
		return (item.deferredAppendWrites != 0);
	}
}

/* The caller holds the volume monitor. Invalidate before a mutation since
 * an error can reach the caller after the transaction committed. */
- (void)invalidateMetadata
{
	ZFSDirectoryRemainderInvalidate(&_directoryRemainder);
	[_lookupAttributes removeAllObjects];
	[_negativeLookups removeAllObjects];
}

- (void)invalidateAttributesForObject:(uint64_t)object
{
	[_lookupAttributes removeObjectForKey:@(object)];
	ZFSDirectoryRemainderInvalidateAttributes(&_directoryRemainder, object);
}

- (void)cacheAttributes:(const zfs_item_attrs_t *)raw
{
	struct lookup_attributes snapshot = {
		.attrs = *raw,
		.expires = NSProcessInfo.processInfo.systemUptime + metadataCacheLifetime,
	};
	if (_lookupAttributes.count >= metadataCacheLimit)
		[_lookupAttributes removeAllObjects];
	_lookupAttributes[@(raw->obj_id)] = [NSData dataWithBytes:&snapshot
	    length:sizeof (snapshot)];
}

- (void)invalidateMetadataIfRemoteFailed
{
	if (_remote != NULL && zfs_fskit_remote_failed(_remote))
		[self invalidateMetadata];
}

- (int)reclaimObject:(NSNumber *)object retained:(bool *)retained
{
	*retained = false;
	int rc = _remote == NULL ? 0 : zfs_fskit_remote_reclaim_status(_remote,
	    object.unsignedLongLongValue, retained);
	/* A long free can commit ranges before failing. Keep an item live
	 * only if the service confirms no destructive operation began. */
	if (!*retained) {
		[_pendingReclaims removeObject:object];
		[_items removeObjectForKey:object];
	}
	return (rc == ENOENT ? 0 : rc);
}

/* The monitor is held and active I/O has drained. Only readers which entered
 * before the gate closed can consume this item's final metadata. Never look
 * up its object number again on their behalf after the handle is gone. */
- (int)retireItem:(ZFSItem *)item knownAttributes:(const zfs_item_attrs_t *)known
{
	BOOL waiting;
	@synchronized (_attributeGate) {
		item.retiring = YES;
		waiting = item.waitingReaders != 0;
	}
	NSData *final = nil;
	int error = 0;
	if (waiting) {
		zfs_item_attrs_t raw = {0};
		if (known != NULL)
			raw = *known;
		else
			error = [self statObject:item.object into:&raw];
		if (error == 0 && raw.obj_id != item.object)
			error = EIO;
		if (error == 0)
			final = [NSData dataWithBytes:&raw length:sizeof (raw)];
	}
	NSNumber *object = @(item.object);
	bool retained;
	int rc = [self reclaimObject:object retained:&retained];
	if (retained) {
		@synchronized (_attributeGate) {
			item.retiring = NO;
		}
	} else {
		item.finalAttributes = rc == 0 ? final : nil;
		item.finalAttributeError = rc == 0 ? error : rc;
	}
	return (rc);
}

- (int)finishWithForce:(BOOL)force
{
	@synchronized (self) {
		dispatch_group_wait(_activeIO, DISPATCH_TIME_FOREVER);
		if (_finished)
			return (0);
		if ([self hasDeferredAppends])
			return (EBUSY);
		int rc = _remote != NULL && !_readOnly ?
		    zfs_fskit_remote_sync(_remote) : 0;
		if (rc != 0 && !force)
			return (rc);
		[self invalidateMetadata];
		if (_remote != NULL) {
			BOOL attemptedDeletion = NO;
			for (NSNumber *object in _pendingReclaims.allObjects) {
				zfs_item_attrs_t raw;
				int reclaimError = zfs_fskit_remote_getattr(_remote,
				    object.unsignedLongLongValue, &raw);
				/* A linked item may still be in use through another name. */
				if (reclaimError == 0 && raw.nlink != 0)
					continue;
				bool retained;
				if (reclaimError == 0) {
					attemptedDeletion = YES;
					ZFSItem *item = _items[object];
					reclaimError = item != nil ?
					    [self retireItem:item knownAttributes:&raw] :
					    [self reclaimObject:object retained:&retained];
				} else if (reclaimError == ENOENT || reclaimError == ESTALE) {
					reclaimError = [self reclaimObject:object retained:&retained];
				}
				if (rc == 0)
					rc = reclaimError;
			}
			/* A failed reclaim can still have committed the deletion. */
			if (attemptedDeletion && !_readOnly) {
				int syncError = zfs_fskit_remote_sync(_remote);
				if (rc == 0)
					rc = syncError;
			}
			if (rc != 0 && !force)
				return (rc);
			zfs_fskit_remote_close(_remote);
			_remote = NULL;
		} else {
			zfs_fskit_pool_export(_poolName.UTF8String);
		}
		[_items removeAllObjects];
		[_pendingReclaims removeAllObjects];
		_finished = YES;
		report_xattr_summary(&_xattrDiagnostics);
		return (0);
	}
}

#pragma mark - Volume lifecycle

- (void)activateWithOptions:(FSTaskOptions *)options
               replyHandler:(void (^)(FSItem *, NSError *))reply
{
	@synchronized (self) {
		dispatch_group_wait(_activeIO, DISPATCH_TIME_FOREVER);
		if (_finished) {
			reply(nil, posix_error(ENODEV));
			return;
		}
		[self invalidateMetadata];
		_readOnly |= ZFSReadOnlyMountRequested(options);
		uint64_t root = 0;
		int rc = _remote != NULL ? zfs_fskit_remote_root_obj(_remote, &root) :
		    zfs_fskit_root_obj(_poolName.UTF8String, &root);
		if (rc == 0 && root == 0)
			rc = EIO;
		if (rc != 0) {
			reply(nil, posix_error(rc));
			return;
		}
		_root = root;
		reply([self itemForObject:root parent:0 name:nil], nil);
	}
}

- (void)deactivateWithOptions:(FSDeactivateOptions)options
                 replyHandler:(void (^)(NSError *))reply
{
	BOOL force = (options & FSDeactivateOptionsForce) != 0;
	reply(posix_error([self finishWithForce:force]));
}

- (void)mountWithOptions:(FSTaskOptions *)options
            replyHandler:(void (^)(NSError *))reply
{
	@synchronized (self) {
		dispatch_group_wait(_activeIO, DISPATCH_TIME_FOREVER);
		_readOnly |= ZFSReadOnlyMountRequested(options);
		/* The mount point is ready. FSKit uses the name after this
		 * callback for the mounted volume's ATTR_VOL_NAME. */
		if (!_finished && _isURLVolume) {
			NSString *label = ZFSVolumeDisplayName(_poolName, _poolGUID);
			if (label != nil)
				self.name = [FSFileName nameWithString:label];
		}
		reply(posix_error(_finished ? ENODEV : 0));
	}
}

- (void)unmountWithReplyHandler:(void (^)(void))reply
{
	/* Deactivation flushes and can report errors to FSKit. */
	reply();
}

#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 260400
- (FSMountOptions)requestedMountOptions API_AVAILABLE(macos(26.4))
{
	@synchronized (self) {
		dispatch_group_wait(_activeIO, DISPATCH_TIME_FOREVER);
		return (_readOnly ? FSMountOptionsReadOnly : 0);
	}
}

#endif

/* The monitor is held and active I/O has drained. Sync confirmed data even
 * when this barrier also has a deferred write failure to report. */
- (int)synchronizeAfterDeferredFailure:(BOOL)failed
{
	int rc = _finished ? ENODEV : 0;
	if (rc == 0 && !_readOnly) {
		rc = zfs_fskit_remote_sync(_remote);
		if (rc != 0)
			[self invalidateMetadata];
	}
	return (rc == 0 && failed ? EIO : rc);
}

- (void)synchronizeWithFlags:(FSSyncFlags)flags
                replyHandler:(void (^)(NSError *))reply
{
	uint64_t before = [self deferredAppendFailures];
	uint64_t after;
	NSArray<ZFSDeferredAppend *> *pending;
	@synchronized (self) {
		dispatch_group_wait(_activeIO, DISPATCH_TIME_FOREVER);
		pending = [self deferredAppendSnapshot:&after];
		if (pending.count == 0) {
			reply(posix_error([self synchronizeAfterDeferredFailure:before != after]));
			return;
		}
	}

	/* Later deferred writes must not postpone this barrier. */
	dispatch_group_t barrier = dispatch_group_create();
	dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
	for (ZFSDeferredAppend *entry in pending) {
		dispatch_group_enter(barrier);
		dispatch_group_notify(entry.completion, queue, ^{
			dispatch_group_leave(barrier);
		});
	}
	dispatch_group_notify(barrier, queue, ^{
		BOOL failed = before != after;
		for (ZFSDeferredAppend *entry in pending)
			failed |= entry.error != 0;
		int rc;
		@synchronized (self) {
			dispatch_group_wait(self->_activeIO, DISPATCH_TIME_FOREVER);
			rc = [self synchronizeAfterDeferredFailure:failed];
		}
		reply(posix_error(rc));
	});
}

- (BOOL)isVolumeRenameInhibited
{
	@synchronized (self) {
		dispatch_group_wait(_activeIO, DISPATCH_TIME_FOREVER);
		return (_finished || !_remote || _readOnly);
	}
}

- (void)setVolumeName:(FSFileName *)name
         replyHandler:(void (^)(FSFileName *, NSError *))reply
{
	@synchronized (self) {
		dispatch_group_wait(_activeIO, DISPATCH_TIME_FOREVER);
		NSString *label = [[NSString alloc] initWithData:name.data encoding:NSUTF8StringEncoding];
		if (_finished || !_remote || _readOnly || !zfs_valid_volume_label(label)) {
			reply(nil, posix_error(_finished ? ESTALE : _readOnly ? EROFS : EINVAL));
			return;
		}
		NSURL *url = zfs_volume_label_url(_poolGUID);
		NSDictionary *entry = @{@"pool":_poolName, @"name":label,
		    @"change":NSUUID.UUID.UUIDString};
		NSError *error = nil;
		NSData *data = [NSJSONSerialization dataWithJSONObject:entry options:0 error:&error];
		[self invalidateMetadata];
		if (!url || !data || ![data writeToURL:url options:NSDataWritingAtomic error:&error]) {
			reply(nil, error ?: posix_error(EIO));
			return;
		}
		reply([FSFileName nameWithString:label], nil);
	}
}

- (uint64_t)maximumFileSize { return (INT64_MAX); }
- (NSInteger)maximumLinkCount { return (32767); }
- (NSInteger)maximumNameLength { return (NAME_MAX); }
- (NSInteger)maximumXattrSize
{
	return (_isURLVolume ? ZFS_FSKIT_RESOURCE_FORK_MAX : 0);
}
/* The context-aware handler authorizes same-owner changes itself. */
- (BOOL)restrictsOwnershipChanges { return (!ZFS_FSKIT_HANDLERS); }
- (BOOL)truncatesLongNames { return (NO); }

- (FSVolumeSupportedCapabilities *)supportedVolumeCapabilities
{
	FSVolumeSupportedCapabilities *caps = [[FSVolumeSupportedCapabilities alloc] init];
	caps.supportsSymbolicLinks = YES;
	caps.supportsHardLinks = YES;
	caps.supportsSparseFiles = YES;
	caps.supports2TBFiles = YES;
	caps.supports64BitObjectIDs = YES;
	caps.supportsHiddenFiles = _isURLVolume;
	/* This volume-wide capability also covers directories. */
	caps.doesNotSupportImmutableFiles = !_isURLVolume;
	/* A bare object number cannot reauthorize an item after reclaim. */
	caps.supportsPersistentObjectIDs = NO;
	caps.caseFormat = FSVolumeCaseFormatSensitive;
	return (caps);
}

- (FSStatFSResult *)volumeStatistics
{
	FSStatFSResult *st = [[FSStatFSResult alloc] initWithFileSystemTypeName:@"zfs"];
	st.blockSize = 4096;
	@synchronized (self) {
		dispatch_group_wait(_activeIO, DISPATCH_TIME_FOREVER);
		uint64_t avail, used, availObjs, usedObjs;
		if (_remote != NULL && zfs_fskit_remote_statfs(_remote, &avail,
		    &used, &availObjs, &usedObjs) == 0) {
			st.usedBytes = used;
			st.availableBytes = avail;
			st.freeBytes = avail;
			st.totalBytes = avail + MIN(used, UINT64_MAX - avail);
			/* Like native ZFS statfs, estimate file slots from free blocks. */
			uint64_t freeFiles = MIN(availObjs, avail / (uint64_t)st.blockSize);
			st.freeFiles = freeFiles;
			st.totalFiles = freeFiles + MIN(usedObjs, UINT64_MAX - freeFiles);
		}
	}
	return (st);
}

#pragma mark - Attributes and lookup

/* Register before waiting for the volume monitor. Never acquire the monitor,
 * perform I/O or call FSKit while holding the gate. */
- (BOOL)beginAttributeRead:(FSItem *)item
{
	if (![item isKindOfClass:[ZFSItem class]])
		return (NO);
	ZFSItem *zitem = (ZFSItem *)item;
	if (zitem.attributeGate != _attributeGate)
		return (NO);
	@synchronized (_attributeGate) {
		if (zitem.retiring)
			return (NO);
		zitem.waitingReaders++;
		return (YES);
	}
}

/* Bound diagnostic traffic even during a large copy. No paths or IDs. */
static void
record_attribute_event(atomic_uint_fast64_t *counter, const char *event)
{
	uint64_t n = atomic_fetch_add_explicit(counter, 1, memory_order_relaxed) + 1;
	if ((n & (n - 1)) == 0)
		os_log(OS_LOG_DEFAULT, "FSKit getattr %{public}s count=%{public}llu",
		    event, (unsigned long long)n);
}

/* Consume an issue-time snapshot once, under the volume monitor. */
- (BOOL)takeCachedAttributes:(uint64_t)object into:(zfs_item_attrs_t *)raw
{
	[self invalidateMetadataIfRemoteFailed];
	NSNumber *key = @(object);
	NSData *cached = _lookupAttributes[key];
	if (cached == nil)
		return (NO);
	struct lookup_attributes snapshot;
	[cached getBytes:&snapshot length:sizeof (snapshot)];
	[_lookupAttributes removeObjectForKey:key];
	if (NSProcessInfo.processInfo.systemUptime >= snapshot.expires)
		return (NO);
	*raw = snapshot.attrs;
	return (YES);
}

- (void)getAttributes:(FSItemGetAttributesRequest *)request
               ofItem:(FSItem *)item
         replyHandler:(void (^)(FSItemAttributes *, NSError *))reply
{
	zfs_fskit_remote_t *remote;
	uint64_t object = 0, parent = 0;
	zfs_item_attrs_t raw = {0};
	FSItemAttributes *attrs = nil;
	int rc = ESTALE;
	BOOL fetch = NO;
	BOOL admitted = [self beginAttributeRead:item];
	@synchronized (self) {
		remote = _remote;
		if (admitted) {
			ZFSItem *reader = (ZFSItem *)item;
			BOOL last;
			@synchronized (_attributeGate) {
				reader.waitingReaders--;
				last = reader.waitingReaders == 0;
			}
			if (reader.retiring && !_finished &&
			    (remote == NULL || !zfs_fskit_remote_failed(remote))) {
				rc = reader.finalAttributeError;
				if (rc == 0 && reader.finalAttributes.length == sizeof (raw)) {
					[reader.finalAttributes getBytes:&raw length:sizeof (raw)];
					attrs = [self attributesFor:&raw parent:reader.parent];
					record_attribute_event(&_queuedAttributes, "before reclaim");
				} else if (rc == 0) {
					rc = ESTALE;
				}
			}
			if (last && reader.retiring)
				reader.finalAttributes = nil;
		}
		if (remote == NULL)
			dispatch_group_wait(_activeIO, DISPATCH_TIME_FOREVER);
		ZFSItem *zitem = [self liveItem:item];
		if (zitem != nil && remote == NULL) {
			rc = [self statObject:zitem.object into:&raw];
			if (rc == 0)
				attrs = [self attributesFor:&raw parent:zitem.parent];
		} else if (zitem != nil) {
			object = zitem.object;
			parent = zitem.parent;
			if ([self takeCachedAttributes:object into:&raw]) {
				attrs = [self attributesFor:&raw parent:parent];
				rc = 0;
			}
			if (rc != 0) {
				dispatch_group_enter(_activeIO);
				fetch = YES;
			}
		}
	}
	if (fetch) {
		@try {
			@synchronized (_ioLocks[object % 64]) {
				rc = zfs_fskit_remote_getattr(remote, object, &raw);
				if (rc == 0)
					attrs = [self attributesFor:&raw parent:parent];
			}
		} @finally {
			dispatch_group_leave(_activeIO);
		}
	}
	if (rc == ESTALE) {
		if (fetch)
			record_attribute_event(&_remoteStale, "remote ESTALE");
		else
			record_attribute_event(&_localStale, "local ESTALE");
	}
	reply(attrs, posix_error(rc));
}

- (void)setAttributes:(FSItemSetAttributesRequest *)newAttributes
               onItem:(FSItem *)item
         replyHandler:(void (^)(FSItemAttributes *, NSError *))reply
{
	@synchronized (self) {
		dispatch_group_wait(_activeIO, DISPATCH_TIME_FOREVER);
		newAttributes.consumedAttributes = 0;
		int rc = [self mutationError];
		ZFSItem *zitem = [self liveItem:item];
		if (rc == 0 && zitem == nil)
			rc = ESTALE;
		zfs_item_attrs_t raw = {0};
		if (rc == 0) {
			BOOL resize = [newAttributes isValid:FSItemAttributeSize];
			BOOL sameSize = NO;
			zfs_fskit_metadata_t change = {0};
			FSItemAttribute consumed = 0;
			rc = prepare_timestamps_and_flags(newAttributes, &change, &consumed);
			if (rc == 0 && (change.fields & ZFS_FSKIT_META_FLAGS) &&
			    [self hasDeferredAppend:zitem])
				rc = EBUSY;
			if (rc == 0)
				consumed |= prepare_ownership(newAttributes, &change);
			if (rc == 0 && [newAttributes isValid:FSItemAttributeMode]) {
				if (newAttributes.mode & ~(S_IFMT | 0777U | S_ISVTX))
					rc = ENOTSUP;
				change.fields |= ZFS_FSKIT_META_MODE;
				change.mode = newAttributes.mode & (0777 | S_ISVTX);
				consumed |= FSItemAttributeMode;
			}

			/* FSKit can expose rejected writes through its cache.
			 * A regular file must quiesce before gaining protection. */
			uint32_t protection = change.flags & ZFS_FSKIT_USER_PROTECTION;
			if (rc == 0 && protection != 0) {
				rc = [self statObject:zitem.object into:&raw];
				[self invalidateMetadataIfRemoteFailed];
				if (rc == 0 && raw.obj_id != zitem.object)
					rc = EIO;
				if (rc == 0 && !S_ISDIR(raw.mode)) {
					uint32_t added = protection & ~raw.flags;
					if (added && (!S_ISREG(raw.mode) ||
					    !ZFS_FSKIT_HANDLERS))
						rc = ENOTSUP;
					else if (added && (zitem.pendingWritableOpens ||
					    zitem.requiresFinalClose))
						rc = EBUSY;
				}
			}

			/* A real resize and metadata updates require separate
			 * transactions. FSKit ignores sizes of nonregular items. */
			if (rc == 0 && resize && change.fields != 0) {
				if (protection == 0) {
					rc = [self statObject:zitem.object into:&raw];
					[self invalidateMetadataIfRemoteFailed];
				}
				if (rc == 0 && S_ISREG(raw.mode)) {
					sameSize = raw.size == newAttributes.size;
					if (!sameSize)
						rc = ENOTSUP;
				}
				resize = NO;
			}
			if (rc == 0 && resize) {
				[self invalidateAttributesForObject:zitem.object];
				bool sizeConsumed = false;
				rc = zfs_fskit_remote_truncate_getattr(_remote,
				    zitem.object, newAttributes.size, &raw, &sizeConsumed);
				[self invalidateMetadataIfRemoteFailed];
				if (sizeConsumed)
					newAttributes.consumedAttributes = FSItemAttributeSize;
			} else if (rc == 0 && change.fields != 0) {
				[self invalidateAttributesForObject:zitem.object];
				rc = zfs_fskit_remote_set_metadata(_remote, zitem.object,
				    &change, &raw);
				[self invalidateMetadataIfRemoteFailed];
				if (rc == 0) {
					if (sameSize && raw.size == newAttributes.size)
						consumed |= FSItemAttributeSize;
					if ((consumed & FSItemAttributeFlags) &&
					    raw.flags != change.flags)
						consumed &= ~FSItemAttributeFlags;
					newAttributes.consumedAttributes = consumed;
				}
			} else if (rc == 0) {
				rc = [self statObject:zitem.object into:&raw];
			}
		}
		reply(rc == 0 ? [self attributesFor:&raw parent:zitem.parent] : nil,
		    posix_error(rc));
	}
}

- (void)lookupItemNamed:(FSFileName *)name
            inDirectory:(FSItem *)directory
           replyHandler:(void (^)(FSItem *, FSFileName *, NSError *))reply
{
	@synchronized (self) {
		ZFSItem *dir = [self liveItem:directory];
		char component[NAME_MAX + 1];
		int rc = dir != nil ? copy_component(name, component, YES) : ESTALE;
		ZFSItem *item = nil;
		BOOL dot = rc == 0 && strcmp(component, ".") == 0;
		BOOL parent = rc == 0 && strcmp(component, "..") == 0;
		NSArray *key = nil;
		if (_remote != NULL && rc == 0 && !dot && !parent) {
			key = @[@(dir.object), [name.data copy]];
			[self invalidateMetadataIfRemoteFailed];
			NSNumber *expires = _negativeLookups[key];
			if (expires != nil) {
				if (NSProcessInfo.processInfo.systemUptime < expires.doubleValue) {
					reply(nil, nil, posix_error(ENOENT));
					return;
				}
				[_negativeLookups removeObjectForKey:key];
			}
		}
		dispatch_group_wait(_activeIO, DISPATCH_TIME_FOREVER);
		if (dot)
			item = dir;
		if (parent)
			item = dir.object == _root ? dir : _items[@(dir.parent)];
		if (rc == 0 && item == nil) {
			uint64_t child = 0;
			zfs_item_attrs_t raw = {0};
			bool missing = false;
			zfs_fskit_companion_t companion = ZFS_FSKIT_COMPANION_NONE;
			char stored[ZFS_FSKIT_NAME_SIZE];
			if (_remote != NULL) {
				rc = zfs_fskit_remote_lookup_resolved(_remote,
				    dir.object, component, &child, &raw, &missing,
				    stored, &companion);
				if (rc == ENOENT && missing && key != nil) {
					if (_negativeLookups.count >= metadataCacheLimit)
						[_negativeLookups removeAllObjects];
					_negativeLookups[key] =
					    @(NSProcessInfo.processInfo.systemUptime + metadataCacheLifetime);
				}
			} else {
				rc = zfs_fskit_lookup_resolved(_poolName.UTF8String,
				    dir.object, component, &child, &missing, stored);
			}
			if (rc == 0 && child != 0) {
				BOOL sameName = strcmp(component, stored) == 0;
				if (!sameName)
					name = [FSFileName nameWithCString:stored];
				item = [self itemForObject:child parent:parent ? 0 : dir.object
				    name:(!parent && sameName) ? name : nil];
				if (companion == ZFS_FSKIT_COMPANION_LEGACY)
					item.hasCompanion = YES;
				else if (companion == ZFS_FSKIT_COMPANION_PROVENANCE)
					item.hasProvenanceCompanion = YES;
				if (raw.obj_id == child)
					[self cacheAttributes:&raw];
			}
		}
		if (rc == 0 && item == nil)
			rc = ESTALE;
		reply(item, rc == 0 ? name : nil, posix_error(rc));
	}
}

/* Called under the same monitor as lookup. The framework may defer reclaim. */
- (void)attemptReclaim:(FSItem *)item block:(void (^)(void))block
{
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 270000
	if (@available(macOS 27.0, *))
		(void) [item tryReclaimWithBlock:block];
	else
#endif
		block();
}

- (void)reclaimItem:(FSItem *)item replyHandler:(void (^)(NSError *))reply
{
	@synchronized (self) {
		dispatch_group_wait(_activeIO, DISPATCH_TIME_FOREVER);
		ZFSItem *zitem = [self liveItem:item];
		if (zitem == nil || zitem.object == _root) {
			reply(nil);
			return;
		}
		if ([self hasDeferredAppend:zitem]) {
			reply(posix_error(EBUSY));
			return;
		}
		[self invalidateMetadata];
		__block int rc = 0;
		void (^reclaim)(void) = ^{
			rc = [self retireItem:zitem knownAttributes:NULL];
		};
		[self attemptReclaim:zitem block:reclaim];
		reply(posix_error(rc));
	}
}

#pragma mark - Open and I/O

- (int)openErrorForItem:(FSItem *)item modes:(FSVolumeOpenModes)modes
{
	uint64_t object;
	ZFSItem *live;
	@synchronized (self) {
		BOOL writing = (modes & FSVolumeOpenModesWrite) != 0;
		int rc = writing ? [self mutationError] : 0;
		live = [self liveItem:item];
		if (rc != 0)
			return (rc);
		if (live == nil)
			return (ESTALE);
		if (!writing)
			return (0);
		object = live.object;
		/* Mark the pending open before dropping the monitor. SETATTR
		 * waits for the I/O lease and still sees a pending open until
		 * its result is registered here. */
		live.pendingWritableOpens++;
		dispatch_group_enter(_activeIO);
	}
	zfs_item_attrs_t raw = {0};
	int rc;
	@try {
		@synchronized (_ioLocks[object % 64]) {
			rc = [self statObject:object into:&raw];
		}
	} @finally {
		dispatch_group_leave(_activeIO);
	}
	/* Modern FSKit enforces O_APPEND during vnode access. Earlier
	 * builds provide no safe append-only write path. */
	uint32_t deniedFlags = UF_IMMUTABLE | SF_IMMUTABLE | SF_APPEND;
	if (!ZFS_FSKIT_HANDLERS)
		deniedFlags |= UF_APPEND;
	@synchronized (self) {
		live.pendingWritableOpens--;
		if (rc != 0)
			return (rc);
		if (raw.obj_id != object)
			return (EIO);
		if ([self liveItem:item] != live)
			return (ESTALE);
		if (raw.flags & deniedFlags)
			return (EPERM);
		rc = [self mutationError];
		if (rc == 0)
			live.requiresFinalClose = YES;
		return (rc);
	}
}

- (void)openItem:(FSItem *)item withModes:(FSVolumeOpenModes)modes
    replyHandler:(void (^)(NSError *))reply
{
	reply(posix_error([self openErrorForItem:item modes:modes]));
}

- (void)closeItem:(FSItem *)item keepingModes:(FSVolumeOpenModes)modes
     replyHandler:(void (^)(NSError *))reply
{
	@synchronized (self) {
		ZFSItem *live = [self liveItem:item];
		if (modes & FSVolumeOpenModesWrite)
			live.requiresFinalClose = YES;
		else if (modes == 0 && live.pendingWritableOpens == 0)
			live.requiresFinalClose = NO;
		reply(posix_error(live == nil ? ESTALE : 0));
	}
}

/* A second, advisory metadata request cannot undo a confirmed write or
 * namespace change. On failure report only the ID from the pinned item.
 * Leave size, times and other unknown fields invalid, never cached or zero.
 * Errors from the original operation and explicit GETATTR still propagate. */
- (FSItemAttributes *)confirmedIdentity:(uint64_t)object error:(int)rc
{
	os_log_error(OS_LOG_DEFAULT, "FSKit post-commit attributes unavailable "
	    "errno=%{public}d", rc);
	FSItemAttributes *attrs = [FSItemAttributes new];
	attrs.fileID = [self fileID:object];
	return (attrs);
}

#if ZFS_FSKIT_HANDLERS
/* nil asks FSKit to fetch volumeStatistics, which drains active I/O.
 * Coalesce these requests without publishing estimated free space. */
- (FSFreeSpace *)spaceUpdate
{
	uint_fast64_t second = (uint_fast64_t)NSProcessInfo.processInfo.systemUptime;
	uint_fast64_t previous = atomic_load_explicit(&_lastSpaceUpdate, memory_order_relaxed);
	if (previous < second && atomic_compare_exchange_strong_explicit(
	    &_lastSpaceUpdate, &previous, second, memory_order_relaxed, memory_order_relaxed))
		return (nil);
	return (FSFreeSpace.noUpdate);
}
#endif

/* A handler result must describe the same item as the transfer. Collect
 * its attributes inside the I/O lease and the same per-item stripe, even
 * for zero-length transfers. Never reacquire the volume monitor here. */
- (int)transferItem:(FSItem *)item writing:(BOOL)write
             offset:(off_t)offset length:(size_t)length
         attributes:(FSItemAttributes **)attributes
          operation:(int (^)(ZFSItem *item))operation
{
	uint64_t object, parent;
	ZFSItem *live;
	@synchronized (self) {
		int rc = write ? [self mutationError] : 0;
		live = [self liveItem:item];
		if (rc)
			return (rc);
		if (live == nil)
			return (ESTALE);
		if (offset < 0)
			return (EINVAL);
		if (length > (uint64_t)INT64_MAX - offset)
			return (write ? EFBIG : EINVAL);
		if (length == 0 && attributes == NULL)
			return (0);
		object = live.object;
		parent = live.parent;
		if (write && length != 0)
			[self invalidateAttributesForObject:object];
		dispatch_group_enter(_activeIO);
	}
	@try {
		@synchronized (_ioLocks[object % 64]) {
			int rc = length == 0 ? 0 : operation(live);
			if (rc == 0 && attributes != NULL) {
				zfs_item_attrs_t raw = {0};
				rc = [self statObject:object into:&raw];
				if (!rc && raw.obj_id != object)
					rc = EIO;
				if (!rc) {
					*attributes = [self attributesFor:&raw parent:parent];
				} else if (write && length != 0) {
					*attributes = [self confirmedIdentity:object error:rc];
					rc = 0;
				}
			}
			return (rc);
		}
	} @finally {
		dispatch_group_leave(_activeIO);
	}
}

- (int)readItem:(FSItem *)item offset:(off_t)offset length:(size_t)length
     intoBuffer:(FSMutableFileDataBuffer *)buffer actual:(size_t *)actual
     attributes:(FSItemAttributes **)attributes
{
	size_t count = MIN(length, buffer.length);
	return ([self transferItem:item writing:NO offset:offset length:count
	    attributes:attributes operation:^int(ZFSItem *live) {
		void *dst = buffer.mutableBytes;
		return (self->_remote != NULL ? zfs_fskit_remote_read(self->_remote,
		    live.object, offset, count, dst, actual) : zfs_fskit_read(
		    self->_poolName.UTF8String, live.object, offset, count, dst, actual));
	}]);
}

#if ZFS_FSKIT_HANDLERS
/* FSKit can write an append as a page containing the old tail and new
 * bytes. The caller holds the object's I/O stripe and a volume lease.
 * The service allows one connection, so no other writer can change the
 * comparison range before the normal EOF-checked write. */
- (int)writeAppendPage:(NSData *)contents toObject:(uint64_t)object
             atOffset:(off_t)offset actual:(size_t *)actual
       predecessorEOF:(uint64_t *)predecessorEOF
{
	zfs_item_attrs_t raw = {0};
	int rc = [self statObject:object into:&raw];
	if (rc != 0)
		return (rc);
	if (raw.obj_id != object)
		return (EIO);
	const uint32_t protection = UF_APPEND | UF_IMMUTABLE | SF_APPEND | SF_IMMUTABLE;
	if (!S_ISREG(raw.mode) || (raw.flags & protection) != UF_APPEND)
		return (EPERM);
	if ((uint64_t)offset > raw.size) {
		*predecessorEOF = raw.size;
		return (EPERM);
	}

	const unsigned char *bytes = contents.bytes;
	size_t prefix = MIN(raw.size - (uint64_t)offset, contents.length);
	unsigned char stored[64 * 1024];
	for (size_t checked = 0; checked < prefix;) {
		size_t length = MIN(prefix - checked, sizeof (stored));
		size_t received = 0;
		rc = zfs_fskit_remote_read(_remote, object, (uint64_t)offset + checked,
		    length, stored, &received);
		if (rc != 0)
			return (rc);
		if (received != length)
			return (EIO);
		if (memcmp(stored, bytes + checked, length) != 0)
			return (EPERM);
		checked += length;
	}

	if (prefix == contents.length) {
		*actual = prefix;
		return (0);
	}
	size_t appended = 0;
	rc = zfs_fskit_remote_write(_remote, object, raw.size,
	    contents.length - prefix, bytes + prefix, &appended);
	if (rc == 0 || appended != 0)
		*actual = prefix + appended;
	return (rc);
}
#endif

- (int)writeData:(NSData *)contents toFile:(FSItem *)item atOffset:(off_t)offset
          actual:(size_t *)actual attributes:(FSItemAttributes **)attributes
     deferred:(ZFSDeferredAppend **)deferred predecessorEOF:(uint64_t *)predecessorEOF
{
	ZFSDeferredAppend *pending = deferred == NULL ? nil : *deferred;
	BOOL mayDefer = deferred != NULL;
	__block ZFSDeferredAppend *reserved = nil;
	__block uint64_t gapAt = UINT64_MAX;
	int error = [self transferItem:item writing:YES offset:offset length:contents.length
	    attributes:attributes operation:^int(ZFSItem *live) {
		if (pending != nil && pending.item != live)
			return (ESTALE);
		uint64_t object = live.object;
		int rc = pending != nil ? EPERM : zfs_fskit_remote_write(self->_remote,
		    object, offset, contents.length, contents.bytes, actual);
#if ZFS_FSKIT_HANDLERS
		if (rc == EPERM && *actual == 0)
			rc = [self writeAppendPage:contents toObject:object atOffset:offset
			    actual:actual predecessorEOF:&gapAt];
		if (gapAt != UINT64_MAX && mayDefer && pending == nil) {
			/* Register while the volume lease still excludes sync. */
			reserved = [self reserveDeferredAppend:live length:contents.length];
			if (reserved == nil) {
				gapAt = UINT64_MAX;
				return (EIO);
			}
		}
#endif
		return (rc);
	}];
	if (reserved != nil)
		*deferred = reserved;
	if (predecessorEOF != NULL)
		*predecessorEOF = gapAt;
	return (error);
}

#if !ZFS_FSKIT_HANDLERS || defined(ZFS_FSKIT_NO_EXTENSION_MAIN)
- (void)readBytesFromFile:(FSItem *)item offset:(off_t)offset length:(size_t)length
               intoBuffer:(FSMutableFileDataBuffer *)buffer
             replyHandler:(void (^)(size_t, NSError *))reply
{
	size_t actual = 0;
	int rc = [self readItem:item offset:offset length:length intoBuffer:buffer
	    actual:&actual attributes:NULL];
	reply(actual, posix_error(rc));
}

- (void)writeBytes:(NSData *)contents toFile:(FSItem *)item atOffset:(off_t)offset
      replyHandler:(void (^)(size_t, NSError *))reply
{
	size_t actual = 0;
	int rc = [self writeData:contents toFile:item atOffset:offset
	    actual:&actual attributes:NULL deferred:NULL predecessorEOF:NULL];
	reply(actual, posix_error(rc));
}
#endif

#if !ZFS_FSKIT_HANDLERS
- (void)readFromFile:(FSItem *)item offset:(off_t)offset length:(size_t)length
          intoBuffer:(FSMutableFileDataBuffer *)buffer
        replyHandler:(void (^)(size_t, NSError *))reply
{
	[self readBytesFromFile:item offset:offset length:length intoBuffer:buffer
	    replyHandler:reply];
}

- (void)writeContents:(NSData *)contents toFile:(FSItem *)item atOffset:(off_t)offset
         replyHandler:(void (^)(size_t, NSError *))reply
{
	[self writeBytes:contents toFile:item atOffset:offset replyHandler:reply];
}
#else
- (void)readFromFile:(FSItem *)item offset:(off_t)offset length:(size_t)length
          intoBuffer:(FSMutableFileDataBuffer *)buffer
        replyHandler:(void (^)(FSReadFileResult *, NSError *))reply
{
	size_t actual = 0;
	FSItemAttributes *attrs = nil;
	int rc = [self readItem:item offset:offset length:length intoBuffer:buffer
	    actual:&actual attributes:&attrs];
	FSReadFileResult *result = rc ? nil : [[FSReadFileResult alloc]
	    initWithBytesRead:actual itemAttributes:attrs];
	reply(result, result ? nil : posix_error(rc ?: EIO));
}

- (void)writeContents:(NSData *)contents toFile:(FSItem *)item atOffset:(off_t)offset
             deferred:(ZFSDeferredAppend *)pending wait:(ZFSAppendWait)wait
         replyHandler:(void (^)(FSWriteFileResult *, NSError *))reply
{
	size_t actual = 0;
	FSItemAttributes *attrs = nil;
	uint64_t predecessorEOF = UINT64_MAX;
	int rc = [self writeData:contents toFile:item atOffset:offset
	    actual:&actual attributes:&attrs deferred:&pending
	    predecessorEOF:&predecessorEOF];
	if (predecessorEOF != UINT64_MAX) {
		NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
		BOOL first = wait.started == 0;
		if (first)
			wait.started = now;
		if (first || predecessorEOF > wait.lastEOF) {
			wait.lastProgress = now;
			wait.lastEOF = predecessorEOF;
			wait.delay = 10 * NSEC_PER_MSEC;
		}
		if (now - wait.lastProgress < 5.0 && now - wait.started < 30.0) {
			/* FSKit can dispatch later pages first. Let the missing page
			 * run without holding this request's lease or I/O stripe. */
			int64_t delay = wait.delay;
			wait.delay = MIN(delay * 2, 100 * NSEC_PER_MSEC);
			dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay),
			    dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
				[self writeContents:contents toFile:item atOffset:offset
				    deferred:pending wait:wait replyHandler:reply];
			});
			return;
		}
		rc = EIO;
	}
	FSWriteFileResult *result = rc ? nil : [[FSWriteFileResult alloc]
	    initWithBytesWritten:actual itemAttributes:attrs freeSpace:[self spaceUpdate]];
	rc = result ? 0 : (rc ?: EIO);
	if (pending != nil)
		[self completeDeferredAppend:pending error:rc];
	reply(result, posix_error(rc));
}

- (void)writeContents:(NSData *)contents toFile:(FSItem *)item atOffset:(off_t)offset
         replyHandler:(void (^)(FSWriteFileResult *, NSError *))reply
{
	[self writeContents:contents toFile:item atOffset:offset deferred:nil
	    wait:(ZFSAppendWait){0} replyHandler:reply];
}
#endif

#pragma mark - Native Finder metadata

/* Implement the standard handler. Implementing the optional limited
 * selector makes macOS route FinderInfo to per-name AppleDouble files.
 * Keep the native allowlist private to this bridge. */
- (BOOL)xattrOperationsInhibited
{
	@synchronized (self) {
		return (_remote == NULL);
	}
}

- (NSArray<FSFileName *> *)nativeXattrNames
{
	static NSArray<FSFileName *> *names;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		names = @[
		    [FSFileName nameWithCString:"com.apple.FinderInfo"],
		    [FSFileName nameWithCString:ZFS_FSKIT_RESOURCE_FORK],
		    [FSFileName nameWithCString:"com.apple.metadata:_kMDItemUserTags"],
		    [FSFileName nameWithCString:"com.apple.metadata:kMDItemFinderComment"],
		    [FSFileName nameWithCString:"com.apple.metadata:kMDItemWhereFroms"],
		    [FSFileName nameWithCString:"com.apple.metadata:kMDItemDownloadedDate"],
		    [FSFileName nameWithCString:"com.apple.metadata:kMDItemTextContentLanguage"],
		    [FSFileName nameWithCString:"com.apple.metadata:kMDItemKeywords"],
		    [FSFileName nameWithCString:"com.apple.metadata:kMDItemIsScreenCapture"],
		    [FSFileName nameWithCString:"com.apple.metadata:kMDItemScreenCaptureType"],
		    [FSFileName nameWithCString:"com.apple.metadata:kMDItemScreenCaptureGlobalRect"],
		    [FSFileName nameWithCString:"com.apple.TextEncoding"],
		    [FSFileName nameWithCString:"com.apple.lastuseddate#PS"],
		    [FSFileName nameWithCString:"com.apple.quarantine"],
		    [FSFileName nameWithCString:ZFS_FSKIT_PROVENANCE]
		];
	});
	return (names);
}

- (BOOL)isPrivateXattr:(FSFileName *)name
{
	return (archive_sync_name(name.data) || [name.data isEqualToData:
	    [FSFileName nameWithCString:ZFS_FSKIT_ACL_BACKUP].data] ||
	    [name.data isEqualToData:
	    [FSFileName nameWithCString:ZFS_FSKIT_PERMISSIONS_BACKUP].data]);
}

- (FSFileName *)supportedXattr:(NSData *)data
{
	if (!_nativeProvenance && [data isEqualToData:
	    [FSFileName nameWithCString:ZFS_FSKIT_PROVENANCE].data])
		return (nil);
	for (FSFileName *name in [self nativeXattrNames])
		if ([data isEqualToData:name.data])
			return (name);
	return (nil);
}

/* Older mounts could leave a provenance-only AppleDouble file. Keep
 * that key with its existing owner without redirecting Finder metadata. */
- (BOOL)hasCompanionForKey:(const char *)key item:(ZFSItem *)item
{
	return (item.hasCompanion || (item.hasProvenanceCompanion &&
	    !strcmp(key, ZFS_FSKIT_PROVENANCE)));
}

/* MACL belongs to macOS. Report only proven absence, never supply a
 * value or amend the native read/write allowlist. On an uncertain path,
 * let macOS consult its AppleDouble store. Called under the volume lock. */
- (int)probeMaclForItem:(ZFSItem *)item
{
	char component[NAME_MAX + 1];
	BOOL root = item.object == _root;
	if (!root && (!item.probeName || !item.parent ||
	    copy_component(item.probeName, component, NO)))
		return (ENOTSUP);
	int rc = zfs_fskit_remote_macl_probe(_remote, item.object,
	    root ? 0 : item.parent, root ? NULL : component);
	return (rc == 0 ? EPROTO : rc);
}

/* The nonce receipt is virtual and never enters the native xattr list.
 * The existing mount session is the only one that can acknowledge the
 * pool transaction. An ordinary VFS fsync may not reach that session. */
- (NSData *)archiveSyncReceipt:(NSData *)name forItem:(ZFSItem *)item error:(int *)err
{
	*err = valid_archive_sync_name(name) ? [self mutationError] : EINVAL;
	if (*err != 0)
		return (nil);
	dispatch_group_wait(_activeIO, DISPATCH_TIME_FOREVER);
	if ([self hasDeferredAppends]) {
		*err = EBUSY;
		return (nil);
	}
	zfs_item_attrs_t attrs;
	*err = [self statObject:item.object into:&attrs];
	if (*err == 0)
		*err = S_ISDIR(attrs.mode) ? zfs_fskit_remote_sync(_remote) : ENOTDIR;
	if (*err != 0) {
		[self invalidateMetadata];
		return (nil);
	}
	return (name);
}

- (NSData *)readXattr:(FSFileName *)name ofItem:(FSItem *)item error:(int *)err
{
	zfs_fskit_remote_t *remote;
	uint64_t object;
	BOOL companion, fallback = NO;
	char key[NAME_MAX + 1];
	@synchronized (self) {
		ZFSItem *live = [self liveItem:item];
		remote = _remote;
		if (live == nil || remote == NULL) {
			*err = live == nil ? ESTALE : ENOTSUP;
			if (name)
				record_xattr_event(&_xattrDiagnostics, "get", name, *err, NO);
			return (nil);
		}
		if (name && archive_sync_name(name.data))
			return ([self archiveSyncReceipt:name.data forItem:live error:err]);
		if (name && fskit_xattr_name_is(name.data, ZFS_FSKIT_MACL)) {
			*err = [self probeMaclForItem:live];
			record_xattr_event(&_xattrDiagnostics, "get", name, *err,
			    *err == ENOTSUP);
			return (nil);
		}
		if (name && (![self supportedXattr:name.data] ||
		    copy_component(name, key, NO))) {
			*err = [self isPrivateXattr:name] ? ENOATTR : ENOTSUP;
			record_xattr_event(&_xattrDiagnostics, "get", name, *err, YES);
			return (nil);
		}
		object = live.object;
		companion = name && [self hasCompanionForKey:key item:live];
		dispatch_group_enter(_activeIO);
	}

	const size_t limit = zfs_fskit_xattr_limit(name ? key : NULL);
	void *buffer = malloc(limit);
	@try {
		if (buffer == NULL) {
			*err = ENOMEM;
			return (nil);
		}
		size_t len = limit;
		@synchronized (_ioLocks[object % 64]) {
			*err = name ? zfs_fskit_remote_getxattr(remote, object,
			    key, buffer, &len) : zfs_fskit_remote_listxattr(
			    remote, object, buffer, &len);
		}
		/* Do not shadow a companion left by an older mount. Never
		 * convert real read failures to a successful fallback. */
		if (companion && *err == ENOATTR) {
			fallback = YES;
			*err = ENOTSUP;
		}
		if (*err != 0)
			return (nil);
		if (len > limit || (name && !strcmp(key, "com.apple.FinderInfo") &&
		    len != 32)) {
			*err = EPROTO;
			return (nil);
		}
		return ([NSData dataWithBytes:buffer length:len]);
	} @finally {
		free(buffer);
		if (name)
			record_xattr_event(&_xattrDiagnostics, "get", name, *err, fallback);
		dispatch_group_leave(_activeIO);
	}
}

- (void)getXattrNamed:(FSFileName *)name ofItem:(FSItem *)item
         replyHandler:(void (^)(NSData *, NSError *))reply
{
	int rc = 0;
	NSData *value = [self readXattr:name ofItem:item error:&rc];
	reply(value, posix_error(rc));
}

- (void)listXattrsOfItem:(FSItem *)item
            replyHandler:(void (^)(NSArray<FSFileName *> *, NSError *))reply
{
	int rc = 0;
	NSData *data = [self readXattr:nil ofItem:item error:&rc];
	NSMutableArray *names = [NSMutableArray array];
	const char *bytes = data.bytes;
	for (size_t n = 0; n < data.length; ) {
		size_t len = strnlen(bytes + n, data.length - n);
		if (!len || len == data.length - n) {
			rc = EPROTO;
			break;
		}
		FSFileName *name = [self supportedXattr:[NSData
		    dataWithBytes:bytes + n length:len]];
		if (name)
			[names addObject:name];
		n += len + 1;
	}
	BOOL fallback = NO;
	if (!rc && !names.count) {
		@synchronized (self) {
			ZFSItem *live = [self liveItem:item];
			fallback = live.hasCompanion ||
			    (_nativeProvenance && live.hasProvenanceCompanion);
			if (fallback)
				rc = ENOTSUP;
		}
	}
	record_xattr_event(&_xattrDiagnostics, "list", nil, rc, fallback);
	reply(rc ? nil : names, posix_error(rc));
}

- (void)setXattrNamed:(FSFileName *)name toData:(NSData *)value
               onItem:(FSItem *)item policy:(FSSetXattrPolicy)policy
         replyHandler:(void (^)(NSError *))reply
{
	@synchronized (self) {
		dispatch_group_wait(_activeIO, DISPATCH_TIME_FOREVER);
		int rc = [self mutationError];
		ZFSItem *live = [self liveItem:item];
		char key[NAME_MAX + 1];
		if (!rc && !live)
			rc = ESTALE;
		BOOL fallback = NO;
		if (!rc && ![self supportedXattr:name.data]) {
			rc = [self isPrivateXattr:name] ? EPERM : ENOTSUP;
			fallback = rc == ENOTSUP;
		}
		if (!rc)
			rc = copy_component(name, key, NO);
		if (!rc && [self hasCompanionForKey:key item:live]) {
			size_t length = 0;
			rc = zfs_fskit_remote_getxattr(_remote, live.object, key,
			    NULL, &length);
			if (rc == ENOATTR) {
				fallback = YES;
				rc = ENOTSUP;
			} else if (rc == ENOTSUP)
				rc = EPERM;
		}
		if (fallback) {
			/* ENOTSUP lets macOS mutate the AppleDouble companion. An
			 * item lock must reject the xattr operation instead. */
			zfs_item_attrs_t raw = {0};
			int error = [self statObject:live.object into:&raw];
			[self invalidateMetadataIfRemoteFailed];
			if (error || (raw.flags & ZFS_FSKIT_WRITE_PROTECTION)) {
				rc = error ? error : EPERM;
				fallback = NO;
			}
		}
		if (!rc && policy == FSSetXattrPolicyDelete) {
			[self invalidateAttributesForObject:live.object];
			rc = zfs_fskit_remote_removexattr(_remote, live.object, key);
			if (rc == ENOTSUP)
				rc = EPERM;
			[self invalidateMetadataIfRemoteFailed];
		} else if (!rc) {
			uint32_t flags = 0;
			switch (policy) {
			case FSSetXattrPolicyAlwaysSet: break;
			case FSSetXattrPolicyMustCreate: flags = ZFS_FSKIT_XATTR_CREATE; break;
			case FSSetXattrPolicyMustReplace: flags = ZFS_FSKIT_XATTR_REPLACE; break;
			default: rc = EINVAL; break;
			}
			if (!rc && !value)
				rc = EINVAL;
			if (!rc && value.length > zfs_fskit_xattr_limit(key))
				rc = E2BIG;
			if (!rc) {
				[self invalidateAttributesForObject:live.object];
				rc = zfs_fskit_remote_setxattr(_remote, live.object, key,
				    value.bytes, value.length, flags);
				/* Never split an existing, read-only native value
				 * and a new AppleDouble value. */
				if (rc == ENOTSUP)
					rc = EPERM;
				[self invalidateMetadataIfRemoteFailed];
			}
		}
		record_xattr_event(&_xattrDiagnostics,
		    policy == FSSetXattrPolicyDelete ? "delete" : "set", name, rc, fallback);
		reply(posix_error(rc));
	}
}

#pragma mark - Directory enumeration

- (void)enumerateDirectory:(FSItem *)directory
          startingAtCookie:(FSDirectoryCookie)cookie
                  verifier:(FSDirectoryVerifier)verifier
       providingAttributes:(FSItemGetAttributesRequest *)attributes
               usingPacker:(FSDirectoryEntryPacker *)packer
              replyHandler:(void (^)(FSDirectoryVerifier, NSError *))reply
{
	@synchronized (self) {
		dispatch_group_wait(_activeIO, DISPATCH_TIME_FOREVER);
		ZFSItem *dir = [self liveItem:directory];
		if (dir == nil) {
			reply(FSDirectoryVerifierInitial, posix_error(ESTALE));
			return;
		}
		BOOL initial = cookie == FSDirectoryCookieInitial;
		if (!initial && verifier != dir.verifier) {
			reply(dir.verifier, [NSError errorWithDomain:FSKitErrorDomain
			    code:FSErrorInvalidDirectoryCookie userInfo:nil]);
			return;
		}
		if (initial)
			ZFSDirectoryRemainderInvalidate(&_directoryRemainder);
		if (attributes == nil && initial) {
			if (![packer packEntryWithName:[FSFileName nameWithCString:"."]
			    itemType:FSItemTypeDirectory itemID:[self fileID:dir.object]
			    nextCookie:after_dot attributes:nil]) {
				reply(dir.verifier, nil);
				return;
			}
			cookie = after_dot;
		}
		if (attributes == nil && cookie == after_dot) {
			if (dir.object != _root && dir.parent == 0) {
				zfs_item_attrs_t raw = {0};
				int rc = [self statObject:dir.object into:&raw];
				if (rc != 0 || raw.parent_id == 0) {
					reply(dir.verifier, posix_error(rc == 0 ? EIO : rc));
					return;
				}
				dir.parent = raw.parent_id;
			}
			FSItemID parent = dir.object == _root ? FSItemIDRootDirectory :
			    [self fileID:dir.parent];
			if (![packer packEntryWithName:[FSFileName nameWithCString:".."]
			    itemType:FSItemTypeDirectory itemID:parent
			    nextCookie:after_dotdot attributes:nil]) {
				reply(dir.verifier, nil);
				return;
			}
			cookie = after_dotdot;
		}
		ZFSDirectoryPosition position = {
			.object = dir.object,
			.verifier = dir.verifier,
			.cursor = initial || cookie <= after_dotdot ? 0 : cookie - after_dotdot,
			.with_attrs = attributes != nil,
			.wanted = attributes.wantedAttributes,
		};
		zfs_readdir_entry_t entries[ZFSDirectoryBatchCapacity];
		bool last_batch = false;
		[self invalidateMetadataIfRemoteFailed];
		size_t count = ZFSDirectoryRemainderTake(&_directoryRemainder,
		    position, entries, &last_batch);
		for (;;) {
			if (count == 0) {
				int rc = _remote != NULL ? zfs_fskit_remote_readdir_batch(_remote,
				    position.object, position.cursor, position.with_attrs,
				    entries, ZFSDirectoryBatchCapacity, &count) :
				    zfs_fskit_readdir_batch(_poolName.UTF8String, position.object,
				    position.cursor, position.with_attrs, entries,
				    ZFSDirectoryBatchCapacity, &count);
				if (rc != 0 || count > ZFSDirectoryBatchCapacity) {
					reply(dir.verifier, posix_error(rc != 0 ? rc : EIO));
					return;
				}
				last_batch = count < ZFSDirectoryBatchCapacity;
			}
			for (size_t i = 0; i < count; i++) {
				zfs_dirent_t *entry = &entries[i].dirent;
				zfs_item_attrs_t *raw = &entries[i].attrs;
				size_t length = strnlen(entry->name, sizeof (entry->name));
				if (entry->obj_id == 0 || entry->next_cookie == 0 ||
				    entry->next_cookie == position.cursor ||
				    entry->next_cookie > UINT64_MAX - after_dotdot ||
				    length == 0 || length == sizeof (entry->name) ||
				    (position.with_attrs && raw->obj_id != entry->obj_id)) {
					reply(dir.verifier, posix_error(EIO));
					return;
				}
				FSItemAttributes *attrs = position.with_attrs ?
				    [self attributesFor:raw parent:dir.object] : nil;
				FSFileName *name = [FSFileName nameWithBytes:entry->name length:length];
				if (![packer packEntryWithName:name itemType:item_type(raw->mode)
				    itemID:[self fileID:entry->obj_id]
				    nextCookie:entry->next_cookie + after_dotdot attributes:attrs]) {
					if (_remote != NULL)
						ZFSDirectoryRemainderStore(&_directoryRemainder,
						    position, &entries[i], count - i, last_batch);
					reply(dir.verifier, nil);
					return;
				}
				position.cursor = entry->next_cookie;
			}
			if (last_batch)
				break;
			count = 0;
		}
		reply(dir.verifier, nil);
	}
}

#pragma mark - Namespace changes

- (void)createItemNamed:(FSFileName *)name type:(FSItemType)type
            inDirectory:(FSItem *)directory
             attributes:(FSItemSetAttributesRequest *)newAttributes
           replyHandler:(void (^)(FSItem *, FSFileName *, NSError *))reply
{
	@synchronized (self) {
		dispatch_group_wait(_activeIO, DISPATCH_TIME_FOREVER);
		newAttributes.consumedAttributes = 0;
		int rc = [self mutationError];
		ZFSItem *dir = [self liveItem:directory];
		char component[NAME_MAX + 1];
		if (rc == 0)
			rc = dir != nil ? copy_component(name, component, NO) : ESTALE;
		uint32_t mode = type == FSItemTypeFile ? S_IFREG : S_IFDIR;
		if (rc == 0 && type != FSItemTypeFile && type != FSItemTypeDirectory)
			rc = ENOTSUP;
		if (rc == 0 && [newAttributes isValid:FSItemAttributeMode]) {
			uint32_t requested = newAttributes.mode & ~S_IFMT;
			uint32_t allowed = 0777 | (type == FSItemTypeDirectory ? S_ISVTX : 0);
			if ((requested & ~allowed) ||
			    ((newAttributes.mode & S_IFMT) &&
			    (newAttributes.mode & S_IFMT) != mode))
				rc = ENOTSUP;
			mode |= requested;
		} else {
			mode |= type == FSItemTypeDirectory ? 0700 : 0600;
		}
		zfs_fskit_metadata_t initial = {0};
		FSItemAttribute consumed = 0;
		if (rc == 0)
			rc = prepare_timestamps_and_flags(newAttributes, &initial, &consumed);
		if (rc == 0)
			(void) prepare_ownership(newAttributes, &initial);
		uint64_t object = 0;
		zfs_item_attrs_t raw = {0};
		if (rc == 0) {
			[self invalidateMetadata];
			rc = zfs_fskit_remote_create_attrs(_remote, dir.object,
			    component, mode, geteuid(), getegid(), &initial, &object, &raw);
		}
		if (rc == 0 && object == 0)
			rc = EIO;
		if (rc != 0) {
			reply(nil, nil, posix_error(rc));
			return;
		}
		dir.verifier = ++_lastVerifier;
		if (raw.obj_id == object) {
			[self cacheAttributes:&raw];
			newAttributes.consumedAttributes = consumed |
			    creation_attributes(newAttributes, &raw);
		}
		ZFSItem *created = [self itemForObject:object parent:dir.object name:name];
		/* A regular create can hand the kernel its first writer. */
		created.requiresFinalClose = type == FSItemTypeFile;
		reply(created, name, nil);
	}
}

- (void)readSymbolicLink:(FSItem *)item
            replyHandler:(void (^)(FSFileName *, NSError *))reply
{
	@synchronized (self) {
		dispatch_group_wait(_activeIO, DISPATCH_TIME_FOREVER);
		ZFSItem *zitem = [self liveItem:item];
		char target[PATH_MAX];
		int rc = ESTALE;
		if (zitem != nil)
			rc = _remote != NULL ? zfs_fskit_remote_readlink(_remote,
			    zitem.object, target, sizeof (target)) : zfs_fskit_readlink(
			    _poolName.UTF8String, zitem.object, target, sizeof (target));
		FSFileName *contents = nil;
		if (rc == 0) {
			size_t length = strnlen(target, sizeof (target));
			if (length == sizeof (target))
				rc = EIO;
			else
				contents = [FSFileName nameWithBytes:target length:length];
		}
		reply(contents, posix_error(rc));
	}
}

- (void)createSymbolicLinkNamed:(FSFileName *)name
                    inDirectory:(FSItem *)directory
                     attributes:(FSItemSetAttributesRequest *)newAttributes
                   linkContents:(FSFileName *)contents
                   replyHandler:(void (^)(FSItem *, FSFileName *, NSError *))reply
{
	@synchronized (self) {
		dispatch_group_wait(_activeIO, DISPATCH_TIME_FOREVER);
		newAttributes.consumedAttributes = 0;
		int rc = [self mutationError];
		ZFSItem *dir = [self liveItem:directory];
		char component[NAME_MAX + 1], target[PATH_MAX];
		if (rc == 0)
			rc = dir != nil ? copy_component(name, component, NO) : ESTALE;
		NSData *bytes = contents.data;
		if (rc == 0 && bytes.length >= sizeof (target))
			rc = ENAMETOOLONG;
		if (rc == 0 && (bytes.length == 0 || memchr(bytes.bytes, '\0', bytes.length)))
			rc = EINVAL;
		zfs_fskit_metadata_t initial = {0};
		FSItemAttribute consumed = 0;
		if (rc == 0)
			rc = prepare_timestamps_and_flags(newAttributes, &initial, &consumed);
		if (rc == 0)
			(void) prepare_ownership(newAttributes, &initial);
		if (rc == 0 && [newAttributes isValid:FSItemAttributeMode]) {
			if ((newAttributes.mode & ~(S_IFMT | 0777U)) ||
			    ((newAttributes.mode & S_IFMT) &&
			    (newAttributes.mode & S_IFMT) != S_IFLNK))
				rc = ENOTSUP;
			initial.fields |= ZFS_FSKIT_META_MODE;
			initial.mode = newAttributes.mode & 0777;
		}
		uint64_t object = 0;
		zfs_item_attrs_t raw = {0};
		if (rc == 0) {
			[self invalidateMetadata];
			memcpy(target, bytes.bytes, bytes.length);
			target[bytes.length] = '\0';
			rc = zfs_fskit_remote_symlink_attrs(_remote, dir.object,
			    component, target, geteuid(), getegid(), &initial, &object, &raw);
		}
		if (rc == 0 && object == 0)
			rc = EIO;
		if (rc != 0) {
			reply(nil, nil, posix_error(rc));
			return;
		}
		dir.verifier = ++_lastVerifier;
		if (raw.obj_id == object) {
			[self cacheAttributes:&raw];
			newAttributes.consumedAttributes = consumed |
			    creation_attributes(newAttributes, &raw);
		}
		reply([self itemForObject:object parent:dir.object name:name], name, nil);
	}
}

- (void)createLinkToItem:(FSItem *)item named:(FSFileName *)name
             inDirectory:(FSItem *)directory
            replyHandler:(void (^)(FSFileName *, NSError *))reply
{
	@synchronized (self) {
		dispatch_group_wait(_activeIO, DISPATCH_TIME_FOREVER);
		int rc = [self mutationError];
		ZFSItem *zitem = [self liveItem:item];
		ZFSItem *dir = [self liveItem:directory];
		char component[NAME_MAX + 1];
		if (rc == 0)
			rc = zitem != nil && dir != nil ? copy_component(name, component, NO) : ESTALE;
		if (rc == 0) {
			[self invalidateMetadata];
			zitem.probeName = nil;
			rc = zfs_fskit_remote_link(_remote, zitem.object, dir.object, component);
		}
		if (rc == 0)
			dir.verifier = ++_lastVerifier;
		reply(rc == 0 ? name : nil, posix_error(rc));
	}
}

- (void)removeItem:(FSItem *)item named:(FSFileName *)name
     fromDirectory:(FSItem *)directory replyHandler:(void (^)(NSError *))reply
{
	@synchronized (self) {
		dispatch_group_wait(_activeIO, DISPATCH_TIME_FOREVER);
		int rc = [self mutationError];
		ZFSItem *zitem = [self liveItem:item];
		ZFSItem *dir = [self liveItem:directory];
		char component[NAME_MAX + 1];
		if (rc == 0)
			rc = zitem != nil && dir != nil ? copy_component(name, component, NO) : ESTALE;
		if (rc == 0 && zitem.object == _root)
			rc = EBUSY;
		if (rc == 0) {
			[self invalidateMetadata];
			zitem.probeName = nil;
			rc = zfs_fskit_remote_remove(_remote, dir.object, component,
			    zitem.object);
		}
		if (rc == 0) {
			dir.verifier = ++_lastVerifier;
			[_pendingReclaims addObject:@(zitem.object)];
		}
		reply(posix_error(rc));
	}
}

- (void)renameItem:(FSItem *)item inDirectory:(FSItem *)sourceDirectory
             named:(FSFileName *)sourceName toNewName:(FSFileName *)destinationName
       inDirectory:(FSItem *)destinationDirectory overItem:(FSItem *)overItem
      replyHandler:(void (^)(FSFileName *, NSError *))reply
{
	@synchronized (self) {
		dispatch_group_wait(_activeIO, DISPATCH_TIME_FOREVER);
		int rc = [self mutationError];
		ZFSItem *zitem = [self liveItem:item];
		ZFSItem *source = [self liveItem:sourceDirectory];
		ZFSItem *destination = [self liveItem:destinationDirectory];
		ZFSItem *over = [self liveItem:overItem];
		if (rc == 0 && (zitem == nil || source == nil || destination == nil ||
		    (overItem != nil && over == nil)))
			rc = ESTALE;
		if (rc == 0 && (zitem.object == _root || over.object == _root))
			rc = EBUSY;
		char from[NAME_MAX + 1], to[NAME_MAX + 1];
		if (rc == 0)
			rc = copy_component(sourceName, from, NO);
		if (rc == 0)
			rc = copy_component(destinationName, to, NO);
		if (rc == 0) {
			[self invalidateMetadata];
			char stored[ZFS_FSKIT_NAME_SIZE];
			zitem.probeName = nil;
			over.probeName = nil;
			rc = zfs_fskit_remote_rename_resolved(_remote, source.object,
			    from, zitem.object, destination.object, to, over.object,
			    over != nil, stored);
			if (rc == 0 && strcmp(to, stored) != 0)
				destinationName = [FSFileName nameWithCString:stored];
		}
		if (rc == 0 && over != zitem) {
			zitem.parent = destination.object;
			source.verifier = ++_lastVerifier;
			destination.verifier = ++_lastVerifier;
			if (over != nil)
				[_pendingReclaims addObject:@(over.object)];
		}
		reply(rc == 0 ? destinationName : nil, posix_error(rc));
	}
}

#if ZFS_FSKIT_HANDLERS
#pragma mark - FSKit handler results (macOS 27)

static BOOL
same_mount_user(FSContext *context)
{
	return (context != nil && context.effectiveUserID == (NSInteger)geteuid());
}

static BOOL
may_set_permissions(FSContext *context, FSItemSetAttributesRequest *attrs)
{
	BOOL uid = [attrs isValid:FSItemAttributeUID];
	BOOL gid = [attrs isValid:FSItemAttributeGID];
	if (!(uid || gid || [attrs isValid:FSItemAttributeMode] ||
	    [attrs isValid:FSItemAttributeFlags]))
		return (YES);
	return (same_mount_user(context) &&
	    (!uid || (NSInteger)attrs.uid == context.effectiveUserID) &&
	    (!gid || (NSInteger)attrs.gid == context.effectiveGroupID));
}

/* Finder's copy service may create an item as root on behalf of the
 * mounting user. Accept only that user's explicitly supplied identity;
 * the usual create path still validates the mode, flags and parent. */
static BOOL
may_create_with_permissions(FSContext *context, FSItemSetAttributesRequest *attrs)
{
	if (may_set_permissions(context, attrs))
		return (YES);
	return (context != nil && context.effectiveUserID == 0 &&
	    [attrs isValid:FSItemAttributeUID] && attrs.uid == geteuid() &&
	    [attrs isValid:FSItemAttributeGID] && attrs.gid == getegid());
}

/* The core namespace methods complete synchronously under the volume
 * monitor. Build their results there, before a competing rename, unlink
 * or reclaim can change the identity or parent. Never replay a mutation
 * if a subsequent attribute read fails. */
- (FSItemAttributes *)replyAttributes:(FSItem *)item committed:(BOOL)committed
                                error:(NSError **)error
{
	if (*error != nil)
		return (nil);
	ZFSItem *live = [self liveItem:item];
	if (live == nil) {
		*error = posix_error(ESTALE);
		return (nil);
	}
	zfs_item_attrs_t raw = {0};
	int rc = 0;
	if (![self takeCachedAttributes:live.object into:&raw])
		rc = [self statObject:live.object into:&raw];
	if (rc || raw.obj_id != live.object) {
		if (committed)
			return ([self confirmedIdentity:live.object error:rc ?: EIO]);
		*error = posix_error(rc ?: EIO);
		return (nil);
	}
	return ([self attributesFor:&raw parent:live.parent]);
}

/* FSKit validates its designated initializers and can reject a result. */
static NSError *
result_error(FSVolumeHandlerResult *result, NSError *error)
{
	return (error ?: (result ? nil : posix_error(EIO)));
}

- (void)activateVolumeWithOptions:(FSTaskOptions *)options
                    replyHandler:(void (^)(FSActivateResult *, NSError *))reply
{
	[self activateWithOptions:options replyHandler:^(FSItem *root, NSError *err) {
		FSActivateResult *r = err ? nil : [[FSActivateResult alloc] initWithRootItem:root];
		reply(r, result_error(r, err));
	}];
}

- (void)deactivateVolumeWithOptions:(FSDeactivateOptions)options
                      replyHandler:(void (^)(NSError *))reply
{
	[self deactivateWithOptions:options replyHandler:reply];
}

- (void)lookupItemNamed:(FSFileName *)name inDirectory:(FSItem *)directory
                context:(FSContext *)context
           replyHandler:(void (^)(FSLookupItemResult *, NSError *))reply
{
	[self lookupItemNamed:name inDirectory:directory
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *err) {
		FSItemAttributes *attrs = [self replyAttributes:item committed:NO error:&err];
		FSLookupItemResult *r = err ? nil : [[FSLookupItemResult alloc]
		    initWithFoundItem:item itemName:used itemAttributes:attrs];
		reply(r, result_error(r, err));
	}];
}

- (void)createItemNamed:(FSFileName *)name type:(FSItemType)type
            inDirectory:(FSItem *)directory attributes:(FSItemSetAttributesRequest *)attrs
                context:(FSContext *)context
           replyHandler:(void (^)(FSCreateItemResult *, NSError *))reply
{
	if (!may_create_with_permissions(context, attrs)) {
		attrs.consumedAttributes = 0;
		reply(nil, posix_error(EPERM));
		return;
	}
	[self createItemNamed:name type:type inDirectory:directory attributes:attrs
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *err) {
		FSItemAttributes *created = [self replyAttributes:item committed:YES error:&err];
		FSItemAttributes *parent = [self replyAttributes:directory committed:YES error:&err];
		FSCreateItemResult *r = err ? nil : [[FSCreateItemResult alloc]
		    initWithNewItem:item newItemName:used newItemAttributes:created
		    directoryAttributes:parent freeSpace:[self spaceUpdate]];
		reply(r, result_error(r, err));
	}];
}

- (void)createSymbolicLinkNamed:(FSFileName *)name inDirectory:(FSItem *)directory
                     attributes:(FSItemSetAttributesRequest *)attrs
                   linkContents:(FSFileName *)contents context:(FSContext *)context
                   replyHandler:(void (^)(FSCreateSymlinkResult *, NSError *))reply
{
	if (!may_create_with_permissions(context, attrs)) {
		attrs.consumedAttributes = 0;
		reply(nil, posix_error(EPERM));
		return;
	}
	[self createSymbolicLinkNamed:name inDirectory:directory attributes:attrs
	    linkContents:contents replyHandler:^(FSItem *item, FSFileName *used, NSError *err) {
		FSItemAttributes *created = [self replyAttributes:item committed:YES error:&err];
		FSItemAttributes *parent = [self replyAttributes:directory committed:YES error:&err];
		FSCreateSymlinkResult *r = err ? nil : [[FSCreateSymlinkResult alloc]
		    initWithNewItem:item newItemName:used newItemAttributes:created
		    directoryAttributes:parent freeSpace:[self spaceUpdate]];
		reply(r, result_error(r, err));
	}];
}

- (void)createLinkToItem:(FSItem *)item named:(FSFileName *)name
             inDirectory:(FSItem *)directory context:(FSContext *)context
            replyHandler:(void (^)(FSCreateLinkResult *, NSError *))reply
{
	[self createLinkToItem:item named:name inDirectory:directory
	    replyHandler:^(FSFileName *used, NSError *err) {
		FSItemAttributes *linked = [self replyAttributes:item committed:YES error:&err];
		FSItemAttributes *parent = [self replyAttributes:directory committed:YES error:&err];
		FSCreateLinkResult *r = err ? nil : [[FSCreateLinkResult alloc]
		    initWithLinkName:used linkAttributes:linked directoryAttributes:parent
		    freeSpace:[self spaceUpdate]];
		reply(r, result_error(r, err));
	}];
}

- (void)renameItem:(FSItem *)item inDirectory:(FSItem *)source
             named:(FSFileName *)from toNewName:(FSFileName *)to
       inDirectory:(FSItem *)destination overItem:(FSItem *)over
           context:(FSContext *)context
      replyHandler:(void (^)(FSRenameItemResult *, NSError *))reply
{
	/* The service evaluates ownership in sticky directories as its own UID. */
	if (!same_mount_user(context)) {
		reply(nil, posix_error(EPERM));
		return;
	}
	[self renameItem:item inDirectory:source named:from toNewName:to
	    inDirectory:destination overItem:over replyHandler:^(FSFileName *used, NSError *err) {
		if (err) {
			reply(nil, err);
			return;
		}
		FSItemAttributes *renamed = [self replyAttributes:item committed:YES error:&err];
		FSItemAttributes *src = [self replyAttributes:source committed:YES error:&err];
		FSItemAttributes *dst = source == destination ? src :
		    [self replyAttributes:destination committed:YES error:&err];
		/* A move to a free name has no displaced vnode. Supply the
		 * optional result explicitly, without issuing GETATTR for nil. */
		FSItemAttributes *displaced = nil;
		if (over != nil && over != item)
			displaced = [self replyAttributes:over committed:YES error:&err];
		FSRenameItemResult *r = err ? nil : [[FSRenameItemResult alloc]
		    initWithNewName:used renamedItemAttributes:renamed
		    sourceDirectoryAttributes:src destinationDirectoryAttributes:dst
		    overItemAttributes:displaced freeSpace:[self spaceUpdate]];
		reply(r, result_error(r, err));
	}];
}

- (void)removeItem:(FSItem *)item named:(FSFileName *)name
     fromDirectory:(FSItem *)directory context:(FSContext *)context
      replyHandler:(void (^)(FSRemoveItemResult *, NSError *))reply
{
	if (!same_mount_user(context)) {
		reply(nil, posix_error(EPERM));
		return;
	}
	[self removeItem:item named:name fromDirectory:directory replyHandler:^(NSError *err) {
		FSItemAttributes *removed = [self replyAttributes:item committed:YES error:&err];
		FSItemAttributes *parent = [self replyAttributes:directory committed:YES error:&err];
		FSRemoveItemResult *r = err ? nil : [[FSRemoveItemResult alloc]
		    initWithItemAttributes:removed directoryAttributes:parent freeSpace:[self spaceUpdate]];
		reply(r, result_error(r, err));
	}];
}

- (void)getAttributes:(FSItemGetAttributesRequest *)request ofItem:(FSItem *)item
              context:(FSContext *)context
         replyHandler:(void (^)(FSGetAttributesResult *, NSError *))reply
{
	[self getAttributes:request ofItem:item replyHandler:^(FSItemAttributes *attrs, NSError *err) {
		FSGetAttributesResult *r = err ? nil :
		    [[FSGetAttributesResult alloc] initWithAttributes:attrs];
		reply(r, result_error(r, err));
	}];
}

- (void)setAttributes:(FSItemSetAttributesRequest *)request onItem:(FSItem *)item
              context:(FSContext *)context
         replyHandler:(void (^)(FSSetAttributesResult *, NSError *))reply
{
	if (!may_set_permissions(context, request)) {
		request.consumedAttributes = 0;
		reply(nil, posix_error(EPERM));
		return;
	}
	[self setAttributes:request onItem:item replyHandler:^(FSItemAttributes *attrs, NSError *err) {
		FSSetAttributesResult *r = err ? nil :
		    [[FSSetAttributesResult alloc] initWithAttributes:attrs freeSpace:[self spaceUpdate]];
		reply(r, result_error(r, err));
	}];
}

- (void)enumerateDirectory:(FSItem *)directory startingAtCookie:(FSDirectoryCookie)cookie
                  verifier:(FSDirectoryVerifier)verifier
       providingAttributes:(FSItemGetAttributesRequest *)attributes
               usingPacker:(FSDirectoryEntryPacker *)packer context:(FSContext *)context
              replyHandler:(void (^)(FSEnumerateDirectoryResult *, NSError *))reply
{
	[self enumerateDirectory:directory startingAtCookie:cookie verifier:verifier
	    providingAttributes:attributes usingPacker:packer
	    replyHandler:^(FSDirectoryVerifier next, NSError *err) {
		FSEnumerateDirectoryResult *r = err ? nil :
		    [[FSEnumerateDirectoryResult alloc] initWithVerifier:next];
		reply(r, result_error(r, err));
	}];
}

- (void)readSymbolicLink:(FSItem *)item context:(FSContext *)context
            replyHandler:(void (^)(FSReadSymlinkResult *, NSError *))reply
{
	[self readSymbolicLink:item replyHandler:^(FSFileName *text, NSError *err) {
		FSItemAttributes *attrs = [self replyAttributes:item committed:NO error:&err];
		FSReadSymlinkResult *r = err ? nil : [[FSReadSymlinkResult alloc]
		    initWithContents:text symlinkAttributes:attrs];
		reply(r, result_error(r, err));
	}];
}

- (void)openItem:(FSItem *)item withModes:(FSVolumeOpenModes)modes
         context:(FSContext *)context replyHandler:(void (^)(NSError *))reply
{
	[self openItem:item withModes:modes replyHandler:reply];
}

- (void)closeItem:(FSItem *)item keepingModes:(FSVolumeOpenModes)modes
          context:(FSContext *)context replyHandler:(void (^)(NSError *))reply
{
	[self closeItem:item keepingModes:modes replyHandler:reply];
}

- (void)setVolumeName:(FSFileName *)name context:(FSContext *)context
         replyHandler:(void (^)(FSVolumeRenameResult *, NSError *))reply
{
	[self setVolumeName:name replyHandler:^(FSFileName *used, NSError *err) {
		FSVolumeRenameResult *r = err ? nil : [[FSVolumeRenameResult alloc] initWithNewName:used];
		reply(r, result_error(r, err));
	}];
}

- (void)getXattrNamed:(FSFileName *)name ofItem:(FSItem *)item context:(FSContext *)context
         replyHandler:(void (^)(FSGetXattrResult *, NSError *))reply
{
	[self getXattrNamed:name ofItem:item replyHandler:^(NSData *value, NSError *err) {
		FSGetXattrResult *r = err ? nil : [[FSGetXattrResult alloc] initWithXattrValue:value];
		reply(r, result_error(r, err));
	}];
}

- (void)setXattrNamed:(FSFileName *)name toData:(NSData *)value
               onItem:(FSItem *)item policy:(FSSetXattrPolicy)policy context:(FSContext *)context
         replyHandler:(void (^)(FSSetXattrResult *, NSError *))reply
{
	[self setXattrNamed:name toData:value onItem:item policy:policy replyHandler:^(NSError *err) {
		FSSetXattrResult *r = err ? nil : [[FSSetXattrResult alloc] initWithFreeSpace:[self spaceUpdate]];
		reply(r, result_error(r, err));
	}];
}

- (void)listXattrsOfItem:(FSItem *)item context:(FSContext *)context
            replyHandler:(void (^)(FSListXattrsResult *, NSError *))reply
{
	[self listXattrsOfItem:item replyHandler:^(NSArray<FSFileName *> *names, NSError *err) {
		FSListXattrsResult *r = err ? nil : [[FSListXattrsResult alloc] initWithXattrNames:names];
		reply(r, result_error(r, err));
	}];
}
#endif

@end
