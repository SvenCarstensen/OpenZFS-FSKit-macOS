// SPDX-License-Identifier: CDDL-1.0
#include <err.h>
#include <signal.h>
#include <stddef.h>

/* Use a connected fixture without resolving or opening the daemon socket. */
#include "../../cmd/os/macos/ZFSFSKit/fskit_client.c"

#define CHECK(expr) do { \
	if (!(expr)) \
		errx(EXIT_FAILURE, "line %d: %s", __LINE__, #expr); \
} while (0)

enum { READERS = 4, READ_SIZE = 8, IO_OFFSET = 17 };

struct fixture {
	zfs_fskit_remote_t *remote;
	int peer;
};

struct io_call {
	zfs_fskit_remote_t *remote;
	uint64_t object;
	bool write;
	void *buffer;
	size_t length, actual;
	int error;
	pthread_t thread;
};

static struct fixture
fixture_open(void)
{
	int pair[2], on = 1;
	CHECK(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0);
	for (size_t i = 0; i < 2; i++) {
		CHECK(setsockopt(pair[i], SOL_SOCKET, SO_NOSIGPIPE, &on,
		    sizeof (on)) == 0);
	}
	zfs_fskit_remote_t *remote = calloc(1, sizeof (*remote));
	CHECK(remote != NULL);
	remote->fd = pair[0];
	atomic_init(&remote->failed, false);
	CHECK(pthread_mutex_init(&remote->send_lock, NULL) == 0);
	CHECK(pthread_mutex_init(&remote->reply_lock, NULL) == 0);
	CHECK(pthread_cond_init(&remote->turn, NULL) == 0);
	return ((struct fixture){ .remote = remote, .peer = pair[1] });
}

static void *
perform_io(void *arg)
{
	struct io_call *call = arg;
	if (call->write) {
		call->error = zfs_fskit_remote_write(call->remote, call->object,
		    IO_OFFSET, call->length, call->buffer, &call->actual);
	} else {
		call->error = zfs_fskit_remote_read(call->remote, call->object,
		    IO_OFFSET, call->length, call->buffer, &call->actual);
	}
	return (NULL);
}

static fsr_request_t
receive_request(int peer, enum fsr_op op, uint64_t offset, size_t length)
{
	fsr_request_t request;
	CHECK(fsr_recv(peer, &request, sizeof (request)) == 0);
	CHECK(request.version == FSR_VERSION);
	CHECK(request.op == (uint32_t)op);
	CHECK(request.value == offset);
	CHECK(request.length == length);
	return (request);
}

static void
send_reply(int peer, uint32_t error, size_t length)
{
	fsr_reply_t reply = { .version = FSR_VERSION, .error = error,
	    .value = { length } };
	CHECK(fsr_send(peer, &reply, sizeof (reply)) == 0);
}

static void
test_pipelined_reads(bool disconnect)
{
	struct fixture fixture = fixture_open();
	struct io_call calls[READERS];
	unsigned char data[READERS][READ_SIZE];
	for (size_t i = 0; i < READERS; i++) {
		calls[i] = (struct io_call){ .remote = fixture.remote,
		    .object = i, .buffer = data[i], .length = READ_SIZE,
		    .actual = SIZE_MAX };
		CHECK(pthread_create(&calls[i].thread, NULL, perform_io,
		    &calls[i]) == 0);
	}

	/* Withhold every reply until all requests arrive on the same socket. */
	uint64_t objects[READERS];
	bool seen[READERS] = { false };
	for (size_t i = 0; i < READERS; i++) {
		fsr_request_t request = receive_request(fixture.peer, FSR_READ,
		    IO_OFFSET, READ_SIZE);
		CHECK(request.obj < READERS);
		CHECK(!seen[request.obj]);
		seen[request.obj] = true;
		objects[i] = request.obj;
	}

	if (disconnect) {
		/* The byte count arrives in a header that never completes. */
		fsr_reply_t reply = { .version = FSR_VERSION, .value = { 2 } };
		CHECK(fsr_send(fixture.peer, &reply,
		    offsetof(fsr_reply_t, attr)) == 0);
		CHECK(close(fixture.peer) == 0);
	} else {
		for (size_t i = 0; i < READERS; i++) {
			unsigned char payload[READ_SIZE];
			size_t count = objects[i] + 1;
			memset(payload, 'a' + objects[i], count);
			send_reply(fixture.peer, 0, count);
			CHECK(fsr_send(fixture.peer, payload, count) == 0);
		}
	}

	for (size_t i = 0; i < READERS; i++) {
		CHECK(pthread_join(calls[i].thread, NULL) == 0);
		if (disconnect) {
			CHECK(calls[i].error != 0);
			CHECK(calls[i].actual == 0);
		} else {
			CHECK(calls[i].error == 0);
			CHECK(calls[i].actual == i + 1);
			for (size_t j = 0; j < calls[i].actual; j++)
				CHECK(data[i][j] == 'a' + i);
		}
	}
	CHECK(zfs_fskit_remote_failed(fixture.remote) == disconnect);
	zfs_fskit_remote_close(fixture.remote);
	if (!disconnect)
		CHECK(close(fixture.peer) == 0);
}

