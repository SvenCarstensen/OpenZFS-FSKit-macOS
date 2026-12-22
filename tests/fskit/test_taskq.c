/* SPDX-License-Identifier: CDDL-1.0 */

#include <assert.h>
#include <dispatch/dispatch.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysmacros.h>
#include <sys/taskq.h>
#include <unistd.h>

enum {
	WORKERS = 4,
	JOBS = 256,
	SMOKE_ITERATIONS = 1024,
	WRAP_ITERATIONS = (1U << 24) + 1024
};

typedef struct completion {
	taskq_t *queue;
	dispatch_semaphore_t signal;
	unsigned int count;
} completion_t;

static void
count_task(void *arg)
{
	completion_t *completion = arg;

	VERIFY3P(taskq_of_curthread(), ==, completion->queue);
	completion->count++;
	if (completion->signal != NULL)
		(void) dispatch_semaphore_signal(completion->signal);
}

static boolean_t
queue_idle(taskq_t *queue)
{
	mutex_enter(&queue->tq_lock);
	boolean_t idle = queue->tq_active == 0 &&
	    queue->tq_task.tqent_next == &queue->tq_task;
	VERIFY3S(queue->tq_dispatch_pending, >=, 0);
	VERIFY3S(queue->tq_dispatch_pending, <=, queue->tq_dispatch_waiters);
	if (idle)
		VERIFY3S(queue->tq_dispatch_waiters, ==, queue->tq_nthreads);
	idle = idle && queue->tq_dispatch_pending == 0;
	mutex_exit(&queue->tq_lock);
	return (idle);
}

typedef struct gate {
	kmutex_t lock;
	kcondvar_t changed;
	unsigned int started;
	boolean_t released;
} gate_t;

static void
hold_worker(void *arg)
{
	gate_t *gate = arg;

	mutex_enter(&gate->lock);
	gate->started++;
	cv_broadcast(&gate->changed);
	while (!gate->released)
		cv_wait(&gate->changed, &gate->lock);
	mutex_exit(&gate->lock);
}

static void
hold_all_workers(taskq_t *queue, gate_t *gate)
{
	mutex_init(&gate->lock, NULL, MUTEX_DEFAULT, NULL);
	cv_init(&gate->changed, NULL, CV_DEFAULT, NULL);

	/* All idle workers must wake even while each dispatched job blocks. */
	for (unsigned int i = 0; i < WORKERS; i++) {
		VERIFY3U(taskq_dispatch(queue, hold_worker, gate, TQ_SLEEP),
		    !=, TASKQID_INVALID);
	}
	mutex_enter(&gate->lock);
	while (gate->started != WORKERS)
		cv_wait(&gate->changed, &gate->lock);
	mutex_exit(&gate->lock);
}

static void
release_workers(gate_t *gate)
{
	mutex_enter(&gate->lock);
	gate->released = B_TRUE;
	cv_broadcast(&gate->changed);
	mutex_exit(&gate->lock);
}

static void
test_idle_dispatch(boolean_t stress)
{
	unsigned int iterations = stress ? WRAP_ITERATIONS : SMOKE_ITERATIONS;
	int workers = stress ? WORKERS : 1;
	taskq_t *queue = taskq_create("fskit_idle", workers, minclsyspri,
	    workers, workers, TASKQ_PREPOPULATE);
	completion_t completion = { .queue = queue };
	taskq_ent_t entry;

	taskq_init_ent(&entry);
	if (stress) {
		completion.signal = dispatch_semaphore_create(0);
		VERIFY3P(completion.signal, !=, NULL);
	}

	taskq_wait(queue);
	VERIFY(queue_idle(queue));
	for (unsigned int i = 0; i < iterations; i++) {
		if (i % 2 == 0) {
			VERIFY3U(taskq_dispatch(queue, count_task, &completion,
			    TQ_SLEEP), !=, TASKQID_INVALID);
		} else {
			taskq_dispatch_ent(queue, count_task, &completion,
			    TQ_SLEEP, &entry);
		}

		/*
		 * Stress the worker's dispatch wait across the Darwin
		 * generation wrap. Synchronize on a separate semaphore to
		 * keep the taskq completion condition out of this loop.
		 */
		if (stress) {
			VERIFY0(dispatch_semaphore_wait(completion.signal,
			    DISPATCH_TIME_FOREVER));
			while (!queue_idle(queue))
				sched_yield();
		} else {
			taskq_wait(queue);
			VERIFY(queue_idle(queue));
		}
		VERIFY3U(completion.count, ==, i + 1);
		VERIFY(taskq_empty_ent(&entry));
	}
	if (stress) {
		gate_t gate = { 0 };

		/* Check every worker again after the full wrap workload. */
		hold_all_workers(queue, &gate);
		release_workers(&gate);
		taskq_wait(queue);
		cv_destroy(&gate.changed);
		mutex_destroy(&gate.lock);
		dispatch_release(completion.signal);
	}
	taskq_destroy(queue);
	if (stress)
		printf("%u idle dispatches passed\n", iterations);
}

