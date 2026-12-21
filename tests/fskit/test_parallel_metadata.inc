// SPDX-License-Identifier: CDDL-1.0

enum metadata_read {
	metadata_get,
	metadata_list_other,
	metadata_list_same,
	metadata_read_count
};

struct fixture_parallel_metadata {
	dispatch_semaphore_t entered[metadata_read_count];
	dispatch_semaphore_t release[metadata_read_count];
	atomic_uint completed;
};

static const char metadata_tag[] = "com.apple.metadata:_kMDItemUserTags";
static const char metadata_info[] = "com.apple.FinderInfo";
static const char metadata_quarantine[] = "com.apple.quarantine";
static const char metadata_list_with_unsupported[] =
    "com.apple.FinderInfo\0com.apple.ResourceFork";

static int
fixture_parallel_xattr(struct fixture_parallel_metadata *fixture, uint64_t object,
    bool get, const char *name, void *value, size_t *length)
{
	enum metadata_read slot;
	if (get) {
		assert(object == child_object && strcmp(name, metadata_tag) == 0);
		assert(*length >= 777);
		memset(value, 0x5a, 777);
		*length = 777;
		slot = metadata_get;
	} else if (object == second_child_object) {
		assert(*length >= sizeof (metadata_list_with_unsupported));
		memcpy(value, metadata_list_with_unsupported,
		    sizeof (metadata_list_with_unsupported));
		*length = sizeof (metadata_list_with_unsupported);
		slot = metadata_list_other;
	} else {
		assert(object == child_object);
		slot = metadata_list_same;
	}
	dispatch_semaphore_signal(fixture->entered[slot]);
	wait_for_event(fixture->release[slot], "xattr read release");
	if (slot == metadata_list_same) {
		assert(*length >= sizeof (metadata_quarantine));
		memcpy(value, metadata_quarantine, sizeof (metadata_quarantine));
		*length = sizeof (metadata_quarantine);
	}
	atomic_fetch_add(&fixture->completed, 1);
	return (0);
}

static int
fixture_parallel_setxattr(struct fixture_parallel_metadata *fixture,
    uint64_t object, const char *name, const void *value, size_t length,
    uint32_t flags)
{
	assert(atomic_load(&fixture->completed) == metadata_read_count);
	assert(object == second_child_object && strcmp(name, metadata_tag) == 0);
	assert(flags == ZFS_FSKIT_XATTR_REPLACE && length == 3 &&
	    memcmp(value, "ZFS", length) == 0);
	return (0);
}

static FSItem *
lookup_metadata_item(ZFSVolume *volume, FSItem *root, const char *component,
    int status)
{
	FSFileName *name = [FSFileName nameWithCString:component];
	__block FSItem *found = nil;
	[volume lookupItemNamed:name inDirectory:root
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		expect_error(error, status);
		assert(status == 0 ? item != nil && used == name : item == nil && used == nil);
		found = item;
	}];
	return (found);
}

static void
expect_metadata_size(ZFSVolume *volume, FSItem *item, uint64_t size)
{
	FSItemGetAttributesRequest *get = [[FSItemGetAttributesRequest alloc] init];
	get.wantedAttributes = FSItemAttributeSize;
	[volume getAttributes:get ofItem:item replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		assert(error == nil && attrs != nil && attrs.size == size);
	}];
}

