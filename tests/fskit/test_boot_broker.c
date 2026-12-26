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
static const char *expected_absent;
static bool absent_appeared;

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
	assert(!media_resolution_forbidden);
	assert(!image && ((absent != NULL) == (expected_absent != NULL)));
	if (absent) {
		uuid_string_t text;
		uuid_unparse_lower(absent, text);
		assert(!strcmp(text, expected_absent));
		if (opened && absent_appeared)
			return (EBUSY);
	}
	if (media_unavailable)
		return (ENOENT);
	int members = fskit_disk_member_count(refs);
	assert(members);
	for (int i = 0; i < FSKIT_DISKS; i++) {
		memset(&disks[i], 0, sizeof (disks[i]));
		disks[i].fd = -1;
		disks[i].unused = i >= members;
		disks[i].omitted = i < members && !strcmp(refs[i], "-");
		assert(!disks[i].omitted || readonly);
		if (disks[i].unused || disks[i].omitted)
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
check_disks_reply(xpc_object_t request, unsigned int selected, bool readonly,
    int expected, void (^process)(xpc_connection_t, xpc_object_t))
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
				process(peer, incoming);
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
	    (size_t)(expected ? 1 : __builtin_popcount(selected) + 1));
	int fds[FSKIT_DISKS];
	if (!expected)
		assert(broker_reply_descriptors(reply, selected, fds) == 0);
	for (int i = 0; i < FSKIT_DISKS; i++) {
		bool has_fd = (selected & (1U << i)) != 0;
		if (expected || !has_fd)
			assert(!xpc_dictionary_get_value(reply, disk_keys[i]));
		if (!expected && has_fd) {
			assert(fds[i] > STDERR_FILENO);
			assert(fcntl(fds[i], F_GETFD) & FD_CLOEXEC);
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
check_reply(const boot_pool_t *pool, xpc_object_t request, int expected)
{
	check_disks_reply(request, (1U << pool->members) - 1,
	    boot_string_is(request, "operation", "status"), expected,
	    ^(xpc_connection_t peer, xpc_object_t incoming) {
		boot_reply(peer, incoming, pool);
	});
}

static void
check_access_reply(xpc_object_t request, unsigned int selected, bool readonly,
    int expected)
{
	check_disks_reply(request, selected, readonly, expected,
	    ^(xpc_connection_t peer, xpc_object_t incoming) {
		access_reply(peer, incoming);
	});
}

static void
check_bad_descriptors(void)
{
	int fd = open(fixture_paths[0], O_RDONLY | O_CLOEXEC);
	assert(fd > STDERR_FILENO);
	xpc_object_t reply = xpc_dictionary_create_empty();
	xpc_dictionary_set_int64(reply, "error", 0);
	xpc_dictionary_set_fd(reply, disk_keys[0], fd);
	xpc_dictionary_set_fd(reply, disk_keys[1], fd);
	xpc_dictionary_set_fd(reply, disk_keys[2], fd);
	int fds[FSKIT_DISKS];
	assert(broker_reply_descriptors(reply, 3, fds) == EINVAL);
	xpc_dictionary_set_value(reply, disk_keys[1], NULL);
	assert(broker_reply_descriptors(reply, 3, fds) == EINVAL);
	assert(broker_reply_descriptors(reply, 5, fds) == 0);
	close(fds[0]);
	close(fds[2]);
	xpc_dictionary_set_value(reply, disk_keys[2], NULL);
	xpc_dictionary_set_string(reply, disk_keys[1], ".");
	assert(broker_reply_descriptors(reply, 3, fds) == EBADF);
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

static int
argument_count(char *const *argv)
{
	int argc = 0;
	while (argv[argc])
		argc++;
	return (argc);
}

#define ACCESS_BROKER_ARGS "zfs-fskit-disks", "--access"
#define MEMBER_ONE "11111111-1111-1111-1111-111111111111"
#define MEMBER_TWO "22222222-2222-2222-2222-222222222222"
#define MEMBER_THREE "33333333-3333-3333-3333-333333333333"
#define MEMBER_FOUR "44444444-4444-4444-4444-444444444444"
#define TWO_MEMBERS "test", MEMBER_ONE, MEMBER_TWO, ".", "."
#define FOUR_MEMBERS "test", MEMBER_ONE, MEMBER_TWO, MEMBER_THREE, MEMBER_FOUR
#define ABSENT_UUID "abcbaabc-1111-1111-1111-111111111111"

static void
check_access_syntax(void)
{
	char *denied[][14] = {
		{ACCESS_BROKER_ARGS, "--virtual", "status", TWO_MEMBERS},
		{ACCESS_BROKER_ARGS, "--socket", "/tmp/zfs.sock", "serve-checked", TWO_MEMBERS, "1"},
		{ACCESS_BROKER_ARGS, "--disk-fds", "status", TWO_MEMBERS},
		{ACCESS_BROKER_ARGS, "--gui", "status", TWO_MEMBERS},
		{ACCESS_BROKER_ARGS, "serve", TWO_MEMBERS},
		{ACCESS_BROKER_ARGS, "serve-ro", TWO_MEMBERS},
		{ACCESS_BROKER_ARGS, "scrub", TWO_MEMBERS},
		{ACCESS_BROKER_ARGS, "snapshot", TWO_MEMBERS, "daily"},
		{ACCESS_BROKER_ARGS, "create-mirror", TWO_MEMBERS},
		{ACCESS_BROKER_ARGS, "destroy", TWO_MEMBERS, "1"},
		{ACCESS_BROKER_ARGS, "rename", TWO_MEMBERS, "1", "new_name"},
		{ACCESS_BROKER_ARGS, "--confirm-rename", "status", TWO_MEMBERS},
		{ACCESS_BROKER_ARGS, "rebuild", TWO_MEMBERS, "1", ABSENT_UUID, "1", "4096"},
		{ACCESS_BROKER_ARGS, "serve-ro-checked", TWO_MEMBERS},
		{ACCESS_BROKER_ARGS, "check", "test"},
	};
	for (size_t i = 0; i < sizeof (denied) / sizeof (denied[0]); i++) {
		pid_t child = fork();
		assert(child >= 0);
		if (child == 0) {
			assert(freopen("/dev/null", "w", stderr));
			xpc_object_t request = access_encode(argument_count(denied[i]), denied[i]);
			xpc_release(request);
			_exit(0);
		}
		int status;
		assert(waitpid(child, &status, 0) == child);
		assert(WIFEXITED(status) && WEXITSTATUS(status) == 2);
	}
}

static void
check_access_requests(void)
{
	struct {
		char *args[14];
		unsigned int selected;
		bool readonly;
		bool replacing;
	} allowed[] = {
		{{ACCESS_BROKER_ARGS, "check"}, 0, true, false},
		{{ACCESS_BROKER_ARGS, "status", TWO_MEMBERS}, 3, true, false},
		{{ACCESS_BROKER_ARGS, "status", TWO_MEMBERS, "1"}, 3, true, false},
		{{ACCESS_BROKER_ARGS, "status", "test", "-", MEMBER_TWO, ".", "."}, 2, true, false},
		{{ACCESS_BROKER_ARGS, "serve-checked", TWO_MEMBERS, "1"}, 3, false, false},
		{{ACCESS_BROKER_ARGS, "serve-ro-checked", "test", "-", MEMBER_TWO, ".", ".", "1"}, 2, true, false},
		{{ACCESS_BROKER_ARGS, "scrub-checked", TWO_MEMBERS, "1"}, 3, false, false},
		{{ACCESS_BROKER_ARGS, "snapshot-checked", TWO_MEMBERS, "day 1", "1"}, 3, false, false},
		{{ACCESS_BROKER_ARGS, "--confirm-destroy", "create-mirror", TWO_MEMBERS}, 3, false, false},
		{{ACCESS_BROKER_ARGS, "--confirm-destroy", "create-raidz1", TWO_MEMBERS}, 3, false, false},
		{{ACCESS_BROKER_ARGS, "--confirm-destroy", "create-raidz2", FOUR_MEMBERS}, 15, false, false},
		{{ACCESS_BROKER_ARGS, "--confirm-destroy", "create-raidz3", FOUR_MEMBERS}, 15, false, false},
		{{ACCESS_BROKER_ARGS, "--confirm-destroy", "create", FOUR_MEMBERS}, 15, false, false},
		{{ACCESS_BROKER_ARGS, "--confirm-destroy-pool", "destroy", TWO_MEMBERS, "1"}, 3, false, false},
		{{ACCESS_BROKER_ARGS, "--confirm-rename", "rename", TWO_MEMBERS, "1", "new_name"}, 3, false, false},
		{{ACCESS_BROKER_ARGS, "plan-rebuild", TWO_MEMBERS, "1", ABSENT_UUID, "1", "4096"}, 3, true, true},
		{{ACCESS_BROKER_ARGS, "--confirm-replace", "rebuild", TWO_MEMBERS, "2", ABSENT_UUID, "1", "4096"}, 3, false, true},
	};
	for (size_t i = 0; i < sizeof (allowed) / sizeof (allowed[0]); i++) {
		char **args = allowed[i].args;
		xpc_object_t request = access_encode(argument_count(args), args);
		expected_absent = allowed[i].replacing ? ABSENT_UUID : NULL;
		media_resolution_forbidden = allowed[i].selected == 0;
		check_access_reply(request, allowed[i].selected, allowed[i].readonly, 0);
		if (allowed[i].replacing) {
			absent_appeared = true;
			check_access_reply(request, 0, false, EBUSY);
			absent_appeared = false;
		}
		xpc_release(request);
	}
	expected_absent = NULL;
	char *status_args[] = {ACCESS_BROKER_ARGS, "status", TWO_MEMBERS, NULL};
	xpc_object_t status = access_encode(argument_count(status_args), status_args);
	media_changed = true;
	check_access_reply(status, 0, false, ENODEV);
	media_changed = false;
	denied_device = 101;
	check_access_reply(status, 0, false, EBUSY);
	denied_device = 0;
	media_resolution_forbidden = true;
	xpc_dictionary_set_int64(status, "version", ACCESS_VERSION + 1);
	check_access_reply(status, 0, false, EINVAL);
	xpc_dictionary_set_int64(status, "version", ACCESS_VERSION);
	xpc_dictionary_set_string(status, "path", "/dev/rdisk1");
	check_access_reply(status, 0, false, EINVAL);
	xpc_dictionary_set_value(status, "path", NULL);
	xpc_dictionary_set_string(status, disk_keys[1], MEMBER_ONE);
	check_access_reply(status, 0, false, EINVAL);
	xpc_dictionary_set_string(status, disk_keys[1], "/dev/rdisk1s2");
	check_access_reply(status, 0, false, EINVAL);
	xpc_dictionary_set_int64(status, disk_keys[1], 42);
	check_access_reply(status, 0, false, EINVAL);
	xpc_release(status);

	char *destroy_args[] = {ACCESS_BROKER_ARGS, "--confirm-destroy-pool",
	    "destroy", TWO_MEMBERS, "1", NULL};
	xpc_object_t destroy = access_encode(argument_count(destroy_args), destroy_args);
	xpc_dictionary_set_string(destroy, "confirmed", "true");
	check_access_reply(destroy, 0, false, EINVAL);
	xpc_dictionary_set_bool(destroy, "confirmed", true);
	xpc_dictionary_set_string(destroy, "guid", "0");
	check_access_reply(destroy, 0, false, EINVAL);
	xpc_dictionary_set_string(destroy, "guid", "1");
	xpc_dictionary_set_string(destroy, disk_keys[0], "-");
	check_access_reply(destroy, 0, false, EINVAL);
	xpc_release(destroy);
	char *check_args[] = {ACCESS_BROKER_ARGS, "check", NULL};
	xpc_object_t check = access_encode(argument_count(check_args), check_args);
	xpc_dictionary_set_value(check, "version", NULL);
	check_access_reply(check, 0, false, EINVAL);
	xpc_dictionary_set_int64(check, "version", ACCESS_VERSION);
	xpc_dictionary_set_string(check, "pool", "test");
	check_access_reply(check, 0, false, EINVAL);
	xpc_release(check);
	media_resolution_forbidden = false;
}

#undef ACCESS_BROKER_ARGS
#undef MEMBER_ONE
#undef MEMBER_TWO
#undef MEMBER_THREE
#undef MEMBER_FOUR
#undef TWO_MEMBERS
#undef FOUR_MEMBERS
#undef ABSENT_UUID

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
	check_access_syntax();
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
	check_bad_descriptors();
	check_access_requests();
	xpc_release(request);
	for (int i = 0; i < FSKIT_DISKS; i++)
		assert(unlink(fixture_paths[i]) == 0);
	puts("boot and access broker synthetic cases passed");
	return (0);
}