static void
test_write_stream(int error, size_t count, bool disconnect)
{
	enum { TAIL_SIZE = 16 };
	struct fixture fixture = fixture_open();
	size_t length = 2 * FSR_MAX_WRITE + TAIL_SIZE;
	unsigned char *source = malloc(length);
	unsigned char *received = malloc(FSR_MAX_WRITE);
	CHECK(source != NULL && received != NULL);
	memset(source, 'a', FSR_MAX_WRITE);
	memset(source + FSR_MAX_WRITE, 'b', FSR_MAX_WRITE);
	memset(source + 2 * FSR_MAX_WRITE, 'c', TAIL_SIZE);
	struct io_call call = { .remote = fixture.remote, .object = 42,
	    .write = true, .buffer = source, .length = length,
	    .actual = SIZE_MAX };
	CHECK(pthread_create(&call.thread, NULL, perform_io, &call) == 0);

	fsr_request_t request = receive_request(fixture.peer, FSR_WRITE_STREAM,
	    IO_OFFSET, length);
	CHECK(request.obj == call.object);
	/* Withhold the only reply until the full stream body has arrived. */
	for (size_t offset = 0; offset < length; offset += FSR_MAX_WRITE) {
		size_t n = MIN(length - offset, FSR_MAX_WRITE);
		CHECK(fsr_recv(fixture.peer, received, n) == 0);
		CHECK(memcmp(received, source + offset, n) == 0);
	}
	if (disconnect) {
		fsr_reply_t reply = { .version = FSR_VERSION, .value = { count } };
		CHECK(fsr_send(fixture.peer, &reply,
		    offsetof(fsr_reply_t, attr)) == 0);
		CHECK(close(fixture.peer) == 0);
	} else {
		send_reply(fixture.peer, error, count);
	}

	CHECK(pthread_join(call.thread, NULL) == 0);
	CHECK(zfs_fskit_remote_failed(fixture.remote) == disconnect);
	CHECK(call.actual == (disconnect ? 0 : count));
	if (disconnect) {
		CHECK(call.error != 0);
	} else {
		CHECK(call.error == error);
		/* A retry leaves bytes on the peer or blocks the client above. */
		CHECK(recv(fixture.peer, received, 1, MSG_DONTWAIT) == -1);
		CHECK(errno == EAGAIN || errno == EWOULDBLOCK);
		CHECK(close(fixture.peer) == 0);
	}
	free(received);
	free(source);
	zfs_fskit_remote_close(fixture.remote);
}

/* A large call crossing the stream limit must retain the confirmed
 * prefix if the following ordinary frame fails after a partial write. */
