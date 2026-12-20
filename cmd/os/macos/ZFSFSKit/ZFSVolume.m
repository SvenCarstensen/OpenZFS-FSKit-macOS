/*
 * Copyright (c) 2025 Jorgen Lundman <lundman@lundman.net>
 */

#define FSKIT_NO_POSIX_WRAPPER
#import "ZFSVolume.h"
#import "VolumeLabel.h"
#include <errno.h>
#include <limits.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include "fskit_client.h"

@interface ZFSItem : FSItem
@property (nonatomic) uint64_t object;
@property (nonatomic) uint64_t parent;
@property (nonatomic) FSDirectoryVerifier verifier;
@end

@implementation ZFSItem
@end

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

static FSItemAttribute
creation_ownership(FSItemSetAttributesRequest *attrs)
{
	FSItemAttribute consumed = 0;
	if ([attrs isValid:FSItemAttributeUID] && attrs.uid == geteuid())
		consumed |= FSItemAttributeUID;
	if ([attrs isValid:FSItemAttributeGID] && attrs.gid == getegid())
		consumed |= FSItemAttributeGID;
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

@implementation ZFSVolume {
	NSString *_poolName;
	uint64_t _poolGUID;
	zfs_fskit_remote_t *_remote;
	BOOL _readOnly;
	BOOL _finished;
	uint64_t _root;
	FSDirectoryVerifier _lastVerifier;
	NSMutableDictionary<NSNumber *, ZFSItem *> *_items;
	NSMutableSet<NSNumber *> *_pendingReclaims;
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
	NSString *label = remote ? ZFSVolumeDisplayName(poolName, poolGUID) : nil;
	self = [super initWithVolumeID:vid
	    volumeName:[FSFileName nameWithString:label ?: poolName]];
	if (self) {
		_poolName = [poolName copy];
		_poolGUID = poolGUID;
		_remote = remote;
		_readOnly = remote == NULL || readOnly ||
		    zfs_fskit_remote_readonly(remote);
		_items = [[NSMutableDictionary alloc] init];
		_pendingReclaims = [[NSMutableSet alloc] init];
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

/* Handle access and backing operations run under the volume lock. */
- (ZFSItem *)itemForObject:(uint64_t)object parent:(uint64_t)parent
{
	ZFSItem *item = _items[@(object)];
	if (item == nil) {
		item = [[ZFSItem alloc] init];
		item.object = object;
		item.parent = parent;
		item.verifier = ++_lastVerifier;
		_items[@(object)] = item;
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

- (int)reclaimObject:(NSNumber *)object
{
	if (_remote == NULL)
		return (0);
	int rc = zfs_fskit_remote_reclaim(_remote, object.unsignedLongLongValue);
	if (rc == 0 || rc == ENOENT) {
		[_pendingReclaims removeObject:object];
		return (0);
	}
	return (rc);
}

- (int)finishWithForce:(BOOL)force
{
	@synchronized (self) {
		if (_finished)
			return (0);
		if (_remote != NULL) {
			int rc = 0;
			for (NSNumber *object in _pendingReclaims.allObjects) {
				int reclaimError = [self reclaimObject:object];
				if (rc == 0)
					rc = reclaimError;
			}
			if (!_readOnly) {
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
		return (0);
	}
}

#pragma mark - Volume lifecycle

- (void)activateWithOptions:(FSTaskOptions *)options
               replyHandler:(void (^)(FSItem *, NSError *))reply
{
	@synchronized (self) {
		if (_finished) {
			reply(nil, posix_error(ENODEV));
			return;
		}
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
		reply([self itemForObject:root parent:0], nil);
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
		_readOnly |= ZFSReadOnlyMountRequested(options);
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
		return (_readOnly ? FSMountOptionsReadOnly : 0);
	}
}

#endif

- (void)synchronizeWithFlags:(FSSyncFlags)flags
                replyHandler:(void (^)(NSError *))reply
{
	@synchronized (self) {
		int rc = _finished ? ENODEV : 0;
		if (rc == 0 && !_readOnly)
			rc = zfs_fskit_remote_sync(_remote);
		reply(posix_error(rc));
	}
}

- (BOOL)isVolumeRenameInhibited
{
	@synchronized (self) {
		return (_finished || !_remote || _readOnly);
	}
}

- (void)setVolumeName:(FSFileName *)name
         replyHandler:(void (^)(FSFileName *, NSError *))reply
{
	@synchronized (self) {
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
- (BOOL)restrictsOwnershipChanges { return (YES); }
- (BOOL)truncatesLongNames { return (NO); }

- (FSVolumeSupportedCapabilities *)supportedVolumeCapabilities
{
	FSVolumeSupportedCapabilities *caps = [[FSVolumeSupportedCapabilities alloc] init];
	caps.supportsSymbolicLinks = YES;
	caps.supportsHardLinks = YES;
	caps.supportsSparseFiles = YES;
	caps.supports2TBFiles = YES;
	caps.supports64BitObjectIDs = YES;
	caps.supportsPersistentObjectIDs = YES;
	caps.caseFormat = FSVolumeCaseFormatSensitive;
	return (caps);
}

- (FSStatFSResult *)volumeStatistics
{
	FSStatFSResult *st = [[FSStatFSResult alloc] initWithFileSystemTypeName:@"zfs"];
	st.blockSize = 4096;
	@synchronized (self) {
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

- (void)getAttributes:(FSItemGetAttributesRequest *)request
               ofItem:(FSItem *)item
         replyHandler:(void (^)(FSItemAttributes *, NSError *))reply
{
	@synchronized (self) {
		ZFSItem *zitem = [self liveItem:item];
		zfs_item_attrs_t raw = {0};
		int rc = zitem != nil ? [self statObject:zitem.object into:&raw] : ESTALE;
		reply(rc == 0 ? [self attributesFor:&raw parent:zitem.parent] : nil,
		    posix_error(rc));
	}
}

- (void)setAttributes:(FSItemSetAttributesRequest *)newAttributes
               onItem:(FSItem *)item
         replyHandler:(void (^)(FSItemAttributes *, NSError *))reply
{
	@synchronized (self) {
		newAttributes.consumedAttributes = 0;
		int rc = [self mutationError];
		ZFSItem *zitem = [self liveItem:item];
		if (rc == 0 && zitem == nil)
			rc = ESTALE;
		zfs_item_attrs_t raw = {0};
		if (rc == 0)
			rc = [self statObject:zitem.object into:&raw];
		if (rc == 0 && S_ISREG(raw.mode) &&
		    [newAttributes isValid:FSItemAttributeSize]) {
			rc = zfs_fskit_remote_truncate(_remote, zitem.object,
			    newAttributes.size);
			if (rc == 0) {
				newAttributes.consumedAttributes = FSItemAttributeSize;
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
		if (rc == 0 && strcmp(component, ".") == 0)
			item = dir;
		BOOL parent = rc == 0 && strcmp(component, "..") == 0;
		if (parent)
			item = dir.object == _root ? dir : _items[@(dir.parent)];
		if (rc == 0 && item == nil) {
			uint64_t child = 0;
			rc = _remote != NULL ? zfs_fskit_remote_lookup(_remote,
			    dir.object, component, &child) : zfs_fskit_lookup(
			    _poolName.UTF8String, dir.object, component, &child);
			if (rc == 0 && child != 0)
				item = [self itemForObject:child parent:parent ? 0 : dir.object];
		}
		if (rc == 0 && item == nil)
			rc = ESTALE;
		reply(item, rc == 0 ? name : nil, posix_error(rc));
	}
}

- (void)reclaimItem:(FSItem *)item replyHandler:(void (^)(NSError *))reply
{
	@synchronized (self) {
		ZFSItem *zitem = [self liveItem:item];
		if (zitem == nil || zitem.object == _root) {
			reply(nil);
			return;
		}
		__block int rc = 0;
		void (^reclaim)(void) = ^{
			NSNumber *object = @(zitem.object);
			rc = [self reclaimObject:object];
			[self->_items removeObjectForKey:object];
		};
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 270000
		if (@available(macOS 27.0, *))
			(void) [zitem tryReclaimWithBlock:reclaim];
		else
#endif
			reclaim();
		reply(posix_error(rc));
	}
}

#pragma mark - Open and I/O

- (void)openItem:(FSItem *)item withModes:(FSVolumeOpenModes)modes
    replyHandler:(void (^)(NSError *))reply
{
	@synchronized (self) {
		int rc = (modes & FSVolumeOpenModesWrite) ? [self mutationError] : 0;
		if (rc == 0 && [self liveItem:item] == nil)
			rc = ESTALE;
		reply(posix_error(rc));
	}
}

- (void)closeItem:(FSItem *)item keepingModes:(FSVolumeOpenModes)modes
     replyHandler:(void (^)(NSError *))reply
{
	@synchronized (self) {
		reply(posix_error([self liveItem:item] == nil ? ESTALE : 0));
	}
}

- (void)readFromFile:(FSItem *)item offset:(off_t)offset length:(size_t)length
          intoBuffer:(FSMutableFileDataBuffer *)buffer
        replyHandler:(void (^)(size_t, NSError *))reply
{
	@synchronized (self) {
		ZFSItem *zitem = [self liveItem:item];
		size_t actual = 0;
		int rc = zitem != nil ? 0 : ESTALE;
		if (rc == 0 && offset < 0)
			rc = EINVAL;
		size_t count = MIN(length, buffer.length);
		if (rc == 0 && count != 0) {
			void *dst = buffer.mutableBytes;
			rc = _remote != NULL ? zfs_fskit_remote_read(_remote,
			    zitem.object, offset, count, dst, &actual) : zfs_fskit_read(
			    _poolName.UTF8String, zitem.object, offset, count, dst, &actual);
		}
		reply(actual, posix_error(rc));
	}
}

- (void)writeContents:(NSData *)contents toFile:(FSItem *)item
             atOffset:(off_t)offset
         replyHandler:(void (^)(size_t, NSError *))reply
{
	@synchronized (self) {
		int rc = [self mutationError];
		ZFSItem *zitem = [self liveItem:item];
		if (rc == 0 && zitem == nil)
			rc = ESTALE;
		if (rc == 0 && offset < 0)
			rc = EINVAL;
		if (rc == 0 && contents.length > (uint64_t)INT64_MAX - offset)
			rc = EFBIG;
		size_t actual = 0;
		if (rc == 0 && contents.length != 0)
			rc = zfs_fskit_remote_write(_remote, zitem.object, offset,
			    contents.length, contents.bytes, &actual);
		reply(actual, posix_error(rc));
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
		uint64_t cursor = initial || cookie <= after_dotdot ?
		    0 : cookie - after_dotdot;
		for (;;) {
			zfs_dirent_t entry = {0};
			zfs_item_attrs_t raw = {0};
			int rc = _remote != NULL ? zfs_fskit_remote_readdir_next(_remote,
			    dir.object, cursor, &entry, &raw) : zfs_fskit_readdir_next(
			    _poolName.UTF8String, dir.object, cursor, &entry, &raw);
			if (rc != 0) {
				reply(dir.verifier, posix_error(rc == ENOENT ? 0 : rc));
				return;
			}
			size_t length = strnlen(entry.name, sizeof (entry.name));
			if (entry.obj_id == 0 || entry.next_cookie == 0 ||
			    entry.next_cookie == cursor || entry.next_cookie > UINT64_MAX - after_dotdot ||
			    length == 0 ||
			    length == sizeof (entry.name)) {
				reply(dir.verifier, posix_error(EIO));
				return;
			}
			FSItemAttributes *attrs = attributes != nil ?
			    [self attributesFor:&raw parent:dir.object] : nil;
			FSFileName *name = [FSFileName nameWithBytes:entry.name length:length];
			if (![packer packEntryWithName:name itemType:item_type(raw.mode)
			    itemID:[self fileID:entry.obj_id] nextCookie:entry.next_cookie + after_dotdot
			    attributes:attrs])
				break;
			cursor = entry.next_cookie;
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
		newAttributes.consumedAttributes = 0;
		int rc = [self mutationError];
		ZFSItem *dir = [self liveItem:directory];
		char component[NAME_MAX + 1];
		if (rc == 0)
			rc = dir != nil ? copy_component(name, component, NO) : ESTALE;
		uint32_t mode = type == FSItemTypeFile ? S_IFREG : S_IFDIR;
		if (rc == 0 && type != FSItemTypeFile && type != FSItemTypeDirectory)
			rc = ENOTSUP;
		FSItemAttribute consumed = creation_ownership(newAttributes);
		if ([newAttributes isValid:FSItemAttributeMode]) {
			mode |= newAttributes.mode & 0777;
			if ((newAttributes.mode & ALLPERMS) == (mode & 0777))
				consumed |= FSItemAttributeMode;
		} else {
			mode |= type == FSItemTypeDirectory ? 0700 : 0600;
		}
		uint64_t object = 0;
		if (rc == 0)
			rc = zfs_fskit_remote_create(_remote, dir.object, component,
			    mode, geteuid(), getegid(), &object);
		if (rc == 0 && object == 0)
			rc = EIO;
		if (rc != 0) {
			reply(nil, nil, posix_error(rc));
			return;
		}
		dir.verifier = ++_lastVerifier;
		newAttributes.consumedAttributes = consumed;
		reply([self itemForObject:object parent:dir.object], name, nil);
	}
}

- (void)readSymbolicLink:(FSItem *)item
            replyHandler:(void (^)(FSFileName *, NSError *))reply
{
	@synchronized (self) {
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
		uint64_t object = 0;
		if (rc == 0) {
			memcpy(target, bytes.bytes, bytes.length);
			target[bytes.length] = '\0';
			rc = zfs_fskit_remote_symlink(_remote, dir.object, component,
			    target, geteuid(), getegid(), &object);
		}
		if (rc == 0 && object == 0)
			rc = EIO;
		if (rc != 0) {
			reply(nil, nil, posix_error(rc));
			return;
		}
		dir.verifier = ++_lastVerifier;
		FSItemAttribute consumed = creation_ownership(newAttributes);
		if ([newAttributes isValid:FSItemAttributeMode] &&
		    (newAttributes.mode & ALLPERMS) == 0777)
			consumed |= FSItemAttributeMode;
		newAttributes.consumedAttributes = consumed;
		reply([self itemForObject:object parent:dir.object], name, nil);
	}
}

- (void)createLinkToItem:(FSItem *)item named:(FSFileName *)name
             inDirectory:(FSItem *)directory
            replyHandler:(void (^)(FSFileName *, NSError *))reply
{
	@synchronized (self) {
		int rc = [self mutationError];
		ZFSItem *zitem = [self liveItem:item];
		ZFSItem *dir = [self liveItem:directory];
		char component[NAME_MAX + 1];
		if (rc == 0)
			rc = zitem != nil && dir != nil ? copy_component(name, component, NO) : ESTALE;
		if (rc == 0)
			rc = zfs_fskit_remote_link(_remote, zitem.object, dir.object, component);
		if (rc == 0)
			dir.verifier = ++_lastVerifier;
		reply(rc == 0 ? name : nil, posix_error(rc));
	}
}

- (void)removeItem:(FSItem *)item named:(FSFileName *)name
     fromDirectory:(FSItem *)directory replyHandler:(void (^)(NSError *))reply
{
	@synchronized (self) {
		int rc = [self mutationError];
		ZFSItem *zitem = [self liveItem:item];
		ZFSItem *dir = [self liveItem:directory];
		char component[NAME_MAX + 1];
		if (rc == 0)
			rc = zitem != nil && dir != nil ? copy_component(name, component, NO) : ESTALE;
		if (rc == 0 && zitem.object == _root)
			rc = EBUSY;
		zfs_item_attrs_t raw = {0};
		if (rc == 0)
			rc = [self statObject:zitem.object into:&raw];
		if (rc == 0)
			rc = zfs_fskit_remote_unlink(_remote, dir.object, component,
			    zitem.object, S_ISDIR(raw.mode));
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
		if (rc == 0)
			rc = zfs_fskit_remote_rename(_remote, source.object, from,
			    zitem.object, destination.object, to, over.object, over != nil);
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

@end
