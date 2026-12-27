// SPDX-License-Identifier: CDDL-1.0
/* Dispatch real Objective-C volume callbacks over the local transport.
 * There is no system mount or extension registration in this test. */
#import "ZFSVolume.h"
#include "zfs_fskit.h"
#include <sys/stat.h>
#include <unistd.h>

@interface ZFSFileSystem : FSUnaryFileSystem <FSUnaryFileSystemOperations>
@end

/* FSTaskOptions and FSMutableFileDataBuffer are constructed by FSKit.
 * Supply just the public properties used by the callbacks. */
@interface TestOptions : NSObject
@property(copy) NSArray<NSString *> *taskOptions;
@end
@implementation TestOptions
@end

#define CHECK(x) do { if (!(x)) { \
	fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); \
	exit(1); } } while (0)

static void
test_mount(BOOL readOnly) API_AVAILABLE(macos(26.0));

static void
test_metadata(ZFSVolume *volume, FSItem *file) API_AVAILABLE(macos(26.0));

static void
test_file_attributes(ZFSVolume *volume, FSItem *file, uint64_t size)
    API_AVAILABLE(macos(26.0));

static void
test_metadata(ZFSVolume *volume, FSItem *file)
{
	FSFileName *tag = [FSFileName nameWithCString:"com.apple.metadata:_kMDItemUserTags"];
	FSFileName *fork = [FSFileName nameWithCString:"com.apple.ResourceFork"];
	NSMutableData *value = [NSMutableData dataWithLength:1027];
	memset(value.mutableBytes, 0x7f, value.length);
	((unsigned char *)value.mutableBytes)[42] = 0;
	__block unsigned called = 0;
	[volume setXattrNamed:tag toData:value onItem:file policy:FSSetXattrPolicyMustCreate
	    replyHandler:^(NSError *err) { CHECK(!err); called++; }];
	[volume setXattrNamed:tag toData:value onItem:file policy:FSSetXattrPolicyMustCreate
	    replyHandler:^(NSError *err) { CHECK(err.code == EEXIST); called++; }];
	[volume getXattrNamed:tag ofItem:file replyHandler:^(NSData *x, NSError *err) {
		CHECK(!err && [x isEqualToData:value]); called++;
	}];
	[volume listXattrsOfItem:file replyHandler:^(NSArray<FSFileName *> *attrs, NSError *err) {
		CHECK(!err && attrs.count == 1 && [attrs[0].data isEqualToData:tag.data]);
		called++;
	}];
	CHECK(![volume respondsToSelector:@selector(supportedXattrNamesForItem:)]);
	CHECK(volume.maximumXattrSize == 1024 * 1024);
	NSMutableData *stream = [NSMutableData dataWithLength:70001];
	memset(stream.mutableBytes, 0x9c, stream.length);
	[volume setXattrNamed:fork toData:stream onItem:file policy:FSSetXattrPolicyMustCreate
	    replyHandler:^(NSError *err) { CHECK(!err); called++; }];
	[volume getXattrNamed:fork ofItem:file replyHandler:^(NSData *x, NSError *err) {
		CHECK(!err && [x isEqualToData:stream]); called++;
	}];
	[volume listXattrsOfItem:file replyHandler:^(NSArray<FSFileName *> *attrs, NSError *err) {
		CHECK(!err && attrs.count == 2 &&
		    [[attrs valueForKey:@"data"] containsObject:fork.data]); called++;
	}];
	[volume setXattrNamed:fork toData:value onItem:file policy:FSSetXattrPolicyMustReplace
	    replyHandler:^(NSError *err) { CHECK(!err); called++; }];
	[volume setXattrNamed:fork toData:[NSMutableData dataWithLength:1024 * 1024 + 1]
	    onItem:file policy:FSSetXattrPolicyAlwaysSet
	    replyHandler:^(NSError *err) { CHECK(err.code == E2BIG); called++; }];
	[volume getXattrNamed:fork ofItem:file replyHandler:^(NSData *x, NSError *err) {
		CHECK(!err && [x isEqualToData:value]); called++;
	}];
	[volume setXattrNamed:fork toData:nil onItem:file policy:FSSetXattrPolicyDelete
	    replyHandler:^(NSError *err) { CHECK(!err); called++; }];
	[volume setXattrNamed:tag toData:[NSData data] onItem:file policy:FSSetXattrPolicyMustReplace
	    replyHandler:^(NSError *err) { CHECK(!err); called++; }];
	[volume getXattrNamed:tag ofItem:file replyHandler:^(NSData *x, NSError *err) {
		CHECK(!err && x && x.length == 0); called++;
	}];
	[volume setXattrNamed:tag toData:nil onItem:file policy:FSSetXattrPolicyDelete
	    replyHandler:^(NSError *err) { CHECK(!err); called++; }];
	[volume getXattrNamed:tag ofItem:file replyHandler:^(NSData *x, NSError *err) {
		CHECK(!x && err.code == ENOATTR); called++;
	}];
	CHECK(called == 15);

	/* Native metadata must round-trip without exposing private keys. */
	NSArray<NSString *> *keys = @[
	    @"com.apple.metadata:kMDItemDownloadedDate",
	    @"com.apple.metadata:kMDItemTextContentLanguage",
	    @"com.apple.metadata:kMDItemKeywords",
	    @"com.apple.metadata:kMDItemIsScreenCapture",
	    @"com.apple.metadata:kMDItemScreenCaptureType",
	    @"com.apple.metadata:kMDItemScreenCaptureGlobalRect"
	];
	for (NSString *key in keys) {
		FSFileName *name = [FSFileName nameWithCString:key.UTF8String];
		[volume setXattrNamed:name toData:value onItem:file
		    policy:FSSetXattrPolicyMustCreate replyHandler:^(NSError *err) {
			CHECK(!err); called++;
		}];
		[volume listXattrsOfItem:file replyHandler:^(NSArray<FSFileName *> *attrs, NSError *err) {
			CHECK(!err && attrs.count == 1 && [attrs[0].data isEqual:name.data]);
			called++;
		}];
		[volume getXattrNamed:name ofItem:file replyHandler:^(NSData *x, NSError *err) {
			CHECK(!err && [x isEqualToData:value]); called++;
		}];
		[volume setXattrNamed:name toData:nil onItem:file
		    policy:FSSetXattrPolicyDelete replyHandler:^(NSError *err) {
			CHECK(!err); called++;
		}];
	}
	NSArray<NSString *> *reserved = @[@"com.apple.macl", @"com.apple.provenance",
	    @"com.apple.decmpfs", @ZFS_FSKIT_ACL_BACKUP, @ZFS_FSKIT_PERMISSIONS_BACKUP, @"com.apple.system.Security"];
	for (NSString *key in reserved) {
		FSFileName *name = [FSFileName nameWithCString:key.UTF8String];
		[volume setXattrNamed:name toData:value onItem:file
		    policy:FSSetXattrPolicyAlwaysSet replyHandler:^(NSError *err) {
			CHECK(err.code == (([key isEqualToString:@ZFS_FSKIT_ACL_BACKUP] ||
			    [key isEqualToString:@ZFS_FSKIT_PERMISSIONS_BACKUP]) ?
			    EPERM : ENOTSUP)); called++;
		}];
	}
	CHECK(called == 15 + 4 * keys.count + reserved.count);
}

