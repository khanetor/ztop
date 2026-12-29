#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOBSD.h>
#include <IOKit/IOKitLib.h>
#include <libproc.h>
#include <mach/mach.h>
#include <net/if.h>
#include <net/route.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/sysctl.h>

typedef const void *HIDRef;
HIDRef IOHIDEventSystemClientCreate(CFAllocatorRef);
int IOHIDEventSystemClientSetMatching(HIDRef, CFDictionaryRef);
CFArrayRef IOHIDEventSystemClientCopyServices(HIDRef);
CFTypeRef IOHIDServiceClientCopyProperty(HIDRef, CFStringRef);
HIDRef IOHIDServiceClientCopyEvent(HIDRef, int64_t, int32_t, int64_t);
double IOHIDEventGetFloatValue(HIDRef, int32_t);

typedef struct IOReportSubscription *IOReportSubscriptionRef;
CFMutableDictionaryRef IOReportCopyChannelsInGroup(CFStringRef, CFStringRef, uint64_t, uint64_t, uint64_t);
IOReportSubscriptionRef IOReportCreateSubscription(void *, CFMutableDictionaryRef, CFMutableDictionaryRef *, uint64_t, CFTypeRef);
CFDictionaryRef IOReportCreateSamples(IOReportSubscriptionRef, CFMutableDictionaryRef, CFTypeRef);
CFDictionaryRef IOReportCreateSamplesDelta(CFDictionaryRef, CFDictionaryRef, CFTypeRef);
CFStringRef IOReportChannelGetChannelName(CFDictionaryRef);
int IOReportStateGetCount(CFDictionaryRef);
int64_t IOReportStateGetResidency(CFDictionaryRef, int);

struct ztop_temp {
    char name[64];
    double celsius;
};

struct ztop_disk {
    char name[64];
    char mount[256];
    uint64_t total, free, read, written;
    int has_io;
};

static int dict_u64(CFDictionaryRef dict, CFStringRef key, uint64_t *out) {
    CFTypeRef number = CFDictionaryGetValue(dict, key);
    int64_t value;
    if (!number || CFGetTypeID(number) != CFNumberGetTypeID() ||
        !CFNumberGetValue(number, kCFNumberSInt64Type, &value) || value < 0) return 0;
    *out = value;
    return 1;
}

int ztop_cpus(uint32_t (*ticks)[4], int max) {
    natural_t cores;
    processor_info_array_t info;
    mach_msg_type_number_t count;
    mach_port_t host = mach_host_self();
    kern_return_t status = host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &cores, &info, &count);
    mach_port_deallocate(mach_task_self(), host);
    if (status != KERN_SUCCESS) return 0;
    int n = (int)cores < max ? (int)cores : max;
    for (int i = 0; i < n; i++) {
        const integer_t *core = info + i * CPU_STATE_MAX;
        ticks[i][0] = core[CPU_STATE_USER];
        ticks[i][1] = core[CPU_STATE_SYSTEM];
        ticks[i][2] = core[CPU_STATE_NICE];
        ticks[i][3] = core[CPU_STATE_IDLE];
    }
    vm_deallocate(mach_task_self(), (vm_address_t)info, count * sizeof(integer_t));
    return n;
}

int ztop_memory(uint64_t *used, uint64_t *total) {
    vm_statistics64_data_t vm;
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    vm_size_t page_size;
    size_t size = sizeof(*total);
    if (sysctlbyname("hw.memsize", total, &size, NULL, 0) != 0 || !*total) return 0;
    mach_port_t host = mach_host_self();
    kern_return_t page_status = host_page_size(host, &page_size);
    kern_return_t status = host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&vm, &count);
    mach_port_deallocate(mach_task_self(), host);
    if (status != KERN_SUCCESS || page_status != KERN_SUCCESS) return 0;
    uint64_t pages = (uint64_t)vm.internal_page_count + vm.wire_count + vm.compressor_page_count;
    *used = (pages > vm.purgeable_count ? pages - vm.purgeable_count : 0) * page_size;
    return 1;
}

int ztop_swap(uint64_t *used, uint64_t *total) {
    struct xsw_usage swap;
    size_t size = sizeof(swap);
    if (sysctlbyname("vm.swapusage", &swap, &size, NULL, 0) != 0) return 0;
    *used = swap.xsu_used;
    *total = swap.xsu_total;
    return 1;
}

