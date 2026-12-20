// SPDX-License-Identifier: CDDL-1.0
/* Standalone test. Link with fskit_disks.c and the broker's system frameworks.
 * Use -fblocks. Run from a writable directory as an ordinary user. */
#include <assert.h>
#include <membership.h>

#define main broker_main
#define fskit_disk_resolve fixture_resolve
#define fskit_disk_check fixture_check
#include "../../cmd/os/macos/zfsd/fskit_broker.c"
#undef fskit_disk_check
#undef fskit_disk_resolve
#undef main

static char fixture_paths[FSKIT_DISKS][64];
static bool media_changed;
static dev_t denied_device;

static void
check_acl(int fd)
{
	assert(boot_acl_safe(fd));
	acl_t acl = acl_init(1);
	acl_entry_t entry;
	acl_permset_t permissions;
	uuid_t owner;
	assert(acl && acl_create_entry(&acl, &entry) == 0);
	assert(mbr_uid_to_uuid(getuid(), owner) == 0);
	assert(acl_set_tag_type(entry, ACL_EXTENDED_ALLOW) == 0);
	assert(acl_set_qualifier(entry, owner) == 0);
	assert(acl_get_permset(entry, &permissions) == 0);
	assert(acl_add_perm(permissions, ACL_READ_DATA) == 0);
	assert(acl_set_fd_np(fd, acl, ACL_TYPE_EXTENDED) == 0);
	assert(boot_acl_safe(fd));
	assert(acl_add_perm(permissions, ACL_WRITE_DATA) == 0);
	assert(acl_set_fd_np(fd, acl, ACL_TYPE_EXTENDED) == 0);
	assert(!boot_acl_safe(fd));
	acl_free(acl);
}

int
fixture_resolve(char *const *refs, bool image, bool opened, bool readonly,
    const uuid_t absent, fskit_disk_t *disks)
{
	(void) refs;
	(void) readonly;
	assert(!image && !absent);
	for (int i = 0; i < FSKIT_DISKS; i++) {
		memset(&disks[i], 0, sizeof (disks[i]));
		strlcpy(disks[i].path, fixture_paths[i], sizeof (disks[i].path));
		disks[i].partition = i + 1;
		disks[i].parent = 10 + i;
		disks[i].device = 100 + i;
	}
	if (opened && media_changed)
		disks[2].partition += 10;
	return (0);
}

int
fixture_check(const fskit_disk_t *disk, int fd, bool readonly)
{
	int flags = fcntl(fd, F_GETFL);
	assert(flags >= 0);
	assert((flags & O_ACCMODE) == (readonly ? O_RDONLY : O_RDWR));
	assert(fcntl(fd, F_GETFD) & FD_CLOEXEC);
	assert(flock(fd, LOCK_EX | LOCK_NB) == 0);
	return (disk->device == denied_device ? EBUSY : 0);
}

static void
check_sender(xpc_connection_t peer, xpc_object_t message)
{
	assert(xpc_connection_get_euid(peer) == geteuid());
	SecCodeRef code = NULL;
	assert(SecCodeCreateWithXPCMessage(message, kSecCSDefaultFlags,
	    &code) == errSecSuccess);
	CFRelease(code);
}

