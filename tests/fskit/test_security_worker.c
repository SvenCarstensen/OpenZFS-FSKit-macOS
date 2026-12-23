/* SPDX-License-Identifier: CDDL-1.0 */

#include <errno.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#define	REQUIRE(condition) do { \
	if (!(condition)) { \
		fprintf(stderr, "%s:%d %s\n", __FILE__, __LINE__, #condition); \
		exit(1); \
	} \
} while (0)

static _Thread_local bool fail_thread_creation;

static int
test_pthread_create(pthread_t *thread, const pthread_attr_t *attr,
    void *(*start)(void *), void *context)
{
	if (fail_thread_creation) {
		fail_thread_creation = false;
		return (EAGAIN);
	}
	return (pthread_create(thread, attr, start, context));
}

/* Inject a start failure only in the worker implementation. */
#define	pthread_create test_pthread_create
#include "fskit_security_worker.h"
#undef pthread_create

enum { CONCURRENT_CALLERS = 4 };

typedef struct check_gate {
	pthread_mutex_t lock;
	pthread_cond_t ready;
	unsigned int arrived;
} check_gate_t;

typedef struct check_context {
	check_gate_t *gate;
	pthread_t caller;
	bool caller_is_main;
	bool result;
	bool complete;
	unsigned int calls;
} check_context_t;

static void
wait_for_checks(check_gate_t *gate)
{
	REQUIRE(pthread_mutex_lock(&gate->lock) == 0);
	gate->arrived++;
	if (gate->arrived == CONCURRENT_CALLERS)
		REQUIRE(pthread_cond_broadcast(&gate->ready) == 0);
	while (gate->arrived < CONCURRENT_CALLERS)
		REQUIRE(pthread_cond_wait(&gate->ready, &gate->lock) == 0);
	REQUIRE(pthread_mutex_unlock(&gate->lock) == 0);
}

static bool
record_check(void *arg)
{
	check_context_t *check = arg;
	bool on_caller = pthread_equal(pthread_self(), check->caller) != 0;

	REQUIRE(pthread_main_np() == 0);
	REQUIRE(on_caller == !check->caller_is_main);
	REQUIRE(++check->calls == 1);
	if (check->gate != NULL)
		wait_for_checks(check->gate);
	check->complete = true;
	return (check->result);
}

static void *
run_check(void *arg)
{
	check_context_t *check = arg;

	check->caller = pthread_self();
	check->caller_is_main = pthread_main_np() != 0;
	REQUIRE(fskit_security_run(record_check, check) == check->result);
	REQUIRE(check->complete);
	REQUIRE(check->calls == 1);
	return (NULL);
}

static void
test_start_failure(void)
{
	check_context_t check = { .caller = pthread_self(),
	    .caller_is_main = true, .result = true };

	fail_thread_creation = true;
	REQUIRE(!fskit_security_run(record_check, &check));
	REQUIRE(!fail_thread_creation);
	REQUIRE(!check.complete);
	REQUIRE(check.calls == 0);
}

static void
test_concurrent_calls(void)
{
	check_gate_t gate = { .lock = PTHREAD_MUTEX_INITIALIZER,
	    .ready = PTHREAD_COND_INITIALIZER };
	check_context_t checks[CONCURRENT_CALLERS] = { 0 };
	pthread_t threads[CONCURRENT_CALLERS - 1];

	for (unsigned int i = 0; i < CONCURRENT_CALLERS; i++) {
		checks[i].gate = &gate;
		checks[i].result = (i % 2 == 0);
	}
	for (unsigned int i = 0; i < CONCURRENT_CALLERS - 1; i++)
		REQUIRE(pthread_create(&threads[i], NULL, run_check,
		    &checks[i + 1]) == 0);
	(void) run_check(&checks[0]);
	for (unsigned int i = 0; i < CONCURRENT_CALLERS - 1; i++)
		REQUIRE(pthread_join(threads[i], NULL) == 0);
	REQUIRE(pthread_cond_destroy(&gate.ready) == 0);
	REQUIRE(pthread_mutex_destroy(&gate.lock) == 0);
}

int
main(void)
{
	check_context_t allowed = { .result = true };
	check_context_t denied = { .result = false };

	/* Bound the fixture if a worker fails to reach the concurrent gate. */
	(void) alarm(10);
	REQUIRE(pthread_main_np() != 0);
	(void) run_check(&allowed);
	(void) run_check(&denied);
	test_start_failure();
	test_concurrent_calls();
	(void) alarm(0);
	puts("FSKit security worker tests passed");
	return (0);
}