static void
test_file_attributes(ZFSVolume *volume, FSItem *file, uint64_t size)
{
	const FSItemAttribute changes = FSItemAttributeMode |
	    FSItemAttributeAccessTime | FSItemAttributeModifyTime |
	    FSItemAttributeBirthTime | FSItemAttributeFlags;
	const struct timespec atime = { .tv_sec = 1700000000, .tv_nsec = 123456789 };
	const struct timespec mtime = { .tv_sec = 1700000001, .tv_nsec = 987654321 };
	const struct timespec btime = { .tv_sec = 1600000000, .tv_nsec = 765432109 };
	FSItemGetAttributesRequest *get = [FSItemGetAttributesRequest new];
	get.wantedAttributes = changes | FSItemAttributeSize;
	__block unsigned called = 0;
	[volume getAttributes:get ofItem:file
	    replyHandler:^(FSItemAttributes *attrs, NSError *e) {
		CHECK(!e && attrs && attrs.mode == 0600 && attrs.size == size);
		called++;
	}];

	FSItemSetAttributesRequest *set = [FSItemSetAttributesRequest new];
	set.mode = 0644;
	set.accessTime = atime;
	set.modifyTime = mtime;
	set.birthTime = btime;
	set.flags = UF_HIDDEN | UF_NODUMP;
	[volume setAttributes:set onItem:file
	    replyHandler:^(FSItemAttributes *attrs, NSError *e) {
		CHECK(!e && attrs);
		called++;
	}];
	[volume getAttributes:get ofItem:file
	    replyHandler:^(FSItemAttributes *attrs, NSError *e) {
		CHECK(!e && attrs && attrs.mode == 0644 && attrs.size == size);
		CHECK(attrs.accessTime.tv_sec == atime.tv_sec &&
		    attrs.accessTime.tv_nsec == atime.tv_nsec);
		CHECK(attrs.modifyTime.tv_sec == mtime.tv_sec &&
		    attrs.modifyTime.tv_nsec == mtime.tv_nsec);
		CHECK(attrs.birthTime.tv_sec == btime.tv_sec &&
		    attrs.birthTime.tv_nsec == btime.tv_nsec);
		CHECK(attrs.flags == (UF_HIDDEN | UF_NODUMP));
		called++;
	}];
	CHECK(called == 3 && set.consumedAttributes == changes);
}

static BOOL
same_timestamp(struct timespec a, struct timespec b)
{
	return (a.tv_sec == b.tv_sec && a.tv_nsec == b.tv_nsec);
}

/* Finder looks up a decomposed path after creating its parent in NFC. */
static void
test_finder_names(ZFSVolume *volume, FSItem *root, NSData *payload)
{
	FSFileName *folder = [FSFileName nameWithCString:"Ger\u00E4te"];
	FSFileName *alias = [FSFileName nameWithCString:"Gera\u0308te"];
	FSFileName *file = [FSFileName nameWithCString:
	    "20mmbox-c\u030Cr\u030Cs\u030Cr\u030Ce\u030Ca\u0301.stl"];
	FSFileName *composed = [FSFileName nameWithCString:
	    "20mmbox-\u010D\u0159\u0161\u0159\u011B\u00E1.stl"];
	CHECK(![folder.data isEqual:alias.data] && ![file.data isEqual:composed.data]);
	__block unsigned called = 0;
	__block FSItem *dir, *item;
	[volume lookupItemNamed:alias inDirectory:root
	    replyHandler:^(FSItem *f, FSFileName *n, NSError *e) {
		CHECK(!f && e.code == ENOENT); called++;
	}];
	const struct timespec folderBirth = { .tv_sec = 1600000000, .tv_nsec = 123456789 };
	FSItemSetAttributesRequest *create = [FSItemSetAttributesRequest new];
	create.birthTime = folderBirth;
	create.flags = UF_COMPRESSED | UF_NODUMP;
	[volume createItemNamed:folder type:FSItemTypeDirectory inDirectory:root
	    attributes:create
	    replyHandler:^(FSItem *f, FSFileName *n, NSError *e) {
		CHECK(!e && f && [n.data isEqual:folder.data]); dir = f; called++;
	}];
	CHECK(create.consumedAttributes == FSItemAttributeBirthTime);
	[volume lookupItemNamed:alias inDirectory:root
	    replyHandler:^(FSItem *f, FSFileName *n, NSError *e) {
		CHECK(!e && f == dir && [n.data isEqual:folder.data]); called++;
	}];
	FSItemSetAttributesRequest *set = [FSItemSetAttributesRequest new];
	set.size = 0;
	set.flags = UF_HIDDEN;
	[volume setAttributes:set onItem:dir replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		CHECK(!error && attrs.type == FSItemTypeDirectory && attrs.flags == UF_HIDDEN);
		CHECK(attrs.birthTime.tv_sec == folderBirth.tv_sec &&
		    attrs.birthTime.tv_nsec == folderBirth.tv_nsec);
		called++;
	}];
	CHECK(set.consumedAttributes == FSItemAttributeFlags);
	[volume createItemNamed:file type:FSItemTypeFile inDirectory:dir
	    attributes:[FSItemSetAttributesRequest new]
	    replyHandler:^(FSItem *f, FSFileName *n, NSError *e) {
		CHECK(!e && f && [n.data isEqual:file.data]); item = f; called++;
	}];
	[volume writeBytes:payload toFile:item atOffset:0
	    replyHandler:^(size_t n, NSError *e) {
		CHECK(!e && n == payload.length); called++;
	}];
	[volume lookupItemNamed:composed inDirectory:dir
	    replyHandler:^(FSItem *f, FSFileName *n, NSError *e) {
		CHECK(!e && f == item && [n.data isEqual:file.data]); item = f; called++;
	}];
	NSMutableData *read = [NSMutableData dataWithLength:payload.length];
	[volume readBytesFromFile:item offset:0 length:read.length intoBuffer:(id)read
	    replyHandler:^(size_t n, NSError *e) {
		CHECK(!e && n == payload.length && [read isEqual:payload]); called++;
	}];
	[volume removeItem:item named:composed fromDirectory:dir
	    replyHandler:^(NSError *e) { CHECK(!e); called++; }];
	[volume removeItem:dir named:alias fromDirectory:root
	    replyHandler:^(NSError *e) { CHECK(!e); called++; }];
	CHECK(called == 10);
	printf("Finder Unicode path and %zu payload bytes verified\n",
	    (size_t)payload.length);
}

