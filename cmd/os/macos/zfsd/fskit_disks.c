// SPDX-License-Identifier: CDDL-1.0
#define FSKIT_NO_POSIX_WRAPPER
#include <CoreFoundation/CoreFoundation.h>
#include <DiskArbitration/DiskArbitration.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/storage/IOMedia.h>
#include <IOKit/storage/IOStorageDeviceCharacteristics.h>
#include <IOKit/storage/IOStorageProtocolCharacteristics.h>
#include <dispatch/dispatch.h>
#include <sys/stat.h>
#include <sys/file.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include "fskit_disks.h"

#define GPT_ZFS "6A898CC3-1DD2-11B2-99A6-080020736631"
#define GPT_EFI "C12A7328-F81F-11D2-BA4B-00A0C93EC93B"

const fskit_disk_create_t *
fskit_disk_create_request(const char *operation, bool confirmed)
{
	static const fskit_disk_create_t requests[] = {
		{"create", "create-confirmed", "raidz1", 4},
		{"create-mirror", "create-mirror-confirmed", "mirror", 2},
		{"create-raidz1", "create-raidz1-confirmed", "raidz1", 2},
		{"create-raidz2", "create-raidz2-confirmed", "raidz2", 3},
		{"create-raidz3", "create-raidz3-confirmed", "raidz3", 4},
	};
	for (size_t i = 0; i < sizeof (requests) / sizeof (requests[0]); i++) {
		const fskit_disk_create_t *request = &requests[i];
		if (!strcmp(operation, confirmed ? request->confirmed_operation :
		    request->operation))
			return (request);
	}
	return (NULL);
}

int
fskit_disk_member_count(char *const *refs)
{
	int members = 0;
	while (members < FSKIT_DISKS && strcmp(refs[members], "."))
		members++;
	if (members < 2)
		return (0);
	for (int i = members; i < FSKIT_DISKS; i++)
		if (strcmp(refs[i], "."))
			return (0);
	return (members);
}

static int
parse_uuid(const char *value, uuid_t uuid)
{
	return (strlen(value) != sizeof (uuid_string_t) - 1 ||
	    uuid_parse(value, uuid) || uuid_is_null(uuid) ? EINVAL : 0);
}

int
fskit_disk_parse_selection(char *const *refs, bool read_only,
    const uuid_t absent, uuid_t *ids, unsigned int *selected)
{
	int members = fskit_disk_member_count(refs);
	bool omitted = false;
	unsigned int slots = 0;
	if (!members)
		return (EINVAL);
	for (int i = 0; i < members; i++) {
		if (!strcmp(refs[i], "-")) {
			if (!read_only || omitted || absent)
				return (EINVAL);
			omitted = true;
			continue;
		}
		if (parse_uuid(refs[i], ids[i]) ||
		    (absent && !uuid_compare(absent, ids[i])))
			return (EINVAL);
		for (int j = 0; j < i; j++)
			if ((slots & (1U << j)) && !uuid_compare(ids[i], ids[j]))
				return (EINVAL);
		slots |= 1U << i;
	}
	*selected = slots;
	return (0);
}

static int
parse_nonzero_uint64(const char *value, uint64_t limit, uint64_t *number)
{
	if (!*value || strspn(value, "0123456789") != strlen(value))
		return (EINVAL);
	errno = 0;
	uintmax_t parsed = strtoumax(value, NULL, 10);
	if (errno || !parsed || parsed > limit)
		return (EINVAL);
	*number = (uint64_t)parsed;
	return (0);
}

bool
fskit_disk_valid_pool_name(const char *pool)
{
	/* Match the ASCII pool-name grammar of the disk operator. */
	size_t length = strlen(pool);
	if (length > 63 ||
	    !(('a' <= pool[0] && pool[0] <= 'z') ||
	    ('A' <= pool[0] && pool[0] <= 'Z')) ||
	    strspn(pool, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
	    "0123456789_.-") != length || strcmp(pool, "mirror") == 0 ||
	    strcmp(pool, "raidz") == 0 || strcmp(pool, "draid") == 0 ||
	    strcmp(pool, "spare") == 0 || strcmp(pool, "log") == 0)
		return (false);
	return (true);
}

