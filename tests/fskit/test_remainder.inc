// SPDX-License-Identifier: CDDL-1.0
#include <stdio.h>

enum { remainder_write_index = 8, remainder_cookie_step = 16 };

struct fixture_remainder {
	size_t total;
	size_t requests;
	size_t rows;
	size_t alias_index;
};

static uint64_t
remainder_fixture_object(size_t index)
{
	return (index == remainder_write_index ? child_object : child_object + index + 1);
}

static int
fixture_remainder_readdir(zfs_fskit_remote_t *remote, uint64_t dir,
    uint64_t cursor, bool with_attrs, zfs_readdir_entry_t *entries,
    size_t capacity, size_t *count)
{
	struct fixture_remainder *fixture = remote->remainder;
	assert(dir == root_object && cursor % remainder_cookie_step == 0);
	size_t first = cursor / remainder_cookie_step;
	assert(first <= fixture->total);
	*count = MIN(capacity, fixture->total - first);
	fixture->requests++;
	fixture->rows += *count;
	for (size_t i = 0; i < *count; i++) {
		size_t index = first + i;
		zfs_readdir_entry_t *entry = &entries[i];
		*entry = (zfs_readdir_entry_t){0};
		(void) snprintf(entry->dirent.name, sizeof (entry->dirent.name),
		    "entry-%04zu", index);
		entry->dirent.obj_id = fixture->alias_index != 0 &&
		    index == fixture->alias_index ? child_object :
		    remainder_fixture_object(index);
		entry->dirent.next_cookie = (index + 1) * remainder_cookie_step;
		entry->attrs.mode = S_IFREG;
		if (with_attrs) {
			entry->attrs.obj_id = entry->dirent.obj_id;
			entry->attrs.mode |= 0600;
			entry->attrs.size = entry->dirent.obj_id == child_object ?
			    remote->size : index;
		}
	}
	return (0);
}

static FSDirectoryVerifier
pack_remainder_page(ZFSVolume *volume, FSItem *root, FSDirectoryCookie cookie,
    FSDirectoryVerifier verifier, FSItemGetAttributesRequest *get, FixturePacker *packer)
{
	__block FSDirectoryVerifier next = FSDirectoryVerifierInitial;
	[volume enumerateDirectory:root startingAtCookie:cookie verifier:verifier
	    providingAttributes:get usingPacker:(FSDirectoryEntryPacker *)packer
	    replyHandler:^(FSDirectoryVerifier current, NSError *error) {
		assert(error == nil);
		assert(cookie == FSDirectoryCookieInitial || current == verifier);
		next = current;
	}];
	assert(next != FSDirectoryVerifierInitial);
	return (next);
}