static void
test_stream_boundary(void)
{
	struct fixture fixture = fixture_open();
	size_t length = FSR_MAX_WRITE_STREAM + 17;
	unsigned char *source = calloc(1, length);
	unsigned char *received = malloc(FSR_MAX_WRITE);
	CHECK(source != NULL && received != NULL);
	source[FSR_MAX_WRITE_STREAM - 1] = 'a';
	source[FSR_MAX_WRITE_STREAM] = 'b';
	struct io_call call = { .remote = fixture.remote, .object = 42,
	    .write = true, .buffer = source, .length = length };
	CHECK(pthread_create(&call.thread, NULL, perform_io, &call) == 0);
	(void) receive_request(fixture.peer, FSR_WRITE_STREAM, IO_OFFSET,
	    FSR_MAX_WRITE_STREAM);
	for (size_t pos = 0; pos < FSR_MAX_WRITE_STREAM; pos += FSR_MAX_WRITE) {
		CHECK(fsr_recv(fixture.peer, received, FSR_MAX_WRITE) == 0);
		CHECK(!memcmp(source + pos, received, FSR_MAX_WRITE));
	}
	send_reply(fixture.peer, 0, FSR_MAX_WRITE_STREAM);
	(void) receive_request(fixture.peer, FSR_WRITE,
	    IO_OFFSET + FSR_MAX_WRITE_STREAM, 17);
	CHECK(fsr_recv(fixture.peer, received, 17) == 0);
	CHECK(!memcmp(source + FSR_MAX_WRITE_STREAM, received, 17));
	send_reply(fixture.peer, ENOSPC, 3);
	CHECK(pthread_join(call.thread, NULL) == 0);
	CHECK(call.error == ENOSPC && call.actual == FSR_MAX_WRITE_STREAM + 3);
	CHECK(!zfs_fskit_remote_failed(fixture.remote));
	CHECK(close(fixture.peer) == 0);
	free(received);
	free(source);
	zfs_fskit_remote_close(fixture.remote);
}

static void
test_oversized_reply(bool write)
{
	struct fixture fixture = fixture_open();
	unsigned char data[READ_SIZE] = { 0 };
	struct io_call call = { .remote = fixture.remote, .object = 42,
	    .write = write, .buffer = data, .length = sizeof (data),
	    .actual = SIZE_MAX };
	CHECK(pthread_create(&call.thread, NULL, perform_io, &call) == 0);
	(void) receive_request(fixture.peer, write ? FSR_WRITE : FSR_READ,
	    IO_OFFSET, sizeof (data));
	if (write) {
		unsigned char payload[sizeof (data)];
		CHECK(fsr_recv(fixture.peer, payload, sizeof (payload)) == 0);
	}

	send_reply(fixture.peer, write ? EIO : 0, sizeof (data) + 1);
	CHECK(close(fixture.peer) == 0);
	CHECK(pthread_join(call.thread, NULL) == 0);
	CHECK(call.error == EPROTO);
	CHECK(zfs_fskit_remote_failed(fixture.remote));
	CHECK(call.actual == 0);
	zfs_fskit_remote_close(fixture.remote);
}

static void
test_metadata_replies(void)
{
	zfs_fskit_metadata_t change = {
	    .fields = ZFS_FSKIT_META_MODE | ZFS_FSKIT_META_MTIME |
	    ZFS_FSKIT_META_ATIME | ZFS_FSKIT_META_BTIME | ZFS_FSKIT_META_FLAGS |
	    ZFS_FSKIT_META_UID | ZFS_FSKIT_META_GID,
	    .mode = 0644, .flags = UF_HIDDEN, .btime = { 79, 987654321 },
	    .uid = 123, .gid = 456,
	    .mtime = { 101, 321 }, .atime = { 99, 123 } };
	for (int trial = 0; trial < 11; trial++) {
		struct fixture f = fixture_open();
		zfs_item_attrs_t result = {0};
		fsr_reply_t p = { .version = FSR_VERSION, .attr = {
		    .obj_id = 42, .mode = S_IFREG | change.mode,
		    .uid = change.uid, .gid = change.gid,
		    .btime = change.btime, .flags = change.flags,
		    .mtime = change.mtime, .atime = change.atime } };
		switch (trial) {
		case 1: p.error = EIO; break;
		case 2: p.attr.obj_id++; break;
		case 3: p.attr.mode |= S_ISUID; break;
		case 4: p.attr.mtime.tv_nsec++; break;
		case 5: p.attr.atime.tv_nsec++; break;
		case 6: p.attr.btime.tv_sec++; break;
		case 7: p.attr.btime.tv_nsec++; break;
		case 8: p.attr.flags ^= UF_NODUMP; break;
		case 9: p.attr.uid++; break;
		case 10: p.attr.gid++; break;
		}
		CHECK(fsr_send(f.peer, &p, sizeof (p)) == 0);
		int err = zfs_fskit_remote_set_metadata(f.remote, 42,
		    &change, &result);
		CHECK(err == (trial == 0 ? 0 : trial == 1 ? EIO : EPROTO));
		CHECK(result.obj_id == (trial ? 0 : 42));
		CHECK(zfs_fskit_remote_failed(f.remote) == (trial >= 2));
		if (!trial) {
			zfs_fskit_metadata_t received;
			CHECK(receive_request(f.peer, FSR_SET_METADATA, 0,
			    sizeof (change)).obj == 42);
			CHECK(fsr_recv(f.peer, &received, sizeof (received)) == 0);
			CHECK(received.fields == change.fields && received.mode == change.mode &&
			    received.uid == change.uid && received.gid == change.gid &&
			    received.flags == change.flags &&
			    received.atime.tv_sec == change.atime.tv_sec &&
			    received.atime.tv_nsec == change.atime.tv_nsec &&
			    received.mtime.tv_sec == change.mtime.tv_sec &&
			    received.mtime.tv_nsec == change.mtime.tv_nsec &&
			    received.btime.tv_sec == change.btime.tv_sec &&
			    received.btime.tv_nsec == change.btime.tv_nsec);
		}
		zfs_fskit_remote_close(f.remote);
		CHECK(close(f.peer) == 0);
	}
}

