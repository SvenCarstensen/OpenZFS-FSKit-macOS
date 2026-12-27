// SPDX-License-Identifier: CDDL-1.0
#pragma once

#include <stdbool.h>
#include <string.h>

#define FSKIT_RUNTIME_PROBE_PREFIX "openzfs_runtime_"
#define FSKIT_RUNTIME_PROBE_QUERY "openzfs-runtime=1"

static inline bool
fskit_runtime_probe_name(const char *name)
{
	const size_t prefix = sizeof (FSKIT_RUNTIME_PROBE_PREFIX) - 1;
	return (name != NULL && !strncmp(name, FSKIT_RUNTIME_PROBE_PREFIX, prefix) &&
	    strlen(name + prefix) == 32 &&
	    strspn(name + prefix, "0123456789abcdef") == 32);
}
