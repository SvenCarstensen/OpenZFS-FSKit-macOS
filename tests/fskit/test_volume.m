// SPDX-License-Identifier: CDDL-1.0
/* Dispatch real Objective-C volume callbacks over the local transport.
 * There is no system mount or extension registration in this test. */
#import "ZFSVolume.h"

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
	[volume setXattrNamed:fork toData:value onItem:file policy:FSSetXattrPolicyAlwaysSet
	    replyHandler:^(NSError *err) { CHECK(err.code == ENOTSUP); called++; }];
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
	CHECK(called == 9);
}

static void
test_file_attributes(ZFSVolume *volume, FSItem *file, uint64_t size)
{
	const FSItemAttribute changes = FSItemAttributeMode |
	    FSItemAttributeAccessTime | FSItemAttributeModifyTime;
	const struct timespec atime = { .tv_sec = 1700000000, .tv_nsec = 123456789 };
	const struct timespec mtime = { .tv_sec = 1700000001, .tv_nsec = 987654321 };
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
		called++;
	}];
	CHECK(called == 3 && set.consumedAttributes == changes);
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
	[volume createItemNamed:folder type:FSItemTypeDirectory inDirectory:root
	    attributes:[FSItemSetAttributesRequest new]
	    replyHandler:^(FSItem *f, FSFileName *n, NSError *e) {
		CHECK(!e && f && [n.data isEqual:folder.data]); dir = f; called++;
	}];
	[volume lookupItemNamed:alias inDirectory:root
	    replyHandler:^(FSItem *f, FSFileName *n, NSError *e) {
		CHECK(!e && f == dir && [n.data isEqual:folder.data]); called++;
	}];
	[volume createItemNamed:file type:FSItemTypeFile inDirectory:dir
	    attributes:[FSItemSetAttributesRequest new]
	    replyHandler:^(FSItem *f, FSFileName *n, NSError *e) {
		CHECK(!e && f && [n.data isEqual:file.data]); item = f; called++;
	}];
	[volume writeContents:payload toFile:item atOffset:0
	    replyHandler:^(size_t n, NSError *e) {
		CHECK(!e && n == payload.length); called++;
	}];
	[volume lookupItemNamed:composed inDirectory:dir
	    replyHandler:^(FSItem *f, FSFileName *n, NSError *e) {
		CHECK(!e && f == item && [n.data isEqual:file.data]); item = f; called++;
	}];
	NSMutableData *read = [NSMutableData dataWithLength:payload.length];
	[volume readFromFile:item offset:0 length:read.length intoBuffer:(id)read
	    replyHandler:^(size_t n, NSError *e) {
		CHECK(!e && n == payload.length && [read isEqual:payload]); called++;
	}];
	[volume removeItem:item named:composed fromDirectory:dir
	    replyHandler:^(NSError *e) { CHECK(!e); called++; }];
	[volume removeItem:dir named:alias fromDirectory:root
	    replyHandler:^(NSError *e) { CHECK(!e); called++; }];
	CHECK(called == 9);
	printf("Finder Unicode path and %zu payload bytes verified\n",
	    (size_t)payload.length);
}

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
		    FSItemAttributeLinkCount | FSItemAttributeMode | FSItemAttributeModifyTime;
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
		[volume readFromFile:item offset:0 length:buffer.length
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
	[volume writeContents:oldPayload toFile:oldDestination atOffset:0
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
	[volume writeContents:copied toFile:temporary atOffset:0
	    replyHandler:^(size_t actual, NSError *error) {
		CHECK(!error && actual == copied.length);
	}];
	FSItemSetAttributesRequest *set = [FSItemSetAttributesRequest new];
	set.mode = sourceAttrs.mode;
	set.modifyTime = sourceAttrs.modifyTime;
	[volume setAttributes:set onItem:temporary
	    replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		CHECK(!error && attrs);
	}];
	CHECK(set.consumedAttributes == (FSItemAttributeMode | FSItemAttributeModifyTime));
	[volume renameItem:temporary inDirectory:root named:temporaryName
	    toNewName:destinationName inDirectory:root overItem:oldDestination
	    replyHandler:^(FSFileName *used, NSError *error) {
		CHECK(!error && [used.data isEqual:destinationName.data]);
	}];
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
	    replacement.modifyTime.tv_sec == sourceAttrs.modifyTime.tv_sec &&
	    replacement.modifyTime.tv_nsec == sourceAttrs.modifyTime.tv_nsec);
	CHECK([read(temporary, payload.length) isEqualToData:payload]);
	[volume reclaimItem:oldDestination replyHandler:^(NSError *error) { CHECK(!error); }];
	CHECK([read(temporary, payload.length) isEqualToData:payload]);
	[volume removeItem:temporary named:destinationName fromDirectory:root
	    replyHandler:^(NSError *error) { CHECK(!error); }];
}

static void
test_mount(BOOL readOnly)
{
	ZFSFileSystem *fs = [ZFSFileSystem new];
	NSURL *url = [NSURL URLWithString:@"zfs://localhost/fskit_lab"];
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
		[volume writeContents:payload toFile:file atOffset:0
		    replyHandler:^(size_t n, NSError *e) {
			CHECK(!e && n == payload.length);
			called++;
		}];
		test_file_attributes(volume, file, payload.length);
		NSMutableData *buf = [NSMutableData dataWithLength:payload.length];
		[volume readFromFile:file offset:0 length:buf.length intoBuffer:(id)buf
		    replyHandler:^(size_t n, NSError *e) {
			CHECK(!e && n == payload.length && [payload isEqualToData:buf]);
			called++;
		}];
		test_copy_rename_over(volume, root, file, payload);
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
