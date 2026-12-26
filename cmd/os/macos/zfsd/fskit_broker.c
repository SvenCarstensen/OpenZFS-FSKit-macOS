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
	    "       zfs-fskit-disks --access check | "
	    "--access <checked physical disk command>\n"
	    "       zfs-fskit-disks --access status "
	    "POOL UUID1 UUID2 UUID3 UUID4 [EXPECTED_GUID]\n"
	    "       zfs-fskit-disks --access serve-ro-checked "
	    "POOL UUID1 UUID2 UUID3 UUID4 EXPECTED_GUID\n"
	    "Pad trailing unused member positions with the literal '.'.\n"
	    "For status and read-only serving, replace one missing member UUID with -.");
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
#define ACCESS_SERVICE "org.openzfsonosx.fskit.access"
#define ACCESS_HOME "/Library/PrivilegedHelperTools/" ACCESS_SERVICE
#define ACCESS_APP ACCESS_HOME "/Helpers/zfs-fskit-pool.app"
#define ACCESS_MACOS ACCESS_APP "/Contents/MacOS/"
#define ACCESS_BROKER ACCESS_MACOS "zfs-fskit-disks"
#define ACCESS_POOL ACCESS_MACOS "zfs-fskit-pool"
#define ACCESS_FRAMEWORKS ACCESS_HOME "/Frameworks"
#define ACCESS_UNAVAILABLE 125
#define ACCESS_VERSION 1

typedef struct broker_paths {
	const char *mach;
	const char *broker;
	const char *app;
	const char *pool;
	const char *frameworks;
} broker_paths_t;