int
fskit_disk_parse_pool_guid(const char *pool, const char *value, uint64_t *guid)
{
	if (!fskit_disk_valid_pool_name(pool))
		return (EINVAL);
	return (parse_nonzero_uint64(value, UINT64_MAX, guid));
}

int
fskit_disk_parse_rename(const char *pool, const char *value,
    const char *new_name, uint64_t *guid)
{
	if (!fskit_disk_valid_pool_name(new_name) || !strcmp(pool, new_name))
		return (EINVAL);
	return (fskit_disk_parse_pool_guid(pool, value, guid));
}

int
fskit_disk_parse_rebuild(const char *pool, char *const *extra,
    fskit_rebuild_t *rebuild)
{
	if (strlen(extra[0]) != 1 || extra[0][0] < '1' ||
	    extra[0][0] > '0' + FSKIT_DISKS ||
	    parse_uuid(extra[1], rebuild->old_uuid) ||
	    fskit_disk_parse_pool_guid(pool, extra[2],
	    &rebuild->expected_guid) ||
	    parse_nonzero_uint64(extra[3], INT64_MAX, &rebuild->minimum_bytes))
		return (EINVAL);
	rebuild->target = extra[0][0] - '1';
	return (0);
}

int
fskit_disk_protect_write(void)
{
	/*
	 * Ignored dispositions survive exec. SIGPIPE also protects progress
	 * reporting if the invoking process or its output reader goes away.
	 */
	struct sigaction action = { .sa_handler = SIG_IGN };
	sigemptyset(&action.sa_mask);
	if (sigaction(SIGINT, &action, NULL) ||
	    sigaction(SIGHUP, &action, NULL) ||
	    sigaction(SIGTERM, &action, NULL) ||
	    sigaction(SIGPIPE, &action, NULL))
		return (errno);
	return (0);
}

static bool
string_is(CFTypeRef value, CFStringRef expected)
{
	return (value && CFGetTypeID(value) == CFStringGetTypeID() &&
	    CFStringCompare(value, expected, kCFCompareCaseInsensitive) ==
	    kCFCompareEqualTo);
}

static bool
property(io_registry_entry_t media, CFStringRef key, CFTypeRef value)
{
	CFTypeRef prop = IORegistryEntryCreateCFProperty(media, key, NULL, 0);
	if (!prop)
		return (false);
	bool ok = CFGetTypeID(value) == CFStringGetTypeID() ?
	    string_is(prop, value) : CFEqual(value, prop);
	CFRelease(prop);
	return (ok);
}

static bool
physical_interconnect(CFTypeRef bus)
{
	static const CFStringRef buses[] = {
		CFSTR(kIOPropertyPhysicalInterconnectTypeUSB),
		CFSTR("USB 4"),
		CFSTR("Thunderbolt"),
		CFSTR("Thunderbolt 3"),
		CFSTR("Thunderbolt 4"),
		CFSTR(kIOPropertyPhysicalInterconnectTypePCIExpress),
		CFSTR(kIOPropertyPhysicalInterconnectTypeSerialATA),
		CFSTR("Serial ATA"),
		CFSTR(kIOPropertyPhysicalInterconnectTypeFireWire),
		CFSTR(kIOPropertyPhysicalInterconnectTypeSerialAttachedSCSI),
	};
	for (size_t i = 0; i < sizeof (buses) / sizeof (buses[0]); i++) {
		if (string_is(bus, buses[i]))
			return (true);
	}
	return (false);
}

