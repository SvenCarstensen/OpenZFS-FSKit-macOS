// SPDX-License-Identifier: CDDL-1.0
/*
 * Small, separate opener. Only system frameworks run before permanent
 * privilege drop. No ZFS parsing or client code runs with elevated rights.
 */
#include <sys/stat.h>
#include <sys/file.h>
#include <sys/acl.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <Security/Security.h>
#include <dispatch/dispatch.h>
#include <mach-o/dyld.h>
#include <xpc/xpc.h>
#include <dirent.h>
#include <err.h>
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <libproc.h>
#include <limits.h>
#include <pwd.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "fskit_disks.h"
#include "fskit_security_worker.h"

static void
usage(void)
{
	errx(2, "usage: zfs-fskit-disks [--virtual] [--socket PATH] "
	    "status|serve|serve-ro|scrub|snapshot "
	    "POOL UUID1 UUID2 UUID3 UUID4 [SNAP]\n"
	    "       zfs-fskit-disks [--virtual] [--socket PATH] serve-checked "
	    "POOL UUID1 UUID2 UUID3 UUID4 EXPECTED_GUID\n"
	    "       zfs-fskit-disks [--virtual] scrub-checked "
	    "POOL UUID1 UUID2 UUID3 UUID4 EXPECTED_GUID\n"
	    "       zfs-fskit-disks [--virtual] snapshot-checked "
	    "POOL UUID1 UUID2 UUID3 UUID4 SNAP EXPECTED_GUID\n"
	    "       zfs-fskit-disks [--virtual] --confirm-destroy "
	    "create|create-mirror|create-raidz1|create-raidz2|create-raidz3 "
	    "POOL UUID1 UUID2 UUID3 UUID4\n"
	    "       zfs-fskit-disks [--virtual] plan-rebuild "
	    "POOL UUID1 UUID2 UUID3 UUID4 SLOT OLD_UUID "
	    "EXPECTED_GUID MINIMUM_BYTES\n"
	    "       zfs-fskit-disks [--virtual] --confirm-replace rebuild "
	    "POOL UUID1 UUID2 UUID3 UUID4 SLOT OLD_UUID "
	    "EXPECTED_GUID MINIMUM_BYTES\n"
	    "       zfs-fskit-disks [--virtual] --confirm-destroy-pool destroy "
	    "POOL UUID1 UUID2 UUID3 UUID4 EXPECTED_GUID\n"
	    "       zfs-fskit-disks [--virtual] --confirm-rename rename "
	    "OLD UUID1 UUID2 UUID3 UUID4 EXPECTED_GUID NEW\n"
	    "       zfs-fskit-disks --gui <physical disk command>\n"
	    "Graphical authorization uses physical disks and checked serve, "
	    "scrub and snapshot commands.\n"
	    "       zfs-fskit-disks --boot status|serve "
	    "POOL GUID UUID1 UUID2 UUID3 UUID4\n"
	    "Pad trailing unused member positions with the literal '.'.\n"
	    "For status and serve-ro, replace one missing member UUID with -.");
}

/* This is never installed setuid. Allow sudo on behalf of an ordinary
 * local account, or an ordinary session with existing device access. */
static uid_t
caller(void)
{
	if (getuid() != geteuid() || getgid() != getegid())
		errx(1, "set-id execution is unsupported");
	if (getuid())
		return (getuid());
	const char *user = getenv("SUDO_UID");
	if (!user || !*user || strspn(user, "0123456789") != strlen(user))
		errx(1, "use sudo from an ordinary account");
	errno = 0;
	unsigned long n = strtoul(user, NULL, 10);
	if (!n || n >= INT_MAX || errno || !getpwuid((uid_t)n))
		errx(1, "invalid caller");
	return ((uid_t)n);
}

static void
drop_privileges(uid_t uid)
{
	if (!geteuid()) {
		struct passwd *pw = getpwuid(uid);
		if (!pw)
			errx(1, "unknown caller");
		gid_t gid = pw->pw_gid;
		if (gid == 0 || setgroups(1, &gid) ||
		    setgid(gid) || setuid(uid))
			err(1, "drop privileges");
	}
	if (!uid || getuid() != uid || geteuid() != uid || !setuid(0))
		errx(1, "unable to drop privileges permanently");
}

#define BOOT_SERVICE "org.openzfsonosx.fskit.boot"
#define BOOT_HOME "/Library/PrivilegedHelperTools/" BOOT_SERVICE
#define BOOT_APP BOOT_HOME "/Helpers/zfs-fskit-pool.app"
#define BOOT_MACOS BOOT_APP "/Contents/MacOS/"
#define BOOT_BROKER BOOT_MACOS "zfs-fskit-disks"
#define BOOT_POOL BOOT_MACOS "zfs-fskit-pool"
#define BOOT_FRAMEWORKS BOOT_HOME "/Frameworks"

static const char *const disk_keys[FSKIT_DISKS] = {
	"disk1", "disk2", "disk3", "disk4"
};

typedef struct boot_pool {
	char *name;
	char *guid;
	char *refs[FSKIT_DISKS];
	int members;
} boot_pool_t;

typedef struct boot_identity {
	char identifier[256];
	char team[11];
} boot_identity_t;