static const broker_paths_t boot_paths = {
	BOOT_SERVICE, BOOT_BROKER, BOOT_APP, BOOT_POOL, BOOT_FRAMEWORKS
};
static const broker_paths_t access_paths = {
	ACCESS_SERVICE, ACCESS_BROKER, ACCESS_APP, ACCESS_POOL, ACCESS_FRAMEWORKS
};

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
	const broker_paths_t *paths;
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
	uuid_t ids[FSKIT_DISKS];
	unsigned int selected;
	if (fskit_disk_parse_selection(args + 2, false, NULL, ids, &selected))
		return (false);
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
	const char *executable = identity->paths->broker;
	char path[PROC_PIDPATHINFO_MAXSIZE];
	if (proc_pidpath(getpid(), path, sizeof (path)) <= 0 ||
	    strcmp(path, executable) || !boot_protected_path(executable, false))
		return (false);
	SecCodeRef self = NULL;
	CFDictionaryRef info = NULL;
	SecRequirementRef requirement = NULL;
	bool valid = false;
	if (SecCodeCopySelf(kSecCSDefaultFlags, &self) == errSecSuccess &&
	    SecCodeCopySigningInformation((SecStaticCodeRef)self,
	    kSecCSSigningInformation, &info) == errSecSuccess &&
	    boot_code_info(info, executable, false) &&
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
	    boot_code_info(info, identity->paths->broker, false);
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
boot_static_code(const char *path, SecRequirementRef requirement,
    const char *service)
{
	CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL,
	    (const UInt8 *)path, strlen(path), service != NULL);
	SecStaticCodeRef code = NULL;
	CFDictionaryRef info = NULL;
	bool valid = url && SecStaticCodeCreateWithPath(url, kSecCSDefaultFlags,
	    &code) == errSecSuccess && SecStaticCodeCheckValidity(code,
	    kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSNoNetworkAccess,
	    requirement) == errSecSuccess;
	if (valid && service)
		valid = SecCodeCopySigningInformation(code, kSecCSSigningInformation,
		    &info) == errSecSuccess && boot_code_info(info, service, true);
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
	const broker_paths_t *paths = identity->paths;
	char identifier[sizeof (identity->identifier)];
	strlcpy(identifier, identity->identifier, sizeof (identifier));
	identifier[strlen(identifier) - strlen(".disks")] = '\0';
	SecRequirementRef requirement = boot_requirement(identity->team, identifier);
	if (!requirement)
		return (false);
	bool valid = boot_protected_path(paths->pool, false) &&
	    boot_static_code(paths->app, requirement, paths->pool);
	CFRelease(requirement);
	if (!valid || !boot_protected_path(paths->frameworks, true))
		return (false);

	requirement = boot_requirement(identity->team, NULL);
	if (!requirement)
		return (false);
	DIR *dir = opendir(paths->frameworks);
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
		int length = snprintf(path, sizeof (path), "%s/%s", paths->frameworks,
		    entry->d_name);
		valid = length > 0 && length < (int)sizeof (path) &&
		    boot_protected_node(path, false) &&
		    boot_static_code(path, requirement, NULL);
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
broker_open_disks(char *const *refs, unsigned int selected, bool readonly,
    const uuid_t absent, int *fds)
{
	fskit_disk_t before[FSKIT_DISKS], after[FSKIT_DISKS];
	int rc = fskit_disk_resolve(refs, false, false, readonly, absent, before);
	if (rc)
		return (rc);
	for (int i = 0; i < FSKIT_DISKS; i++) {
		bool open_slot = (selected & (1U << i)) != 0;
		if (open_slot != (!before[i].omitted && !before[i].unused))
			return (EINVAL);
		if (!open_slot)
			continue;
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
	rc = fskit_disk_resolve(refs, false, true, readonly, absent, after);
	if (rc)
		return (rc);
	for (int i = 0; i < FSKIT_DISKS; i++) {
		if (before[i].omitted != after[i].omitted ||
		    before[i].unused != after[i].unused ||
		    before[i].partition != after[i].partition ||
		    before[i].parent != after[i].parent ||
		    before[i].device != after[i].device)
			return (ENODEV);
		if (!(selected & (1U << i)))
			continue;
		rc = fskit_disk_check(&after[i], fds[i], readonly);
		if (rc)
			return (rc);
	}
	return (0);
}

static void
broker_reply(xpc_connection_t peer, xpc_object_t reply, const int *fds, int rc)
{
	for (int i = 0; i < FSKIT_DISKS && !rc; i++) {
		if (fds[i] < 0)
			continue;
		xpc_object_t fd = xpc_fd_create(fds[i]);
		if (!fd) {
			rc = EIO;
			break;
		}
		xpc_dictionary_set_value(reply, disk_keys[i], fd);
		xpc_release(fd);
	}
	for (int i = 0; i < FSKIT_DISKS; i++) {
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
boot_reply(xpc_connection_t peer, xpc_object_t request, const boot_pool_t *pool)
{
	xpc_object_t reply = xpc_dictionary_create_reply(request);
	if (!reply)
		return;
	int fds[FSKIT_DISKS] = {-1, -1, -1, -1};
	const char *op = boot_operation(request, pool);
	unsigned int selected = (1U << pool->members) - 1;
	int rc = op ? broker_open_disks(pool->refs, selected,
	    !strcmp(op, "status"), NULL, fds) : EINVAL;
	broker_reply(peer, reply, fds, rc);
}

static void
broker_listen(uid_t uid, boot_identity_t identity,
    void (^reply)(xpc_connection_t, xpc_object_t))
{
	const char *service = identity.paths->mach;
	xpc_connection_t listener = xpc_connection_create_mach_service(service,
	    dispatch_get_main_queue(), XPC_CONNECTION_MACH_SERVICE_LISTENER);
	if (!listener || xpc_connection_set_peer_team_identity_requirement(listener,
	    identity.identifier))
		errx(1, "cannot authenticate peers for %s", service);
	xpc_connection_set_event_handler(listener, ^(xpc_object_t event) {
		if (xpc_get_type(event) != XPC_TYPE_CONNECTION)
			errx(1, "cannot listen for %s", service);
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
			reply(peer, request);
		});
		xpc_connection_activate(peer);
	});
	xpc_connection_activate(listener);
	dispatch_main();
}

static int
broker_reply_descriptors(xpc_object_t reply, unsigned int selected, int *fds)
{
	for (int i = 0; i < FSKIT_DISKS; i++)
		fds[i] = -1;
	if (xpc_dictionary_get_count(reply) != (size_t)__builtin_popcount(selected) + 1)
		return (EINVAL);
	for (int i = 0; i < FSKIT_DISKS; i++)
		if (!(selected & (1U << i)) &&
		    xpc_dictionary_get_value(reply, disk_keys[i]))
			return (EINVAL);
	for (int i = 0; i < FSKIT_DISKS; i++) {
		if (!(selected & (1U << i)))
			continue;
		int fd = xpc_dictionary_dup_fd(reply, disk_keys[i]);
		if (fd > STDERR_FILENO && !fcntl(fd, F_SETFD, FD_CLOEXEC)) {
			fds[i] = fd;
			continue;
		}
		if (fd >= 0)
			close(fd);
		for (int j = 0; j < i; j++) {
			if (fds[j] >= 0)
				close(fds[j]);
			fds[j] = -1;
		}
		return (EBADF);
	}
	return (0);
}

static void
broker_receive(const boot_identity_t *identity, xpc_object_t request,
    unsigned int selected, int *fds, int unavailable)
{
	const char *service = identity->paths->mach;
	xpc_connection_t connection = xpc_connection_create_mach_service(service,
	    NULL, XPC_CONNECTION_MACH_SERVICE_PRIVILEGED);
	if (!connection || xpc_connection_set_peer_team_identity_requirement(connection,
	    identity->identifier))
		errx(unavailable, "cannot authenticate %s", service);
	xpc_connection_set_event_handler(connection, ^(xpc_object_t event) {
		(void) event;
	});
	xpc_connection_activate(connection);
	dispatch_semaphore_t received = dispatch_semaphore_create(0);
	if (!received)
		errx(unavailable, "cannot wait for %s", service);
	__block xpc_object_t reply = NULL;
	xpc_connection_send_message_with_reply(connection, request, NULL,
	    ^(xpc_object_t result) {
		reply = xpc_retain(result);
		dispatch_semaphore_signal(received);
	});
	if (dispatch_semaphore_wait(received,
	    dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC)))
		errx(unavailable, "%s timed out", service);
	dispatch_release(received);
	if (xpc_get_type(reply) != XPC_TYPE_DICTIONARY ||
	    xpc_connection_get_euid(connection) != 0 || !boot_peer(reply, identity))
		errx(unavailable, "no authenticated reply from %s", service);
	xpc_object_t error = xpc_dictionary_get_value(reply, "error");
	if (!error || xpc_get_type(error) != XPC_TYPE_INT64)
		errx(unavailable, "invalid reply from %s", service);
	int64_t rc = xpc_int64_get_value(error);
	if (rc < 0 || rc > ELAST || (rc && xpc_dictionary_get_count(reply) != 1))
		errx(unavailable, "invalid error from %s", service);
	if (rc)
		errc(selected ? 1 : unavailable, (int)rc, "%s rejected the %s", service,
		    selected ? "disk request" : "access handshake");
	rc = broker_reply_descriptors(reply, selected, fds);
	if (rc)
		errc(unavailable, (int)rc, "invalid descriptors from %s", service);
	xpc_release(reply);
	xpc_connection_cancel(connection);
	xpc_release(connection);
}

static void
boot_receive(const boot_identity_t *identity, const boot_pool_t *pool,
    const char *op, int *fds)
{
	xpc_object_t request = xpc_dictionary_create_empty();
	if (!request)
		errx(1, "cannot allocate boot request");
	xpc_dictionary_set_string(request, "operation", op);
	xpc_dictionary_set_string(request, "pool", pool->name);
	xpc_dictionary_set_string(request, "guid", pool->guid);
	for (int i = 0; i < FSKIT_DISKS; i++)
		xpc_dictionary_set_string(request, disk_keys[i], pool->refs[i]);
	broker_receive(identity, request, (1U << pool->members) - 1, fds, 1);
	xpc_release(request);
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
	boot_identity_t identity = { .paths = &boot_paths };
	if (!fskit_security_run(boot_self_identity, &identity))
		errx(1, "boot mode requires the protected, signed installed broker");
	if (listener)
		broker_listen(uid, identity, ^(xpc_connection_t peer, xpc_object_t request) {
			boot_reply(peer, request, &pool);
		});
	else
		boot_client(&identity, &pool, argv[2]);
}

typedef enum access_fields {
	ACCESS_NO_EXTRA,
	ACCESS_GUID,
	ACCESS_RENAME,
	ACCESS_SNAPSHOT,
	ACCESS_REPLACE
} access_fields_t;

typedef struct access_operation {
	const char *name;
	const char *pool_operation;
	const char *confirmation;
	access_fields_t fields;
	bool readonly;
	bool serving;
	const fskit_disk_create_t *create;
} access_operation_t;

typedef struct access_request {
	access_operation_t op;
	int extras;
	char *pool;
	char *refs[FSKIT_DISKS];
	char *extra[4];
	fskit_rebuild_t replacement;
	unsigned int selected;
} access_request_t;

/* The dictionaries contain typed operation fields and UUIDs. No request can
 * name a device path, executable, environment, socket or input descriptor. */
static const char *const access_keys[][4] = {
	[ACCESS_NO_EXTRA] = {NULL},
	[ACCESS_GUID] = {"guid"},
	[ACCESS_RENAME] = {"guid", "new-name"},
	[ACCESS_SNAPSHOT] = {"snapshot", "guid"},
	[ACCESS_REPLACE] = {"slot", "old-uuid", "guid", "minimum-bytes"},
};

static bool
access_operation(const char *name, access_operation_t *op)
{
	static const access_operation_t operations[] = {
		{"check", NULL, NULL, ACCESS_NO_EXTRA, true, false, NULL},
		{"status", "status", NULL, ACCESS_NO_EXTRA, true, false, NULL},
		{"status-checked", "status-checked", NULL, ACCESS_GUID, true, false, NULL},
		{"serve-checked", "serve-checked", NULL, ACCESS_GUID, false, true, NULL},
		{"serve-ro-checked", "serve-ro-checked", NULL, ACCESS_GUID, true, true, NULL},
		{"scrub-checked", "scrub-checked", NULL, ACCESS_GUID, false, false, NULL},
		{"snapshot-checked", "snapshot-checked", NULL, ACCESS_SNAPSHOT,
		    false, false, NULL},
		{"destroy", "destroy-confirmed", "--confirm-destroy-pool",
		    ACCESS_GUID, false, false, NULL},
		{"rename", "rename-confirmed", "--confirm-rename", ACCESS_RENAME,
		    false, false, NULL},
		{"plan-rebuild", "plan-rebuild", NULL, ACCESS_REPLACE, true, false, NULL},
		{"rebuild", "rebuild-confirmed", "--confirm-replace", ACCESS_REPLACE,
		    false, false, NULL},
	};
	if (!name)
		return (false);
	for (size_t i = 0; i < sizeof (operations) / sizeof (operations[0]); i++) {
		if (!strcmp(name, operations[i].name)) {
			*op = operations[i];
			return (true);
		}
	}
	const fskit_disk_create_t *create = fskit_disk_create_request(name, false);
	if (!create)
		return (false);
	*op = (access_operation_t) {
		.name = create->operation,
		.pool_operation = create->confirmed_operation,
		.confirmation = "--confirm-destroy",
		.create = create
	};
	return (true);
}

static int
access_extra_count(const access_operation_t *op)
{
	int count = 0;
	while (count < 4 && access_keys[op->fields][count])
		count++;
	return (count);
}

static bool
access_decode(xpc_object_t message, access_request_t *req)
{
	memset(req, 0, sizeof (*req));
	if (xpc_dictionary_get_int64(message, "version") != ACCESS_VERSION ||
	    !access_operation(xpc_dictionary_get_string(message, "operation"),
	    &req->op))
		return (false);
	if (!req->op.pool_operation)
		return (xpc_dictionary_get_count(message) == 2);
	req->extras = access_extra_count(&req->op);
	size_t fields = 3 + FSKIT_DISKS + req->extras + (req->op.confirmation != NULL);
	if (xpc_dictionary_get_count(message) != fields)
		return (false);
	if (req->op.confirmation && !xpc_dictionary_get_bool(message, "confirmed"))
		return (false);
	req->pool = (char *)xpc_dictionary_get_string(message, "pool");
	if (!req->pool || !fskit_disk_valid_pool_name(req->pool))
		return (false);
	for (int i = 0; i < FSKIT_DISKS; i++) {
		req->refs[i] = (char *)xpc_dictionary_get_string(message, disk_keys[i]);
		if (!req->refs[i])
			return (false);
	}
	for (int i = 0; i < req->extras; i++) {
		req->extra[i] = (char *)xpc_dictionary_get_string(message,
		    access_keys[req->op.fields][i]);
		if (!req->extra[i])
			return (false);
	}

	int members = fskit_disk_member_count(req->refs);
	if (!members || (req->op.create && members < req->op.create->minimum_members))
		return (false);
	if (req->op.fields == ACCESS_REPLACE &&
	    (fskit_disk_parse_rebuild(req->pool, req->extra, &req->replacement) ||
	    req->replacement.target >= (unsigned int)members))
		return (false);
	uint64_t guid;
	if (req->op.fields == ACCESS_GUID &&
	    fskit_disk_parse_pool_guid(req->pool, req->extra[0], &guid))
		return (false);
	if (req->op.fields == ACCESS_RENAME &&
	    fskit_disk_parse_rename(req->pool, req->extra[0], req->extra[1], &guid))
		return (false);
	if (req->op.fields == ACCESS_SNAPSHOT) {
		const char *snap = req->extra[0];
		if (!*snap || strlen(req->pool) + 1 + strlen(snap) >= 256 ||
		    strspn(snap, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
		    "0123456789_.: -") != strlen(snap) ||
		    fskit_disk_parse_pool_guid(req->pool, req->extra[1], &guid))
			return (false);
	}
	const unsigned char *absent = req->op.fields == ACCESS_REPLACE ?
	    req->replacement.old_uuid : NULL;
	uuid_t ids[FSKIT_DISKS];
	return (!fskit_disk_parse_selection(req->refs, req->op.readonly, absent,
	    ids, &req->selected));
}

static void
access_reply(xpc_connection_t peer, xpc_object_t message)
{
	xpc_object_t reply = xpc_dictionary_create_reply(message);
	if (!reply)
		return;
	access_request_t req;
	int fds[FSKIT_DISKS] = {-1, -1, -1, -1};
	int rc = EINVAL;
	if (access_decode(message, &req)) {
		const unsigned char *absent = req.op.fields == ACCESS_REPLACE ?
		    req.replacement.old_uuid : NULL;
		rc = req.op.pool_operation ? broker_open_disks(req.refs, req.selected,
		    req.op.readonly, absent, fds) : 0;
	}
	broker_reply(peer, reply, fds, rc);
}

static xpc_object_t
access_encode(int argc, char **argv)
{
	int pos = 2;
	const char *confirmation = NULL;
	if (pos < argc && argv[pos][0] == '-')
		confirmation = argv[pos++];
	const char *name = pos < argc ? argv[pos] : NULL;
	if (name && !strcmp(name, "status") && argc == pos + 3 + FSKIT_DISKS)
		name = "status-checked";
	access_operation_t op;
	if (!access_operation(name, &op) ||
	    (op.confirmation && (!confirmation ||
	    strcmp(op.confirmation, confirmation))) ||
	    (!op.confirmation && confirmation))
		usage();
	int extras = access_extra_count(&op);
	if (argc != pos + 1 + (op.pool_operation ? 1 + FSKIT_DISKS + extras : 0))
		usage();
	xpc_object_t message = xpc_dictionary_create_empty();
	if (!message)
		errx(1, "cannot allocate access request");
	xpc_dictionary_set_int64(message, "version", ACCESS_VERSION);
	xpc_dictionary_set_string(message, "operation", op.name);
	if (!op.pool_operation)
		return (message);
	xpc_dictionary_set_string(message, "pool", argv[pos + 1]);
	for (int i = 0; i < FSKIT_DISKS; i++)
		xpc_dictionary_set_string(message, disk_keys[i], argv[pos + 2 + i]);
	for (int i = 0; i < extras; i++)
		xpc_dictionary_set_string(message, access_keys[op.fields][i],
		    argv[pos + 2 + FSKIT_DISKS + i]);
	if (confirmation)
		xpc_dictionary_set_bool(message, "confirmed", true);
	return (message);
}

static void
access_client(boot_identity_t *identity, int argc, char **argv)
{
	xpc_object_t message = access_encode(argc, argv);
	access_request_t req;
	if (!access_decode(message, &req))
		usage();
	if (!fskit_security_run(boot_verify_service, identity))
		errx(ACCESS_UNAVAILABLE,
		    "cannot verify the installed access pool service and libraries");
	int fds[FSKIT_DISKS];
	/* Decoded strings borrow storage from the dictionary until exec. */
	broker_receive(identity, message, req.selected, fds, ACCESS_UNAVAILABLE);
	if (!req.op.pool_operation) {
		xpc_release(message);
		return;
	}
	const unsigned char *absent = req.op.fields == ACCESS_REPLACE ?
	    req.replacement.old_uuid : NULL;
	fskit_disk_t media[FSKIT_DISKS];
	int rc = fskit_disk_resolve(req.refs, false, true, req.op.readonly, absent,
	    media);
	if (rc)
		errc(1, rc, "access selection changed after opening");
	char inherited[FSKIT_DISKS][24];
	for (int i = 0; i < FSKIT_DISKS; i++) {
		rc = fskit_disk_check(&media[i], fds[i], req.op.readonly);
		if (rc)
			errc(1, rc, "device identity, access or lock changed");
		if (fds[i] >= 0 && fcntl(fds[i], F_SETFD, 0))
			err(1, "inherit checked device descriptor");
		snprintf(inherited[i], sizeof (inherited[i]), "%d", fds[i]);
	}
	if (!req.op.readonly && !req.op.serving &&
	    (rc = fskit_disk_protect_write()))
		errc(1, rc, "protect %s from interruption", req.op.name);

	char *env[] = {"PATH=/usr/bin:/bin:/usr/sbin:/sbin", NULL};
	char *args[] = {ACCESS_POOL, req.op.create ? "--gui-create-fds" : "--disk-fds",
	    (char *)req.op.pool_operation, req.pool, req.refs[0], req.refs[1],
	    req.refs[2], req.refs[3], inherited[0], inherited[1], inherited[2],
	    inherited[3], req.extra[0], req.extra[1], req.extra[2], req.extra[3], NULL};
	execve(ACCESS_POOL, args, env);
	err(1, "start unprivileged access pool service");
}

static void
access_main(int argc, char **argv)
{
	bool listener = !strcmp(argv[1], "--access-listener");
	uid_t uid = getuid();
	if (listener) {
		if (argc != 3 || uid || geteuid() || getgid() || getegid() || getppid() != 1)
			errx(1, "access listener must run directly under launchd as root");
		uid = boot_uid(argv[2]);
		const struct passwd *owner = uid ? getpwuid(uid) : NULL;
		if (!owner || !owner->pw_gid)
			errx(1, "access listener requires an enrolled ordinary user");
	} else {
		if (!uid || uid != geteuid() || getgid() != getegid())
			errx(ACCESS_UNAVAILABLE, "access client requires an ordinary user");
		drop_privileges(uid);
	}
	boot_identity_t identity = { .paths = &access_paths };
	if (!fskit_security_run(boot_self_identity, &identity))
		errx(ACCESS_UNAVAILABLE,
		    "access mode requires the protected, signed installed broker");
	if (listener) {
		broker_listen(uid, identity, ^(xpc_connection_t peer, xpc_object_t request) {
			access_reply(peer, request);
		});
	} else {
		access_client(&identity, argc, argv);
	}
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
	if (argc > 1 && (!strcmp(argv[1], "--access") ||
	    !strcmp(argv[1], "--access-listener"))) {
		access_main(argc, argv);
		return (0);
	}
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