#if ZFS_FSKIT_HANDLERS
/* FSKit creates FSContext. Supply its public caller identity properties. */
@interface TestContext : NSObject
@end
@implementation TestContext
- (NSInteger)realUserID { return (getuid()); }
- (NSInteger)effectiveUserID { return (geteuid()); }
- (NSInteger)realGroupID { return (getgid()); }
- (NSInteger)effectiveGroupID { return (getegid()); }
@end

@interface ForeignTestContext : TestContext
@end
@implementation ForeignTestContext
- (NSInteger)effectiveUserID { return ((NSInteger)geteuid() + 1); }
@end

@interface CopyServiceTestContext : TestContext
@end
@implementation CopyServiceTestContext
- (NSInteger)effectiveUserID { return (0); }
- (NSInteger)effectiveGroupID { return (0); }
@end

static void
test_permissions(ZFSVolume *volume, FSItem *root, FSItem *file)
{
	FSContext *context = (FSContext *)[TestContext new];
	FSContext *foreign = (FSContext *)[ForeignTestContext new];
	FSContext *copyService = (FSContext *)[CopyServiceTestContext new];
	FSFileName *copyName = [FSFileName nameWithCString:"delegated-copy"];
	FSItemSetAttributesRequest *copy = [FSItemSetAttributesRequest new];
	copy.mode = 0640;
	copy.uid = geteuid();
	copy.gid = getegid();
	[volume createItemNamed:copyName type:FSItemTypeFile inDirectory:root
	    attributes:copy context:foreign
	    replyHandler:^(FSCreateItemResult *result, NSError *error) {
		CHECK(!result && error.code == EPERM);
	}];
	copy.uid = 0;
	[volume createItemNamed:copyName type:FSItemTypeFile inDirectory:root
	    attributes:copy context:copyService
	    replyHandler:^(FSCreateItemResult *result, NSError *error) {
		CHECK(!result && error.code == EPERM);
	}];
	copy.uid = geteuid();
	[volume createItemNamed:copyName type:FSItemTypeFile inDirectory:root
	    attributes:copy context:copyService
	    replyHandler:^(FSCreateItemResult *result, NSError *error) {
		CHECK(result && !error && copy.consumedAttributes ==
		    (FSItemAttributeMode | FSItemAttributeUID | FSItemAttributeGID));
	}];
	[volume lookupItemNamed:copyName inDirectory:root
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		CHECK(item && !error);
		FSItemSetAttributesRequest *mode = [FSItemSetAttributesRequest new];
		mode.mode = S_IFREG | 0600;
		[volume setAttributes:mode onItem:item context:copyService
		    replyHandler:^(FSSetAttributesResult *result, NSError *err) {
			CHECK(result && !err &&
			    mode.consumedAttributes == FSItemAttributeMode);
		}];
		[volume getAttributes:[FSItemGetAttributesRequest new] ofItem:item
		    replyHandler:^(FSItemAttributes *result, NSError *err) {
			CHECK(!err && result.mode == 0600);
		}];
		mode.mode = S_ISUID | 0600;
		[volume setAttributes:mode onItem:item context:copyService
		    replyHandler:^(FSSetAttributesResult *result, NSError *err) {
			CHECK(!result && err.code == EPERM && mode.consumedAttributes == 0);
		}];
		mode.mode = 0640;
		mode.uid = 0;
		[volume setAttributes:mode onItem:item context:copyService
		    replyHandler:^(FSSetAttributesResult *result, NSError *err) {
			CHECK(!result && err.code == EPERM && mode.consumedAttributes == 0);
		}];
		[volume removeItem:item named:used fromDirectory:root
		    replyHandler:^(NSError *removeError) { CHECK(!removeError); }];
	}];
	FSItemSetAttributesRequest *attrs = [FSItemSetAttributesRequest new];
	attrs.mode = S_ISVTX | 0750;
	attrs.uid = geteuid();
	attrs.gid = getegid();
	FSFileName *name = [FSFileName nameWithCString:"permissions-directory"];
	__block FSItem *dir;
	[volume createItemNamed:name type:FSItemTypeDirectory inDirectory:root
	    attributes:attrs context:context
	    replyHandler:^(FSCreateItemResult *result, NSError *error) {
		CHECK(!error && result);
		CHECK(attrs.consumedAttributes ==
		    (FSItemAttributeMode | FSItemAttributeUID | FSItemAttributeGID));
	}];
	[volume lookupItemNamed:name inDirectory:root
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		CHECK(item && used && !error);
		dir = item;
	}];
	CHECK(dir != nil);
	FSItemGetAttributesRequest *get = [FSItemGetAttributesRequest new];
	get.wantedAttributes = FSItemAttributeMode | FSItemAttributeUID | FSItemAttributeGID;
	[volume getAttributes:get ofItem:dir replyHandler:^(FSItemAttributes *actual,
	    NSError *error) {
		CHECK(!error && actual.mode == attrs.mode && actual.uid == attrs.uid &&
		    actual.gid == attrs.gid);
	}];

	FSItemSetAttributesRequest *change = [FSItemSetAttributesRequest new];
	change.uid = geteuid();
	change.gid = getegid();
	[volume setAttributes:change onItem:file context:context
	    replyHandler:^(FSSetAttributesResult *result, NSError *error) {
		CHECK(!error && result);
		CHECK(change.consumedAttributes == (FSItemAttributeUID | FSItemAttributeGID));
	}];
	change.mode = 0777;
	[volume setAttributes:change onItem:file context:foreign
	    replyHandler:^(FSSetAttributesResult *result, NSError *error) {
		CHECK(!result && error.code == EPERM && change.consumedAttributes == 0);
	}];

	FSItemSetAttributesRequest *unsupported = [FSItemSetAttributesRequest new];
	unsupported.mode = S_ISUID | 0600;
	FSFileName *invalid = [FSFileName nameWithCString:"permissions-unsupported"];
	[volume createItemNamed:invalid type:FSItemTypeFile inDirectory:root
	    attributes:unsupported context:context
	    replyHandler:^(FSCreateItemResult *result, NSError *error) {
		CHECK(!result && error.code == ENOTSUP && unsupported.consumedAttributes == 0);
	}];
	[volume lookupItemNamed:invalid inDirectory:root context:context
	    replyHandler:^(FSLookupItemResult *result, NSError *error) {
		CHECK(!result && error.code == ENOENT);
	}];
	[volume removeItem:dir named:name fromDirectory:root context:foreign
	    replyHandler:^(FSRemoveItemResult *result, NSError *error) {
		CHECK(!result && error.code == EPERM);
	}];
	[volume removeItem:dir named:name fromDirectory:root context:context
	    replyHandler:^(FSRemoveItemResult *result, NSError *error) {
		CHECK(!error && result);
	}];

	void (^setFlags)(FSContext *, uint32_t, int) =
	    ^(FSContext *caller, uint32_t flags, int expected) {
		FSItemSetAttributesRequest *flagsOnly = [FSItemSetAttributesRequest new];
		flagsOnly.flags = flags;
		[volume setAttributes:flagsOnly onItem:file context:caller
		    replyHandler:^(FSSetAttributesResult *result, NSError *error) {
			CHECK(expected ? !result && error.code == expected : result && !error);
			CHECK(flagsOnly.consumedAttributes == (expected ? 0 : FSItemAttributeFlags));
		}];
	};
	setFlags(context, SF_IMMUTABLE, ENOTSUP);
	setFlags(context, SF_APPEND, ENOTSUP);
	setFlags(context, UF_APPEND, EBUSY);
	setFlags(context, UF_IMMUTABLE, EBUSY);
	[volume closeItem:file keepingModes:FSVolumeOpenModesRead context:context
	    replyHandler:^(NSError *error) { CHECK(!error); }];
	setFlags(context, UF_IMMUTABLE, EBUSY);
	[volume closeItem:file keepingModes:0 context:context
	    replyHandler:^(NSError *error) { CHECK(!error); }];
	setFlags(context, UF_IMMUTABLE, 0);
	[volume openItem:file withModes:FSVolumeOpenModesWrite context:context
	    replyHandler:^(NSError *error) { CHECK(error.code == EPERM); }];
	[volume writeBytes:[NSData dataWithBytes:"x" length:1] toFile:file atOffset:0
	    replyHandler:^(size_t written, NSError *error) {
		CHECK(written == 0 && error.code == EPERM);
	}];
	[volume setXattrNamed:[FSFileName nameWithString:@"org.openzfs.test.unsupported"]
	    toData:[NSData data] onItem:file policy:FSSetXattrPolicyAlwaysSet
	    replyHandler:^(NSError *error) { CHECK(error.code == EPERM); }];
	setFlags(foreign, 0, EPERM);
	setFlags(context, 0, 0);
	[volume openItem:file withModes:FSVolumeOpenModesWrite context:context
	    replyHandler:^(NSError *error) { CHECK(!error); }];
	setFlags(context, UF_IMMUTABLE, EBUSY);
	[volume closeItem:file keepingModes:0 context:context
	    replyHandler:^(NSError *error) { CHECK(!error); }];
	setFlags(context, UF_APPEND, 0);
	[volume openItem:file withModes:FSVolumeOpenModesWrite context:context
	    replyHandler:^(NSError *error) { CHECK(!error); }];
	[volume closeItem:file keepingModes:0 context:context
	    replyHandler:^(NSError *error) { CHECK(!error); }];
	setFlags(context, 0, 0);
}