static void
test_directory_remainder(FSTaskOptions *options)
{
	zfs_fskit_remote_t *remote;
	assert(zfs_fskit_remote_open("Fixture", fixture_guid, &remote) == 0);
	ZFSVolume *volume = [[ZFSVolume alloc] initWithPoolName:@"Fixture"
	    poolGUID:fixture_guid remote:remote readOnly:NO];
	FSItem *root = activate(volume, options);
	FSItemSetAttributesRequest *set = [[FSItemSetAttributesRequest alloc] init];
	FSFileName *name = [FSFileName nameWithCString:"entry-0008"];
	__block FSItem *child;
	[volume createItemNamed:name type:FSItemTypeFile inDirectory:root attributes:set
	    replyHandler:^(FSItem *item, FSFileName *used, NSError *error) {
		assert(error == nil && used == name && item != nil);
		child = item;
	}];
	struct fixture_remainder fixture = { .total = 1200 };
	remote->remainder = &fixture;
	FSItemGetAttributesRequest *get = [[FSItemGetAttributesRequest alloc] init];
	get.wantedAttributes = FSItemAttributeSize;
	FixturePacker *packer = [[FixturePacker alloc] init];
	packer.names = [NSMutableArray array];
	packer.cookie = FSDirectoryCookieInitial;
	FSDirectoryVerifier verifier = FSDirectoryVerifierInitial;
	for (size_t first = 0; first < fixture.total; first += 8) {
		packer.capacity = first + 8;
		verifier = pack_remainder_page(volume, root, packer.cookie, verifier, get, packer);
		assert(packer.names.count == first + 8);
		for (size_t i = first; i < first + 8; i++) {
			NSString *expected = [NSString stringWithFormat:@"entry-%04zu", i];
			assert([packer.names[i].string isEqualToString:expected]);
		}
		assert(packer.cookie == (first + 8) * remainder_cookie_step + 2);
		assert(packer.lastType == FSItemTypeFile);
		assert(packer.lastAttributes.fileID == remainder_fixture_object(first + 7));
		assert(packer.lastAttributes.size == first + 7);
	}
	assert(fixture.requests == 38 && fixture.rows == 1200);
	packer.capacity++;
	(void) pack_remainder_page(volume, root, packer.cookie, verifier, get, packer);
	assert(packer.names.count == 1200 && fixture.requests == 39 && fixture.rows == 1200);

	/* Draining a saved part of a full batch must still fetch the next page. */
	fixture = (struct fixture_remainder){ .total = 32 };
	[packer.names removeAllObjects];
	packer.capacity = 8;
	verifier = pack_remainder_page(volume, root, FSDirectoryCookieInitial,
	    FSDirectoryVerifierInitial, get, packer);
	assert(fixture.requests == 1 && packer.names.count == 8);
	packer.capacity = 32;
	(void) pack_remainder_page(volume, root, packer.cookie, verifier, get, packer);
	assert(packer.names.count == 32 && fixture.requests == 2 && fixture.rows == 32);

	/* A partial write can change the pending row even when it reports an error. */
	fixture = (struct fixture_remainder){ .total = 9 };
	[packer.names removeAllObjects];
	packer.capacity = 8;
	verifier = pack_remainder_page(volume, root, FSDirectoryCookieInitial,
	    FSDirectoryVerifierInitial, get, packer);
	assert(fixture.requests == 1 && fixture.rows == 9);
	NSData *data = [@"ZF" dataUsingEncoding:NSUTF8StringEncoding];
	[volume writeContents:data toFile:child atOffset:31
	    replyHandler:^(size_t actual, NSError *error) {
		assert(actual == 1);
		expect_error(error, ENOSPC);
	}];
	packer.capacity = 9;
	(void) pack_remainder_page(volume, root, packer.cookie, verifier, get, packer);
	assert(packer.names.count == 9 && [packer.names.lastObject.data isEqual:name.data]);
	assert(packer.lastAttributes.size == 32 && fixture.requests == 2 && fixture.rows == 10);

	/* A different attribute request must start again from the supplied cookie. */
	[packer.names removeAllObjects];
	packer.capacity = 8;
	verifier = pack_remainder_page(volume, root, FSDirectoryCookieInitial,
	    FSDirectoryVerifierInitial, get, packer);
	get.wantedAttributes = FSItemAttributeMode;
	packer.capacity = 9;
	(void) pack_remainder_page(volume, root, packer.cookie, verifier, get, packer);
	assert(packer.names.count == 9 && [packer.names.lastObject.data isEqual:name.data]);
	assert(fixture.requests == 4 && fixture.rows == 20);

	/* A write to an entry already packed leaves unrelated attributes usable. */
	fixture = (struct fixture_remainder){ .total = 10 };
	[packer.names removeAllObjects];
	packer.capacity = 9;
	verifier = pack_remainder_page(volume, root, FSDirectoryCookieInitial,
	    FSDirectoryVerifierInitial, get, packer);
	[volume writeContents:data toFile:child atOffset:0
	    replyHandler:^(size_t actual, NSError *error) {
		assert(actual == data.length && error == nil);
	}];
	packer.capacity = 10;
	(void) pack_remainder_page(volume, root, packer.cookie, verifier, get, packer);
	assert(packer.names.count == 10 && packer.lastAttributes.size == 9);
	assert(fixture.requests == 1 && fixture.rows == 10);

	/* Readdir without requested attributes can reuse even the mutated row. */
	fixture = (struct fixture_remainder){ .total = 9 };
	[packer.names removeAllObjects];
	packer.capacity = 10;
	verifier = pack_remainder_page(volume, root, FSDirectoryCookieInitial,
	    FSDirectoryVerifierInitial, nil, packer);
	[volume writeContents:data toFile:child atOffset:0
	    replyHandler:^(size_t actual, NSError *error) {
		assert(actual == data.length && error == nil);
	}];
	packer.capacity = 11;
	(void) pack_remainder_page(volume, root, packer.cookie, verifier, nil, packer);
	assert(packer.names.count == 11 && [packer.names.lastObject.data isEqual:name.data]);
	assert(packer.lastAttributes == nil && fixture.requests == 1 && fixture.rows == 9);

	FSFileName *alias = [FSFileName nameWithCString:"entry-0009"];
	[volume createLinkToItem:child named:alias inDirectory:root
	    replyHandler:^(FSFileName *used, NSError *error) {
		assert(error == nil && used == alias);
	}];
	fixture = (struct fixture_remainder){ .total = 10, .alias_index = 9 };
	[packer.names removeAllObjects];
	packer.capacity = 9;
	verifier = pack_remainder_page(volume, root, FSDirectoryCookieInitial,
	    FSDirectoryVerifierInitial, get, packer);
	assert([packer.names.lastObject.data isEqual:name.data]);
	set.size = 12;
	[volume setAttributes:set onItem:child
	    replyHandler:^(FSItemAttributes *result, NSError *error) {
		assert(error == nil && result.size == 12);
	}];
	packer.capacity = 10;
	(void) pack_remainder_page(volume, root, packer.cookie, verifier, get, packer);
	assert(packer.names.count == 10 && [packer.names.lastObject.data isEqual:alias.data]);
	assert(packer.lastAttributes.fileID == child_object && packer.lastAttributes.size == 12);
	assert(fixture.requests == 2 && fixture.rows == 11);
	assert([volume finishWithForce:NO] == 0);
}