static void
test_creation_replies(bool symlink)
{
	zfs_fskit_metadata_t initial;
	memset(&initial, 0x7f, sizeof (initial));
	initial.fields = ZFS_FSKIT_META_BTIME | ZFS_FSKIT_META_FLAGS;
	initial.btime = (struct timespec){ 99, 123 };
	initial.flags = UF_HIDDEN;
	const char target[] = "../data";
	for (int trial = 0; trial < 5; trial++) {
		struct fixture f = fixture_open();
		zfs_item_attrs_t result = {0};
		uint64_t object = 0;
		fsr_reply_t p = { .version = FSR_VERSION, .value = { 42 },
		    .attr = { .obj_id = 42, .parent_id = 21,
		    .mode = symlink ? S_IFLNK | 0777 : S_IFREG | 0644,
		    .btime = initial.btime, .flags = initial.flags } };
		switch (trial) {
		case 1: p.attr.btime.tv_nsec++; break;
		case 2: p.attr.flags = 0; break;
		case 3: p.attr.parent_id++; break;
		case 4: p.attr.obj_id++; break;
		}
		CHECK(fsr_send(f.peer, &p, sizeof (p)) == 0);
		int err = symlink ?
		    zfs_fskit_remote_symlink_attrs(f.remote, 21, "link",
		    target, getuid(), getgid(), &initial, &object, &result) :
		    zfs_fskit_remote_create_attrs(f.remote, 21, "file",
		    S_IFREG | 0644, getuid(), getgid(), &initial, &object, &result);
		CHECK(err == (trial ? EPROTO : 0));
		CHECK(object == (trial ? 0 : 42) && result.obj_id == object);
		CHECK(zfs_fskit_remote_failed(f.remote) == (trial != 0));
		if (!trial) {
			zfs_fskit_metadata_t received;
			CHECK(receive_request(f.peer, symlink ? FSR_SYMLINK : FSR_CREATE,
			    0, sizeof (initial) + (symlink ? sizeof (target) : 0)).obj == 21);
			CHECK(fsr_recv(f.peer, &received, sizeof (received)) == 0);
			CHECK(received.fields == initial.fields && received.mode == 0 &&
			    received.flags == initial.flags && received.btime.tv_sec == 99 &&
			    received.btime.tv_nsec == 123 && !received.atime.tv_sec &&
			    !received.atime.tv_nsec && !received.mtime.tv_sec &&
			    !received.mtime.tv_nsec);
			if (symlink) {
				char text[sizeof (target)];
				CHECK(fsr_recv(f.peer, text, sizeof (text)) == 0);
				CHECK(!memcmp(text, target, sizeof (text)));
			}
		}
		zfs_fskit_remote_close(f.remote);
		CHECK(close(f.peer) == 0);
	}
}

