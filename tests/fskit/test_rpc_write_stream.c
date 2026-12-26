// SPDX-License-Identifier: CDDL-1.0
#include <err.h>
#include <errno.h>
#include <pthread.h>

static int fail_worker;
static int
start_worker(pthread_t *thread, const pthread_attr_t *attr,
    void *(*callback)(void *), void *context)
{
	if (fail_worker) {
		fail_worker = 0;
		return (EAGAIN);
	}
	return (pthread_create(thread, attr, callback, context));
}

#define pthread_create start_worker
#include "fskit_security_worker.h"
#undef pthread_create

/* Exercise the service protocol with socketpairs and a gated write backend. */
int fskit_service_main(int, char **);
#define main fskit_service_main
#define zfs_fskit_write mock_write
#define zfs_fskit_getattr mock_getattr
#define zfs_fskit_reclaim mock_reclaim
#define zfs_fskit_sync mock_sync
#define zfs_fskit_sync_committed mock_sync_committed
#define	zfs_fskit_root_compression mock_root_compression
#define	fskit_pool_status mock_pool_status
#define	fskit_pool_export mock_pool_export
#define	fskit_pool_export_suspended mock_pool_export_suspended
#include "../../cmd/os/macos/zfsd/fskit_service.c"
#include <spawn.h>
#include <sys/wait.h>
#undef fskit_pool_export_suspended
#undef fskit_pool_export
#undef fskit_pool_status
#undef zfs_fskit_root_compression
#undef zfs_fskit_sync_committed
#undef zfs_fskit_sync
#undef zfs_fskit_reclaim
#undef zfs_fskit_getattr
#undef zfs_fskit_write
#undef main

#define CHECK(expr) do { \
	if (!(expr)) \
		errx(EXIT_FAILURE, "line %d: %s", __LINE__, #expr); \
} while (0)

enum { OBJECT = 42, OFFSET = 17, TAIL = 19, PARTIAL = 7 };
static unsigned sync_calls, reclaim_calls;
static int getattr_error = ESTALE;
static int reclaim_error;
static int root_compression_error;
static nvlist_t *pool_config;
extern char **environ;

int
mock_pool_export(const char *pool)
{
	if (strcmp(pool, "stalled-suspended") == 0) {
		for (;;)
			pause();
	}
	if (strcmp(pool, "slow") == 0) {
		usleep(100000);
		return (0);
	}
	return (strcmp(pool, "healthy") == 0 ? 0 : ESHUTDOWN);
}

boolean_t
mock_pool_export_suspended(const char *pool)
{
	return (strcmp(pool, "stalled-suspended") == 0);
}

static void
test_export_watchdog(char *executable)
{
	CHECK(export_pool("healthy", NSEC_PER_SEC) == 0 && !export_unconfirmed);
	CHECK(export_pool("slow", 10 * NSEC_PER_MSEC) == 0 && !export_unconfirmed);
	CHECK(export_pool("suspended", NSEC_PER_SEC) == ESHUTDOWN &&
	    export_unconfirmed);
	export_unconfirmed = false;

	char option[] = "--export-timeout";
	char *args[] = { executable, option, NULL };
	pid_t child, waited;
	int status;
	CHECK(posix_spawnp(&child, executable, NULL, NULL, args, environ) == 0);
	do {
		waited = waitpid(child, &status, 0);
	} while (waited == -1 && errno == EINTR);
	CHECK(waited == child && WIFEXITED(status) &&
	    WEXITSTATUS(status) == EXIT_FAILURE);
}

int
mock_getattr(const char *pool, uint64_t obj, zfs_item_attrs_t *attrs)
{
	CHECK(!strcmp(pool, "mock") && obj == OBJECT && attrs);
	if (!getattr_error)
		*attrs = (zfs_item_attrs_t){ .obj_id = obj, .nlink = 0 };
	return (getattr_error);
}

int
mock_reclaim(const char *pool, uint64_t obj)
{
	CHECK(!strcmp(pool, "mock") && obj == OBJECT);
	reclaim_calls++;
	return (reclaim_error);
}

int
mock_sync(const char *pool)
{
	CHECK(!strcmp(pool, "mock"));
	sync_calls++;
	return (EIO);
}

