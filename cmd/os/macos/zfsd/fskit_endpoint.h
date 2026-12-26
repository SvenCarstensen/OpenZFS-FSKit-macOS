// SPDX-License-Identifier: CDDL-1.0
#ifndef FSKIT_ENDPOINT_H
#define	FSKIT_ENDPOINT_H

#include <stdbool.h>
#include <sys/types.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>

enum fskit_endpoint_mode {
	FSKIT_ENDPOINT_SERVE,
	FSKIT_ENDPOINT_CHECK,
	FSKIT_ENDPOINT_HOLD
};

#define	FSKIT_ENDPOINT_INITIALIZER \
	{ .group = -1, .directory = -1, .listener = -1 }

typedef struct fskit_endpoint {
	int group;
	int directory;
	int listener;
	struct sockaddr_un address;
	char path[sizeof (((struct sockaddr_un *)0)->sun_path)];
	char name[sizeof (((struct sockaddr_un *)0)->sun_path)];
	struct stat bound;
	bool published;
} fskit_endpoint_t;

int fskit_endpoint_open(fskit_endpoint_t *, const struct sockaddr_un *, bool,
    enum fskit_endpoint_mode);
int fskit_endpoint_listen(fskit_endpoint_t *);
void fskit_endpoint_stop(fskit_endpoint_t *);
void fskit_endpoint_close(fskit_endpoint_t *);

#endif
