/* SPDX-License-Identifier: CDDL-1.0 */

#include <Security/Security.h>
#include <bsm/libbsm.h>
#include <fcntl.h>
#include <libproc.h>
#include <limits.h>
#include <mach/message.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

extern bool fskit_peer_task_matches(const audit_token_t *, const char *,
    const char *, const uint8_t *, size_t);

enum { cdhash_size = 20 };

static void require(bool condition, const char *description)
{
    if (!condition) {
        fprintf(stderr, "FSKit peer-task test failed: %s\n", description);
        exit(1);
    }
}

static CFDictionaryRef signing_info(const char *executable)
{
    CFURLRef path = CFURLCreateFromFileSystemRepresentation(NULL,
        (const UInt8 *)executable, strlen(executable), false);
    require(path != NULL, "create fixture URL");
    SecStaticCodeRef code = NULL;
    require(SecStaticCodeCreateWithPath(path, kSecCSDefaultFlags, &code) == errSecSuccess && code,
        "read fixture static code");
    CFRelease(path);
    CFDictionaryRef info = NULL;
    require(SecCodeCopySigningInformation(code, kSecCSSigningInformation, &info) == errSecSuccess && info,
        "read fixture signing information");
    CFRelease(code);
    return info;
}

static int open_peer_socket(bool listener)
{
    struct sockaddr_un address = { .sun_family = AF_UNIX, .sun_path = "peer.sock" };
    address.sun_len = SUN_LEN(&address);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    require(fd >= 0 && fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, "open private peer socket");
    if (listener) {
        require(bind(fd, (const struct sockaddr *)&address, address.sun_len) == 0 &&
            listen(fd, 1) == 0, "listen on private peer socket");
    } else {
        require(connect(fd, (const struct sockaddr *)&address, address.sun_len) == 0,
            "connect to private peer socket");
    }
    return fd;
}

static void check_cross_process_peer(char *executable, const char *team,
    const char *identifier, const uint8_t digest[cdhash_size])
{
    alarm(15);
    int listener = open_peer_socket(true);
    char *const arguments[] = { executable, "socket-peer", NULL };
    char *const environment[] = { NULL };
    pid_t child;
    require(posix_spawn(&child, executable, NULL, NULL, arguments, environment) == 0,
        "spawn the signed socket peer");
    int fd = accept(listener, NULL, NULL);
    audit_token_t token;
    socklen_t length = sizeof(token);
    require(fd >= 0 && getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0 &&
        length == sizeof(token) && audit_token_to_pid(token) == child,
        "read the spawned peer's audit token");

    char path[PROC_PIDPATHINFO_MAXSIZE], expected[PATH_MAX];
    require(proc_pidpath_audittoken(&token, path, sizeof(path)) > 0 &&
        realpath(executable, expected) && strcmp(path, expected) == 0,
        "resolve the spawned peer's executable using its audit token");
    require(fskit_peer_task_matches(&token, team, identifier, digest, cdhash_size),
        "accept the spawned peer's identity");
    uint8_t altered[cdhash_size];
    memcpy(altered, digest, sizeof(altered));
    altered[0] ^= 0x80;
    require(!fskit_peer_task_matches(&token, team, identifier, altered, sizeof(altered)),
        "reject an altered CDHash for the spawned peer");

    require(write(fd, "Y", 1) == 1, "release the signed socket peer");
    close(fd);
    close(listener);
    int status;
    require(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0,
        "reap the signed socket peer");
    alarm(0);
}