int
mock_pool_status(const char *pool, nvlist_t **config)
{
	CHECK(strcmp(pool, "mock") == 0);
	*config = fnvlist_dup(pool_config);
	return (0);
}

int
mock_root_compression(const char *pool, uint64_t *uncompressed,
    uint64_t *compressed)
{
	CHECK(strcmp(pool, "mock") == 0);
	if (root_compression_error != 0)
		return (root_compression_error);
	*uncompressed = UINT64_MAX;
	*compressed = 4096;
	return (0);
}

static void
test_reclaim_handle(int terminal_error, bool attempt_deletion)
{
	avl_tree_t handles;
	avl_create(&handles, compare_handles, sizeof (struct handle),
	    offsetof(struct handle, node));
	struct handle *entry = calloc(1, sizeof (*entry));
	CHECK(entry != NULL);
	entry->id = OBJECT;
	entry->may_be_unlinked = true;
	avl_add(&handles, entry);

	fsr_request_t q = { .op = FSR_RECLAIM, .obj = OBJECT };
	fsr_reply_t p = {0};
	reclaim_calls = 0;
	getattr_error = EIO;
	CHECK(dispatch_request("mock", &handles, &q, &p, NULL) == EIO);
	CHECK(p.value[0] == 1 && reclaim_calls == 0);
	getattr_error = attempt_deletion ? 0 : terminal_error;
	reclaim_error = terminal_error;
	CHECK(dispatch_request("mock", &handles, &q, &p, NULL) == terminal_error);
	CHECK(p.value[0] == 0 && reclaim_calls == (attempt_deletion ? 1u : 0u));
	getattr_error = EIO;
	q.op = FSR_GETATTR;
	CHECK(dispatch_request("mock", &handles, &q, &p, NULL) == ESTALE);
	getattr_error = ESTALE;
	reclaim_error = 0;
	avl_destroy(&handles);
}

static void
test_disconnect(bool readonly, bool pending, int expected)
{
	int pair[2];
	CHECK(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0);
	avl_tree_t handles;
	avl_create(&handles, compare_handles, sizeof (struct handle),
	    offsetof(struct handle, node));
	if (pending) {
		struct handle *entry = calloc(1, sizeof (*entry));
		CHECK(entry != NULL);
		entry->id = OBJECT;
		entry->may_be_unlinked = true;
		avl_add(&handles, entry);
	}
	sync_calls = 0;
	read_only = readonly;
	CHECK(disconnect_volume(pair[0], "mock", &handles) == expected);
	CHECK(sync_calls == (readonly ? 0u : 1u));
	read_only = false;
	CHECK(close(pair[1]) == 0);
}

enum test_mode { COMPLETE, SHORT, ERROR, ABORT };
static const size_t stream_calls[] = {
	[COMPLETE] = 3, [SHORT] = 1, [ERROR] = 2, [ABORT] = 1
};

static struct {
	pthread_mutex_t lock;
	pthread_cond_t changed;
	enum test_mode mode;
	size_t calls, commit_waits;
	bool allow_first, allow_last, allow_sync;
} backend = { .lock = PTHREAD_MUTEX_INITIALIZER,
    .changed = PTHREAD_COND_INITIALIZER };

int
mock_sync_committed(const char *pool)
{
	CHECK(!strcmp(pool, "mock"));
	pthread_mutex_lock(&backend.lock);
	backend.commit_waits++;
	pthread_cond_broadcast(&backend.changed);
	while (!backend.allow_sync)
		pthread_cond_wait(&backend.changed, &backend.lock);
	pthread_mutex_unlock(&backend.lock);
	return (ESHUTDOWN);
}