static bool
transport(io_registry_entry_t whole, bool image)
{
	io_name_t name;
	if (image && IORegistryEntryGetName(whole, name) != KERN_SUCCESS)
		return (false);
	CFTypeRef proto = IORegistryEntrySearchCFProperty(whole, kIOServicePlane,
	    CFSTR(kIOPropertyProtocolCharacteristicsKey), NULL,
	    kIORegistryIterateRecursively | kIORegistryIterateParents);
	if (!proto)
		return (false);
	if (CFGetTypeID(proto) != CFDictionaryGetTypeID()) {
		CFRelease(proto);
		return (false);
	}
	CFTypeRef bus = CFDictionaryGetValue(proto,
	    CFSTR(kIOPropertyPhysicalInterconnectTypeKey));
	bool ok;
	if (image) {
		CFTypeRef device = IORegistryEntrySearchCFProperty(whole,
		    kIOServicePlane, CFSTR(kIOPropertyDeviceCharacteristicsKey),
		    NULL, kIORegistryIterateRecursively | kIORegistryIterateParents);
		ok = string_is(bus, CFSTR(kIOPropertyPhysicalInterconnectTypeVirtual)) &&
		    device && CFGetTypeID(device) == CFDictionaryGetTypeID() &&
		    string_is(CFDictionaryGetValue(device, CFSTR(kIOPropertyProductNameKey)),
		    CFSTR("Disk Image"));
		if (device)
			CFRelease(device);
	} else {
		ok = physical_interconnect(bus) &&
		    string_is(CFDictionaryGetValue(proto,
		    CFSTR(kIOPropertyPhysicalInterconnectLocationKey)),
		    CFSTR(kIOPropertyExternalKey));
	}
	CFRelease(proto);
	return (ok);
}

/* No APFS containers, unknown siblings, additional data partitions or
 * active consumers. An optional unmounted EFI partition is permitted. */
static bool
siblings_safe(io_registry_entry_t scheme, uint64_t selected)
{
	io_iterator_t iterator;
	if (IORegistryEntryGetChildIterator(scheme, kIOServicePlane,
	    &iterator) != KERN_SUCCESS)
		return (false);
	bool seen = false, ok = true;
	int efi = 0;
	io_registry_entry_t child;
	while ((child = IOIteratorNext(iterator))) {
		uint64_t id;
		if (IORegistryEntryGetRegistryEntryID(child, &id) != KERN_SUCCESS)
			ok = false;
		else if (id == selected)
			seen = true;
		else if (!IOObjectConformsTo(child, "IOMedia") ||
		    !property(child, CFSTR("Content Hint"), CFSTR(GPT_EFI)) ||
		    !property(child, CFSTR("Leaf"), kCFBooleanTrue) ||
		    !property(child, CFSTR("Open"), kCFBooleanFalse) || ++efi > 1)
			ok = false;
		IOObjectRelease(child);
	}
	ok = ok && seen && IOIteratorIsValid(iterator);
	IOObjectRelease(iterator);
	return (ok);
}