static bool
boot_parse_pool(char **args, boot_pool_t *pool)
{
	uint64_t guid;
	if (fskit_disk_parse_pool_guid(args[0], args[1], &guid))
		return (false);
	int members = fskit_disk_member_count(args + 2);
	if (!members)
		return (false);
	uuid_t ids[FSKIT_DISKS];
	for (int i = 0; i < members; i++) {
		const char *ref = args[2 + i];
		if (strlen(ref) != sizeof (uuid_string_t) - 1 ||
		    uuid_parse(ref, ids[i]) || uuid_is_null(ids[i]))
			return (false);
		for (int j = 0; j < i; j++)
			if (uuid_compare(ids[i], ids[j]) == 0)
				return (false);
	}
	pool->name = args[0];
	pool->guid = args[1];
	pool->members = members;
	for (int i = 0; i < FSKIT_DISKS; i++)
		pool->refs[i] = args[2 + i];
	return (true);
}

static uid_t
boot_uid(const char *text)
{
	if (!*text || strspn(text, "0123456789") != strlen(text))
		return (0);
	errno = 0;
	unsigned long value = strtoul(text, NULL, 10);
	return (errno || value >= INT_MAX ? 0 : (uid_t)value);
}

static bool
boot_acl_safe(int fd)
{
	acl_t acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED);
	if (!acl)
		return (errno == ENOENT);
	const acl_permset_mask_t mutation = ACL_WRITE_DATA | ACL_APPEND_DATA |
	    ACL_DELETE | ACL_DELETE_CHILD | ACL_WRITE_ATTRIBUTES |
	    ACL_WRITE_EXTATTRIBUTES | ACL_WRITE_SECURITY | ACL_CHANGE_OWNER;
	bool safe = true;
	acl_entry_t entry;
	int index = ACL_FIRST_ENTRY;
	int rc;
	while ((rc = acl_get_entry(acl, index, &entry)) == 0) {
		index = ACL_NEXT_ENTRY;
		acl_tag_t tag;
		acl_permset_mask_t mask;
		if (acl_get_tag_type(entry, &tag) ||
		    (tag != ACL_EXTENDED_DENY && (tag != ACL_EXTENDED_ALLOW ||
		    acl_get_permset_mask_np(entry, &mask) || (mask & mutation)))) {
			safe = false;
			break;
		}
	}
	safe = safe && rc == -1 && errno == EINVAL;
	acl_free(acl);
	return (safe);
}

static bool
boot_protected_node(const char *path, bool directory)
{
	int fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY |
	    O_NONBLOCK | (directory ? O_DIRECTORY : 0));
	if (fd < 0)
		return (false);
	struct stat st;
	bool safe = fstat(fd, &st) == 0 && st.st_uid == 0 && st.st_gid == 0 &&
	    !(st.st_mode & (S_IWGRP | S_IWOTH)) &&
	    (directory ? S_ISDIR(st.st_mode) : S_ISREG(st.st_mode) &&
	    st.st_nlink == 1 && !(st.st_mode & (S_ISUID | S_ISGID))) &&
	    boot_acl_safe(fd);
	close(fd);
	return (safe);
}

/* Check each ancestor from the root down. A later path-based signature
 * check or exec can race a root installer, but an ordinary user cannot
 * replace an ancestor or swap the verified executable through this path. */
static bool
boot_protected_path(const char *path, bool directory)
{
	char prefix[PATH_MAX];
	if (path[0] != '/' || strlcpy(prefix, path, sizeof (prefix)) >=
	    sizeof (prefix) || !boot_protected_node("/", true))
		return (false);
	for (char *end = strchr(prefix + 1, '/'); end;
	    end = strchr(end + 1, '/')) {
		*end = '\0';
		if (!boot_protected_node(prefix, true))
			return (false);
		*end = '/';
	}
	return (boot_protected_node(path, directory));
}

static bool
boot_signing_string(CFDictionaryRef info, CFStringRef key, char *out,
    size_t size, const char *allowed)
{
	CFTypeRef value = CFDictionaryGetValue(info, key);
	return (value && CFGetTypeID(value) == CFStringGetTypeID() &&
	    CFStringGetCString(value, out, size, kCFStringEncodingASCII) &&
	    CFStringGetLength(value) == (CFIndex)strlen(out) &&
	    *out && strspn(out, allowed) == strlen(out));
}

static SecRequirementRef
boot_requirement(const char *team, const char *identifier)
{
	CFStringRef expression;
	if (identifier)
		expression = CFStringCreateWithFormat(NULL, NULL, CFSTR(
		    "anchor apple generic and certificate leaf[subject.OU] = \"%s\""
		    " and identifier \"%s\""), team, identifier);
	else
		expression = CFStringCreateWithFormat(NULL, NULL, CFSTR(
		    "anchor apple generic and certificate leaf[subject.OU] = \"%s\""),
		    team);
	SecRequirementRef requirement = NULL;
	if (expression) {
		(void) SecRequirementCreateWithString(expression, kSecCSDefaultFlags,
		    &requirement);
		CFRelease(expression);
	}
	return (requirement);
}