int ztop_gpu(void) {
    io_iterator_t devices;
    CFMutableDictionaryRef match = IOServiceMatching("IOAccelerator");
    if (!match || IOServiceGetMatchingServices(kIOMainPortDefault, match, &devices) != KERN_SUCCESS) return -1;

    // shortcut: report the busiest GPU, split out devices when adding a GPU list.
    int busiest = -1;
    io_service_t device;
    while ((device = IOIteratorNext(devices))) {
        CFTypeRef stats = IORegistryEntryCreateCFProperty(device, CFSTR("PerformanceStatistics"), kCFAllocatorDefault, 0);
        IOObjectRelease(device);
        if (!stats) continue;
        uint64_t value;
        if (CFGetTypeID(stats) == CFDictionaryGetTypeID() &&
            dict_u64(stats, CFSTR("Device Utilization %"), &value) && value <= 100 && (int)value > busiest) {
            busiest = (int)value;
        }
        CFRelease(stats);
    }
    IOObjectRelease(devices);
    return busiest;
}

// The ANE energy counter stays at 0 on an M4 Pro even under load, so this reads the bandwidth histogram:
// the percentage of samples since the last call in which the ANE moved data faster than the lowest bin.
int ztop_ane(double *active) {
    static int ready;
    static IOReportSubscriptionRef subscription;
    static CFMutableDictionaryRef channels;
    static CFDictionaryRef previous;
    if (!ready) {
        ready = 1;
        CFMutableDictionaryRef wanted = IOReportCopyChannelsInGroup(CFSTR("PMP"), CFSTR("AF BW"), 0, 0, 0);
        if (wanted) {
            subscription = IOReportCreateSubscription(NULL, wanted, &channels, 0, NULL);
            CFRelease(wanted);
        }
    }
    if (!subscription || !channels) return 0;

    CFDictionaryRef current = IOReportCreateSamples(subscription, channels, NULL);
    if (!current) return 0;
    CFDictionaryRef delta = previous ? IOReportCreateSamplesDelta(previous, current, NULL) : NULL;
    if (previous) CFRelease(previous);
    previous = current;
    if (!delta) return 0;

    int found = 0;
    *active = 0;
    CFArrayRef list = CFDictionaryGetValue(delta, CFSTR("IOReportChannels"));
    for (CFIndex i = 0; list && i < CFArrayGetCount(list); i++) {
        CFDictionaryRef channel = CFArrayGetValueAtIndex(list, i);
        CFStringRef name = IOReportChannelGetChannelName(channel);
        if (!name || !CFStringHasPrefix(name, CFSTR("ANE")) || !CFStringHasSuffix(name, CFSTR("RD+WR"))) continue;
        found = 1;
        int64_t total = 0, busy = 0;
        for (int bin = 0; bin < IOReportStateGetCount(channel); bin++) {
            int64_t samples = IOReportStateGetResidency(channel, bin);
            if (samples <= 0) continue;
            total += samples;
            if (bin > 0) busy += samples;
        }
        if (total && 100.0 * busy / total > *active) *active = 100.0 * busy / total;
    }
    CFRelease(delta);
    return found;
}

int ztop_temps(struct ztop_temp *out, int max) {
    static HIDRef client;
    if (!client) {
        int page = 0xff00, usage = 5;
        CFNumberRef values[] = {
            CFNumberCreate(NULL, kCFNumberIntType, &page),
            CFNumberCreate(NULL, kCFNumberIntType, &usage),
        };
        CFStringRef keys[] = { CFSTR("PrimaryUsagePage"), CFSTR("PrimaryUsage") };
        CFDictionaryRef match = values[0] && values[1]
            ? CFDictionaryCreate(NULL, (const void **)keys, (const void **)values, 2,
                                 &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks)
            : NULL;
        if (values[0]) CFRelease(values[0]);
        if (values[1]) CFRelease(values[1]);
        if (!match) return 0;
        client = IOHIDEventSystemClientCreate(NULL);
        if (client) IOHIDEventSystemClientSetMatching(client, match);
        CFRelease(match);
        if (!client) return 0;
    }
    CFArrayRef services = IOHIDEventSystemClientCopyServices(client);
    if (!services) return 0;
    int count = 0;
    for (CFIndex i = 0; i < CFArrayGetCount(services); i++) {
        HIDRef service = CFArrayGetValueAtIndex(services, i);
        HIDRef event = IOHIDServiceClientCopyEvent(service, 15, 0, 0);
        if (!event) continue;
        double celsius = IOHIDEventGetFloatValue(event, 15 << 16);
        CFRelease(event);
        // Unconnected sensors report values such as -9201.
        if (!(celsius > 0 && celsius < 150)) continue;
        CFTypeRef product = IOHIDServiceClientCopyProperty(service, CFSTR("Product"));
        if (!product) continue;
        char name[64];
        int named = CFGetTypeID(product) == CFStringGetTypeID() &&
                    CFStringGetCString(product, name, sizeof(name), kCFStringEncodingUTF8);
        CFRelease(product);
        if (!named) continue;
        int slot = 0;
        while (slot < count && strcmp(out[slot].name, name) != 0) slot++;
        if (slot == count) {
            if (count == max) continue;
            memcpy(out[count].name, name, sizeof(name));
            out[count++].celsius = celsius;
        } else if (celsius > out[slot].celsius) {
            out[slot].celsius = celsius;
        }
    }
    CFRelease(services);
    return count;
}

