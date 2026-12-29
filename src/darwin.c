#include "platform.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOBSD.h>
#include <IOKit/IOKitLib.h>
#include <libproc.h>
#include <mach/mach.h>
#include <net/if.h>
#include <net/if_mib.h>
#include <stdlib.h>
#include <sys/mount.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <sys/time.h>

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

static int dict_i64(CFDictionaryRef dict, CFStringRef key, int64_t *out) {
    CFTypeRef number = CFDictionaryGetValue(dict, key);
    return number && CFGetTypeID(number) == CFNumberGetTypeID() && CFNumberGetValue(number, kCFNumberSInt64Type, out);
}

static int dict_u64(CFDictionaryRef dict, CFStringRef key, uint64_t *out) {
    int64_t value;
    if (!dict_i64(dict, key, &value) || value < 0) return 0;
    *out = value;
    return 1;
}

int ztop_load(double loads[3]) {
    return getloadavg(loads, 3) == 3;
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
        count = add_temp(out, count, max, name, celsius);
    }
    CFRelease(services);
    return count;
}

static int driver_io(io_registry_entry_t driver, uint64_t *read, uint64_t *written) {
    CFTypeRef stats = IORegistryEntryCreateCFProperty(driver, CFSTR("Statistics"), kCFAllocatorDefault, 0);
    if (!stats) return 0;
    int ok = CFGetTypeID(stats) == CFDictionaryGetTypeID() &&
             dict_u64(stats, CFSTR("Bytes (Read)"), read) && dict_u64(stats, CFSTR("Bytes (Write)"), written);
    CFRelease(stats);
    return ok;
}

static int disk_io(const char *bsd_name, uint64_t *read, uint64_t *written) {
    io_registry_entry_t entry = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, bsd_name));
    while (entry && !IOObjectConformsTo(entry, "IOBlockStorageDriver")) {
        io_registry_entry_t parent = 0;
        IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent);
        IOObjectRelease(entry);
        entry = parent;
    }
    if (!entry) return 0;
    int ok = driver_io(entry, read, written);
    IOObjectRelease(entry);
    return ok;
}

// Volumes share the counters of their physical disk, so the total comes from the drivers.
int ztop_disk_total(uint64_t bytes[2]) {
    io_iterator_t drivers;
    CFMutableDictionaryRef match = IOServiceMatching("IOBlockStorageDriver");
    if (!match || IOServiceGetMatchingServices(kIOMainPortDefault, match, &drivers) != KERN_SUCCESS) return 0;
    int found = 0;
    bytes[0] = bytes[1] = 0;
    io_service_t driver;
    while ((driver = IOIteratorNext(drivers))) {
        uint64_t read, written;
        if (driver_io(driver, &read, &written)) {
            found = 1;
            bytes[0] += read;
            bytes[1] += written;
        }
        IOObjectRelease(driver);
    }
    IOObjectRelease(drivers);
    return found;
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

uint64_t ztop_clock(void) {
    struct timeval now;
    gettimeofday(&now, NULL);
    return (uint64_t)now.tv_sec * 1000000 + now.tv_usec;
}

int ztop_start(int pid, uint64_t *start) {
    struct kinfo_proc info;
    size_t size = sizeof(info);
    int mib[] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, pid };
    if (sysctl(mib, 4, &info, &size, NULL, 0) != 0 || size == 0) return 0;
    *start = (uint64_t)info.kp_proc.p_starttime.tv_sec * 1000000 + info.kp_proc.p_starttime.tv_usec;
    return 1;
}

// Adds what `ps` can't report. Threads and disk use are only readable for the user's own processes.
void ztop_process_details(struct ztop_process *process) {
    char path[PROC_PIDPATHINFO_MAXSIZE];
    if (proc_pidpath(process->pid, path, sizeof(path)) > 0) {
        const char *slash = strrchr(path, '/');
        strlcpy(process->name, slash ? slash + 1 : path, sizeof(process->name));
    }
    ztop_start(process->pid, &process->start);
    struct rusage_info_v2 usage;
    if (proc_pid_rusage(process->pid, RUSAGE_INFO_V2, (rusage_info_t *)&usage) == 0) {
        process->has_io = 1;
        process->read = usage.ri_diskio_bytesread;
        process->written = usage.ri_diskio_byteswritten;
    }
    struct proc_taskinfo task;
    if (proc_pidinfo(process->pid, PROC_PIDTASKINFO, 0, &task, sizeof(task)) == sizeof(task))
        process->threads = task.pti_threadnum;
}