static bool
boot_code_info(CFDictionaryRef info, const char *executable, bool service)
{
	CFTypeRef main = CFDictionaryGetValue(info, kSecCodeInfoMainExecutable);
	char path[PATH_MAX];
	if (!main || CFGetTypeID(main) != CFURLGetTypeID() ||
	    !CFURLGetFileSystemRepresentation(main, true, (UInt8 *)path,
	    sizeof (path)) || strcmp(path, executable))
		return (false);
	CFTypeRef value = CFDictionaryGetValue(info, kSecCodeInfoFlags);
	int flags;
	if (!value || CFGetTypeID(value) != CFNumberGetTypeID() ||
	    !CFNumberGetValue(value, kCFNumberIntType, &flags) ||
	    !(flags & kSecCodeSignatureRuntime))
		return (false);
	CFDictionaryRef entitlements = CFDictionaryGetValue(info,
	    kSecCodeInfoEntitlementsDict);
	if (!entitlements)
		return (true);
	if (CFGetTypeID(entitlements) != CFDictionaryGetTypeID())
		return (false);
	CFIndex count = CFDictionaryGetCount(entitlements);
	if (!service)
		return (count == 0);
	/* Allow exactly the entitlement keys produced for the pool service. */
	count -= CFDictionaryContainsKey(entitlements,
	    CFSTR("com.apple.application-identifier"));
	count -= CFDictionaryContainsKey(entitlements,
	    CFSTR("com.apple.developer.team-identifier"));
	count -= CFDictionaryContainsKey(entitlements,
	    CFSTR("com.apple.security.application-groups"));
	return (count == 0);
}

static bool
boot_self_identity(void *context)
{
	boot_identity_t *identity = context;
	char path[PROC_PIDPATHINFO_MAXSIZE];
	if (proc_pidpath(getpid(), path, sizeof (path)) <= 0 ||
	    strcmp(path, BOOT_BROKER) || !boot_protected_path(BOOT_BROKER, false))
		return (false);
	SecCodeRef self = NULL;
	CFDictionaryRef info = NULL;
	SecRequirementRef requirement = NULL;
	bool valid = false;
	if (SecCodeCopySelf(kSecCSDefaultFlags, &self) == errSecSuccess &&
	    SecCodeCopySigningInformation((SecStaticCodeRef)self,
	    kSecCSSigningInformation, &info) == errSecSuccess &&
	    boot_code_info(info, BOOT_BROKER, false) &&
	    boot_signing_string(info, kSecCodeInfoIdentifier, identity->identifier,
	    sizeof (identity->identifier),
	    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-") &&
	    boot_signing_string(info, kSecCodeInfoTeamIdentifier, identity->team,
	    sizeof (identity->team), "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789") &&
	    strlen(identity->team) == sizeof (identity->team) - 1) {
		size_t length = strlen(identity->identifier);
		if (length > strlen(".pool.disks") && !strcmp(identity->identifier +
		    length - strlen(".pool.disks"), ".pool.disks"))
			requirement = boot_requirement(identity->team, identity->identifier);
		valid = requirement && SecCodeCheckValidity(self,
		    kSecCSNoNetworkAccess, requirement) == errSecSuccess;
	}
	if (requirement)
		CFRelease(requirement);
	if (info)
		CFRelease(info);
	if (self)
		CFRelease(self);
	return (valid);
}

struct boot_peer_check {
	xpc_object_t message;
	const boot_identity_t *identity;
};

/* The XPC team requirement checks the signing identity on each message.
 * Use the message's audit token to additionally pin the protected binary
 * and its runtime configuration, without looking up a recyclable PID. */
static bool
boot_check_sender(void *context)
{
	const struct boot_peer_check *check = context;
	xpc_object_t message = check->message;
	const boot_identity_t *identity = check->identity;
	SecCodeRef code = NULL;
	CFDictionaryRef info = NULL;
	SecRequirementRef requirement = boot_requirement(identity->team,
	    identity->identifier);
	bool valid = requirement && SecCodeCreateWithXPCMessage(message,
	    kSecCSDefaultFlags, &code) == errSecSuccess && SecCodeCheckValidity(code,
	    kSecCSNoNetworkAccess, requirement) == errSecSuccess &&
	    SecCodeCopySigningInformation((SecStaticCodeRef)code,
	    kSecCSSigningInformation, &info) == errSecSuccess &&
	    boot_code_info(info, BOOT_BROKER, false);
	if (info)
		CFRelease(info);
	if (code)
		CFRelease(code);
	if (requirement)
		CFRelease(requirement);
	return (valid);
}

static bool
boot_peer(xpc_object_t message, const boot_identity_t *identity)
{
	/* Keep the received message alive until its sender has been checked. */
	struct boot_peer_check check = { .message = message, .identity = identity };
	return (fskit_security_run(boot_check_sender, &check));
}

static bool
boot_static_code(const char *path, SecRequirementRef requirement, bool service)
{
	CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL,
	    (const UInt8 *)path, strlen(path), service);
	SecStaticCodeRef code = NULL;
	CFDictionaryRef info = NULL;
	bool valid = url && SecStaticCodeCreateWithPath(url, kSecCSDefaultFlags,
	    &code) == errSecSuccess && SecStaticCodeCheckValidity(code,
	    kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSNoNetworkAccess,
	    requirement) == errSecSuccess;
	if (valid && service)
		valid = SecCodeCopySigningInformation(code, kSecCSSigningInformation,
		    &info) == errSecSuccess && boot_code_info(info, BOOT_POOL, true);
	if (info)
		CFRelease(info);
	if (code)
		CFRelease(code);
	if (url)
		CFRelease(url);
	return (valid);
}

