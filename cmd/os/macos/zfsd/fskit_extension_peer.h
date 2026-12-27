// SPDX-License-Identifier: CDDL-1.0
#ifndef FSKIT_EXTENSION_PEER_H
#define FSKIT_EXTENSION_PEER_H

#include <sys/socket.h>
#include <sys/un.h>
#include <libproc.h>
#include <mach/message.h>
#include <Security/Security.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <unistd.h>
#include "fskit_security_worker.h"

extern bool fskit_peer_task_matches(const audit_token_t *, const char *,
    const char *, const uint8_t *, size_t);

static bool
fskit_peer_signing_string(CFDictionaryRef info, CFStringRef key, char *out,
    size_t size, const char *allowed)
{
	CFTypeRef value = CFDictionaryGetValue(info, key);
	return (value && CFGetTypeID(value) == CFStringGetTypeID() &&
	    CFStringGetCString(value, out, size, kCFStringEncodingASCII) &&
	    CFStringGetLength(value) == (CFIndex)strlen(out) &&
	    strspn(out, allowed) == strlen(out));
}

static bool
fskit_peer_signing_number(CFDictionaryRef info, CFStringRef key, int64_t *out)
{
	CFTypeRef value = CFDictionaryGetValue(info, key);
	return (value && CFGetTypeID(value) == CFNumberGetTypeID() &&
	    CFNumberGetValue(value, kCFNumberSInt64Type, out));
}

static bool
fskit_peer_hardened(CFDictionaryRef info, bool extension)
{
	int64_t flags;
	if (!fskit_peer_signing_number(info, kSecCodeInfoFlags, &flags) ||
	    !(flags & kSecCodeSignatureRuntime))
		return (false);

	CFDictionaryRef entitlements = CFDictionaryGetValue(info,
	    kSecCodeInfoEntitlementsDict);
	if (!entitlements || CFGetTypeID(entitlements) != CFDictionaryGetTypeID())
		return (false);
	if (extension && (CFDictionaryGetValue(entitlements,
	    CFSTR("com.apple.developer.fskit.fsmodule")) != kCFBooleanTrue ||
	    CFDictionaryGetValue(entitlements,
	    CFSTR("com.apple.security.app-sandbox")) != kCFBooleanTrue))
		return (false);

	/* The production and development packages carry no runtime exceptions. */
	const CFStringRef exceptions[] = {
		CFSTR("get-task-allow"),
		CFSTR("com.apple.security.get-task-allow"),
		CFSTR("com.apple.security.cs.disable-library-validation"),
		CFSTR("com.apple.security.cs.allow-dyld-environment-variables"),
		CFSTR("com.apple.security.cs.allow-unsigned-executable-memory"),
		CFSTR("com.apple.security.cs.disable-executable-page-protection"),
		CFSTR("com.apple.security.cs.allow-jit"),
	};
	for (size_t i = 0; i < sizeof (exceptions) / sizeof (exceptions[0]); i++) {
		CFTypeRef enabled = CFDictionaryGetValue(entitlements, exceptions[i]);
		if (enabled && enabled != kCFBooleanFalse)
			return (false);
	}
	return (true);
}

static bool
fskit_peer_matches(SecStaticCodeRef code, const char *team,
    const char *identifier)
{
	/* Use the Apple Development and Developer ID Application certificate
	 * extensions also required by the packager. */
	CFStringRef expression = CFStringCreateWithFormat(NULL, NULL, CFSTR(
	    "anchor apple generic and certificate leaf[subject.OU] = \"%s\""
	    " and identifier \"%s\" and"
	    " (certificate leaf[field.1.2.840.113635.100.6.1.12] exists or"
	    " certificate leaf[field.1.2.840.113635.100.6.1.13] exists)"),
	    team, identifier);
	if (!expression)
		return (false);
	SecRequirementRef requirement = NULL;
	OSStatus result = SecRequirementCreateWithString(expression,
	    kSecCSDefaultFlags, &requirement);
	CFRelease(expression);
	if (result != errSecSuccess)
		return (false);
	result = SecStaticCodeCheckValidity(code, kSecCSNoNetworkAccess,
	    requirement);
	CFRelease(requirement);
	return (result == errSecSuccess);
}

static SecStaticCodeRef
fskit_peer_static_code(const char *path)
{
	CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL,
	    (const UInt8 *)path, strlen(path), false);
	if (!url)
		return (NULL);
	SecStaticCodeRef code = NULL;
	OSStatus result = SecStaticCodeCreateWithPath(url, kSecCSDefaultFlags,
	    &code);
	CFRelease(url);
	return (result == errSecSuccess ? code : NULL);
}

