// SPDX-License-Identifier: CDDL-1.0
#pragma once

#import <FSKit/FSKit.h>
#include <errno.h>
#include <os/log.h>
#include <stdatomic.h>
#include <stdint.h>
#include <string.h>

enum xattr_diagnostic_operation {
	XATTR_DIAG_GET,
	XATTR_DIAG_SET,
	XATTR_DIAG_DELETE,
	XATTR_DIAG_LIST,
	XATTR_DIAG_OPERATION_COUNT
};

enum xattr_diagnostic_outcome {
	XATTR_DIAG_SUCCESS,
	XATTR_DIAG_ABSENT,
	XATTR_DIAG_FALLBACK,
	XATTR_DIAG_ERROR,
	XATTR_DIAG_OUTCOME_COUNT
};

enum xattr_diagnostic_attribute {
	XATTR_DIAG_FINDER_INFO,
	XATTR_DIAG_RESOURCE_FORK,
	XATTR_DIAG_MACL,
	XATTR_DIAG_DECMPFS,
	XATTR_DIAG_OTHER,
	XATTR_DIAG_ATTRIBUTE_COUNT
};

typedef struct {
	atomic_uint_fast64_t macl_absent, macl_errors;
	atomic_uint_fast64_t provenance[XATTR_DIAG_LIST][XATTR_DIAG_OUTCOME_COUNT];
	atomic_uint_fast64_t other_enotsup[XATTR_DIAG_OPERATION_COUNT]
	    [XATTR_DIAG_ATTRIBUTE_COUNT][2];
} XattrDiagnostics;

static inline BOOL
fskit_xattr_name_is(NSData *data, const char *name)
{
	size_t length = strlen(name);
	return (data.length == length && memcmp(data.bytes, name, length) == 0);
}

static inline void
xattr_diagnostic_increment(atomic_uint_fast64_t *counter, const char *op,
    const char *attribute, const char *outcome)
{
	uint64_t n = atomic_fetch_add_explicit(counter, 1, memory_order_relaxed) + 1;
	if (n != 0 && (n & (n - 1)) == 0)
		os_log(OS_LOG_DEFAULT, "FSKit xattr progress operation=%{public}s "
		    "attribute=%{public}s outcome=%{public}s count=%{public}llu",
		    op, attribute, outcome, (unsigned long long)n);
}

/* Only fixed strings are sent to the log, including for unexpected names. */
static inline void
record_xattr_event(XattrDiagnostics *diagnostics, const char *operation,
    FSFileName *name, int rc, BOOL legacy)
{
	static const char *const operations[] = { "get", "set", "delete", "list" };
	static const char *const outcomes[] = { "success", "absent", "fallback", "error" };
	static const char *const attributes[] = {
		"finder_info", "resource_fork", "macl", "decmpfs", "other"
	};
	NSData *data = name.data;
	/* Only the fixed key and outcome are logged, never attribute bytes. */
	if (operation && !strcmp(operation, "get") && rc != ENOTSUP &&
	    fskit_xattr_name_is(data, "com.apple.macl")) {
		BOOL missing = rc == ENOATTR;
		xattr_diagnostic_increment(missing ? &diagnostics->macl_absent :
		    &diagnostics->macl_errors, "get", "macl", missing ? "absent" : "error");
		return;
	}
	BOOL provenance = fskit_xattr_name_is(data, "com.apple.provenance");
	if ((!provenance && rc != ENOTSUP) || operation == NULL)
		return;
	unsigned int op = 0;
	while (op < XATTR_DIAG_OPERATION_COUNT && strcmp(operations[op], operation))
		op++;
	if (op == XATTR_DIAG_OPERATION_COUNT)
		return;

	if (provenance && op != XATTR_DIAG_LIST) {
		enum xattr_diagnostic_outcome outcome = XATTR_DIAG_ERROR;
		if (rc == 0)
			outcome = XATTR_DIAG_SUCCESS;
		else if (rc == ENOATTR)
			outcome = XATTR_DIAG_ABSENT;
		else if (rc == ENOTSUP && legacy)
			outcome = XATTR_DIAG_FALLBACK;
		xattr_diagnostic_increment(&diagnostics->provenance[op][outcome],
		    operations[op], "provenance", outcomes[outcome]);
	} else if (rc == ENOTSUP) {
		enum xattr_diagnostic_attribute attribute = XATTR_DIAG_OTHER;
		if (fskit_xattr_name_is(data, "com.apple.FinderInfo"))
			attribute = XATTR_DIAG_FINDER_INFO;
		else if (fskit_xattr_name_is(data, "com.apple.ResourceFork"))
			attribute = XATTR_DIAG_RESOURCE_FORK;
		else if (fskit_xattr_name_is(data, "com.apple.macl"))
			attribute = XATTR_DIAG_MACL;
		else if (fskit_xattr_name_is(data, "com.apple.decmpfs"))
			attribute = XATTR_DIAG_DECMPFS;
		xattr_diagnostic_increment(&diagnostics->other_enotsup[op][attribute][!!legacy],
		    operations[op], attributes[attribute], legacy ? "fallback" : "enotsup");
	}
}