static int disk_io(const char *bsd_name, uint64_t *read, uint64_t *written) {
    int ok = 0;
    io_registry_entry_t entry = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, bsd_name));
    while (entry && !IOObjectConformsTo(entry, "IOBlockStorageDriver")) {
        io_registry_entry_t parent = 0;
        IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent);
        IOObjectRelease(entry);
        entry = parent;
    }
    if (!entry) return 0;
    CFTypeRef stats = IORegistryEntryCreateCFProperty(entry, CFSTR("Statistics"), kCFAllocatorDefault, 0);
    IOObjectRelease(entry);
    if (!stats) return 0;
    if (CFGetTypeID(stats) == CFDictionaryGetTypeID())
        ok = dict_u64(stats, CFSTR("Bytes (Read)"), read) && dict_u64(stats, CFSTR("Bytes (Write)"), written);
    CFRelease(stats);
    return ok;
}

int ztop_disks(struct ztop_disk *out, int max) {
    struct statfs *mounts;
    int mounted = getmntinfo(&mounts, MNT_NOWAIT);
    int count = 0;
    for (int i = 0; i < mounted && count < max; i++) {
        if (strncmp(mounts[i].f_mntfromname, "/dev/", 5) != 0 || !mounts[i].f_blocks) continue;
        struct ztop_disk *disk = &out[count++];
        strlcpy(disk->name, mounts[i].f_mntfromname, sizeof(disk->name));
        strlcpy(disk->mount, mounts[i].f_mntonname, sizeof(disk->mount));
        disk->total = mounts[i].f_blocks * mounts[i].f_bsize;
        disk->free = mounts[i].f_bavail * mounts[i].f_bsize;
        disk->has_io = disk_io(disk->name + 5, &disk->read, &disk->written);
    }
    return count;
}

int ztop_process_io(int pid, uint64_t counters[3]) {
    struct rusage_info_v2 usage;
    if (proc_pid_rusage(pid, RUSAGE_INFO_V2, (rusage_info_t *)&usage) != 0) return 0;
    counters[0] = usage.ri_diskio_bytesread;
    counters[1] = usage.ri_diskio_byteswritten;
    counters[2] = usage.ri_proc_start_abstime;
    return 1;
}

int ztop_network(uint64_t bytes[2]) {
    int mib[] = { CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0 };
    size_t size = 0;
    if (sysctl(mib, 6, NULL, &size, NULL, 0) != 0 || size == 0) return 0;
    uint8_t *buffer = malloc(size);
    if (!buffer) return 0;
    int ok = sysctl(mib, 6, buffer, &size, NULL, 0) == 0;
    bytes[0] = bytes[1] = 0;
    for (size_t offset = 0; ok && offset < size;) {
        uint16_t length;
        const uint8_t *msg = buffer + offset;
        if (size - offset < 4) { ok = 0; break; }
        memcpy(&length, msg, sizeof(length));
        if (length < 4 || length > size - offset) { ok = 0; break; }
        if (msg[2] == RTM_VERSION && msg[3] == RTM_IFINFO2 && length >= sizeof(struct if_msghdr2)) {
            struct if_msghdr2 iface;
            memcpy(&iface, msg, sizeof(iface));
            if (!(iface.ifm_flags & IFF_LOOPBACK)) {
                // shortcut: VPN traffic can count twice, split the totals by interface when adding a network view.
                bytes[0] += iface.ifm_data.ifi_ibytes;
                bytes[1] += iface.ifm_data.ifi_obytes;
            }
        }
        offset += length;
    }
    free(buffer);
    return ok;
}