int
mock_write(const char *pool, uint64_t object, off_t offset, size_t length,
    const void *buf, size_t *written)
{
	CHECK(!strcmp(pool, "mock"));
	CHECK(object == OBJECT);
	pthread_mutex_lock(&backend.lock);
	enum test_mode mode = backend.mode;
	size_t call = backend.calls++;
	bool followup = length == 1;
	if (followup) {
		CHECK(mode != ABORT);
		CHECK(call == stream_calls[mode]);
		CHECK(backend.allow_last || mode != COMPLETE);
		CHECK(offset == OFFSET);
	} else {
		CHECK(call < stream_calls[mode]);
		CHECK(offset == OFFSET + (off_t)(call * FSR_MAX_WRITE));
		CHECK(length == (call == 2 ? TAIL : FSR_MAX_WRITE));
	}
	pthread_cond_broadcast(&backend.changed);
	while (call == 0 && !backend.allow_first)
		pthread_cond_wait(&backend.changed, &backend.lock);
	while (mode == COMPLETE && call == 2 && !backend.allow_last)
		pthread_cond_wait(&backend.changed, &backend.lock);
	/* Check the input after the gate to detect early reuse of the buffer. */
	unsigned char expected = followup ? 'z' : 'a' + call;
	const unsigned char *data = buf;
	for (size_t i = 0; i < length; i++)
		CHECK(data[i] == expected);
	pthread_mutex_unlock(&backend.lock);
	bool failure = mode == ERROR && call == 1;
	*written = failure || (mode == SHORT && call == 0) ? PARTIAL : length;
	return (failure ? EIO : 0);
}

struct service_fixture {
	struct io_window window;
	avl_tree_t handles;
	struct handle handle;
	int fd, error;
	size_t requests;
};

static void *
run_service(void *arg)
{
	struct service_fixture *fixture = arg;
	for (size_t i = 0; i < fixture->requests && !fixture->error; i++)
		fixture->error = process(fixture->fd, "mock", &fixture->handles,
		    &fixture->window);
	io_drain(&fixture->window);
	return (NULL);
}

static void
withhold_reply(int fd)
{
	struct pollfd readable = { .fd = fd, .events = POLLIN };
	CHECK(poll(&readable, 1, 25) == 0);
}

static void
check_reply(int fd, uint32_t error, size_t actual)
{
	fsr_reply_t p;
	CHECK(fsr_recv(fd, &p, sizeof (p)) == 0);
	CHECK(p.version == FSR_VERSION);
	CHECK(p.error == error);
	CHECK(p.value[0] == actual);
}

static void
test_metadata_framing(void)
{
	const size_t header = sizeof (zfs_fskit_metadata_t);
	const struct {
		uint32_t op, length;
		const char *target;
	} invalid[] = {
		{ FSR_SET_METADATA, header - 1, NULL },
		{ FSR_CREATE, 0, NULL },
		{ FSR_CREATE, header + 1, NULL },
		{ FSR_SYMLINK, header, NULL },
		{ FSR_SYMLINK, header + FSR_MAX_LINK + 1, NULL },
		{ FSR_SYMLINK, header + 3, "a\0b" },
		{ FSR_SYMLINK, header + 3, "abc" },
	};
	unsigned char data[sizeof (zfs_fskit_metadata_t) + FSR_MAX_LINK];
	struct io_window window = { .lock = PTHREAD_MUTEX_INITIALIZER,
	    .changed = PTHREAD_COND_INITIALIZER };
	window.jobs[0].data = data;
	avl_tree_t handles;
	avl_create(&handles, compare_handles, sizeof (struct handle),
	    offsetof(struct handle, node));
	for (size_t i = 0; i < sizeof (invalid) / sizeof (invalid[0]); i++) {
		int pair[2];
		CHECK(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0);
		fsr_request_t q = { .version = FSR_VERSION, .op = invalid[i].op,
		    .length = invalid[i].length, .obj = OBJECT, .name = "item" };
		CHECK(fsr_send(pair[0], &q, sizeof (q)) == 0);
		if (invalid[i].target) {
			zfs_fskit_metadata_t initial = {0};
			CHECK(fsr_send(pair[0], &initial, header) == 0);
			CHECK(fsr_send(pair[0], invalid[i].target, q.length - header) == 0);
		}
		CHECK(shutdown(pair[0], SHUT_WR) == 0);
		CHECK(process(pair[1], "mock", &handles, &window) == EPROTO);
		CHECK(close(pair[0]) == 0 && close(pair[1]) == 0);
	}
	avl_destroy(&handles);
	CHECK(pthread_cond_destroy(&window.changed) == 0);
	CHECK(pthread_mutex_destroy(&window.lock) == 0);
}