static bool
boot_verify_service(void *context)
{
	const boot_identity_t *identity = context;
	char identifier[sizeof (identity->identifier)];
	strlcpy(identifier, identity->identifier, sizeof (identifier));
	identifier[strlen(identifier) - strlen(".disks")] = '\0';
	SecRequirementRef requirement = boot_requirement(identity->team, identifier);
	if (!requirement)
		return (false);
	bool valid = boot_protected_path(BOOT_POOL, false) &&
	    boot_static_code(BOOT_APP, requirement, true);
	CFRelease(requirement);
	if (!valid || !boot_protected_path(BOOT_FRAMEWORKS, true))
		return (false);

	requirement = boot_requirement(identity->team, NULL);
	if (!requirement)
		return (false);
	DIR *dir = opendir(BOOT_FRAMEWORKS);
	valid = dir != NULL;
	while (valid) {
		errno = 0;
		struct dirent *entry = readdir(dir);
		if (!entry) {
			valid = errno == 0;
			break;
		}
		if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, ".."))
			continue;
		char path[PATH_MAX];
		int length = snprintf(path, sizeof (path), "%s/%s", BOOT_FRAMEWORKS,
		    entry->d_name);
		valid = length > 0 && length < (int)sizeof (path) &&
		    boot_protected_node(path, false) &&
		    boot_static_code(path, requirement, false);
	}
	if (dir)
		closedir(dir);
	CFRelease(requirement);
	return (valid);
}

static bool
boot_string_is(xpc_object_t request, const char *key, const char *expected)
{
	const char *actual = xpc_dictionary_get_string(request, key);
	return (actual && strcmp(actual, expected) == 0);
}

static const char *
boot_operation(xpc_object_t request, const boot_pool_t *pool)
{
	if (xpc_dictionary_get_count(request) != FSKIT_DISKS + 3 ||
	    !boot_string_is(request, "pool", pool->name) ||
	    !boot_string_is(request, "guid", pool->guid))
		return (NULL);
	for (int i = 0; i < FSKIT_DISKS; i++)
		if (!boot_string_is(request, disk_keys[i], pool->refs[i]))
			return (NULL);
	const char *op = xpc_dictionary_get_string(request, "operation");
	return (op && (!strcmp(op, "status") || !strcmp(op, "serve")) ? op : NULL);
}

static int
boot_open(const boot_pool_t *pool, bool readonly, int *fds)
{
	fskit_disk_t before[FSKIT_DISKS], after[FSKIT_DISKS];
	int rc = fskit_disk_resolve(pool->refs, false, false, readonly, NULL, before);
	if (rc)
		return (rc);
	for (int i = 0; i < pool->members; i++) {
		if (before[i].omitted || before[i].unused)
			return (EINVAL);
		int flags = (readonly ? O_RDONLY : O_RDWR) | O_NOFOLLOW_ANY |
		    O_EXLOCK | O_EXCL | O_NONBLOCK | O_CLOEXEC;
		fds[i] = open(before[i].path, flags);
		if (fds[i] < 0)
			return (errno);
		if (fds[i] <= STDERR_FILENO)
			return (EBADF);
		rc = fskit_disk_check(&before[i], fds[i], readonly);
		if (rc)
			return (rc);
	}
	rc = fskit_disk_resolve(pool->refs, false, true, readonly, NULL, after);
	if (rc)
		return (rc);
	for (int i = 0; i < pool->members; i++) {
		if (after[i].omitted || after[i].unused ||
		    before[i].partition != after[i].partition ||
		    before[i].parent != after[i].parent ||
		    before[i].device != after[i].device)
			return (ENODEV);
		rc = fskit_disk_check(&after[i], fds[i], readonly);
		if (rc)
			return (rc);
	}
	return (0);
}

static void
boot_reply(xpc_connection_t peer, xpc_object_t request, const boot_pool_t *pool)
{
	xpc_object_t reply = xpc_dictionary_create_reply(request);
	if (!reply)
		return;
	int fds[FSKIT_DISKS] = {-1, -1, -1, -1};
	const char *op = boot_operation(request, pool);
	int rc = op ? boot_open(pool, !strcmp(op, "status"), fds) : EINVAL;
	for (int i = 0; i < pool->members && !rc; i++) {
		xpc_object_t fd = xpc_fd_create(fds[i]);
		if (!fd) {
			rc = EIO;
			break;
		}
		xpc_dictionary_set_value(reply, disk_keys[i], fd);
		xpc_release(fd);
	}
	for (int i = 0; i < pool->members; i++) {
		if (fds[i] >= 0)
			close(fds[i]);
		if (rc)
			xpc_dictionary_set_value(reply, disk_keys[i], NULL);
	}
	xpc_dictionary_set_int64(reply, "error", rc);
	xpc_connection_send_message(peer, reply);
	xpc_release(reply);
}