static void
rename_with_context(ZFSVolume *volume, FSItem *root, FSItem *item,
    FSFileName *source, FSFileName *destination, FSItem *over)
{
	__block BOOL called = NO;
	[volume renameItem:item inDirectory:root named:source toNewName:destination
	    inDirectory:root overItem:over context:(FSContext *)[TestContext new]
	    replyHandler:^(FSRenameItemResult *result, NSError *error) {
		CHECK(!called && !error && result);
		called = YES;
	}];
	CHECK(called);
}

static void
test_finder_info_hard_links(ZFSVolume *volume, FSItem *root, FSItem *file,
    FSFileName *name, NSData *payload)
{
	id<FSVolumeHandler> handler = volume;
	id<FSVolumeXattrHandler> xattrs = volume;
	FSContext *context = (FSContext *)[TestContext new];
	FSFileName *finderInfo = [FSFileName nameWithCString:"com.apple.FinderInfo"];
	FSFileName *aliasName = [FSFileName nameWithCString:"finder-info-alias"];
	FSFileName *renamed = [FSFileName nameWithCString:"finder-info-renamed"];
	const unsigned char finderBytes[32] = { 'T', 'E', 'X', 'T', 't', 't', 'x', 't', 0x40 };
	NSData *value = [NSData dataWithBytes:finderBytes length:sizeof (finderBytes)];
	CHECK(!xattrs.xattrOperationsInhibited);

	FSItem *(^lookup)(FSFileName *, int) = ^FSItem *(FSFileName *entry, int expectedError) {
		__block BOOL called = NO;
		__block FSItem *found = nil;
		[volume lookupItemNamed:entry inDirectory:root
		    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
			CHECK(!called);
			if (expectedError == 0)
				CHECK(!error && item && [used.data isEqual:entry.data]);
			else
				CHECK(!item && !used && error.code == expectedError);
			found = item;
			called = YES;
		}];
		CHECK(called);
		return (found);
	};
	void (^checkXattr)(FSItem *, NSData *) = ^(FSItem *item, NSData *expected) {
		CHECK(![volume respondsToSelector:@selector(supportedXattrNamesForItem:)]);
		__block unsigned called = 0;
		[xattrs listXattrsOfItem:item context:context
		    replyHandler:^(FSListXattrsResult *result, NSError *error) {
			CHECK(called++ == 0 && !error && result);
		}];
		[xattrs getXattrNamed:finderInfo ofItem:item context:context
		    replyHandler:^(FSGetXattrResult *result, NSError *error) {
			CHECK(called++ == 1);
			if (expected)
				CHECK(!error && result);
			else
				CHECK(!result && error.code == ENOATTR &&
				    [error.domain isEqualToString:NSPOSIXErrorDomain]);
		}];
		/* Handler result classes have no public payload accessors. */
		[volume listXattrsOfItem:item
		    replyHandler:^(NSArray<FSFileName *> *attrs, NSError *error) {
			CHECK(called++ == 2 && !error && attrs);
			NSArray<NSData *> *names = [attrs valueForKey:@"data"];
			CHECK([names isEqualToArray:(expected ? @[finderInfo.data] : @[])]);
		}];
		[volume getXattrNamed:finderInfo ofItem:item
		    replyHandler:^(NSData *actual, NSError *error) {
			CHECK(called++ == 3);
			if (expected)
				CHECK(!error && [actual isEqualToData:expected]);
			else
				CHECK(!actual && error.code == ENOATTR);
		}];
		CHECK(called == 4);
	};
	void (^checkNoSidecar)(FSFileName *) = ^(FSFileName *entry) {
		lookup([FSFileName nameWithString:[@"._" stringByAppendingString:entry.string]],
		    ENOENT);
	};

	__block unsigned called = 0;
	[handler createLinkToItem:file named:aliasName inDirectory:root context:context
	    replyHandler:^(FSCreateLinkResult *result, NSError *error) {
		CHECK(called++ == 0 && !error && result);
	}];
	FSItem *original = lookup(name, 0);
	FSItem *alias = lookup(aliasName, 0);
	CHECK(called == 1 && original == file && alias == original);
	[xattrs setXattrNamed:finderInfo toData:value onItem:original
	    policy:FSSetXattrPolicyMustCreate context:context
	    replyHandler:^(FSSetXattrResult *result, NSError *error) {
		CHECK(called++ == 1 && !error && result);
	}];
	CHECK(called == 2);
	checkXattr(original, value);
	checkXattr(alias, value);
	checkNoSidecar(name);
	checkNoSidecar(aliasName);

	rename_with_context(volume, root, alias, aliasName, renamed, nil);
	lookup(aliasName, ENOENT);
	original = lookup(name, 0);
	alias = lookup(renamed, 0);
	CHECK(original == file && alias == original);
	checkXattr(original, value);
	checkXattr(alias, value);
	for (FSFileName *entry in @[name, aliasName, renamed])
		checkNoSidecar(entry);

	[xattrs setXattrNamed:finderInfo toData:nil onItem:alias
	    policy:FSSetXattrPolicyDelete context:context
	    replyHandler:^(FSSetXattrResult *result, NSError *error) {
		CHECK(called++ == 2 && !error && result);
	}];
	CHECK(called == 3);
	FSItemGetAttributesRequest *get = [FSItemGetAttributesRequest new];
	get.wantedAttributes = FSItemAttributeSupportsLimitedXAttrs | FSItemAttributeLinkCount;
	for (FSFileName *entry in @[name, renamed]) {
		FSItem *item = lookup(entry, 0);
		checkXattr(item, nil);
		__block BOOL gotAttrs = NO;
		[volume getAttributes:get ofItem:item
		    replyHandler:^(FSItemAttributes *attrs, NSError *error) {
			CHECK(!gotAttrs && !error && [attrs isValid:FSItemAttributeSupportsLimitedXAttrs]);
			CHECK(!attrs.supportsLimitedXAttrs && attrs.linkCount == 2);
			gotAttrs = YES;
		}];
		CHECK(gotAttrs);
		NSMutableData *read = [NSMutableData dataWithLength:payload.length + 1];
		[volume readBytesFromFile:item offset:0 length:read.length
		    intoBuffer:(FSMutableFileDataBuffer *)read
		    replyHandler:^(size_t actual, NSError *error) {
			CHECK(!error && actual == payload.length);
			read.length = actual;
		}];
		CHECK([read isEqualToData:payload]);
	}
	[volume removeItem:alias named:renamed fromDirectory:root
	    replyHandler:^(NSError *error) { CHECK(called++ == 3 && !error); }];
	CHECK(called == 4);
	puts("FSKit xattr handler shared FinderInfo across hard links and rename");
}

