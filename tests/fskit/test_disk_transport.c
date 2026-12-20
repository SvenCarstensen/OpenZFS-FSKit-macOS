// SPDX-License-Identifier: CDDL-1.0
#include <assert.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <sys/stat.h>
#include <string.h>

/* Model the IOService path of a GPT ZFS partition without opening a device. */
enum {
	PARTITION = 1,
	SCHEME,
	WHOLE,
	CHILDREN,
};

static CFMutableDictionaryRef registry[WHOLE + 1];
static bool partition_seen, name_available;

static CFTypeRef
fixture_property(io_registry_entry_t entry, CFStringRef key,
    CFAllocatorRef allocator, IOOptionBits options)
{
	assert((entry == WHOLE || entry == PARTITION) && !allocator && !options);
	CFTypeRef value = CFDictionaryGetValue(registry[entry], key);
	return (value ? CFRetain(value) : NULL);
}

static CFTypeRef
fixture_search(io_registry_entry_t entry, const io_name_t plane,
    CFStringRef key, CFAllocatorRef allocator, IOOptionBits options)
{
	assert(entry == WHOLE && !strcmp(plane, kIOServicePlane));
	assert(options == (kIORegistryIterateRecursively | kIORegistryIterateParents));
	return (fixture_property(entry, key, allocator, 0));
}

static kern_return_t
fixture_name(io_registry_entry_t entry, io_name_t name)
{
	assert(entry == WHOLE);
	if (!name_available)
		return (KERN_FAILURE);
	strlcpy(name, "Synthetic Media", sizeof (io_name_t));
	return (KERN_SUCCESS);
}

static kern_return_t
fixture_id(io_registry_entry_t entry, uint64_t *id)
{
	assert(entry == WHOLE || entry == PARTITION);
	*id = entry;
	return (KERN_SUCCESS);
}

static kern_return_t
fixture_parent(io_registry_entry_t entry, const io_name_t plane,
    io_registry_entry_t *parent)
{
	assert((entry == PARTITION || entry == SCHEME) &&
	    !strcmp(plane, kIOServicePlane));
	*parent = entry == PARTITION ? SCHEME : WHOLE;
	return (KERN_SUCCESS);
}

static kern_return_t
fixture_children(io_registry_entry_t entry, const io_name_t plane,
    io_iterator_t *iterator)
{
	assert(entry == SCHEME && !strcmp(plane, kIOServicePlane));
	*iterator = CHILDREN;
	partition_seen = false;
	return (KERN_SUCCESS);
}

static io_object_t
fixture_next(io_iterator_t iterator)
{
	assert(iterator == CHILDREN);
	if (partition_seen)
		return (0);
	partition_seen = true;
	return (PARTITION);
}

static boolean_t
fixture_valid(io_iterator_t iterator)
{
	assert(iterator == CHILDREN);
	return (true);
}

static boolean_t
fixture_conforms(io_object_t entry, const io_name_t class)
{
	return (entry == SCHEME ? !strcmp(class, "IOGUIDPartitionScheme") :
	    entry == WHOLE && !strcmp(class, "IOMedia"));
}

static kern_return_t
fixture_release(io_object_t entry)
{
	assert(entry == PARTITION || entry == SCHEME || entry == WHOLE ||
	    entry == CHILDREN);
	return (KERN_SUCCESS);
}

static int
fixture_stat(const char *path, struct stat *st)
{
	assert(!strcmp(path, "/dev/rdisk42s2"));
	memset(st, 0, sizeof (*st));
	st->st_mode = S_IFCHR;
	st->st_rdev = makedev(12, 42);
	return (0);
}

#define IORegistryEntryCreateCFProperty fixture_property
#define IORegistryEntrySearchCFProperty fixture_search
#define IORegistryEntryGetName fixture_name
#define IORegistryEntryGetRegistryEntryID fixture_id
#define IORegistryEntryGetParentEntry fixture_parent
#define IORegistryEntryGetChildIterator fixture_children
#define IOIteratorNext fixture_next
#define IOIteratorIsValid fixture_valid
#define IOObjectConformsTo fixture_conforms
#define IOObjectRelease fixture_release
#define lstat fixture_stat
#include "../../cmd/os/macos/zfsd/fskit_disks.c"
#undef lstat
#undef IOObjectRelease
#undef IOObjectConformsTo
#undef IOIteratorIsValid
#undef IOIteratorNext
#undef IORegistryEntryGetChildIterator
#undef IORegistryEntryGetParentEntry
#undef IORegistryEntryGetRegistryEntryID
#undef IORegistryEntryGetName
#undef IORegistryEntrySearchCFProperty
#undef IORegistryEntryCreateCFProperty