static void
test_write_stream(enum test_mode mode, bool sync_mutations)
{
	const size_t length = 2 * FSR_MAX_WRITE + TAIL;
	const size_t slot_size = WRITE_STREAM_BUFFERS * FSR_MAX_WRITE;
	struct service_fixture fixture = {
		.window = { .lock = PTHREAD_MUTEX_INITIALIZER,
		    .changed = PTHREAD_COND_INITIALIZER,
		    .sync_mutations = sync_mutations },
		.handle = { .id = OBJECT },
		.requests = mode == ABORT ? 1 : 2
	};
	unsigned char *buffers = malloc(IO_DEPTH * slot_size);
	unsigned char *source = malloc(FSR_MAX_WRITE);
	CHECK(buffers && source);
	for (size_t i = 0; i < IO_DEPTH; i++)
		fixture.window.jobs[i].data = buffers + i * slot_size;
	avl_create(&fixture.handles, compare_handles, sizeof (struct handle),
	    offsetof(struct handle, node));
	avl_add(&fixture.handles, &fixture.handle);
	backend.mode = mode;
	backend.calls = backend.commit_waits = 0;
	backend.allow_first = backend.allow_last = backend.allow_sync = false;

	int sockets[2], on = 1;
	CHECK(socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) == 0);
	for (size_t i = 0; i < 2; i++)
		CHECK(setsockopt(sockets[i], SOL_SOCKET, SO_NOSIGPIPE, &on,
		    sizeof (on)) == 0);
	fixture.fd = sockets[0];
	int peer = sockets[1];
	int socket_buffer = 16 * 1024;
	CHECK(setsockopt(peer, SOL_SOCKET, SO_SNDBUF, &socket_buffer,
	    sizeof (socket_buffer)) == 0);
	pthread_t thread;
	CHECK(pthread_create(&thread, NULL, run_service, &fixture) == 0);

	fsr_request_t q = { .version = FSR_VERSION, .op = FSR_WRITE_STREAM,
	    .length = length, .value = OFFSET, .obj = OBJECT };
	memset(source, 'a', FSR_MAX_WRITE);
	CHECK(fsr_send_frame(peer, &q, sizeof (q), source, FSR_MAX_WRITE) == 0);
	pthread_mutex_lock(&backend.lock);
	while (backend.calls == 0)
		pthread_cond_wait(&backend.changed, &backend.lock);
	pthread_mutex_unlock(&backend.lock);

	/* The socket cannot hold a whole chunk. The second send can finish
	 * only if the service receives it while the first write is blocked. */
	memset(source, 'b', FSR_MAX_WRITE);
	CHECK(fsr_send(peer, source, mode == ABORT ? TAIL : FSR_MAX_WRITE) == 0);
	struct io_window *window = &fixture.window;
	struct write_stream *stream = &window->jobs[0].stream;
	if (mode == ABORT) {
		CHECK(shutdown(peer, SHUT_WR) == 0);
		pthread_mutex_lock(&window->lock);
		while (!stream->aborted)
			pthread_cond_wait(&window->changed, &window->lock);
		CHECK(stream->received == FSR_MAX_WRITE);
		pthread_mutex_unlock(&window->lock);
	} else {
		withhold_reply(peer);
	}

	pthread_mutex_lock(&backend.lock);
	CHECK(backend.calls == 1);
	backend.allow_first = true;
	pthread_cond_broadcast(&backend.changed);
	pthread_mutex_unlock(&backend.lock);

	if (mode != ABORT) {
		if (mode != COMPLETE) {
			pthread_mutex_lock(&window->lock);
			while (!stream->stopped)
				pthread_cond_wait(&window->changed, &window->lock);
			pthread_mutex_unlock(&window->lock);
			withhold_reply(peer);
		}
		memset(source, 'c', TAIL);
		CHECK(fsr_send(peer, source, TAIL) == 0);
		q.op = FSR_WRITE;
		q.length = 1;
		CHECK(fsr_send_frame(peer, &q, sizeof (q), "z", 1) == 0);
		if (mode == COMPLETE) {
			pthread_mutex_lock(&backend.lock);
			while (backend.calls < 3)
				pthread_cond_wait(&backend.changed, &backend.lock);
			pthread_mutex_unlock(&backend.lock);
			withhold_reply(peer);
			pthread_mutex_lock(&backend.lock);
			backend.allow_last = true;
			pthread_cond_broadcast(&backend.changed);
			pthread_mutex_unlock(&backend.lock);
		}
		size_t count = mode == COMPLETE ? length : PARTIAL;
		if (mode == ERROR)
			count += FSR_MAX_WRITE;
		if (sync_mutations) {
			pthread_mutex_lock(&backend.lock);
			while (backend.commit_waits == 0)
				pthread_cond_wait(&backend.changed, &backend.lock);
			withhold_reply(peer);
			backend.allow_sync = true;
			pthread_cond_broadcast(&backend.changed);
			pthread_mutex_unlock(&backend.lock);
		}
		int sync_error = sync_mutations ? ESHUTDOWN : 0;
		check_reply(peer, mode == ERROR ? EIO : sync_error, count);
		check_reply(peer, sync_error, 1);
	}

	CHECK(pthread_join(thread, NULL) == 0);
	CHECK(fixture.error == (mode == ABORT ? ECONNRESET : 0));
	CHECK(backend.calls == stream_calls[mode] + (mode != ABORT));
	CHECK(backend.commit_waits == (sync_mutations && mode != ABORT ? 2 : 0));
	if (mode == ABORT) {
		char byte;
		ssize_t n = recv(peer, &byte, 1, MSG_DONTWAIT);
		CHECK(n == 0 || (n < 0 && (errno == EAGAIN ||
		    errno == EWOULDBLOCK || errno == ECONNRESET)));
	}
	CHECK(close(fixture.fd) == 0);
	if (mode == ABORT) {
		char byte;
		ssize_t n = recv(peer, &byte, 1, MSG_DONTWAIT);
		CHECK(n == 0 || (n < 0 && errno == ECONNRESET));
	}
	CHECK(close(peer) == 0);
	avl_remove(&fixture.handles, &fixture.handle);
	avl_destroy(&fixture.handles);
	pthread_cond_destroy(&window->changed);
	pthread_mutex_destroy(&window->lock);
	free(source);
	free(buffers);
}