static void
test_symlink_attributes(ZFSVolume *volume, FSItem *root, FSFileName *targetName,
    FSItem *target)
{
	id<FSVolumeHandler> handler = volume;
	FSContext *context = (FSContext *)[TestContext new];
	const FSItemAttribute times = FSItemAttributeAccessTime |
	    FSItemAttributeModifyTime | FSItemAttributeBirthTime;
	const struct timespec atime = { .tv_sec = 1710000000, .tv_nsec = 234567890 };
	const struct timespec mtime = { .tv_sec = 1710000001, .tv_nsec = 876543210 };
	const struct timespec btime = { .tv_sec = 1610000000, .tv_nsec = 234567891 };
	const struct timespec initialBirth = { .tv_sec = 1610000001, .tv_nsec = 123456789 };
	FSItemGetAttributesRequest *get = [FSItemGetAttributesRequest new];
	get.wantedAttributes = FSItemAttributeType | FSItemAttributeFileID |
	    FSItemAttributeMode | FSItemAttributeSize | FSItemAttributeChangeTime |
	    FSItemAttributeFlags | times;

	/* Handler results expose initializers only. Inspect the values through
	 * the core callbacks on the same service connection. */
	FSItemAttributes *(^attributes)(FSItem *) = ^FSItemAttributes *(FSItem *item) {
		CHECK(item);
		__block FSItemAttributes *result = nil;
		[volume getAttributes:get ofItem:item
		    replyHandler:^(FSItemAttributes *attrs, NSError *error) {
			CHECK(!result && !error && attrs);
			result = attrs;
		}];
		CHECK(result);
		return (result);
	};
	void (^setAttributes)(FSItem *, FSItemSetAttributesRequest *, int,
	    FSItemAttribute) = ^(FSItem *item, FSItemSetAttributesRequest *request,
	    int expectedError, FSItemAttribute consumed) {
		__block BOOL called = NO;
		[handler setAttributes:request onItem:item context:context
		    replyHandler:^(FSSetAttributesResult *result, NSError *error) {
			CHECK(!called);
			if (expectedError == 0) {
				CHECK(!error && result);
			} else {
				CHECK(!result && error.code == expectedError &&
				    [error.domain isEqualToString:NSPOSIXErrorDomain]);
			}
			called = YES;
		}];
		CHECK(called && request.consumedAttributes == consumed);
	};

	FSItemAttributes *targetBefore = attributes(target);
	CHECK(targetBefore.type == FSItemTypeFile);
	FSFileName *missing = [FSFileName nameWithCString:"missing-link-target"];
	__block BOOL confirmedMissing = NO;
	[volume lookupItemNamed:missing inDirectory:root
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		CHECK(!confirmedMissing && !item && !used && error.code == ENOENT);
		confirmedMissing = YES;
	}];
	CHECK(confirmedMissing);
	FSFileName *dangling = [FSFileName nameWithCString:
	    "./missing-link-target//sub directory/../Gera\u0308te"];
	for (FSFileName *contents in @[targetName, dangling]) {
		FSFileName *name = [FSFileName nameWithCString:
		    contents == dangling ? "metadata-dangling" : "metadata-link"];
		__block unsigned called = 0;
		FSItemSetAttributesRequest *create = [FSItemSetAttributesRequest new];
		create.mode = 0755;
		create.birthTime = initialBirth;
		create.flags = UF_HIDDEN;
		[handler createSymbolicLinkNamed:name inDirectory:root
		    attributes:create linkContents:contents
		    context:context replyHandler:^(FSCreateSymlinkResult *result, NSError *error) {
			CHECK(!error && result);
			called++;
		}];
		CHECK(create.consumedAttributes ==
		    (FSItemAttributeMode | FSItemAttributeBirthTime | FSItemAttributeFlags));
		__block FSItem *link = nil;
		[volume lookupItemNamed:name inDirectory:root
		    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
			CHECK(!error && item && [used.data isEqual:name.data]);
			link = item;
			called++;
		}];
		CHECK(called == 2 && link);
		FSItemAttributes *before = attributes(link);
		CHECK(before.type == FSItemTypeSymlink && before.mode == 0755 &&
		    before.size == contents.data.length && before.fileID != targetBefore.fileID);
		CHECK(before.flags == UF_HIDDEN && same_timestamp(before.birthTime, initialBirth));
		FSItemSetAttributesRequest *timestamps = [FSItemSetAttributesRequest new];
		timestamps.mode = 0751;
		timestamps.accessTime = atime;
		timestamps.modifyTime = mtime;
		timestamps.birthTime = btime;
		timestamps.flags = UF_NODUMP;
		timestamps.size = 0;
		setAttributes(link, timestamps, 0, times | FSItemAttributeMode | FSItemAttributeFlags);

		/* FSKit can supply an unconsumed size for nonregular items. */
		FSItemSetAttributesRequest *size = [FSItemSetAttributesRequest new];
		size.size = 0;
		setAttributes(link, size, 0, 0);
		size.mode = 0700;
		size.flags = UF_IMMUTABLE;
		setAttributes(link, size, ENOTSUP, 0);

		[handler getAttributes:get ofItem:link context:context
		    replyHandler:^(FSGetAttributesResult *result, NSError *error) {
			CHECK(!error && result);
			called++;
		}];
		FSItemAttributes *after = attributes(link);
		CHECK(after.fileID == before.fileID && after.type == FSItemTypeSymlink &&
		    after.mode == 0751 && after.size == contents.data.length &&
		    after.flags == UF_NODUMP && same_timestamp(after.birthTime, btime) &&
		    same_timestamp(after.accessTime, atime) &&
		    same_timestamp(after.modifyTime, mtime));
		[handler readSymbolicLink:link context:context
		    replyHandler:^(FSReadSymlinkResult *result, NSError *error) {
			CHECK(!error && result);
			called++;
		}];
		[volume readSymbolicLink:link replyHandler:^(FSFileName *actual, NSError *error) {
			CHECK(!error && [actual.data isEqual:contents.data]);
			called++;
		}];
		[volume removeItem:link named:name fromDirectory:root
		    replyHandler:^(NSError *error) {
			CHECK(!error);
			called++;
		}];
		CHECK(called == 6);
	}

	FSItemAttributes *targetAfter = attributes(target);
	CHECK(targetAfter.fileID == targetBefore.fileID &&
	    targetAfter.type == targetBefore.type && targetAfter.mode == targetBefore.mode &&
	    targetAfter.size == targetBefore.size && targetAfter.flags == targetBefore.flags &&
	    same_timestamp(targetAfter.birthTime, targetBefore.birthTime) &&
	    same_timestamp(targetAfter.accessTime, targetBefore.accessTime) &&
	    same_timestamp(targetAfter.modifyTime, targetBefore.modifyTime) &&
	    same_timestamp(targetAfter.changeTime, targetBefore.changeTime));
	printf("FSKit handler preserved mode, timestamps, and flags on both symbolic links\n");
}
#endif