static void
test_object_metadata_cache(ZFSVolume *volume, zfs_fskit_remote_t *remote,
    FSItem *root, FSItem *child, FSItem *other)
{
	FSFileName *alias = [FSFileName nameWithCString:"alias"];
	[volume createLinkToItem:child named:alias inDirectory:root
	    replyHandler:^(FSFileName *used, NSError *error) {
		assert(error == nil && used == alias);
	}];

	FSFileName *tag = [FSFileName nameWithCString:metadata_tag];
	NSData *payload = [NSData dataWithBytes:"ZFS" length:3];
	FSItemSetAttributesRequest *set = [[FSItemSetAttributesRequest alloc] init];
	set.size = 7;
	remote->truncate_error = EIO;
	void (^mutations[])(void) = {
		^{
			[volume writeContents:payload toFile:child atOffset:31
			    replyHandler:^(size_t actual, NSError *error) {
				assert(actual == 1);
				expect_error(error, ENOSPC);
			}];
		},
		^{
			[volume setAttributes:set onItem:child
			    replyHandler:^(FSItemAttributes *result, NSError *error) {
				assert(result == nil && set.consumedAttributes == FSItemAttributeSize);
				expect_error(error, EIO);
			}];
		},
		^{
			[volume setXattrNamed:tag toData:payload onItem:child
			    policy:FSSetXattrPolicyAlwaysSet replyHandler:^(NSError *error) {
				expect_error(error, ENOTSUP);
			}];
		},
		^{
			[volume setXattrNamed:tag toData:nil onItem:child
			    policy:FSSetXattrPolicyDelete replyHandler:^(NSError *error) {
				expect_error(error, ENOTSUP);
			}];
		},
	};
	uint64_t sizes[] = {32, 7, 7, 7};
	for (size_t i = 0; i < sizeof (sizes) / sizeof (sizes[0]); i++) {
		assert(lookup_metadata_item(volume, root, "alias", 0) == child);
		assert(lookup_metadata_item(volume, root, "other", 0) == other);
		(void) lookup_metadata_item(volume, root, "missing", ENOENT);
		unsigned lookups = remote_lookup_count;
		unsigned stats = remote_getattr_count;

		mutations[i]();

		expect_metadata_size(volume, child, sizes[i]);
		assert(remote_getattr_count == stats + 1);
		expect_metadata_size(volume, other, 19);
		assert(remote_getattr_count == stats + 1);
		(void) lookup_metadata_item(volume, root, "missing", ENOENT);
		assert(remote_lookup_count == lookups);
	}
}

static void
test_failed_deactivation_preserves_hardlink(ZFSVolume *volume, FSItem *root,
    FSItem *child, FSFileName *original)
{
	[volume removeItem:child named:original fromDirectory:root
	    replyHandler:^(NSError *error) { assert(error == nil); }];
	unsigned reclaims = reclaim_count, closed = close_count;
	sync_error = EIO;
	assert([volume finishWithForce:NO] == EIO);
	sync_error = 0;

	FSItemGetAttributesRequest *get = [[FSItemGetAttributesRequest alloc] init];
	get.wantedAttributes = FSItemAttributeLinkCount;
	unsigned stats = remote_getattr_count;
	[volume getAttributes:get ofItem:child
	    replyHandler:^(FSItemAttributes *attrs, NSError *error) {
		assert(error == nil && attrs != nil && attrs.linkCount == 1);
	    }];
	assert(remote_getattr_count == stats + 1);
	assert(reclaim_count == reclaims && close_count == closed);
	assert(lookup_metadata_item(volume, root, "alias", 0) == child);
	assert([volume finishWithForce:NO] == 0);
	assert(reclaim_count == reclaims && close_count == closed + 1);
}

static void
expect_pending_metadata(dispatch_semaphore_t event)
{
	assert(dispatch_semaphore_wait(event,
	    dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC)) != 0);
}