static bool
fskit_peer_matches_task(CFDictionaryRef info, const audit_token_t *token,
    const char *team, const char *identifier)
{
	CFTypeRef hash = CFDictionaryGetValue(info, kSecCodeInfoUnique);
	return (hash && CFGetTypeID(hash) == CFDataGetTypeID() &&
	    fskit_peer_task_matches(token, team, identifier,
	    CFDataGetBytePtr(hash), (size_t)CFDataGetLength(hash)));
}

struct fskit_pinned_extension {
	const char *path;
	unsigned char hash[20];
};

static bool
fskit_verify_extension_peer(int fd, const struct fskit_pinned_extension *pinned)
{
	audit_token_t token;
	socklen_t length = sizeof (token);
	if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) != 0 ||
	    length != sizeof (token))
		return (false);

	SecStaticCodeRef self = NULL, peer = NULL;
	CFDictionaryRef self_info = NULL, peer_info = NULL;
	bool verified = false;
	char team[11], service[256], extension[sizeof (service) + 1];
	char self_path[PROC_PIDPATHINFO_MAXSIZE];
	char peer_path[PROC_PIDPATHINFO_MAXSIZE], current_path[sizeof (peer_path)];
	if (proc_pidpath(getpid(), self_path, sizeof (self_path)) <= 0 ||
	    !(self = fskit_peer_static_code(self_path)) ||
	    SecCodeCopySigningInformation(self, kSecCSSigningInformation,
	    &self_info) != errSecSuccess || !fskit_peer_hardened(self_info, false) ||
	    !fskit_peer_signing_string(self_info, kSecCodeInfoTeamIdentifier, team,
	    sizeof (team), "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789") ||
	    strlen(team) != sizeof (team) - 1 ||
	    !fskit_peer_signing_string(self_info, kSecCodeInfoIdentifier, service,
	    sizeof (service), "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
	    "abcdefghijklmnopqrstuvwxyz0123456789.-"))
		goto out;

	size_t service_length = strlen(service);
	if (service_length <= strlen(".pool"))
		goto out;
	size_t base = service_length - strlen(".pool");
	if (strcmp(service + base, ".pool") ||
	    !fskit_peer_matches(self, team, service) ||
	    !fskit_peer_matches_task(self_info, NULL, team, service))
		goto out;
	memcpy(extension, service, base);
	memcpy(extension + base, ".fsext", sizeof (".fsext"));

	/* Resolve the live executable with the same kernel token used for the
	 * task check. The signed file's CDHash must match the running code. */
	verified = proc_pidpath_audittoken(&token, peer_path, sizeof (peer_path)) > 0 &&
	    (!pinned || !strcmp(peer_path, pinned->path)) &&
	    (peer = fskit_peer_static_code(peer_path)) &&
	    fskit_peer_matches(peer, team, extension) &&
	    SecCodeCopySigningInformation(peer, kSecCSSigningInformation,
	    &peer_info) == errSecSuccess && fskit_peer_hardened(peer_info, true) &&
	    fskit_peer_matches_task(peer_info, &token, team, extension) &&
	    proc_pidpath_audittoken(&token, current_path, sizeof (current_path)) > 0 &&
	    strcmp(peer_path, current_path) == 0;
	if (verified && pinned) {
		CFDataRef hash = CFDictionaryGetValue(peer_info, kSecCodeInfoUnique);
		verified = hash && CFGetTypeID(hash) == CFDataGetTypeID() &&
		    CFDataGetLength(hash) == sizeof (pinned->hash) &&
		    !memcmp(pinned->hash, CFDataGetBytePtr(hash), sizeof (pinned->hash));
	}

out:
	if (peer_info)
		CFRelease(peer_info);
	if (self_info)
		CFRelease(self_info);
	if (peer)
		CFRelease(peer);
	if (self)
		CFRelease(self);
	return (verified);
}

struct fskit_peer_check {
	int fd;
	const struct fskit_pinned_extension *pinned;
	bool verified;
};

static bool
fskit_run_peer_check(void *context)
{
	struct fskit_peer_check *check = context;
	check->verified = fskit_verify_extension_peer(check->fd, check->pinned);
	return (true);
}

/* A rejected peer and a check that could not run are different outcomes. */
static bool
fskit_check_extension_peer(int fd, const struct fskit_pinned_extension *pinned,
    bool *verified)
{
	struct fskit_peer_check check = { .fd = fd, .pinned = pinned };
	bool completed = fskit_security_run(fskit_run_peer_check, &check);
	*verified = completed && check.verified;
	return (completed);
}

#endif /* FSKIT_EXTENSION_PEER_H */