static void
check_reply(const boot_pool_t *pool, xpc_object_t request, int expected)
{
	xpc_connection_t listener = xpc_connection_create(NULL, NULL);
	xpc_connection_set_event_handler(listener, ^(xpc_object_t event) {
		if (xpc_get_type(event) != XPC_TYPE_CONNECTION)
			return;
		xpc_connection_t peer = (xpc_connection_t)event;
		xpc_connection_set_event_handler(peer, ^(xpc_object_t incoming) {
			if (xpc_get_type(incoming) == XPC_TYPE_DICTIONARY) {
				check_sender(peer, incoming);
				boot_reply(peer, incoming, pool);
			}
		});
		xpc_connection_activate(peer);
	});
	xpc_connection_activate(listener);
	xpc_endpoint_t endpoint = xpc_endpoint_create(listener);
	xpc_connection_t client = xpc_connection_create_from_endpoint(endpoint);
	xpc_connection_set_event_handler(client, ^(xpc_object_t event) {
		(void) event;
	});
	xpc_connection_activate(client);
	dispatch_semaphore_t received = dispatch_semaphore_create(0);
	xpc_connection_send_message_with_reply(client, request, NULL,
	    ^(xpc_object_t reply) {
		assert(xpc_get_type(reply) == XPC_TYPE_DICTIONARY);
		check_sender(client, reply);
		assert(xpc_dictionary_get_int64(reply, "error") == expected);
		assert(xpc_dictionary_get_count(reply) ==
		    (expected ? 1 : FSKIT_DISKS + 1));
		for (int i = 0; i < FSKIT_DISKS; i++) {
			int fd = xpc_dictionary_dup_fd(reply, disk_keys[i]);
			assert(expected ? fd == -1 : fd > STDERR_FILENO);
			if (fd >= 0)
				close(fd);
		}
		dispatch_semaphore_signal(received);
	});
	assert(dispatch_semaphore_wait(received,
	    dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0);
	dispatch_release(received);
	xpc_connection_cancel(client);
	xpc_release(client);
	xpc_release(endpoint);
	xpc_connection_cancel(listener);
	xpc_release(listener);
}

int
main(void)
{
	assert(getuid() && geteuid());
	assert(boot_protected_node("/", true));
	assert(boot_protected_node("/Library", true));
	assert(boot_uid("501") == 501 && !boot_uid("0") && !boot_uid("+501"));
	assert(!boot_uid("99999999999999999999999999"));
	char *args[] = {"test", "18446744073709551615",
	    "11111111-1111-1111-1111-111111111111",
	    "22222222-2222-2222-2222-222222222222",
	    "33333333-3333-3333-3333-333333333333",
	    "44444444-4444-4444-4444-444444444444"};
	boot_pool_t pool;
	assert(boot_parse_pool(args, &pool));
	char *fourth = args[5];
	args[5] = "-";
	assert(!boot_parse_pool(args, &pool));
	args[5] = args[2];
	assert(!boot_parse_pool(args, &pool));
	args[5] = fourth;
	assert(boot_parse_pool(args, &pool));

	xpc_object_t request = xpc_dictionary_create_empty();
	xpc_dictionary_set_string(request, "pool", pool.name);
	xpc_dictionary_set_string(request, "guid", pool.guid);
	for (int i = 0; i < FSKIT_DISKS; i++) {
		xpc_dictionary_set_string(request, disk_keys[i], pool.refs[i]);
		snprintf(fixture_paths[i], sizeof (fixture_paths[i]),
		    "member%d.XXXXXX", i);
		int fd = mkstemp(fixture_paths[i]);
		assert(fd >= 0);
		assert(!boot_protected_node(fixture_paths[i], false));
		check_acl(fd);
		close(fd);
	}
	xpc_dictionary_set_string(request, "operation", "serve");
	check_reply(&pool, request, 0);
	xpc_dictionary_set_string(request, "operation", "status");
	check_reply(&pool, request, 0);
	xpc_dictionary_set_string(request, "operation", "scrub");
	check_reply(&pool, request, EINVAL);
	xpc_dictionary_set_string(request, "operation", "serve");
	xpc_dictionary_set_string(request, "guid", "123");
	check_reply(&pool, request, EINVAL);
	xpc_dictionary_set_string(request, "guid", pool.guid);
	xpc_dictionary_set_string(request, disk_keys[1], pool.refs[2]);
	check_reply(&pool, request, EINVAL);
	xpc_dictionary_set_string(request, disk_keys[1], pool.refs[1]);
	xpc_dictionary_set_string(request, "unexpected", "field");
	check_reply(&pool, request, EINVAL);
	xpc_dictionary_set_value(request, "unexpected", NULL);
	media_changed = true;
	check_reply(&pool, request, ENODEV);
	media_changed = false;
	denied_device = 102;
	check_reply(&pool, request, EBUSY);
	denied_device = 0;
	check_reply(&pool, request, 0);
	xpc_release(request);
	for (int i = 0; i < FSKIT_DISKS; i++)
		assert(unlink(fixture_paths[i]) == 0);
	puts("boot broker synthetic cases passed");
	return (0);
}