static void
boot_listen(uid_t uid, boot_pool_t pool, boot_identity_t identity)
{
	xpc_connection_t listener = xpc_connection_create_mach_service(BOOT_SERVICE,
	    dispatch_get_main_queue(), XPC_CONNECTION_MACH_SERVICE_LISTENER);
	if (!listener || xpc_connection_set_peer_team_identity_requirement(listener,
	    identity.identifier))
		errx(1, "cannot authenticate boot listener peers");
	xpc_connection_set_event_handler(listener, ^(xpc_object_t event) {
		if (xpc_get_type(event) != XPC_TYPE_CONNECTION)
			errx(1, "cannot listen for the boot Mach service");
		xpc_connection_t peer = (xpc_connection_t)event;
		xpc_connection_set_target_queue(peer, dispatch_get_main_queue());
		__block bool requested = false;
		xpc_connection_set_event_handler(peer, ^(xpc_object_t request) {
			if (xpc_get_type(request) != XPC_TYPE_DICTIONARY)
				return;
			if (requested || xpc_connection_get_euid(peer) != uid ||
			    !boot_peer(request, &identity)) {
				xpc_connection_cancel(peer);
				return;
			}
			requested = true;
			boot_reply(peer, request, &pool);
		});
		xpc_connection_activate(peer);
	});
	xpc_connection_activate(listener);
	dispatch_main();
}

static int
boot_reply_descriptors(xpc_object_t reply, const boot_pool_t *pool, int *fds)
{
	for (int i = 0; i < FSKIT_DISKS; i++)
		fds[i] = -1;
	if (xpc_dictionary_get_count(reply) != (size_t)pool->members + 1)
		return (EINVAL);
	for (int i = pool->members; i < FSKIT_DISKS; i++)
		if (xpc_dictionary_get_value(reply, disk_keys[i]))
			return (EINVAL);
	for (int i = 0; i < pool->members; i++) {
		int fd = xpc_dictionary_dup_fd(reply, disk_keys[i]);
		if (fd > STDERR_FILENO && !fcntl(fd, F_SETFD, FD_CLOEXEC)) {
			fds[i] = fd;
			continue;
		}
		if (fd >= 0)
			close(fd);
		for (int j = 0; j < i; j++) {
			close(fds[j]);
			fds[j] = -1;
		}
		return (EBADF);
	}
	return (0);
}

static void
boot_receive(const boot_identity_t *identity, const boot_pool_t *pool,
    const char *op, int *fds)
{
	xpc_connection_t connection = xpc_connection_create_mach_service(BOOT_SERVICE,
	    NULL, XPC_CONNECTION_MACH_SERVICE_PRIVILEGED);
	if (!connection || xpc_connection_set_peer_team_identity_requirement(connection,
	    identity->identifier))
		errx(1, "cannot authenticate the boot listener");
	xpc_connection_set_event_handler(connection, ^(xpc_object_t event) {
		(void) event;
	});
	xpc_connection_activate(connection);
	xpc_object_t request = xpc_dictionary_create_empty();
	if (!request)
		errx(1, "cannot allocate boot request");
	xpc_dictionary_set_string(request, "operation", op);
	xpc_dictionary_set_string(request, "pool", pool->name);
	xpc_dictionary_set_string(request, "guid", pool->guid);
	for (int i = 0; i < FSKIT_DISKS; i++)
		xpc_dictionary_set_string(request, disk_keys[i], pool->refs[i]);

	dispatch_semaphore_t received = dispatch_semaphore_create(0);
	if (!received)
		errx(1, "cannot wait for the boot listener");
	__block xpc_object_t reply = NULL;
	xpc_connection_send_message_with_reply(connection, request, NULL,
	    ^(xpc_object_t result) {
		reply = xpc_retain(result);
		dispatch_semaphore_signal(received);
	});
	xpc_release(request);
	if (dispatch_semaphore_wait(received,
	    dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC)))
		errx(1, "boot listener timed out");
	dispatch_release(received);
	if (xpc_get_type(reply) != XPC_TYPE_DICTIONARY ||
	    xpc_connection_get_euid(connection) != 0 || !boot_peer(reply, identity))
		errx(1, "no authenticated reply from the root boot listener");
	xpc_object_t error = xpc_dictionary_get_value(reply, "error");
	if (!error || xpc_get_type(error) != XPC_TYPE_INT64)
		errx(1, "invalid boot listener reply");
	int64_t rc = xpc_int64_get_value(error);
	if (rc < 0 || rc > ELAST)
		errx(1, "invalid boot listener error");
	if (rc)
		errc(1, (int)rc, "boot listener could not open the requested partitions");
	rc = boot_reply_descriptors(reply, pool, fds);
	if (rc)
		errc(1, (int)rc, "invalid boot listener descriptors");
	xpc_release(reply);
	xpc_connection_cancel(connection);
	xpc_release(connection);
}