static void
check_health_report(uint64_t guid, const char *expected)
{
	int fds[2], saved_stderr = dup(STDERR_FILENO);
	CHECK(saved_stderr >= 0);
	CHECK(pipe(fds) == 0);
	CHECK(dup2(fds[1], STDERR_FILENO) == STDERR_FILENO);
	CHECK(close(fds[1]) == 0);
	report_disk_health("mock", guid);
	CHECK(dup2(saved_stderr, STDERR_FILENO) == STDERR_FILENO);
	CHECK(close(saved_stderr) == 0);

	char report[PIPE_BUF];
	ssize_t size = read(fds[0], report, sizeof (report));
	CHECK(size == (ssize_t)strlen(expected));
	CHECK(memcmp(report, expected, (size_t)size) == 0);
	CHECK(close(fds[0]) == 0);
}

static void
test_pool_health(void)
{
	const uint64_t guid = 1234;
	nvlist_t *config = fnvlist_alloc(), *root = fnvlist_alloc();
	vdev_stat_t stats = { .vs_state = VDEV_STATE_HEALTHY };
	fnvlist_add_uint64_array(root, ZPOOL_CONFIG_VDEV_STATS,
	    (uint64_t *)&stats, sizeof (stats) / sizeof (uint64_t));
	fnvlist_add_nvlist(config, ZPOOL_CONFIG_VDEV_TREE, root);
	fnvlist_add_uint64(config, ZPOOL_CONFIG_POOL_GUID, guid);
	bool healthy = true;
	CHECK(check_pool_health(config, guid, &healthy) != 0 && !healthy);
	fnvlist_add_uint64(config, ZPOOL_CONFIG_ERRCOUNT, 0);
	CHECK(check_pool_health(config, guid, &healthy) == 0 && healthy);
	pool_config = config;
	check_health_report(guid,
	    "FSKIT_COMPRESSION mock 1234 18446744073709551615 4096\n"
	    "FSKIT_HEALTH mock 1234 ONLINE\n");
	root_compression_error = EBUSY;
	check_health_report(guid, "FSKIT_HEALTH mock 1234 ONLINE\n");
	root_compression_error = 0;
	pool_config = NULL;
	CHECK(check_pool_health(config, guid + 1, &healthy) == ESTALE && !healthy);
	/* Suspension is indicated by presence, even for failmode=wait (0). */
	fnvlist_add_uint64(config, ZPOOL_CONFIG_SUSPENDED, 0);
	CHECK(check_pool_health(config, guid, &healthy) == 0 && !healthy);
	fnvlist_remove(config, ZPOOL_CONFIG_SUSPENDED);
	fnvlist_add_uint64(config, ZPOOL_CONFIG_ERRCOUNT, 1);
	CHECK(check_pool_health(config, guid, &healthy) == 0 && !healthy);
	fnvlist_add_uint64(config, ZPOOL_CONFIG_ERRCOUNT, 0);
	stats.vs_checksum_errors = 1;
	fnvlist_add_uint64_array(root, ZPOOL_CONFIG_VDEV_STATS,
	    (uint64_t *)&stats, sizeof (stats) / sizeof (uint64_t));
	fnvlist_add_nvlist(config, ZPOOL_CONFIG_VDEV_TREE, root);
	CHECK(check_pool_health(config, guid, &healthy) == 0 && !healthy);
	nvlist_free(root);
	nvlist_free(config);
}