typedef struct job {
	taskq_ent_t entry;
	atomic_uint runs;
} job_t;

typedef struct producer {
	taskq_t *queue;
	job_t *jobs;
	unsigned int start;
	unsigned int end;
} producer_t;

static void
run_job(void *arg)
{
	job_t *job = arg;

	VERIFY0(atomic_fetch_add_explicit(&job->runs, 1, memory_order_relaxed));
}

static void *
enqueue_jobs(void *arg)
{
	const producer_t *producer = arg;

	for (unsigned int i = producer->start; i < producer->end; i++) {
		job_t *job = &producer->jobs[i];

		if (i % 2 == 0) {
			VERIFY3U(taskq_dispatch(producer->queue, run_job, job,
			    TQ_SLEEP), !=, TASKQID_INVALID);
		} else {
			taskq_dispatch_ent(producer->queue, run_job, job,
			    TQ_FRONT, &job->entry);
		}
	}
	return (NULL);
}

static void
test_parallel_dispatch(void)
{
	taskq_t *queue = taskq_create("fskit_parallel", WORKERS, minclsyspri,
	    WORKERS, WORKERS + JOBS, TASKQ_PREPOPULATE);
	job_t jobs[JOBS];
	gate_t gate = { 0 };
	producer_t producers[] = {
		{ queue, jobs, 0, JOBS / 2 },
		{ queue, jobs, JOBS / 2, JOBS }
	};
	pthread_t threads[sizeof (producers) / sizeof (producers[0])];

	taskq_wait(queue);
	VERIFY(queue_idle(queue));
	hold_all_workers(queue, &gate);

	for (unsigned int i = 0; i < JOBS; i++) {
		taskq_init_ent(&jobs[i].entry);
		atomic_init(&jobs[i].runs, 0);
	}
	for (unsigned int i = 0; i < ARRAY_SIZE(producers); i++) {
		VERIFY0(pthread_create(&threads[i], NULL, enqueue_jobs,
		    &producers[i]));
	}
	for (unsigned int i = 0; i < ARRAY_SIZE(producers); i++)
		VERIFY0(pthread_join(threads[i], NULL));

	/* Enqueuing work while every worker is active must reserve no wakes. */
	mutex_enter(&queue->tq_lock);
	VERIFY3S(queue->tq_active, ==, WORKERS);
	VERIFY0(queue->tq_dispatch_waiters);
	VERIFY0(queue->tq_dispatch_pending);
	mutex_exit(&queue->tq_lock);

	release_workers(&gate);

	/* Destruction drains submitted work and wakes idle workers. */
	taskq_destroy(queue);
	for (unsigned int i = 0; i < JOBS; i++) {
		VERIFY3U(atomic_load_explicit(&jobs[i].runs,
		    memory_order_relaxed), ==, 1);
		VERIFY(taskq_empty_ent(&jobs[i].entry));
	}
	cv_destroy(&gate.changed);
	mutex_destroy(&gate.lock);
}

int
main(int argc, char **argv)
{
	if (argc == 2 && strcmp(argv[1], "--stress") == 0) {
		alarm(1200);
		test_idle_dispatch(B_TRUE);
	} else if (argc == 1) {
		alarm(30);
		test_idle_dispatch(B_FALSE);
		test_parallel_dispatch();
		puts("FSKit taskq tests passed");
	} else {
		fprintf(stderr, "Usage: %s [--stress]\n", argv[0]);
		return (EXIT_FAILURE);
	}

	alarm(0);
	return (EXIT_SUCCESS);
}
