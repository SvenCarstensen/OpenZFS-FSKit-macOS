// SPDX-License-Identifier: CDDL-1.0
#include <err.h>

/* Exercise the service protocol with socketpairs and a gated write backend. */
int fskit_service_main(int, char **);
#define main fskit_service_main
#define zfs_fskit_write mock_write
#include "../../cmd/os/macos/zfsd/fskit_service.c"
#undef zfs_fskit_write
#undef main

#define CHECK(expr) do { \
	if (!(expr)) \
		errx(EXIT_FAILURE, "line %d: %s", __LINE__, #expr); \
} while (0)

enum { OBJECT = 42, OFFSET = 17, TAIL = 19, PARTIAL = 7 };
enum test_mode { COMPLETE, SHORT, ERROR, ABORT };
static const size_t stream_calls[] = {
	[COMPLETE] = 3, [SHORT] = 1, [ERROR] = 2, [ABORT] = 1
};

static struct {
	pthread_mutex_t lock;
	pthread_cond_t changed;
	enum test_mode mode;
	size_t calls;
	bool allow_first, allow_last;
} backend = { .lock = PTHREAD_MUTEX_INITIALIZER,
    .changed = PTHREAD_COND_INITIALIZER };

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
test_write_stream(enum test_mode mode)
{
	const size_t length = 2 * FSR_MAX_WRITE + TAIL;
	const size_t slot_size = WRITE_STREAM_BUFFERS * FSR_MAX_WRITE;
	struct service_fixture fixture = {
		.window = { .lock = PTHREAD_MUTEX_INITIALIZER,
		    .changed = PTHREAD_COND_INITIALIZER },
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
	backend.calls = 0;
	backend.allow_first = backend.allow_last = false;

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
		check_reply(peer, mode == ERROR ? EIO : 0, count);
		check_reply(peer, 0, 1);
	}

	CHECK(pthread_join(thread, NULL) == 0);
	CHECK(fixture.error == (mode == ABORT ? ECONNRESET : 0));
	CHECK(backend.calls == stream_calls[mode] + (mode != ABORT));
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

int
main(void)
{
	alarm(15);
	test_write_stream(COMPLETE);
	test_write_stream(SHORT);
	test_write_stream(ERROR);
	test_write_stream(ABORT);
	alarm(0);
	return (EXIT_SUCCESS);
}
