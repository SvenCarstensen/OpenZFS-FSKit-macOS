# SPDX-License-Identifier: CDDL-1.0
# Supply this file after the configured Makefile, from the build directory.
# Use the existing FSKit volume-test objects and libraries.
CLIENT_CRASH_BUILD ?= .local-build/client-crash
client_crash_fixture = $(CLIENT_CRASH_BUILD)/volume-client
client_crash_objects = $(filter-out tests/fskit/fskit_volume_test-test_volume.$(OBJEXT), \
	$(fskit_volume_test_OBJECTS))

.PHONY: client-crash-lab $(client_crash_fixture)
client-crash-lab: $(client_crash_fixture)

$(client_crash_fixture):
	umask 077 && mkdir -p "$(CLIENT_CRASH_BUILD)"
	$(OBJC) $(DEFS) $(DEFAULT_INCLUDES) $(INCLUDES) \
	    $(fskit_volume_test_CPPFLAGS) $(CPPFLAGS) \
	    $(fskit_volume_test_OBJCFLAGS) $(OBJCFLAGS) \
	    -c "$(srcdir)/tests/fskit/client_crash.m" -o "$(CLIENT_CRASH_BUILD)/client.o"
	$(fskit_volume_test_LINK) $(client_crash_objects) \
	    "$(CLIENT_CRASH_BUILD)/client.o" $(fskit_volume_test_LDADD) $(LIBS)

crash_service = $(CLIENT_CRASH_BUILD)/pool-service
crash_service_objects = $(filter-out cmd/os/macos/zfsd/zfs_fskit_pool-fskit_service.$(OBJEXT), \
	$(zfs_fskit_pool_OBJECTS))

.PHONY: $(crash_service)
client-crash-lab: $(crash_service)

$(crash_service):
	umask 077 && mkdir -p "$(CLIENT_CRASH_BUILD)"
	$(CC) $(DEFS) $(DEFAULT_INCLUDES) $(INCLUDES) \
	    $(zfs_fskit_pool_CPPFLAGS) $(CPPFLAGS) \
	    $(zfs_fskit_pool_CFLAGS) $(CFLAGS) \
	    -c "$(srcdir)/tests/fskit/client_crash_service.c" -o "$(CLIENT_CRASH_BUILD)/service.o"
	$(zfs_fskit_pool_LINK) $(crash_service_objects) \
	    "$(CLIENT_CRASH_BUILD)/service.o" $(zfs_fskit_pool_LDADD) $(LIBS)