static CFMutableDictionaryRef
dictionary(void)
{
	CFMutableDictionaryRef result = CFDictionaryCreateMutable(NULL, 0,
	    &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
	assert(result);
	return (result);
}

static void
set_protocol(CFTypeRef bus, CFTypeRef location)
{
	CFMutableDictionaryRef protocol = dictionary();
	if (bus)
		CFDictionarySetValue(protocol, CFSTR("Physical Interconnect"), bus);
	if (location)
		CFDictionarySetValue(protocol,
		    CFSTR("Physical Interconnect Location"), location);
	CFDictionarySetValue(registry[WHOLE], CFSTR("Protocol Characteristics"),
	    protocol);
	CFRelease(protocol);
}

static void
set_device(CFStringRef product, CFStringRef medium)
{
	CFMutableDictionaryRef device = dictionary();
	CFDictionarySetValue(device, CFSTR("Product Name"), product);
	CFDictionarySetValue(device, CFSTR("Medium Type"), medium);
	CFDictionarySetValue(registry[WHOLE], CFSTR("Device Characteristics"), device);
	CFRelease(device);
}

static void
check(bool image, bool read_only, int expected)
{
	fskit_disk_t disk = { 0 };
	assert(inspect(PARTITION, image, false, read_only, &disk) == expected);
	if (!expected) {
		assert(disk.partition == PARTITION && disk.parent == WHOLE);
		assert(disk.device == makedev(12, 42));
	}
}

int
main(void)
{
	CFMutableDictionaryRef media = registry[PARTITION] = dictionary();
	CFMutableDictionaryRef whole = registry[WHOLE] = dictionary();
	CFDictionarySetValue(media, CFSTR("Whole"), kCFBooleanFalse);
	CFDictionarySetValue(media, CFSTR("Leaf"), kCFBooleanTrue);
	CFDictionarySetValue(media, CFSTR("Content Hint"), CFSTR(GPT_ZFS));
	CFDictionarySetValue(media, CFSTR("Content"), CFSTR(GPT_ZFS));
	CFDictionarySetValue(media, CFSTR("Open"), kCFBooleanFalse);
	CFDictionarySetValue(media, CFSTR("BSD Name"), CFSTR("disk42s2"));
	int major_id = 12, minor_id = 42;
	CFNumberRef major = CFNumberCreate(NULL, kCFNumberIntType, &major_id);
	CFNumberRef minor = CFNumberCreate(NULL, kCFNumberIntType, &minor_id);
	CFDictionarySetValue(media, CFSTR("BSD Major"), major);
	CFDictionarySetValue(media, CFSTR("BSD Minor"), minor);
	CFRelease(major);
	CFRelease(minor);
	CFDictionarySetValue(media, CFSTR("Writable"), kCFBooleanTrue);
	CFDictionarySetValue(whole, CFSTR("Writable"), kCFBooleanTrue);
	CFDictionarySetValue(whole, CFSTR("Whole"), kCFBooleanTrue);
	CFDictionarySetValue(whole, CFSTR("Content"), CFSTR("GUID_partition_scheme"));

	check(false, false, ENODEV);
	CFDictionarySetValue(whole, CFSTR("Protocol Characteristics"), CFSTR("USB"));
	check(false, false, ENODEV);
	const CFStringRef buses[] = {CFSTR("USB"), CFSTR("Thunderbolt"),
		CFSTR("PCI-Express"), CFSTR("SATA"), CFSTR("Serial ATA"),
		CFSTR("FireWire"), CFSTR("SAS"), CFSTR("USB 4"),
		CFSTR("Thunderbolt 3"), CFSTR("Thunderbolt 4")};
	for (size_t i = 0; i < sizeof (buses) / sizeof (buses[0]); i++) {
		set_protocol(buses[i], CFSTR("External"));
		check(false, false, 0);
		set_protocol(buses[i], CFSTR("Internal"));
		check(false, false, ENODEV);
	}
	set_protocol(CFSTR("usb"), CFSTR("external"));
	set_device(CFSTR("Generic enclosure"), CFSTR("Rotational"));
	check(false, false, 0);
	set_device(CFSTR("Another enclosure"), CFSTR("Solid State"));
	check(false, false, 0);
	const CFTypeRef rejected[] = {NULL, kCFBooleanTrue, CFSTR("Network"),
		CFSTR("USB Storage"), CFSTR("Virtual Interface")};
	for (size_t i = 0; i < sizeof (rejected) / sizeof (rejected[0]); i++) {
		set_protocol(rejected[i], CFSTR("External"));
		check(false, false, ENODEV);
	}
	const CFTypeRef locations[] = {NULL, CFSTR("Internal/External"),
		kCFBooleanTrue};
	for (size_t i = 0; i < sizeof (locations) / sizeof (locations[0]); i++) {
		set_protocol(CFSTR("USB"), locations[i]);
		check(false, true, ENODEV);
	}

	set_protocol(CFSTR("USB"), CFSTR("External"));
	const CFTypeRef not_writable[] = {NULL, kCFBooleanFalse, CFSTR("true")};
	for (size_t i = 0; i < sizeof (not_writable) / sizeof (not_writable[0]); i++) {
		const io_registry_entry_t entries[] = {WHOLE, PARTITION};
		for (size_t j = 0; j < sizeof (entries) / sizeof (entries[0]); j++) {
			CFMutableDictionaryRef entry = registry[entries[j]];
			if (not_writable[i])
				CFDictionarySetValue(entry, CFSTR("Writable"), not_writable[i]);
			else
				CFDictionaryRemoveValue(entry, CFSTR("Writable"));
			check(false, false, ENODEV);
			check(false, true, 0);
			CFDictionarySetValue(entry, CFSTR("Writable"), kCFBooleanTrue);
		}
	}

	name_available = true;
	set_protocol(CFSTR("Virtual Interface"), NULL);
	check(true, false, ENODEV);
	CFDictionaryRemoveValue(media, CFSTR("Writable"));
	CFDictionaryRemoveValue(whole, CFSTR("Writable"));
	set_device(CFSTR("Disk Image"), CFSTR("Solid State"));
	check(true, false, 0);
	check(false, true, ENODEV);
	set_protocol(CFSTR("USB"), CFSTR("External"));
	check(true, true, ENODEV);

	CFRelease(media);
	CFRelease(whole);
	puts("disk transport synthetic cases passed");
	return (0);
}