static int
inspect(io_registry_entry_t media, bool image, bool opened, bool read_only,
    fskit_disk_t *disk)
{
	io_registry_entry_t scheme = 0, whole = 0;
	int result = ENODEV;
	if (!property(media, CFSTR("Whole"), kCFBooleanFalse) ||
	    !property(media, CFSTR("Leaf"), kCFBooleanTrue) ||
	    !property(media, CFSTR("Content Hint"), CFSTR(GPT_ZFS)) ||
	    !property(media, CFSTR("Content"), CFSTR(GPT_ZFS)) ||
	    !property(media, CFSTR("Open"), opened ? kCFBooleanTrue : kCFBooleanFalse) ||
	    IORegistryEntryGetRegistryEntryID(media, &disk->partition) ||
	    IORegistryEntryGetParentEntry(media, kIOServicePlane, &scheme) ||
	    !IOObjectConformsTo(scheme, "IOGUIDPartitionScheme") ||
	    !siblings_safe(scheme, disk->partition) ||
	    IORegistryEntryGetParentEntry(scheme, kIOServicePlane, &whole) ||
	    !IOObjectConformsTo(whole, "IOMedia") ||
	    !property(whole, CFSTR("Whole"), kCFBooleanTrue) ||
	    !property(whole, CFSTR("Content"), CFSTR("GUID_partition_scheme")) ||
	    IORegistryEntryGetRegistryEntryID(whole, &disk->parent) ||
	    !transport(whole, image) ||
	    (!image && !read_only &&
	    (!property(whole, CFSTR(kIOMediaWritableKey), kCFBooleanTrue) ||
	    !property(media, CFSTR(kIOMediaWritableKey), kCFBooleanTrue))))
		goto done;
	CFStringRef bsd = IORegistryEntryCreateCFProperty(media,
	    CFSTR("BSD Name"), NULL, 0);
	char name[48], extra;
	unsigned int unit, slice;
	if (!bsd)
		goto done;
	bool ok = CFGetTypeID(bsd) == CFStringGetTypeID() &&
	    CFStringGetCString(bsd, name, sizeof (name), kCFStringEncodingASCII) &&
	    sscanf(name, "disk%us%u%c", &unit, &slice, &extra) == 2 && slice;
	CFRelease(bsd);
	if (!ok)
		goto done;
	snprintf(disk->path, sizeof (disk->path), "/dev/rdisk%us%u", unit, slice);
	struct stat st;
	if (strcmp(name, disk->path + 6) || lstat(disk->path, &st) ||
	    !S_ISCHR(st.st_mode))
		goto done;
	int major_id = major(st.st_rdev), minor_id = minor(st.st_rdev);
	CFNumberRef ma = CFNumberCreate(NULL, kCFNumberIntType, &major_id);
	CFNumberRef mi = CFNumberCreate(NULL, kCFNumberIntType, &minor_id);
	if (property(media, CFSTR("BSD Major"), ma) &&
	    property(media, CFSTR("BSD Minor"), mi)) {
		disk->device = st.st_rdev;
		result = 0;
	}
	CFRelease(ma);
	CFRelease(mi);
done:
	if (whole)
		IOObjectRelease(whole);
	if (scheme)
		IOObjectRelease(scheme);
	return (result);
}

int
fskit_disk_resolve(char *const *refs, bool image, bool opened,
    bool read_only, const uuid_t absent, fskit_disk_t *set)
{
	io_iterator_t iterator;
	uuid_t ids[FSKIT_DISKS];
	unsigned int selected;
	int members = fskit_disk_member_count(refs);
	int err = fskit_disk_parse_selection(refs, read_only, absent, ids, &selected);
	if (err)
		return (err);
	memset(set, 0, sizeof (*set) * FSKIT_DISKS);
	for (int i = 0; i < FSKIT_DISKS; i++) {
		set[i].fd = -1;
		set[i].unused = i >= members;
		set[i].omitted = !set[i].unused && !(selected & (1U << i));
	}
	/*
	 * Check the old UUID on every IOService, including disks without
	 * a registered service. Only IOMedia can satisfy a selected slot.
	 */
	kern_return_t kr = absent ? IORegistryCreateIterator(kIOMainPortDefault,
	    kIOServicePlane, kIORegistryIterateRecursively, &iterator) :
	    IOServiceGetMatchingServices(kIOMainPortDefault,
	    IOServiceMatching("IOMedia"), &iterator);
	if (kr != KERN_SUCCESS || !iterator)
		return (EIO);
	io_registry_entry_t media;
	while (!err && (media = IOIteratorNext(iterator))) {
		CFStringRef value = IORegistryEntryCreateCFProperty(media,
		    CFSTR("UUID"), NULL, 0);
		uuid_string_t text;
		uuid_t found;
		if (value && CFGetTypeID(value) == CFStringGetTypeID() &&
		    CFStringGetCString(value, text, sizeof (text),
		    kCFStringEncodingASCII) &&
		    !uuid_parse(text, found)) {
			if (absent && !uuid_compare(absent, found))
				err = EBUSY;
			for (int i = 0; i < members && !err; i++) {
				if (set[i].omitted || uuid_compare(ids[i], found))
					continue;
				if (IOObjectConformsTo(media, "IOMedia"))
					err = set[i].partition ? EEXIST :
					    inspect(media, image, opened, read_only,
					    &set[i]);
				break;
			}
		}
		if (value)
			CFRelease(value);
		IOObjectRelease(media);
	}
	if (!IOIteratorIsValid(iterator))
		err = EAGAIN;
	IOObjectRelease(iterator);
	for (int i = 0; !err && i < members; i++) {
		if (set[i].omitted)
			continue;
		if (!set[i].parent || !set[i].partition)
			return (ENODEV);
		for (int j = 0; j < i; j++)
			if (!set[j].omitted &&
			    (set[j].parent == set[i].parent ||
			    set[j].device == set[i].device))
				return (EINVAL);
	}
	return (err);
}