/* Neither probes nor a failed authorization attempt may downgrade the
 * active connection. Only an ordinary, completed open can replace it. */
static void
test_handshake_worker(void)
{
	int pair[2];
	fsr_request_t q = { .version = FSR_VERSION, .op = FSR_PROBE,
	    .value = 1, .name = "mock" };
	fsr_reply_t p;
	struct io_window window = { .provenance = true, .sync_mutations = true };
	CHECK(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0);
	fail_worker = 1;
	CHECK(fsr_send(pair[0], &q, sizeof (q)) == 0);
	CHECK(handshake(pair[1], "mock", 1, false, &window, NULL) < 0);
	CHECK(fsr_recv(pair[0], &p, sizeof (p)) == 0 && !p.error);
	CHECK(fail_worker && window.provenance && window.sync_mutations && !p.value[2]);
	q.op = FSR_OPEN;
	CHECK(fsr_send(pair[0], &q, sizeof (q)) == 0);
	CHECK(handshake(pair[1], "mock", 1, false, &window, NULL) < 0);
	CHECK(fsr_recv(pair[0], &p, sizeof (p)) == 0 && p.error == EAGAIN);
	CHECK(!fail_worker && window.provenance && window.sync_mutations && !p.value[2]);
	close(pair[0]);
	close(pair[1]);

	CHECK(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0);
	CHECK(fsr_send(pair[0], &q, sizeof (q)) == 0);
	CHECK(handshake(pair[1], "mock", 1, false, &window, NULL) == pair[1]);
	CHECK(fsr_recv(pair[0], &p, sizeof (p)) == 0 && !p.error);
	CHECK(!window.provenance && !window.sync_mutations && !p.value[2] && !p.value[3]);
	q.flags = FSR_OPEN_SYNC_MUTATIONS;
	CHECK(fsr_send(pair[0], &q, sizeof (q)) == 0);
	CHECK(handshake(pair[1], "mock", 1, false, &window, NULL) == pair[1]);
	CHECK(fsr_recv(pair[0], &p, sizeof (p)) == 0 && !p.error);
	CHECK(!window.provenance && window.sync_mutations && p.value[3] == q.flags);
	close(pair[0]);
	close(pair[1]);
}

int
main(int argc, char **argv)
{
	if (argc == 2 && strcmp(argv[1], "--export-timeout") == 0) {
		alarm(5);
		(void) export_pool("stalled-suspended", 100 * NSEC_PER_MSEC);
		return (2);
	}
	test_export_watchdog(argv[0]);
	test_handshake_worker();
	test_pool_health();
	test_reclaim_handle(ENOENT, false);
	test_reclaim_handle(ESTALE, false);
	test_reclaim_handle(EIO, true);
	test_disconnect(true, false, 0);
	test_disconnect(false, false, EIO);
	test_disconnect(false, true, ESTALE);
	getattr_error = 0;
	reclaim_error = ENOSPC;
	test_disconnect(false, true, ENOSPC);
	getattr_error = ESTALE;
	reclaim_error = 0;
	alarm(15);
	test_metadata_framing();
	test_write_stream(COMPLETE, false);
	test_write_stream(COMPLETE, true);
	test_write_stream(SHORT, true);
	test_write_stream(ERROR, true);
	test_write_stream(ABORT, true);
	alarm(0);
	return (EXIT_SUCCESS);
}
