// SPDX-License-Identifier: CDDL-1.0

#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#ifndef FIXTURE_BUILD
#define FIXTURE_BUILD 1
#endif

int
main(int argc, char **argv)
{
	if (argc == 3 && !strcmp(argv[1], "endpoint-idle") &&
	    !strcmp(argv[2], "--hold")) {
		puts("idle");
		if (fflush(stdout) != 0)
			return (1);
		return (getchar() == EOF ? 0 : 1);
	}
	if (argc != 2)
		return (2);
	if (!strcmp(argv[1], "ignore"))
		signal(SIGTERM, SIG_IGN);
	if (!strcmp(argv[1], "active") && open("/dev/zero", O_RDONLY) < 0)
		return (1);
	printf("ready%d\n", FIXTURE_BUILD);
	if (fflush(stdout) != 0)
		return (1);
	for (;;)
		pause();
}