static void
test_copy_rename_over(ZFSVolume *volume, FSItem *root, FSItem *source, NSData *payload)
{
	FSItem *(^create)(FSFileName *) = ^FSItem *(FSFileName *name) {
		__block FSItem *created = nil;
		[volume createItemNamed:name type:FSItemTypeFile inDirectory:root
		    attributes:[FSItemSetAttributesRequest new]
		    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
			CHECK(!error && [used.data isEqual:name.data]);
			created = item;
		}];
		CHECK(created);
		return (created);
	};
	FSItemAttributes *(^attributes)(FSItem *) = ^FSItemAttributes *(FSItem *item) {
		FSItemGetAttributesRequest *get = [FSItemGetAttributesRequest new];
		get.wantedAttributes = FSItemAttributeFileID | FSItemAttributeSize |
		    FSItemAttributeLinkCount | FSItemAttributeMode | FSItemAttributeModifyTime |
		    FSItemAttributeBirthTime | FSItemAttributeFlags;
		__block FSItemAttributes *result = nil;
		[volume getAttributes:get ofItem:item
		    replyHandler:^(FSItemAttributes *attrs, NSError *error) {
			CHECK(!error);
			result = attrs;
		}];
		CHECK(result);
		return (result);
	};
	NSData *(^read)(FSItem *, NSUInteger) = ^NSData *(FSItem *item, NSUInteger size) {
		NSMutableData *buffer = [NSMutableData dataWithLength:size + 1];
		__block BOOL called = NO;
		[volume readBytesFromFile:item offset:0 length:buffer.length
		    intoBuffer:(FSMutableFileDataBuffer *)buffer
		    replyHandler:^(size_t actual, NSError *error) {
			CHECK(!error && actual == size);
			called = YES;
		}];
		CHECK(called);
		buffer.length = size;
		return (buffer);
	};

	FSFileName *destinationName = [FSFileName nameWithCString:"copy-destination"];
	FSFileName *temporaryName = [FSFileName nameWithCString:"copy-temporary"];
	FSItem *oldDestination = create(destinationName);
	NSData *oldPayload = [@"previous destination" dataUsingEncoding:NSUTF8StringEncoding];
	[volume writeBytes:oldPayload toFile:oldDestination atOffset:0
	    replyHandler:^(size_t actual, NSError *error) {
		CHECK(!error && actual == oldPayload.length);
	}];
	FSItemAttributes *original = attributes(oldDestination);
	CHECK(original.linkCount == 1 && original.size == oldPayload.length);
	[volume lookupItemNamed:destinationName inDirectory:root
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		CHECK(!error && item == oldDestination && [used.data isEqual:destinationName.data]);
	}];

	FSItemAttributes *sourceAttrs = attributes(source);
	CHECK(sourceAttrs.size == payload.length);
	NSData *copied = read(source, payload.length);
	CHECK([copied isEqualToData:payload]);
	FSItem *temporary = create(temporaryName);
	[volume writeBytes:copied toFile:temporary atOffset:0
	    replyHandler:^(size_t actual, NSError *error) {
		CHECK(!error && actual == copied.length);
	}];
	FSItemSetAttributesRequest *set = [FSItemSetAttributesRequest new];
	set.mode = sourceAttrs.mode;
	set.modifyTime = sourceAttrs.modifyTime;
	set.birthTime = sourceAttrs.birthTime;
	set.flags = sourceAttrs.flags;
	[volume setAttributes:set onItem:temporary
	    replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		CHECK(!error && attrs);
	}];
	CHECK(set.consumedAttributes == (FSItemAttributeMode | FSItemAttributeModifyTime |
	    FSItemAttributeBirthTime | FSItemAttributeFlags));