static void
boot_client(boot_identity_t *identity, const boot_pool_t *pool, char *op)
{
	if (!fskit_security_run(boot_verify_service, identity))
		errx(1, "cannot verify the installed boot pool service and libraries");
	int fds[FSKIT_DISKS];
	boot_receive(identity, pool, op, fds);
	bool readonly = strcmp(op, "status") == 0;
	fskit_disk_t media[FSKIT_DISKS];
	int rc = fskit_disk_resolve(pool->refs, false, true, readonly, NULL, media);
	if (rc)
		errc(1, rc, "boot selection changed after opening");
	char inherited[FSKIT_DISKS][24] = {"-1", "-1", "-1", "-1"};
	for (int i = 0; i < pool->members; i++) {
		if (media[i].omitted || media[i].unused ||
		    fskit_disk_check(&media[i], fds[i], readonly))
			errx(1, "boot device identity, access or lock changed");
		snprintf(inherited[i], sizeof (inherited[i]), "%d", fds[i]);
		if (fcntl(fds[i], F_SETFD, 0) < 0)
			err(1, "inherit checked boot descriptor");
	}
	char *env[] = {"PATH=/usr/bin:/bin:/usr/sbin:/sbin", NULL};
	char *args[] = {BOOT_POOL, "--disk-fds", readonly ? "status" : "serve-checked",
	    pool->name, pool->refs[0], pool->refs[1], pool->refs[2], pool->refs[3],
	    inherited[0], inherited[1], inherited[2], inherited[3],
	    readonly ? NULL : pool->guid, NULL};
	execve(BOOT_POOL, args, env);
	err(1, "start unprivileged boot pool service");
}

static void
boot_main(int argc, char **argv)
{
	bool listener = strcmp(argv[1], "--boot-listener") == 0;
	boot_pool_t pool;
	if (argc != 9 || !boot_parse_pool(argv + 3, &pool))
		usage();
	uid_t uid = 0;
	if (listener) {
		uid = boot_uid(argv[2]);
		if (!uid || getuid() || geteuid() || getgid() || getegid() || getppid() != 1)
			errx(1, "boot listener must run directly under launchd as root");
	} else {
		if (strcmp(argv[2], "status") && strcmp(argv[2], "serve"))
			usage();
		if (!getuid() || getuid() != geteuid() || getgid() != getegid())
			errx(1, "boot client requires an ordinary user");
		drop_privileges(getuid());
	}
	boot_identity_t identity;
	if (!fskit_security_run(boot_self_identity, &identity))
		errx(1, "boot mode requires the protected, signed installed broker");
	if (listener)
		boot_listen(uid, pool, identity);
	else
		boot_client(&identity, &pool, argv[2]);
}

/* Only Apple's authopen receives elevated privileges. Its stdin carries
 * the caller's transaction-scoped AuthorizationExternalForm and its stdout
 * returns a single open file descriptor over a private Unix socket. */
#define AUTHOPEN_FAILED 125

static int
authopen_member(const char *path, int flags,
    const AuthorizationExternalForm *authorization)
{
	int input[2], channel[2];
	if (pipe2(input, O_CLOEXEC) || socketpair(AF_UNIX, SOCK_STREAM, 0,
	    channel))
		err(AUTHOPEN_FAILED, "prepare macOS authorization channels");
	if (input[0] <= STDERR_FILENO || channel[0] <= STDERR_FILENO)
		errx(AUTHOPEN_FAILED, "macOS authorization requires standard descriptors");

	ssize_t sent;
	do {
		sent = write(input[1], authorization, sizeof (*authorization));
	} while (sent < 0 && errno == EINTR);
	if (sent != sizeof (*authorization))
		errx(AUTHOPEN_FAILED, "send macOS authorization reference");
	close(input[1]);

	posix_spawn_file_actions_t actions;
	posix_spawnattr_t attributes;
	int rc = posix_spawn_file_actions_init(&actions);
	if (rc)
		errc(AUTHOPEN_FAILED, rc, "initialize macOS authorization actions");
	rc = posix_spawnattr_init(&attributes);
	if (rc)
		errc(AUTHOPEN_FAILED, rc, "initialize macOS authorization attributes");
	if ((rc = posix_spawn_file_actions_adddup2(&actions, input[0],
	    STDIN_FILENO)) ||
	    (rc = posix_spawn_file_actions_adddup2(&actions, channel[1],
	    STDOUT_FILENO)) ||
	    (rc = posix_spawn_file_actions_addinherit_np(&actions, STDERR_FILENO)) ||
	    (rc = posix_spawnattr_setflags(&attributes, POSIX_SPAWN_CLOEXEC_DEFAULT)))
		errc(AUTHOPEN_FAILED, rc, "isolate macOS authorization descriptors");

	char flag_text[24];
	snprintf(flag_text, sizeof (flag_text), "%d", flags);
	const char tool[] = "/usr/libexec/authopen";
	char *args[] = {(char *)tool, "-stdoutpipe", "-extauth", "-o",
	    flag_text, (char *)path, NULL};
	char *env[] = {"PATH=/usr/bin:/bin:/usr/sbin:/sbin", NULL};
	pid_t child;
	rc = posix_spawn(&child, tool, &actions, &attributes, args, env);
	posix_spawnattr_destroy(&attributes);
	posix_spawn_file_actions_destroy(&actions);
	close(input[0]);
	close(channel[1]);
	if (rc)
		errc(AUTHOPEN_FAILED, rc, "start macOS authorization");

	union {
		struct cmsghdr alignment;
		char bytes[CMSG_SPACE(sizeof (int))];
	} control;
	char bytes[16];
	struct iovec payload = { .iov_base = bytes, .iov_len = sizeof (bytes) };
	struct msghdr reply = {
		.msg_iov = &payload, .msg_iovlen = 1,
		.msg_control = control.bytes, .msg_controllen = sizeof (control.bytes)
	};
	ssize_t received;
	do {
		received = recvmsg(channel[0], &reply, 0);
	} while (received < 0 && errno == EINTR);
	close(channel[0]);
	if (received < 0)
		(void) kill(child, SIGKILL);
	int status;
	pid_t waited;
	do {
		waited = waitpid(child, &status, 0);
	} while (waited < 0 && errno == EINTR);

	if (waited != child || !WIFEXITED(status) || WEXITSTATUS(status) ||
	    received <= 0 || (reply.msg_flags & (MSG_CTRUNC | MSG_TRUNC)))
		errx(AUTHOPEN_FAILED, "macOS could not authorize opening the requested partition");
	struct cmsghdr *message = CMSG_FIRSTHDR(&reply);
	if (!message || message->cmsg_level != SOL_SOCKET ||
	    message->cmsg_type != SCM_RIGHTS ||
	    message->cmsg_len != CMSG_LEN(sizeof (int)) ||
	    CMSG_NXTHDR(&reply, message))
		errx(AUTHOPEN_FAILED, "macOS returned an invalid authorization reply");

	int fd;
	memcpy(&fd, CMSG_DATA(message), sizeof (fd));
	if (fd <= STDERR_FILENO || fcntl(fd, F_SETFD, FD_CLOEXEC))
		errx(AUTHOPEN_FAILED, "invalid descriptor from macOS authorization");
	return (fd);
}