static void
test_handle_replies(void)
{
	const struct {
		int error;
		uint64_t retained;
		int expected;
	} cases[] = {
		{0, 0, 0}, {EIO, 1, EIO}, {EIO, 0, EIO},
		{ENOENT, 0, ENOENT}, {ESTALE, 0, ESTALE},
		{0, 1, EPROTO}, {EIO, 2, EPROTO},
		{ENOENT, 1, EPROTO}, {ESTALE, 1, EPROTO},
	};
	for (size_t i = 0; i < sizeof (cases) / sizeof (cases[0]); i++) {
		struct fixture f = fixture_open();
		fsr_reply_t p = { .version = FSR_VERSION, .error = cases[i].error,
		    .value = { cases[i].retained } };
		CHECK(fsr_send(f.peer, &p, sizeof (p)) == 0);
		bool retained = true;
		int err = zfs_fskit_remote_reclaim_status(f.remote, 42, &retained);
		CHECK(err == cases[i].expected);
		CHECK(retained == (err == EIO && cases[i].retained == 1));
		CHECK(zfs_fskit_remote_failed(f.remote) == (err == EPROTO));
		zfs_fskit_remote_close(f.remote);
		CHECK(close(f.peer) == 0);
	}

	struct fixture f = fixture_open();
	fsr_reply_t p = { .version = FSR_VERSION, .error = EIO, .value = {1} };
	/* A retained flag in a truncated frame cannot authorize a retry. */
	CHECK(fsr_send(f.peer, &p, sizeof (p) - 1) == 0);
	CHECK(shutdown(f.peer, SHUT_WR) == 0);
	bool retained = true;
	CHECK(zfs_fskit_remote_reclaim_status(f.remote, 42, &retained) != 0);
	CHECK(!retained && zfs_fskit_remote_failed(f.remote));
	zfs_fskit_remote_close(f.remote);
	CHECK(close(f.peer) == 0);

	f = fixture_open();
	p = (fsr_reply_t){ .version = FSR_VERSION, .attr = { .obj_id = 43 } };
	CHECK(fsr_send(f.peer, &p, sizeof (p)) == 0);
	zfs_item_attrs_t attr = {0};
	CHECK(zfs_fskit_remote_getattr(f.remote, 42, &attr) == EPROTO);
	CHECK(!attr.obj_id && zfs_fskit_remote_failed(f.remote));
	zfs_fskit_remote_close(f.remote);
	CHECK(close(f.peer) == 0);
}

static void
test_name_replies(void)
{
	CHECK(fsr_name_matches("Ger\u00e4te", "Gera\u0308te"));
	CHECK(fsr_name_matches("Gera\u0308te", "Ger\u00e4te"));
	CHECK(fsr_name_matches("\xff", "\xff"));
	CHECK(!fsr_name_matches("\xff", "\xfe"));
	CHECK(!fsr_name_matches("file", "File"));
	CHECK(!fsr_name_matches("1", "\u2460"));
	CHECK(!fsr_name_matches("item", "../item"));

	for (unsigned i = 0; i < 3; i++) {
		struct fixture f = fixture_open();
		fsr_reply_t p = { .version = FSR_VERSION, .value = { 7 } };
		if (i == 0)
			memset(p.dirent.name, 'x', sizeof (p.dirent.name));
		else if (i == 1)
			strcpy(p.dirent.name, "wrong");
		CHECK(fsr_send(f.peer, &p, sizeof (p)) == 0);
		uint64_t child;
		CHECK(zfs_fskit_remote_lookup(f.remote, 1, "name", &child) ==
		    EPROTO);
		CHECK(zfs_fskit_remote_failed(f.remote));
		CHECK(close(f.peer) == 0);
		zfs_fskit_remote_close(f.remote);
	}
}

static void
test_macl_replies(void)
{
	fsr_reply_t replies[] = {
		{ .version = FSR_VERSION },
		{ .version = FSR_VERSION, .error = ENOATTR, .value = { 1 } },
		{ .version = FSR_VERSION, .error = ENOTSUP, .value = { 0, 3 } },
		{ .version = FSR_VERSION, .error = ENOATTR },
		{ .version = FSR_VERSION, .error = ENOTSUP },
		{ .version = FSR_VERSION, .error = EIO },
	};
	for (size_t i = 0; i < sizeof (replies) / sizeof (replies[0]); i++) {
		struct fixture f = fixture_open();
		CHECK(fsr_send(f.peer, &replies[i], sizeof (replies[i])) == 0);
		int rc = zfs_fskit_remote_macl_probe(f.remote, 1, 0, NULL);
		CHECK(rc == (i < 3 ? EPROTO : (int)replies[i].error));
		CHECK(zfs_fskit_remote_failed(f.remote) == (i < 3));
		zfs_fskit_remote_close(f.remote);
		CHECK(close(f.peer) == 0);
	}
}