// shortcut: reads the first battery, add a list when a Mac has more than one.
int ztop_battery(struct ztop_battery *out) {
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"));
    if (!service) return 0;
    CFMutableDictionaryRef info = NULL;
    kern_return_t status = IORegistryEntryCreateCFProperties(service, &info, kCFAllocatorDefault, 0);
    IOObjectRelease(service);
    if (status != KERN_SUCCESS || !info) return 0;

    *out = (struct ztop_battery){ .percent = -1, .watts = -1, .health = -1, .seconds = -1, .state = BATTERY_UNKNOWN };
    int64_t now, full, millivolts, milliamps, design, nominal, minutes;
    if (dict_i64(info, CFSTR("CurrentCapacity"), &now) && dict_i64(info, CFSTR("MaxCapacity"), &full) && full > 0)
        out->percent = 100.0 * now / full;
    if (dict_i64(info, CFSTR("Voltage"), &millivolts) && dict_i64(info, CFSTR("Amperage"), &milliamps))
        out->watts = (milliamps < 0 ? -milliamps : milliamps) * (double)millivolts / 1e6;

    CFDictionaryRef data = CFDictionaryGetValue(info, CFSTR("BatteryData"));
    if (!data || CFGetTypeID(data) != CFDictionaryGetTypeID()) data = info;
    if ((dict_i64(info, CFSTR("DesignCapacity"), &design) || dict_i64(data, CFSTR("DesignCapacity"), &design)) &&
        (dict_i64(info, CFSTR("NominalChargeCapacity"), &nominal) || dict_i64(data, CFSTR("NominalChargeCapacity"), &nominal)) &&
        design > 0) out->health = nominal > design ? 100 : 100.0 * nominal / design;

    CFBooleanRef charging = CFDictionaryGetValue(info, CFSTR("IsCharging"));
    CFBooleanRef charged = CFDictionaryGetValue(info, CFSTR("FullyCharged"));
    CFBooleanRef plugged = CFDictionaryGetValue(info, CFSTR("ExternalConnected"));
    out->state = charging == kCFBooleanTrue ? BATTERY_CHARGING
        : charged == kCFBooleanTrue ? BATTERY_FULL
        : plugged == kCFBooleanTrue ? BATTERY_IDLE
        : BATTERY_DISCHARGING;
    // 65535 means that the system is still estimating.
    if ((out->state == BATTERY_CHARGING || out->state == BATTERY_DISCHARGING) &&
        dict_i64(info, CFSTR("TimeRemaining"), &minutes) && minutes > 0 && minutes < 65535) out->seconds = minutes * 60;
    CFRelease(info);
    return out->percent >= 0;
}

int ztop_network(uint64_t bytes[2]) {
    int highest;
    size_t size = sizeof(highest);
    int count_mib[] = { CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_SYSTEM, IFMIB_IFCOUNT };
    if (sysctl(count_mib, 5, &highest, &size, NULL, 0) != 0) return 0;
    bytes[0] = bytes[1] = 0;
    for (int i = 1; i <= highest; i++) {
        // NET_RT_IFLIST2 is easier to list, but its counters wrap at 4 GiB.
        struct ifmibdata iface;
        int mib[] = { CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_IFDATA, i, IFDATA_GENERAL };
        size = sizeof(iface);
        if (sysctl(mib, 6, &iface, &size, NULL, 0) != 0 || (iface.ifmd_flags & IFF_LOOPBACK)) continue;
        // shortcut: VPN traffic can count twice, split the totals by interface when adding a network view.
        bytes[0] += iface.ifmd_data.ifi_ibytes;
        bytes[1] += iface.ifmd_data.ifi_obytes;
    }
    return 1;
}
