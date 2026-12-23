// SPDX-License-Identifier: CDDL-1.0
#ifndef FSKIT_EXTENSION_PEER_H
#define FSKIT_EXTENSION_PEER_H

#include <sys/socket.h>
#include <sys/un.h>
#include <mach/message.h>
#include <Security/Security.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include "fskit_security_worker.h"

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
	int64_t flags, status;
	if (!fskit_peer_signing_number(info, kSecCodeInfoFlags, &flags) ||
	    !(flags & kSecCodeSignatureRuntime) ||
	    !fskit_peer_signing_number(info, kSecCodeInfoStatus, &status) ||
	    !(status & kSecCodeStatusValid) || (status & kSecCodeStatusDebugged))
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
fskit_peer_matches(SecCodeRef code, const char *team, const char *identifier)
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
	result = SecCodeCheckValidity(code, kSecCSNoNetworkAccess, requirement);
	CFRelease(requirement);
	return (result == errSecSuccess);
}

static bool
fskit_verify_extension_peer(int fd)
{
	audit_token_t token;
	socklen_t length = sizeof (token);
	if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) != 0 ||
	    length != sizeof (token))
		return (false);

	const SecCSFlags information = kSecCSSigningInformation |
	    kSecCSDynamicInformation;
	SecCodeRef self = NULL, peer = NULL;
	CFDictionaryRef self_info = NULL, peer_info = NULL, attributes = NULL;
	CFDataRef audit_data = NULL;
	bool verified = false;
	char team[11], service[256], extension[sizeof (service) + 1];
	if (SecCodeCopySelf(kSecCSDefaultFlags, &self) != errSecSuccess ||
	    SecCodeCheckValidity(self, kSecCSNoNetworkAccess, NULL) != errSecSuccess ||
	    SecCodeCopySigningInformation((SecStaticCodeRef)self, information,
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
	    !fskit_peer_matches(self, team, service))
		goto out;
	memcpy(extension, service, base);
	memcpy(extension + base, ".fsext", sizeof (".fsext"));

	audit_data = CFDataCreate(NULL, (const UInt8 *)&token, sizeof (token));
	if (!audit_data)
		goto out;
	const void *key = kSecGuestAttributeAudit, *value = audit_data;
	attributes = CFDictionaryCreate(NULL, &key, &value, 1,
	    &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
	verified = attributes && SecCodeCopyGuestWithAttributes(NULL, attributes,
	    kSecCSDefaultFlags, &peer) == errSecSuccess &&
	    fskit_peer_matches(peer, team, extension) &&
	    SecCodeCopySigningInformation((SecStaticCodeRef)peer, information,
	    &peer_info) == errSecSuccess && fskit_peer_hardened(peer_info, true);

out:
	if (peer_info)
		CFRelease(peer_info);
	if (self_info)
		CFRelease(self_info);
	if (attributes)
		CFRelease(attributes);
	if (audit_data)
		CFRelease(audit_data);
	if (peer)
		CFRelease(peer);
	if (self)
		CFRelease(self);
	return (verified);
}

struct fskit_peer_check {
	int fd;
	bool verified;
};

static bool
fskit_run_peer_check(void *context)
{
	struct fskit_peer_check *check = context;
	check->verified = fskit_verify_extension_peer(check->fd);
	return (true);
}

/* A rejected peer and a check that could not run are different outcomes. */
static bool
fskit_check_extension_peer(int fd, bool *verified)
{
	struct fskit_peer_check check = { .fd = fd };
	bool completed = fskit_security_run(fskit_run_peer_check, &check);
	*verified = completed && check.verified;
	return (completed);
}

#endif /* FSKIT_EXTENSION_PEER_H */