/* Report once, after the volume drains its operations. */
static inline void
report_xattr_summary(const XattrDiagnostics *diagnostics)
{
	unsigned long long operations[XATTR_DIAG_LIST] = {0};
	unsigned long long outcomes[XATTR_DIAG_OUTCOME_COUNT] = {0};
	unsigned long long other = 0;
	for (unsigned int op = 0; op < XATTR_DIAG_LIST; op++) {
		for (unsigned int result = 0; result < XATTR_DIAG_OUTCOME_COUNT; result++) {
			uint64_t n = atomic_load_explicit(&diagnostics->provenance[op][result],
			    memory_order_relaxed);
			operations[op] += n;
			outcomes[result] += n;
		}
	}
	for (unsigned int op = 0; op < XATTR_DIAG_OPERATION_COUNT; op++) {
		for (unsigned int attr = 0; attr < XATTR_DIAG_ATTRIBUTE_COUNT; attr++) {
			other += atomic_load_explicit(&diagnostics->other_enotsup[op][attr][0],
			    memory_order_relaxed);
			other += atomic_load_explicit(&diagnostics->other_enotsup[op][attr][1],
			    memory_order_relaxed);
		}
	}
	unsigned long long maclMissing = atomic_load_explicit(
	    &diagnostics->macl_absent, memory_order_relaxed);
	unsigned long long maclFallback = atomic_load_explicit(
	    &diagnostics->other_enotsup[XATTR_DIAG_GET][XATTR_DIAG_MACL][1],
	    memory_order_relaxed);
	unsigned long long maclErrors = atomic_load_explicit(
	    &diagnostics->macl_errors, memory_order_relaxed) +
	    atomic_load_explicit(
	    &diagnostics->other_enotsup[XATTR_DIAG_GET][XATTR_DIAG_MACL][0],
	    memory_order_relaxed);
	os_log(OS_LOG_DEFAULT, "FSKit xattr summary provenance_get=%{public}llu "
	    "provenance_set=%{public}llu provenance_delete=%{public}llu "
	    "provenance_success=%{public}llu provenance_absent=%{public}llu "
	    "provenance_fallback=%{public}llu provenance_errors=%{public}llu "
	    "other_enotsup=%{public}llu macl_get_absent=%{public}llu "
	    "macl_get_fallback=%{public}llu macl_get_errors=%{public}llu",
	    operations[XATTR_DIAG_GET],
	    operations[XATTR_DIAG_SET], operations[XATTR_DIAG_DELETE],
	    outcomes[XATTR_DIAG_SUCCESS], outcomes[XATTR_DIAG_ABSENT],
	    outcomes[XATTR_DIAG_FALLBACK], outcomes[XATTR_DIAG_ERROR], other,
	    maclMissing, maclFallback, maclErrors);
}