int main(int argc, char **argv)
{
    require(argc == 2, "expected fixture mode");
    if (strcmp(argv[1], "socket-peer") == 0) {
        alarm(15);
        int fd = open_peer_socket(false);
        char reply;
        require(read(fd, &reply, 1) == 1 && reply == 'Y', "wait for peer identity verification");
        close(fd);
        return 0;
    }
    const bool signed_fixture = strcmp(argv[1], "signed") == 0;
    require(signed_fixture || strcmp(argv[1], "adhoc") == 0, "unknown fixture mode");
    CFDictionaryRef info = signing_info(argv[0]);
    CFDataRef hash = CFDictionaryGetValue(info, kSecCodeInfoUnique);
    require(hash && CFGetTypeID(hash) == CFDataGetTypeID() && CFDataGetLength(hash) == cdhash_size,
        "read the real CDHash");
    uint8_t digest[cdhash_size + 1] = {0};
    memcpy(digest, CFDataGetBytePtr(hash), cdhash_size);
    char identifier[256];
    CFStringRef code_identifier = CFDictionaryGetValue(info, kSecCodeInfoIdentifier);
    require(code_identifier && CFGetTypeID(code_identifier) == CFStringGetTypeID() &&
        CFStringGetCString(code_identifier, identifier, sizeof(identifier), kCFStringEncodingUTF8),
        "read the real signing identifier");
    char team[11] = "A123456789";
    CFStringRef code_team = CFDictionaryGetValue(info, kSecCodeInfoTeamIdentifier);
    if (signed_fixture) {
        require(code_team && CFGetTypeID(code_team) == CFStringGetTypeID() &&
            CFStringGetCString(code_team, team, sizeof(team), kCFStringEncodingASCII) &&
            strlen(team) == sizeof(team) - 1, "read the real signing team");
    } else {
        require(!code_team || (CFGetTypeID(code_team) == CFStringGetTypeID() &&
            CFStringGetLength(code_team) == 0), "ad hoc fixture must have no signing team");
    }
    CFRelease(info);

    int pair[2];
    require(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0, "create private socketpair");
    audit_token_t peer;
    socklen_t length = sizeof(peer);
    require(getsockopt(pair[0], SOL_LOCAL, LOCAL_PEERTOKEN, &peer, &length) == 0 &&
        length == sizeof(peer), "read peer audit token from socketpair");
    close(pair[0]);
    close(pair[1]);

    require(fskit_peer_task_matches(NULL, team, identifier, digest, cdhash_size) == signed_fixture,
        "self accepts only the hardened signed fixture");
    require(fskit_peer_task_matches(&peer, team, identifier, digest, cdhash_size) == signed_fixture,
        "peer audit token accepts only the hardened signed fixture");
    static const audit_token_t invalid_peer = {0};
    require(!fskit_peer_task_matches(&invalid_peer, team, identifier, digest, cdhash_size),
        "reject an invalid audit token");
    require(!fskit_peer_task_matches(NULL, NULL, identifier, digest, cdhash_size),
        "reject null team");
    require(!fskit_peer_task_matches(NULL, team, NULL, digest, cdhash_size),
        "reject null identifier");
    require(!fskit_peer_task_matches(NULL, team, identifier, NULL, cdhash_size),
        "reject null CDHash");
    require(!fskit_peer_task_matches(NULL, team, identifier, digest, cdhash_size - 1),
        "reject truncated CDHash");
    require(!fskit_peer_task_matches(NULL, team, identifier, digest, cdhash_size + 1),
        "reject oversized CDHash");
    static const char invalid_utf8[] = { (char)0xff, '\0' };
    require(!fskit_peer_task_matches(NULL, invalid_utf8, identifier, digest, cdhash_size),
        "reject non-UTF-8 team");
    require(!fskit_peer_task_matches(NULL, team, invalid_utf8, digest, cdhash_size),
        "reject non-UTF-8 identifier");
    require(!fskit_peer_task_matches(NULL, "", identifier, digest, cdhash_size),
        "reject empty team");
    require(!fskit_peer_task_matches(NULL, team, "", digest, cdhash_size),
        "reject empty identifier");

    if (signed_fixture) {
        check_cross_process_peer(argv[0], team, identifier, digest);
        const char original = team[0];
        team[0] = team[0] == 'A' ? 'B' : 'A';
        require(!fskit_peer_task_matches(&peer, team, identifier, digest, cdhash_size),
            "reject a different signing team");
        team[0] = original;
        require(!fskit_peer_task_matches(&peer, team, "org.example.openzfs.other", digest, cdhash_size),
            "reject a different signing identifier");
        digest[0] ^= 0x80;
        require(!fskit_peer_task_matches(NULL, team, identifier, digest, cdhash_size),
            "self rejects an altered CDHash");
        require(!fskit_peer_task_matches(&peer, team, identifier, digest, cdhash_size),
            "peer audit token rejects an altered CDHash");
    }
    puts(signed_fixture ? "FSKit signed peer-task binding cases passed." :
        "FSKit ad hoc peer-task binding cases passed.");
    return 0;
}
