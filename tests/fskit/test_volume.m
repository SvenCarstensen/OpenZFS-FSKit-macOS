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
		test_metadata(volume, file);
		NSData *payload = [@"native volume" dataUsingEncoding:NSUTF8StringEncoding];
		[volume writeContents:payload toFile:file atOffset:0
		    replyHandler:^(size_t n, NSError *e) {
			CHECK(!e && n == payload.length);
			called++;
		}];
		NSMutableData *buf = [NSMutableData dataWithLength:payload.length];
		[volume readFromFile:file offset:0 length:buf.length intoBuffer:(id)buf
		    replyHandler:^(size_t n, NSError *e) {
			CHECK(!e && n == payload.length && [payload isEqualToData:buf]);
			called++;
		}];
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