static void
test_xattr_replies(void)
{
	fsr_reply_t replies[] = {
		{ .version = FSR_VERSION, .value = { 0, 5 } },
		{ .version = FSR_VERSION, .value = { 1, 2 } },
		{ .version = FSR_VERSION, .error = ERANGE, .value = { 1, 9 } },
		{ .version = FSR_VERSION, .value = { 0, ZFS_FSKIT_RESOURCE_FORK_MAX + 1 } },
	};
	for (size_t i = 0; i < sizeof (replies) / sizeof (replies[0]); i++) {
		struct fixture f = fixture_open();
		CHECK(fsr_send(f.peer, &replies[i], sizeof (replies[i])) == 0);
		unsigned char buf[8] = { 0xab };
		size_t len = sizeof (buf);
		CHECK(zfs_fskit_remote_getxattr(f.remote, 1, ZFS_FSKIT_RESOURCE_FORK,
		    i == 3 ? NULL : buf, &len) == EPROTO);
		CHECK(zfs_fskit_remote_failed(f.remote) && buf[0] == 0xab);
		zfs_fskit_remote_close(f.remote);
		CHECK(close(f.peer) == 0);
	}
}

#include "test_compact.inc"

static void
test_stalled_volume(void)
{
	struct fixture f = fixture_open();
	CHECK(fsr_set_volume_timeouts(f.remote->fd) == 0);
	int options[] = { SO_SNDTIMEO, SO_RCVTIMEO };
	for (size_t i = 0; i < sizeof (options) / sizeof (options[0]); i++) {
		struct timeval timeout;
		socklen_t size = sizeof (timeout);
		CHECK(getsockopt(f.remote->fd, SOL_SOCKET, options[i], &timeout,
		    &size) == 0 && timeout.tv_sec == 300);
	}

	/* Shorten the actual socket timer for the permanently stalled case. */
	struct timeval short_wait = { .tv_usec = 100000 };
	CHECK(setsockopt(f.remote->fd, SOL_SOCKET, SO_RCVTIMEO, &short_wait,
	    sizeof (short_wait)) == 0);
	size_t actual = 1;
	uint8_t byte = 0;
	CHECK(zfs_fskit_remote_write(f.remote, 1, 0, 1, &byte, &actual) != 0);
	CHECK(actual == 0 && zfs_fskit_remote_failed(f.remote));
	fsr_request_t request;
	CHECK(fsr_recv(f.peer, &request, sizeof (request)) == 0 &&
	    request.op == FSR_WRITE && request.length == 1);
	CHECK(fsr_recv(f.peer, &byte, 1) == 0);
	CHECK(recv(f.peer, &byte, 1, 0) == 0);
	close(f.peer);
	zfs_fskit_remote_close(f.remote);
}

static void
timed_out(int signum)
{
	(void) signum;
	static const char message[] = "FSKit RPC regression test timed out\n";
	(void) write(STDERR_FILENO, message, sizeof (message) - 1);
	_exit(EXIT_FAILURE);
}

int
main(void)
{
	CHECK(signal(SIGALRM, timed_out) != SIG_ERR);
	alarm(15);
	test_stalled_volume();
	test_pipelined_reads(false);
	test_pipelined_reads(true);
	test_write_stream(0, 2 * FSR_MAX_WRITE + 16, false);
	test_write_stream(0, FSR_MAX_WRITE + 7, false);
	test_write_stream(EIO, FSR_MAX_WRITE + 7, false);
	test_write_stream(0, FSR_MAX_WRITE, true);
	test_stream_boundary();
	test_oversized_reply(false);
	test_oversized_reply(true);
	test_macl_replies();
	test_xattr_replies();
	test_compact();
	test_name_replies();
	test_handle_replies();
	test_metadata_replies();
	test_creation_replies(false);
	test_creation_replies(true);
	alarm(0);
	return (EXIT_SUCCESS);
}