static void
test_parallel_metadata(FSTaskOptions *options)
{
	zfs_fskit_remote_t *remote;
	assert(zfs_fskit_remote_open("Fixture", fixture_guid, &remote) == 0);
	remote->second_lookup = true;
	ZFSVolume *volume = [[ZFSVolume alloc] initWithPoolName:@"Fixture"
	    poolGUID:fixture_guid remote:remote readOnly:NO];
	FSItem *root = activate(volume, options);
	FSFileName *file = [FSFileName nameWithCString:"first"];
	FSItemSetAttributesRequest *set = [[FSItemSetAttributesRequest alloc] init];
	__block FSItem *child = nil;
	[volume createItemNamed:file type:FSItemTypeFile inDirectory:root attributes:set
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		assert(error == nil && used == file && item != nil);
		child = item;
	}];
	FSItem *other = lookup_metadata_item(volume, root, "other", 0);
	assert(other != child);
	test_object_metadata_cache(volume, remote, root, child, other);

	dispatch_queue_t queue = dispatch_queue_create("org.openzfs.fskit.test.xattr",
	    DISPATCH_QUEUE_CONCURRENT);
	dispatch_group_t requests = dispatch_group_create();
	NSData *payload = [NSData dataWithBytes:"ZFS" length:3];
	struct fixture_parallel_writes writes = {
		.entered = {dispatch_semaphore_create(0)},
		.release = {dispatch_semaphore_create(0)},
	};
	remote->parallel_writes = &writes;
	dispatch_group_async(requests, queue, ^{
		[volume writeContents:payload toFile:child atOffset:0
		    replyHandler:^(size_t actual, NSError *error) {
			assert(actual == 2);
			expect_error(error, ENOSPC);
		}];
	});
	wait_for_event(writes.entered[0], "write before unrelated open");
	dispatch_semaphore_t close_reply = dispatch_semaphore_create(0);
	dispatch_group_async(requests, queue, ^{
		[volume openItem:other withModes:FSVolumeOpenModesWrite
		    replyHandler:^(NSError *error) { assert(error == nil); }];
		[volume closeItem:other keepingModes:0 replyHandler:^(NSError *error) {
			assert(error == nil);
			dispatch_semaphore_signal(close_reply);
		}];
	});
	wait_for_event(close_reply, "unrelated open and close during write");
	dispatch_semaphore_signal(writes.release[0]);
	assert(dispatch_group_wait(requests,
	    dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)) == 0);
	remote->parallel_writes = NULL;

	struct fixture_parallel_metadata reads = {0};
	for (size_t i = 0; i < metadata_read_count; i++) {
		reads.entered[i] = dispatch_semaphore_create(0);
		reads.release[i] = dispatch_semaphore_create(0);
	}
	remote->parallel_metadata = &reads;
	FSFileName *tag = [FSFileName nameWithCString:metadata_tag];
	dispatch_semaphore_t get_reply = dispatch_semaphore_create(0);
	dispatch_group_async(requests, queue, ^{
		[volume getXattrNamed:tag ofItem:child replyHandler:^(NSData *value, NSError *error) {
			assert(error == nil && value.length == 777);
			const unsigned char *bytes = value.bytes;
			for (size_t i = 0; i < value.length; i++)
				assert(bytes[i] == 0x5a);
			dispatch_semaphore_signal(get_reply);
		}];
	});
	wait_for_event(reads.entered[metadata_get], "first xattr read");
	dispatch_group_async(requests, queue, ^{
		[volume listXattrsOfItem:other replyHandler:^(NSArray<FSFileName *> *names,
		    NSError *error) {
			assert(error == nil && names.count == 1);
			assert([names.firstObject.data isEqual:
			    [FSFileName nameWithCString:metadata_info].data]);
		}];
	});
	wait_for_event(reads.entered[metadata_list_other], "overlapping unrelated xattr list");

	dispatch_semaphore_t same_started = dispatch_semaphore_create(0);
	dispatch_group_async(requests, queue, ^{
		dispatch_semaphore_signal(same_started);
		[volume listXattrsOfItem:child replyHandler:^(NSArray<FSFileName *> *names,
		    NSError *error) {
			assert(error == nil && names.count == 1);
			assert([names.firstObject.data isEqual:
			    [FSFileName nameWithCString:metadata_quarantine].data]);
		}];
	});
	wait_for_event(same_started, "same object xattr list start");
	expect_pending_metadata(reads.entered[metadata_list_same]);
	dispatch_semaphore_signal(reads.release[metadata_get]);
	wait_for_event(get_reply, "private xattr value");
	wait_for_event(reads.entered[metadata_list_same], "ordered xattr list");

	dispatch_semaphore_t mutation_started = dispatch_semaphore_create(0);
	dispatch_semaphore_t mutation_reply = dispatch_semaphore_create(0);
	dispatch_group_async(requests, queue, ^{
		dispatch_semaphore_signal(mutation_started);
		[volume setXattrNamed:tag toData:payload onItem:other
		    policy:FSSetXattrPolicyMustReplace replyHandler:^(NSError *error) {
			assert(error == nil);
			dispatch_semaphore_signal(mutation_reply);
		}];
	});
	wait_for_event(mutation_started, "xattr mutation start");
	expect_pending_metadata(mutation_reply);
	dispatch_semaphore_signal(reads.release[metadata_list_other]);
	expect_pending_metadata(mutation_reply);
	dispatch_semaphore_signal(reads.release[metadata_list_same]);
	wait_for_event(mutation_reply, "xattr mutation after all reads");
	assert(dispatch_group_wait(requests,
	    dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)) == 0);

	remote->parallel_metadata = NULL;
	test_failed_deactivation_preserves_hardlink(volume, root, child, file);
}
