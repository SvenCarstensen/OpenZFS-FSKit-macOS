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
static bool media_unavailable;
static bool media_changed;
static dev_t denied_device;
static bool media_resolution_forbidden;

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
	(void) readonly;
	assert(!media_resolution_forbidden);
	assert(!image && !absent);
	if (media_unavailable)
		return (ENOENT);
	int members = fskit_disk_member_count(refs);
	assert(members);
	for (int i = 0; i < FSKIT_DISKS; i++) {
		memset(&disks[i], 0, sizeof (disks[i]));
		disks[i].fd = -1;
		disks[i].unused = i >= members;
		if (disks[i].unused)
			continue;
		strlcpy(disks[i].path, fixture_paths[i], sizeof (disks[i].path));
		disks[i].partition = i + 1;
		disks[i].parent = 10 + i;
		disks[i].device = 100 + i;
	}
	if (opened && media_changed)
		disks[members - 1].partition += 10;
	return (0);
}

int
fixture_check(const fskit_disk_t *disk, int fd, bool readonly)
{
	assert(!disk->unused);
	int flags = fcntl(fd, F_GETFL);
	assert(flags >= 0);
	assert((flags & O_ACCMODE) == (readonly ? O_RDONLY : O_RDWR));
	assert(fcntl(fd, F_GETFD) & FD_CLOEXEC);
	assert(flock(fd, LOCK_EX | LOCK_NB) == 0);
	return (disk->device == denied_device ? EBUSY : 0);
}

