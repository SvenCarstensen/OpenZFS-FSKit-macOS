// SPDX-License-Identifier: CDDL-1.0
enum compact_case {
	COMPACT_OK, COMPACT_EMPTY, COMPACT_ERRNO, COMPACT_OLD_REPLY,
	COMPACT_BAD_COUNT, COMPACT_BAD_ERROR, COMPACT_SHORT_BODY,
	COMPACT_EXTRA_BYTE, COMPACT_BAD_NAME, COMPACT_BAD_LENGTH,
	COMPACT_BAD_TYPE, COMPACT_BAD_OBJECT, COMPACT_BAD_COOKIE,
	COMPACT_BAD_ATTRS
};

struct compact_call {
	zfs_fskit_remote_t *remote;
	bool with_attrs;
	zfs_readdir_entry_t entries[2];
	size_t count;
	int error;
};

static void *
perform_compact_read(void *arg)
{
	struct compact_call *call = arg;
	call->error = zfs_fskit_remote_readdir_batch(call->remote, 42, 17,
	    call->with_attrs, call->entries, 2, &call->count);
	return (NULL);
}

static void
check_compact_reply(bool with_attrs, enum compact_case which)
{
	struct fixture fixture = fixture_open();
	struct compact_call call = {
	    .remote = fixture.remote, .with_attrs = with_attrs, .count = SIZE_MAX,
	};
	pthread_t thread;
	CHECK(pthread_create(&thread, NULL, perform_compact_read, &call) == 0);
	fsr_request_t q = receive_request(fixture.peer, FSR_READDIR_BATCH,
	    17, sizeof (call.entries));
	CHECK(q.obj == 42 && q.flags == (with_attrs ? FSR_READDIR_ATTRS : 0));

	zfs_readdir_entry_t body[2] = { 0 };
	const char short_name[] = { (char)0xff, 'a', '\0' };
	const size_t max_name = sizeof (body[1].dirent.name) - 1;
	const uint32_t type[] = { S_IFLNK, S_IFDIR };
	const uint64_t object[] = { 101, 202 }, cookie[] = { UINT64_MAX, 23 };
	memcpy(body[0].dirent.name, short_name, sizeof (short_name));
	memset(body[1].dirent.name, 'z', max_name);
	for (size_t i = 0; i < 2; i++) {
		body[i].dirent.obj_id = object[i];
		body[i].dirent.next_cookie = cookie[i];
		body[i].dirent.is_dir = S_ISDIR(type[i]);
		body[i].attrs = (zfs_item_attrs_t){
		    .mode = type[i] | 0751, .size = 1ULL << 45, .uid = 123,
		    .gid = 456, .flags = 3, .nlink = 20, .obj_id = object[i],
		    .parent_id = q.obj, .mtime = { .tv_sec = 50, .tv_nsec = 7 },
		};
	}

	fsr_reply_t p = { .version = FSR_VERSION };
	size_t attr_length = with_attrs ? sizeof (zfs_item_attrs_t) : 0;
	size_t trailer = 2 * sizeof (uint64_t) + 2 * sizeof (uint16_t);
	size_t first_length = sizeof (short_name) - 1 + trailer + attr_length;
	size_t count = which == COMPACT_EMPTY || which == COMPACT_ERRNO ? 0 : 2;
	CHECK(fsr_readdir_pack(&q, &p, body, count) == 0);
	CHECK(p.value[1] == count);
	if (count) {
		CHECK(p.value[0] == first_length + max_name + trailer + attr_length);
		CHECK(p.value[0] < sizeof (body));
		CHECK(memcmp(body, short_name, sizeof (short_name) - 1) == 0);
		CHECK(((char *)body)[first_length] == 'z');
		if (!with_attrs)
			CHECK(p.value[0] < sizeof (body) / 2);
	}

	char *wire = (char *)body;
	size_t bytes = p.value[0];
	uint64_t zero = 0;
	uint16_t bad_type = 1, bad_length = max_name + 1;
	int error = EPROTO;
	switch (which) {
	case COMPACT_OK:
	case COMPACT_EMPTY:
		error = 0;
		break;
	case COMPACT_ERRNO:
		p.error = error = ENOTDIR;
		break;
	case COMPACT_OLD_REPLY:
		p.value[0] = sizeof (body);
		p.value[1] = 0;
		bytes = 0;
		break;
	case COMPACT_BAD_COUNT:
		p.value[1] = UINT64_MAX;
		bytes = 0;
		break;
	case COMPACT_BAD_ERROR:
		p.error = ENOTDIR;
		bytes = 0;
		break;
	case COMPACT_SHORT_BODY:
		bytes--;
		error = ECONNRESET;
		break;
	case COMPACT_EXTRA_BYTE:
		memmove(wire + 1, wire, bytes);
		wire[0] = 'x';
		p.value[0] = ++bytes;
		break;
	case COMPACT_BAD_NAME:
		wire[0] = '/';
		break;
	case COMPACT_BAD_LENGTH:
		memcpy(wire + bytes - sizeof (bad_length), &bad_length,
		    sizeof (bad_length));
		break;
	case COMPACT_BAD_TYPE:
		memcpy(wire + bytes - 2 * sizeof (bad_type), &bad_type,
		    sizeof (bad_type));
		break;
	case COMPACT_BAD_OBJECT:
		memcpy(wire + bytes - trailer, &zero, sizeof (zero));
		break;
	case COMPACT_BAD_COOKIE:
		memcpy(wire + bytes - trailer + sizeof (uint64_t), &cookie[0],
		    sizeof (cookie[0]));
		break;
	case COMPACT_BAD_ATTRS:
		CHECK(with_attrs);
		memcpy(wire + bytes - trailer - attr_length +
		    offsetof(zfs_item_attrs_t, obj_id), &zero, sizeof (zero));
		break;
	}
	CHECK(fsr_send_frame(fixture.peer, &p, sizeof (p), body, bytes) == 0);
	if (which == COMPACT_SHORT_BODY)
		CHECK(shutdown(fixture.peer, SHUT_WR) == 0);

	CHECK(pthread_join(thread, NULL) == 0);
	CHECK(call.error == error);
	CHECK(zfs_fskit_remote_failed(fixture.remote) ==
	    (error == EPROTO || error == ECONNRESET));
	CHECK(call.count == (error ? 0 : count));
	if (which == COMPACT_OK) {
		CHECK(memcmp(call.entries[0].dirent.name, short_name,
		    sizeof (short_name)) == 0);
		CHECK(strlen(call.entries[1].dirent.name) == max_name);
		CHECK(strspn(call.entries[1].dirent.name, "z") == max_name);
		for (size_t i = 0; i < 2; i++) {
			const zfs_readdir_entry_t *entry = &call.entries[i];
			const zfs_item_attrs_t *attrs = &entry->attrs;
			CHECK(entry->dirent.obj_id == object[i]);
			CHECK(entry->dirent.next_cookie == cookie[i]);
			CHECK(entry->dirent.is_dir == S_ISDIR(type[i]));
			if (with_attrs) {
				CHECK(attrs->mode == (type[i] | 0751) &&
				    attrs->size == (1ULL << 45) && attrs->uid == 123 &&
				    attrs->gid == 456 && attrs->flags == 3 &&
				    attrs->nlink == 20 && attrs->obj_id == object[i] &&
				    attrs->parent_id == q.obj &&
				    attrs->mtime.tv_sec == 50 && attrs->mtime.tv_nsec == 7);
			} else {
				CHECK(attrs->mode == type[i] && attrs->obj_id == 0 &&
				    attrs->size == 0 && attrs->parent_id == 0);
			}
		}
	}
	zfs_fskit_remote_close(fixture.remote);
	CHECK(close(fixture.peer) == 0);
}

static void
test_compact(void)
{
	check_compact_reply(false, COMPACT_OK);
	for (enum compact_case which = COMPACT_OK; which <= COMPACT_BAD_ATTRS;
	    which++)
		check_compact_reply(true, which);
}