#if ZFS_FSKIT_HANDLERS
	rename_with_context(volume, root, temporary, temporaryName, destinationName,
	    oldDestination);
#else
	[volume renameItem:temporary inDirectory:root named:temporaryName
	    toNewName:destinationName inDirectory:root overItem:oldDestination
	    replyHandler:^(FSFileName *used, NSError *error) {
		CHECK(!error && [used.data isEqual:destinationName.data]);
	}];
#endif
	[volume lookupItemNamed:temporaryName inDirectory:root
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		CHECK(!item && !used && error.code == ENOENT);
	}];
	[volume lookupItemNamed:destinationName inDirectory:root
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		CHECK(!error && item == temporary && [used.data isEqual:destinationName.data]);
	}];
	FSItemAttributes *displaced = attributes(oldDestination);
	CHECK(displaced.fileID == original.fileID && displaced.linkCount == 0 &&
	    displaced.mode == original.mode && displaced.size == oldPayload.length);
	CHECK([read(oldDestination, oldPayload.length) isEqualToData:oldPayload]);
	FSItemAttributes *replacement = attributes(temporary);
	CHECK(replacement.fileID != original.fileID && replacement.linkCount == 1 &&
	    replacement.mode == sourceAttrs.mode && replacement.size == payload.length &&
	    replacement.flags == sourceAttrs.flags &&
	    same_timestamp(replacement.birthTime, sourceAttrs.birthTime) &&
	    same_timestamp(replacement.modifyTime, sourceAttrs.modifyTime));
	CHECK([read(temporary, payload.length) isEqualToData:payload]);
	[volume reclaimItem:oldDestination replyHandler:^(NSError *error) { CHECK(!error); }];
	CHECK([read(temporary, payload.length) isEqualToData:payload]);
	[volume removeItem:temporary named:destinationName fromDirectory:root
	    replyHandler:^(NSError *error) { CHECK(!error); }];
}