static bool
check_sender(void *context)
{
	assert(!pthread_main_np());
	xpc_object_t message = context;
	SecCodeRef code = NULL;
	bool found = SecCodeCreateWithXPCMessage(message, kSecCSDefaultFlags,
	    &code) == errSecSuccess && code != NULL;
	if (code)
		CFRelease(code);
	return (found);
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
				assert(xpc_connection_get_euid(peer) == geteuid());
				assert(check_sender(incoming));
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
	dispatch_queue_t reply_queue = dispatch_queue_create(
	    "fskit.test.boot-reply", DISPATCH_QUEUE_SERIAL);
	dispatch_semaphore_t received = dispatch_semaphore_create(0);
	assert(reply_queue && received);
	__block xpc_object_t reply = NULL;
	xpc_connection_send_message_with_reply(client, request, reply_queue,
	    ^(xpc_object_t result) {
		reply = xpc_retain(result);
		dispatch_semaphore_signal(received);
	});
	assert(pthread_main_np());
	assert(dispatch_semaphore_wait(received,
	    dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0);
	/* Finish the callback before checking the retained reply on a worker. */
	dispatch_sync(reply_queue, ^{});
	dispatch_release(received);
	dispatch_release(reply_queue);
	assert(xpc_get_type(reply) == XPC_TYPE_DICTIONARY);
	assert(xpc_connection_get_euid(client) == geteuid());
	assert(fskit_security_run(check_sender, reply));
	assert(xpc_dictionary_get_int64(reply, "error") == expected);
	assert(xpc_dictionary_get_count(reply) ==
	    (size_t)(expected ? 1 : pool->members + 1));
	int fds[FSKIT_DISKS];
	if (!expected)
		assert(boot_reply_descriptors(reply, pool, fds) == 0);
	for (int i = 0; i < FSKIT_DISKS; i++) {
		if (expected || i >= pool->members)
			assert(!xpc_dictionary_get_value(reply, disk_keys[i]));
		if (!expected && i < pool->members) {
			assert(fds[i] > STDERR_FILENO);
			assert(fcntl(fds[i], F_GETFD) & FD_CLOEXEC);
			bool readonly = boot_string_is(request, "operation", "status");
			assert((fcntl(fds[i], F_GETFL) & O_ACCMODE) ==
			    (readonly ? O_RDONLY : O_RDWR));
			unsigned char slot;
			assert(pread(fds[i], &slot, 1, 0) == 1 && slot == i);
			close(fds[i]);
		} else if (!expected) {
			assert(fds[i] == -1);
		}
	}
	xpc_release(reply);
	xpc_connection_cancel(client);
	xpc_release(client);
	xpc_release(endpoint);
	xpc_connection_cancel(listener);
	xpc_release(listener);
}

static void
check_bad_descriptors(const boot_pool_t *pool)
{
	assert(pool->members == 2);
	int fd = open(fixture_paths[0], O_RDONLY | O_CLOEXEC);
	assert(fd > STDERR_FILENO);
	xpc_object_t reply = xpc_dictionary_create_empty();
	xpc_dictionary_set_int64(reply, "error", 0);
	xpc_dictionary_set_fd(reply, disk_keys[0], fd);
	xpc_dictionary_set_fd(reply, disk_keys[1], fd);
	xpc_dictionary_set_fd(reply, disk_keys[2], fd);
	int fds[FSKIT_DISKS];
	assert(boot_reply_descriptors(reply, pool, fds) == EINVAL);
	xpc_dictionary_set_value(reply, disk_keys[1], NULL);
	assert(boot_reply_descriptors(reply, pool, fds) == EINVAL);
	xpc_dictionary_set_value(reply, disk_keys[2], NULL);
	xpc_dictionary_set_string(reply, disk_keys[1], ".");
	assert(boot_reply_descriptors(reply, pool, fds) == EBADF);
	for (int i = 0; i < FSKIT_DISKS; i++)
		assert(fds[i] == -1);
	xpc_release(reply);
	close(fd);
}

static void
check_create_syntax(void)
{
	const struct {
		const char *operation;
		const char *layout;
		int minimum_members;
	} cases[] = {
		{"create", "raidz1", 4},
		{"create-mirror", "mirror", 2},
		{"create-raidz1", "raidz1", 2},
		{"create-raidz2", "raidz2", 3},
		{"create-raidz3", "raidz3", 4},
	};
	for (size_t i = 0; i < sizeof (cases) / sizeof (cases[0]); i++) {
		const fskit_disk_create_t *create =
		    fskit_disk_create_request(cases[i].operation, false);
		assert(create && !strcmp(create->layout, cases[i].layout));
		assert(create->minimum_members == cases[i].minimum_members);
		assert(!fskit_disk_create_request(create->operation, true));
		assert(!fskit_disk_create_request(create->confirmed_operation, false));
		assert(fskit_disk_create_request(create->confirmed_operation, true) ==
		    create);
	}
	assert(!fskit_disk_create_request("create-raidz4", false));
	assert(!fskit_disk_create_request("create-MIRROR", false));
	assert(!fskit_disk_create_request("create-raidz-confirmed", true));
}

static void
check_rename_syntax(void)
{
	uint64_t guid = 0;
	assert(fskit_disk_parse_rename("test", "18446744073709551615",
	    "new_pool-1.0", &guid) == 0 && guid == UINT64_MAX);
	const char *const bad_guids[] = {"", "0", "-1", "+1",
	    "18446744073709551616", "1x"};
	for (size_t i = 0; i < sizeof (bad_guids) / sizeof (bad_guids[0]); i++)
		assert(fskit_disk_parse_rename("test", bad_guids[i], "new", &guid) ==
		    EINVAL);
	const char *const bad_names[] = {"", "1pool", "pool/new", "pool@snap",
	    "a b", "mirror", "raidz", "draid", "spare", "log"};
	for (size_t i = 0; i < sizeof (bad_names) / sizeof (bad_names[0]); i++) {
		assert(fskit_disk_parse_rename("test", "1", bad_names[i], &guid) ==
		    EINVAL);
		assert(fskit_disk_parse_rename(bad_names[i], "1", "test", &guid) ==
		    EINVAL);
	}
	assert(fskit_disk_parse_rename("test", "1", "test", &guid) == EINVAL);
	char name[65];
	memset(name, 'a', sizeof (name));
	name[64] = '\0';
	assert(fskit_disk_parse_rename("test", "1", name, &guid) == EINVAL);
	name[63] = '\0';
	assert(fskit_disk_parse_rename("test", "1", name, &guid) == 0);
}

static void
check_gui_syntax(void)
{
#define	GUI_BROKER	"zfs-fskit-disks", "--gui"
#define	GUI_MEMBERS	"test", "11111111-1111-1111-1111-111111111111", \
	"22222222-2222-2222-2222-222222222222", ".", "."
	char *denied[][12] = {
		{GUI_BROKER, "--virtual", "status", GUI_MEMBERS},
		{GUI_BROKER, "--socket", "/tmp/test-socket", "serve-checked",
		    GUI_MEMBERS, "1"},
		{GUI_BROKER, "serve", GUI_MEMBERS},
		{GUI_BROKER, "serve-ro", GUI_MEMBERS},
		{GUI_BROKER, "scrub", GUI_MEMBERS},
		{GUI_BROKER, "snapshot", GUI_MEMBERS, "daily"},
		{GUI_BROKER, "create-mirror", GUI_MEMBERS},
		{GUI_BROKER, "destroy", GUI_MEMBERS, "1"},
		{GUI_BROKER, "rename", GUI_MEMBERS, "1", "new_name"},
		{GUI_BROKER, "serve-checked", GUI_MEMBERS, "0"},
	};
#undef GUI_MEMBERS
#undef GUI_BROKER

	for (size_t i = 0; i < sizeof (denied) / sizeof (denied[0]); i++) {
		pid_t child = fork();
		assert(child >= 0);
		if (child == 0) {
			media_resolution_forbidden = true;
			assert(freopen("/dev/null", "w", stderr));
			int argc = 0;
			while (denied[i][argc])
				argc++;
			_exit(broker_main(argc, denied[i]));
		}
		int status;
		assert(waitpid(child, &status, 0) == child);
		assert(WIFEXITED(status) && WEXITSTATUS(status) == 2);
	}
}

int
main(void)
{
	assert(getuid() && geteuid());
	assert(boot_protected_node("/", true));
	assert(boot_protected_node("/Library", true));
	assert(boot_uid("501") == 501 && !boot_uid("0") && !boot_uid("+501"));
	assert(!boot_uid("99999999999999999999999999"));
	check_create_syntax();
	check_rename_syntax();
	check_gui_syntax();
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
	assert(pool.members == 4);
	char *third = args[4];
	args[4] = ".";
	assert(!boot_parse_pool(args, &pool));
	args[5] = ".";
	assert(boot_parse_pool(args, &pool) && pool.members == 2);
	char *second = args[3];
	args[3] = ".";
	assert(!boot_parse_pool(args, &pool));
	args[3] = "-";
	assert(!boot_parse_pool(args, &pool));
	args[3] = second;
	args[4] = "..";
	assert(!boot_parse_pool(args, &pool));
	args[4] = third;
	assert(boot_parse_pool(args, &pool) && pool.members == 3);
	args[5] = fourth;
	assert(boot_parse_pool(args, &pool) && pool.members == 4);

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
		unsigned char slot = i;
		assert(write(fd, &slot, 1) == 1);
		close(fd);
	}
	xpc_dictionary_set_string(request, "operation", "serve");
	check_reply(&pool, request, 0);
	xpc_dictionary_set_string(request, "operation", "status");
	check_reply(&pool, request, 0);
	const char *const denied[] = {"serve-ro", "serve-checked", "scrub",
	    "snapshot", "create", "create-mirror", "create-raidz1",
	    "create-raidz2", "create-raidz3", "rebuild", "destroy", "rename",
	    "rename-confirmed"};
	for (size_t i = 0; i < sizeof (denied) / sizeof (denied[0]); i++) {
		xpc_dictionary_set_string(request, "operation", denied[i]);
		check_reply(&pool, request, EINVAL);
	}
	xpc_dictionary_set_string(request, "operation", "serve");
	xpc_dictionary_set_string(request, "pool", "other-test");
	check_reply(&pool, request, EINVAL);
	xpc_dictionary_set_string(request, "pool", pool.name);
	xpc_dictionary_set_string(request, "guid", "123");
	check_reply(&pool, request, EINVAL);
	xpc_dictionary_set_string(request, "guid", pool.guid);
	xpc_dictionary_set_string(request, disk_keys[1], pool.refs[2]);
	check_reply(&pool, request, EINVAL);
	xpc_dictionary_set_string(request, disk_keys[1], pool.refs[1]);
	xpc_dictionary_set_string(request, "unexpected", "field");
	check_reply(&pool, request, EINVAL);
	xpc_dictionary_set_value(request, "unexpected", NULL);
	media_unavailable = true;
	check_reply(&pool, request, ENOENT);
	xpc_dictionary_set_string(request, "operation", "status");
	check_reply(&pool, request, ENOENT);
	media_unavailable = false;
	xpc_dictionary_set_string(request, "operation", "serve");
	media_changed = true;
	check_reply(&pool, request, ENODEV);
	media_changed = false;
	denied_device = 102;
	check_reply(&pool, request, EBUSY);
	xpc_dictionary_set_string(request, "operation", "status");
	check_reply(&pool, request, EBUSY);
	denied_device = 0;
	check_reply(&pool, request, 0);
	for (int i = FSKIT_DISKS - 1; i >= 2; i--) {
		args[i + 2] = ".";
		assert(boot_parse_pool(args, &pool) && pool.members == i);
		xpc_dictionary_set_string(request, disk_keys[i], ".");
		xpc_dictionary_set_string(request, "operation", "serve");
		check_reply(&pool, request, 0);
		xpc_dictionary_set_string(request, "operation", "status");
		check_reply(&pool, request, 0);
		media_changed = true;
		check_reply(&pool, request, ENODEV);
		media_changed = false;
		xpc_dictionary_set_value(request, disk_keys[i], NULL);
		check_reply(&pool, request, EINVAL);
		xpc_dictionary_set_string(request, disk_keys[i], "-");
		check_reply(&pool, request, EINVAL);
		xpc_dictionary_set_string(request, disk_keys[i], ".");
	}
	check_bad_descriptors(&pool);
	xpc_release(request);
	for (int i = 0; i < FSKIT_DISKS; i++)
		assert(unlink(fixture_paths[i]) == 0);
	puts("boot broker synthetic cases passed");
	return (0);
}
