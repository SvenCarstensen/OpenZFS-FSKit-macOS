// SPDX-License-Identifier: CDDL-1.0
#ifndef FSKIT_SECURITY_WORKER_H
#define FSKIT_SECURITY_WORKER_H

#include <pthread.h>
#include <stdbool.h>
#include <stddef.h>

struct fskit_security_work {
	bool (*check)(void *);
	void *context;
	pthread_mutex_t lock;
	pthread_cond_t changed;
	bool done;
	bool result;
};

static void *
fskit_security_worker(void *arg)
{
	struct fskit_security_work *work = arg;
	bool result = work->check(work->context);
	pthread_mutex_lock(&work->lock);
	work->result = result;
	work->done = true;
	pthread_cond_signal(&work->changed);
	pthread_mutex_unlock(&work->lock);
	return (NULL);
}

/* Security can block on IPC. Keep the synchronous check off the main thread. */
static bool
fskit_security_run(bool (*check)(void *), void *context)
{
	if (!pthread_main_np())
		return (check(context));

	pthread_attr_t attr;
	if (pthread_attr_init(&attr) != 0)
		return (false);
	/* The wait is a cancellation point and the worker borrows this stack. */
	int cancel_state;
	if (pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &cancel_state) != 0) {
		pthread_attr_destroy(&attr);
		return (false);
	}
	struct fskit_security_work work = {
		.check = check,
		.context = context,
		.lock = PTHREAD_MUTEX_INITIALIZER,
		.changed = PTHREAD_COND_INITIALIZER,
	};
	pthread_t thread;
	int error = pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
	if (!error)
		error = pthread_create(&thread, &attr, fskit_security_worker, &work);
	pthread_attr_destroy(&attr);
	if (!error) {
		/* The worker releases the mutex after its last use of the context
		 * and completion state, so both can remain on the caller's stack. */
		pthread_mutex_lock(&work.lock);
		while (!work.done)
			pthread_cond_wait(&work.changed, &work.lock);
		pthread_mutex_unlock(&work.lock);
	}
	pthread_cond_destroy(&work.changed);
	pthread_mutex_destroy(&work.lock);
	pthread_setcancelstate(cancel_state, NULL);
	return (work.result);
}

#endif /* FSKIT_SECURITY_WORKER_H */