#if ZFS_FSKIT_HANDLERS
static void
test_copy_rename_absent(ZFSVolume *volume, FSItem *root)
{
	FSItem *(^lookup)(FSFileName *, int) = ^FSItem *(FSFileName *name, int expectedError) {
		__block BOOL called = NO;
		__block FSItem *found = nil;
		[volume lookupItemNamed:name inDirectory:root
		    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
			CHECK(!called);
			if (expectedError == 0)
				CHECK(!error && item && [used.data isEqual:name.data]);
			else
				CHECK(error.code == expectedError && !item && !used);
			found = item;
			called = YES;
		}];
		CHECK(called);
		return (found);
	};
	const unsigned count = 50;
	for (unsigned i = 0; i < count; i++) {
		FSFileName *temporaryName = [FSFileName nameWithString:
		    [NSString stringWithFormat:@".handler-copy-%u.tmp", i]];
		FSFileName *destination = [FSFileName nameWithString:
		    [NSString stringWithFormat:@"handler-copy-%u", i]];
		FSFileName *target = i == 0 ? [FSFileName nameWithCString:"missing-target"] : nil;
		FSFileName *alias = i == 1 ? [FSFileName nameWithCString:"handler-hard-link"] : nil;
		NSData *payload = [[NSString stringWithFormat:@"copied data %u", i]
		    dataUsingEncoding:NSUTF8StringEncoding];
		lookup(destination, ENOENT);
		__block FSItem *temporary = nil;
		void (^created)(FSItem *, FSFileName *, NSError *) =
		    ^(FSItem *item, FSFileName *used, NSError *error) {
			CHECK(!temporary && !error && item && [used.data isEqual:temporaryName.data]);
			temporary = item;
		};
		FSItemSetAttributesRequest *set = [FSItemSetAttributesRequest new];
		if (target) {
			[volume createSymbolicLinkNamed:temporaryName inDirectory:root attributes:set
			    linkContents:target replyHandler:created];
		} else {
			[volume createItemNamed:temporaryName type:FSItemTypeFile inDirectory:root
			    attributes:set replyHandler:created];
			CHECK(temporary);
			[volume writeBytes:payload toFile:temporary atOffset:0
			    replyHandler:^(size_t actual, NSError *error) {
				CHECK(!error && actual == payload.length);
			}];
		}
		CHECK(temporary);
		if (alias) {
			[volume createLinkToItem:temporary named:alias inDirectory:root
			    replyHandler:^(FSFileName *used, NSError *error) {
				CHECK(!error && [used.data isEqual:alias.data]);
			}];
		}

		rename_with_context(volume, root, temporary, temporaryName, destination, nil);
		lookup(temporaryName, ENOENT);
		FSItem *published = lookup(destination, 0);
		CHECK(published == temporary);
		if (target) {
			[volume readSymbolicLink:published replyHandler:^(FSFileName *contents, NSError *error) {
				CHECK(!error && [contents.data isEqual:target.data]);
			}];
		} else {
			NSMutableData *read = [NSMutableData dataWithLength:payload.length + 1];
			[volume readBytesFromFile:published offset:0 length:read.length
			    intoBuffer:(FSMutableFileDataBuffer *)read
			    replyHandler:^(size_t actual, NSError *error) {
				CHECK(!error && actual == payload.length);
				read.length = actual;
			}];
			CHECK([read isEqualToData:payload]);
		}
		if (alias) {
			FSItem *linked = lookup(alias, 0);
			CHECK(linked == published);
			rename_with_context(volume, root, linked, alias, destination, published);
			CHECK(lookup(alias, 0) == linked && lookup(destination, 0) == linked);
			FSItemGetAttributesRequest *get = [FSItemGetAttributesRequest new];
			get.wantedAttributes = FSItemAttributeLinkCount;
			[volume getAttributes:get ofItem:published
			    replyHandler:^(FSItemAttributes *attrs, NSError *error) {
				CHECK(!error && attrs.linkCount == 2);
			}];
			[volume removeItem:published named:alias fromDirectory:root
			    replyHandler:^(NSError *error) { CHECK(!error); }];
		}
		[volume removeItem:published named:destination fromDirectory:root
		    replyHandler:^(NSError *error) { CHECK(!error); }];
	}
	printf("FSKit rename handler published %u entries at previously absent names\n", count);
}
#endif

static void
test_mount(BOOL readOnly)
{
	ZFSFileSystem *fs = [ZFSFileSystem new];
	NSURL *url = [NSURL URLWithString:readOnly ? @"zfs://localhost/fskit_lab" :
	    @"zfs://localhost/fskit_lab?mount=EB8B2415-849B-4D47-91BD-0634F1F28C39"];
	FSGenericURLResource *resource = [[FSGenericURLResource alloc] initWithURL:url];
	TestOptions *options = [TestOptions new];
	options.taskOptions = readOnly ? @[@"-o", @"ro"] : @[];
	__block unsigned called = 0;
	__block ZFSVolume *volume;
	__block FSItem *root, *file;
	[fs probeResource:resource replyHandler:^(FSProbeResult *r, NSError *e) {
		CHECK(r && !e);
		called++;
	}];
	[fs loadResource:resource options:(id)options
	    replyHandler:^(FSVolume *v, NSError *e) {
		CHECK(v && !e);
		volume = (ZFSVolume *)v;
		called++;
	}];
	CHECK(called == 2);
	[volume activateWithOptions:(id)options replyHandler:^(FSItem *item, NSError *e) {
		CHECK(item && !e);
		root = item;
		called++;
	}];
	CHECK(called == 3 && volume.volumeStatistics.availableBytes);
	FSFileName *name = [FSFileName nameWithCString:"callback"];
	FSItemSetAttributesRequest *attrs = [FSItemSetAttributesRequest new];
	attrs.mode = 0600;
	[volume createItemNamed:name type:FSItemTypeFile inDirectory:root
	    attributes:attrs replyHandler:^(FSItem *f, FSFileName *n, NSError *e) {
		CHECK(readOnly ? !f && e.code == EROFS : f && n && !e);
		file = f;
		called++;
	}];
	CHECK(called == 4);
	if (readOnly) {
		[volume setXattrNamed:[FSFileName nameWithCString:"com.apple.FinderInfo"]
		    toData:[NSMutableData dataWithLength:32] onItem:root
		    policy:FSSetXattrPolicyAlwaysSet replyHandler:^(NSError *e) {
			CHECK(e.code == EROFS);
		}];
	} else {
		NSData *stl = [NSMutableData dataWithLength:684];
		if ([NSProcessInfo.processInfo.arguments containsObject:@"--stdin-stl"]) {
			stl = [[NSFileHandle fileHandleWithStandardInput] readDataOfLength:685];
			CHECK(stl.length == 684);
		}
		test_finder_names(volume, root, stl);
		test_metadata(volume, file);
		NSData *payload = [@"native volume" dataUsingEncoding:NSUTF8StringEncoding];
		[volume writeBytes:payload toFile:file atOffset:0
		    replyHandler:^(size_t n, NSError *e) {
			CHECK(!e && n == payload.length);
			called++;
		}];
		test_file_attributes(volume, file, payload.length);
#if ZFS_FSKIT_HANDLERS
		test_symlink_attributes(volume, root, name, file);
		test_permissions(volume, root, file);
#endif
		NSMutableData *buf = [NSMutableData dataWithLength:payload.length];
		[volume readBytesFromFile:file offset:0 length:buf.length intoBuffer:(id)buf
		    replyHandler:^(size_t n, NSError *e) {
			CHECK(!e && n == payload.length && [payload isEqualToData:buf]);
			called++;
		}];
		test_copy_rename_over(volume, root, file, payload);
#if ZFS_FSKIT_HANDLERS
		test_copy_rename_absent(volume, root);
		test_finder_info_hard_links(volume, root, file, name, payload);
#endif
		[volume removeItem:file named:name fromDirectory:root
		    replyHandler:^(NSError *e) {
			CHECK(!e);
			called++;
		}];
		CHECK(called == 7);
	}
	[fs unloadResource:resource options:(id)options replyHandler:^(NSError *e) {
		CHECK(!e);
		called++;
	}];
	CHECK(called == (readOnly ? 5 : 8));
}

int
main(void)
{
	@autoreleasepool {
		if (@available(macOS 26.0, *)) {
			test_mount(NO);
			test_mount(YES);
			puts("FSKit URL and volume callbacks passed with local service");
			return (0);
		}
		return (77);
	}
}
