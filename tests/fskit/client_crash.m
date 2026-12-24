// SPDX-License-Identifier: CDDL-1.0
/* Run project-side FSKit callbacks in an ordinary private process. */
#define FSKIT_NO_POSIX_WRAPPER
#import "ZFSVolume.h"
#include "fskit_rpc.h"
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

@interface ZFSFileSystem : FSUnaryFileSystem <FSUnaryFileSystemOperations>
@end

@interface CrashOptions : NSObject
@property(copy) NSArray<NSString *> *taskOptions;
@end
@implementation CrashOptions
@end

#define CHECK(x) do { if (!(x)) { \
	fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); \
	exit(1); } } while (0)

static FSItem *
create_file(ZFSVolume *volume, FSItem *root, const char *name)
{
	FSItemSetAttributesRequest *attrs = [FSItemSetAttributesRequest new];
	attrs.mode = 0600;
	__block FSItem *item;
	[volume createItemNamed:[FSFileName nameWithCString:name] type:FSItemTypeFile
	    inDirectory:root attributes:attrs
	    replyHandler:^(FSItem *f, FSFileName *n, NSError *error) {
		CHECK(f && n && !error);
		item = f;
	}];
	CHECK(item);
	return (item);
}

static NSError *
write_file(ZFSVolume *volume, FSItem *item, NSData *data, off_t offset)
{
	__block unsigned called = 0;
	__block NSError *failure;
	[volume writeContents:data toFile:item atOffset:offset
#if ZFS_FSKIT_HANDLERS
	    replyHandler:^(FSWriteFileResult *result, NSError *error) {
		CHECK(error ? result == nil : result != nil);
#else
	    replyHandler:^(size_t written, NSError *error) {
		CHECK(written == (error ? 0 : data.length));
#endif
		failure = error;
		called++;
	}];
	CHECK(called == 1);
	return (failure);
}

static void
verify_size(ZFSVolume *volume, FSItem *item, uint64_t size)
{
	FSItemGetAttributesRequest *attrs = [FSItemGetAttributesRequest new];
	attrs.wantedAttributes = FSItemAttributeSize;
	__block unsigned called = 0;
	[volume getAttributes:attrs ofItem:item replyHandler:^(FSItemAttributes *a, NSError *error) {
		CHECK(a && !error && a.size == size);
		called++;
	}];
	CHECK(called == 1);
}

static void
interrupted_write(const char *pool, NSData *committed, NSData *candidate,
    size_t prefix) API_AVAILABLE(macos(26.0));

static void
interrupted_write(const char *pool, NSData *committed, NSData *candidate, size_t prefix)
{
	ZFSFileSystem *fs = [ZFSFileSystem new];
	NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"zfs://localhost/%s", pool]];
	FSGenericURLResource *resource = [[FSGenericURLResource alloc] initWithURL:url];
	CrashOptions *options = [CrashOptions new];
	options.taskOptions = @[];
	[fs probeResource:resource replyHandler:^(FSProbeResult *r, NSError *error) {
		CHECK(r && !error);
	}];
	__block ZFSVolume *volume;
	[fs loadResource:resource options:(id)options
	    replyHandler:^(FSVolume *v, NSError *error) {
		CHECK(v && !error);
		volume = (ZFSVolume *)v;
	}];
	CHECK(volume);
	__block FSItem *root;
	[volume activateWithOptions:(id)options replyHandler:^(FSItem *item, NSError *error) {
		CHECK(item && !error);
		root = item;
	}];
	CHECK(root);
	FSItem *file = create_file(volume, root, "committed.bin");
	CHECK(!write_file(volume, file, committed, 0));
	verify_size(volume, file, committed.length);
	verify_size(volume, create_file(volume, root, "empty.bin"), 0);
	FSItem *partial = create_file(volume, root, "candidate.bin");
	CHECK(!write_file(volume, partial, [candidate subdataWithRange:NSMakeRange(0, prefix)], 0));
	verify_size(volume, partial, prefix);
	__block unsigned syncs = 0;
	[volume synchronizeWithFlags:FSSyncFlagsWait replyHandler:^(NSError *error) {
		CHECK(!error);
		syncs++;
	}];
	CHECK(syncs == 1);
	puts("Committed callback writes and sync acknowledged");
	fflush(stdout);

	NSData *append = [candidate subdataWithRange:NSMakeRange(prefix, candidate.length - prefix)];
	NSError *error = write_file(volume, partial, append, prefix);
	CHECK([error.domain isEqualToString:NSPOSIXErrorDomain] &&
	    (error.code == EPIPE || error.code == ECONNRESET));
	printf("Interrupted write callback failed with errno %ld\n", (long)error.code);
	FSItemGetAttributesRequest *attrs = [FSItemGetAttributesRequest new];
	attrs.wantedAttributes = FSItemAttributeSize;
	__block unsigned checks = 0;
	[volume getAttributes:attrs ofItem:file replyHandler:^(FSItemAttributes *a, NSError *e) {
		CHECK(!a && e);
		checks++;
	}];
	[volume synchronizeWithFlags:FSSyncFlagsWait replyHandler:^(NSError *e) {
		CHECK(e);
		checks++;
	}];
	CHECK(checks == 2);
	puts("Disconnected callbacks rejected cached attributes and sync");
}

int
main(int argc, char **argv)
{
	CHECK(argc == 6 && geteuid() != 0 && geteuid() == getuid());
	const char *namePrefix = "fskit_client_crash_";
	size_t namePrefixLength = strlen(namePrefix);
	CHECK(!strncmp(argv[1], namePrefix, namePrefixLength));
	const char *suffix = argv[1] + namePrefixLength;
	CHECK(strlen(suffix) == 16 && strspn(suffix, "0123456789abcdef") == 16);
	const char *endpoint = getenv("ZFS_FSKIT_SOCKET");
	CHECK(endpoint && !strcmp(endpoint, argv[5]));
	const char *scratchPrefix = "/.local-build/cc.";
	const char *scratch = strstr(endpoint, scratchPrefix);
	CHECK(scratch);
	const char *socketName = strchr(scratch + strlen(scratchPrefix), '/');
	CHECK(socketName && !strcmp(socketName, "/s"));
	struct sockaddr_un address;
	struct stat st;
	CHECK(!fsr_address(&address) && !strcmp(address.sun_path, endpoint) &&
	    !lstat(endpoint, &st) && S_ISSOCK(st.st_mode) && st.st_uid == geteuid());
	@autoreleasepool {
		if (@available(macOS 26.0, *)) {
			NSData *committed = [NSData dataWithContentsOfFile:@(argv[2])];
			NSData *candidate = [NSData dataWithContentsOfFile:@(argv[3])];
			size_t prefix = strtoul(argv[4], NULL, 10);
			CHECK(committed.length && prefix && prefix < candidate.length);
			interrupted_write(argv[1], committed, candidate, prefix);
			return (0);
		}
		return (77);
	}
}