int
fskit_disk_check(const fskit_disk_t *media, int fd, bool read_only)
{
	if (media->unused)
		return (fd == -1 ? 0 : EINVAL);
	if (media->omitted)
		return (read_only && fd == -1 ? 0 : EINVAL);
	int flags = fcntl(fd, F_GETFL);
	if (flags < 0)
		return (errno);
	if ((flags & O_ACCMODE) != (read_only ? O_RDONLY : O_RDWR))
		return (EACCES);
	struct stat st;
	if (fstat(fd, &st) || !S_ISCHR(st.st_mode) ||
	    st.st_rdev != media->device)
		return (ENODEV);
	if (flock(fd, LOCK_EX | LOCK_NB))
		return (errno);
	return (0);
}

static DASessionRef session;
static DADiskRef disks[FSKIT_DISKS];
static dispatch_semaphore_t response;
static int claim_error;
static bool claimed[FSKIT_DISKS];

static DADissenterRef
keep_claim(DADiskRef disk, void *ctx)
{
	(void) disk;
	(void) ctx;
	return (DADissenterCreate(NULL, kDAReturnBusy, CFSTR("OpenZFS pool active")));
}

static void
received(DADiskRef disk, DADissenterRef dissenter, void *ctx)
{
	(void) disk;
	(void) ctx;
	claim_error = dissenter ? EBUSY : 0;
	dispatch_semaphore_signal(response);
}

int
fskit_disk_claim(const fskit_disk_t *set)
{
	session = DASessionCreate(NULL);
	if (!session)
		return (EIO);
	response = dispatch_semaphore_create(0);
	DASessionSetDispatchQueue(session,
	    dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0));
	for (int i = 0; i < FSKIT_DISKS; i++) {
		if (set[i].omitted || set[i].unused)
			continue;
		disks[i] = DADiskCreateFromBSDName(NULL, session, set[i].path + 6);
		if (!disks[i])
			return (ENODEV);
		DADiskClaim(disks[i], kDADiskClaimOptionDefault, keep_claim,
		    NULL, received, NULL);
		if (dispatch_semaphore_wait(response,
		    dispatch_time(DISPATCH_TIME_NOW, 45 * NSEC_PER_SEC)))
			return (ETIMEDOUT);
		if (claim_error)
			return (claim_error);
		claimed[i] = true;
	}
	return (0);
}

void
fskit_disk_release(void)
{
	for (int i = 0; i < FSKIT_DISKS; i++) {
		if (disks[i]) {
			if (claimed[i])
				DADiskUnclaim(disks[i]);
			CFRelease(disks[i]);
			disks[i] = NULL;
		}
	}
	if (session) {
		DASessionSetDispatchQueue(session, NULL);
		CFRelease(session);
		session = NULL;
	}
	/* The service exits after a single operation. A timed-out callback
	 * may still use the semaphore until process exit. */
}
