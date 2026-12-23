# SPDX-License-Identifier: CDDL-1.0
# Supply this file after the configured Makefile, from the build directory.
# Build the regular FSKit lab binaries and libraries before using this target.
POWERCUT_BUILD ?= .local-build/powercut
powercut_source = $(srcdir)/tests/fskit/powercut_cache.c
powercut_kernel = $(POWERCUT_BUILD)/kernel.lo
powercut_cache = $(POWERCUT_BUILD)/cache.o
powercut_pool = $(POWERCUT_BUILD)/zfs-fskit-pool
powercut_layout = $(POWERCUT_BUILD)/rpc-layout

.PHONY: powercut-lab $(powercut_pool)
powercut-lab: $(powercut_pool)

# Explicitly rebuild only private outputs and link against already-built inputs.
$(powercut_pool):
	umask 077 && mkdir -p "$(POWERCUT_BUILD)"
	$(LIBTOOL) --tag=CC $(AM_V_lt) $(AM_LIBTOOLFLAGS) $(LIBTOOLFLAGS) \
	    --mode=compile $(CC) $(DEFS) $(DEFAULT_INCLUDES) $(INCLUDES) \
	    $(libzpool_la_CPPFLAGS) $(CPPFLAGS) $(libzpool_la_CFLAGS) $(CFLAGS) \
	    -Dpread=powercut_pread -Dpwrite=powercut_pwrite -Dfsync=powercut_fsync \
	    -c "$(srcdir)/lib/libzpool/kernel.c" -o "$(powercut_kernel)"
	$(CC) $(CFLAGS) -Wall -Wextra -Werror -c "$(powercut_source)" -o "$(powercut_cache)"
	$(CC) $(CFLAGS) -Wall -Wextra -Werror -DPOWERCUT_RPC_LAYOUT \
	    "$(powercut_source)" -o "$(powercut_layout)"
	$(zfs_fskit_pool_LINK) $(zfs_fskit_pool_OBJECTS) \
	    "$(powercut_kernel)" "$(powercut_cache)" $(zfs_fskit_pool_LDADD) $(LIBS)