int
main(int argc, char **argv)
{
	if (argc > 1 && (!strcmp(argv[1], "--boot") ||
	    !strcmp(argv[1], "--boot-listener"))) {
		boot_main(argc, argv);
		return (1);
	}
	bool gui = argc > 1 && !strcmp(argv[1], "--gui");
	if (gui && !getuid())
		errx(1, "graphical authorization requires an ordinary user");
	uid_t uid = caller();
	bool image = false, confirm_destroy = false, confirm_replace = false;
	bool confirm_destroy_pool = false, confirm_rename = false;
	char *socket = NULL;
	int pos = gui ? 2 : 1;
	if (pos < argc && strcmp(argv[pos], "--virtual") == 0) {
		image = true;
		pos++;
	}
	if (pos < argc && strcmp(argv[pos], "--confirm-destroy") == 0) {
		confirm_destroy = true;
		pos++;
	} else if (pos < argc && strcmp(argv[pos], "--confirm-replace") == 0) {
		confirm_replace = true;
		pos++;
	} else if (pos < argc && strcmp(argv[pos], "--confirm-destroy-pool") == 0) {
		confirm_destroy_pool = true;
		pos++;
	} else if (pos < argc && strcmp(argv[pos], "--confirm-rename") == 0) {
		confirm_rename = true;
		pos++;
	}
	if (pos + 1 < argc && !strcmp(argv[pos], "--socket")) {
		socket = argv[pos + 1];
		pos += 2;
	}
	if (pos + 6 > argc)
		usage();
	char *op = argv[pos], *pool = argv[pos + 1], **refs = argv + pos + 2;
	const fskit_disk_create_t *create = fskit_disk_create_request(op, false);
	bool serve_checked = strcmp(op, "serve-checked") == 0;
	bool scrub_checked = strcmp(op, "scrub-checked") == 0;
	bool snapshot_checked = strcmp(op, "snapshot-checked") == 0;
	bool checked = serve_checked || scrub_checked || snapshot_checked;
	bool snapshot = strcmp(op, "snapshot") == 0;
	bool rebuild = strcmp(op, "rebuild") == 0;
	bool plan = strcmp(op, "plan-rebuild") == 0;
	bool destroy = strcmp(op, "destroy") == 0;
	bool rename = strcmp(op, "rename") == 0;
	bool serve_readonly = strcmp(op, "serve-ro") == 0;
	bool serving = strcmp(op, "serve") == 0 || serve_readonly || serve_checked;
	bool status = strcmp(op, "status") == 0;
	bool readonly = plan || status || serve_readonly;
	int extras = rebuild || plan ? 4 : rename || snapshot_checked ? 2 :
	    snapshot || destroy || checked;
	int members = fskit_disk_member_count(refs);
	if (argc != pos + 6 + extras || !members ||
	    (gui && (image || socket || !(status || checked || plan ||
	    create || rebuild || destroy || rename))) ||
	    (create && members < create->minimum_members) ||
	    (create != NULL) != confirm_destroy || rebuild != confirm_replace ||
	    destroy != confirm_destroy_pool || rename != confirm_rename ||
	    (socket && (!serving || *socket != '/')) ||
	    (!create && !destroy && !rename && !snapshot && !rebuild && !serving &&
	    !readonly && !scrub_checked && !snapshot_checked && strcmp(op, "scrub")))
		usage();
	fskit_rebuild_t replacement;
	const unsigned char *absent = NULL;
	if (rebuild || plan) {
		if (fskit_disk_parse_rebuild(pool, refs + FSKIT_DISKS,
		    &replacement) || replacement.target >= (unsigned int)members)
			usage();
		absent = replacement.old_uuid;
	}
	uint64_t expected_guid;
	if ((destroy || checked) && fskit_disk_parse_pool_guid(pool,
	    refs[FSKIT_DISKS + snapshot_checked], &expected_guid))
		usage();
	if (rename && fskit_disk_parse_rename(pool, refs[4], refs[5],
	    &expected_guid))
		usage();
	if (!gui && (rebuild || destroy || rename)) {
		int rc = fskit_disk_protect_write();
		if (rc)
			errc(1, rc, "protect %s from interruption", op);
	}
	fskit_disk_t before[FSKIT_DISKS], after[FSKIT_DISKS];
	int rc = fskit_disk_resolve(refs, image, false, readonly, absent, before);
	if (absent && rc == EBUSY)
		errx(1, "the old partition UUID is still present in the IORegistry");
	if (rc)
		errc(1, rc, "cannot select the requested idle, distinct ZFS partitions");
	AuthorizationExternalForm authorization;
	bool has_authorization = false;
	char inherited[FSKIT_DISKS][24];
	for (int i = 0; i < FSKIT_DISKS; i++) {
		if (!before[i].omitted && !before[i].unused) {
			int flags = (readonly ? O_RDONLY : O_RDWR) |
			    O_NOFOLLOW_ANY | O_EXLOCK | O_EXCL | O_NONBLOCK;
			if (gui)
				flags |= O_CLOEXEC;
			int fd = open(before[i].path, flags);
			if (fd < 0 && errno == EACCES && gui) {
				if (!has_authorization &&
				    fread(&authorization, sizeof (authorization), 1, stdin) != 1)
					errx(AUTHOPEN_FAILED, "missing macOS authorization reference");
				has_authorization = true;
				fd = authopen_member(before[i].path, flags, &authorization);
			}
			if (fd < 0)
				err(1, "cannot exclusively open member %d", i + 1);
			before[i].fd = fd;
			rc = fskit_disk_check(&before[i], fd, readonly);
			if (rc || fd <= STDERR_FILENO)
				errc(1, rc ? rc : EBADF, "device access, identity or lock");
		}
		snprintf(inherited[i], sizeof (inherited[i]), "%d", before[i].fd);
	}
	if (has_authorization)
		(void) memset_s(&authorization, sizeof (authorization), 0,
		    sizeof (authorization));
	if (gui && !freopen("/dev/null", "r", stdin))
		err(1, "clear authorization input before starting pool service");
	drop_privileges(uid);
	rc = fskit_disk_resolve(refs, image, true, readonly, absent, after);
	if (absent && rc == EBUSY)
		errx(1, "the old partition UUID appeared in the IORegistry");
	if (rc)
		errc(1, rc, "selection changed after opening");
	for (int i = 0; i < FSKIT_DISKS; i++)
		if (before[i].partition != after[i].partition ||
		    before[i].parent != after[i].parent ||
		    fskit_disk_check(&after[i], before[i].fd, readonly))
			errx(1, "media changed after opening");

	if (gui && !readonly && !serving && (rc = fskit_disk_protect_write()))
		errc(1, rc, "protect %s from interruption", op);
	if (gui)
		for (int i = 0; i < members; i++)
			if (before[i].fd >= 0 && fcntl(before[i].fd, F_SETFD, 0))
				err(1, "inherit checked device descriptor");

	char executable[PATH_MAX], path[PATH_MAX], endpoint[PATH_MAX];
	uint32_t n = sizeof (executable);
	if (_NSGetExecutablePath(executable, &n) || !realpath(executable, path))
		errx(1, "cannot locate sibling pool service");
	char *name = strrchr(path, '/');
	if (!name || strlcpy(name + 1, "zfs-fskit-pool",
	    sizeof (path) - (name + 1 - path)) >= sizeof (path) - (name + 1 - path))
		errx(1, "pool service path is too long");
	char *env[] = {"PATH=/usr/bin:/bin:/usr/sbin:/sbin", NULL, NULL};
	if (socket) {
		if (snprintf(endpoint, sizeof (endpoint), "ZFS_FSKIT_SOCKET=%s",
		    socket) >= (int)sizeof (endpoint))
			usage();
		env[1] = endpoint;
	}
	const char *service_op = create ? create->confirmed_operation : op;
	if (rebuild)
		service_op = "rebuild-confirmed";
	if (destroy)
		service_op = "destroy-confirmed";
	if (rename)
		service_op = "rename-confirmed";
	char *args[] = {path, gui && create ? "--gui-create-fds" :
	    image ? "--virtual-fds" : "--disk-fds",
	    (char *)service_op, pool,
	    refs[0], refs[1], refs[2], refs[3], inherited[0], inherited[1],
	    inherited[2], inherited[3], extras ? refs[4] : NULL,
	    extras >= 2 ? refs[5] : NULL, extras >= 3 ? refs[6] : NULL,
	    extras >= 4 ? refs[7] : NULL, NULL};
	execve(path, args, env);
	err(1, "start unprivileged pool service");
}
