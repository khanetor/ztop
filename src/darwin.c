#include <CoreFoundation/CFNumber.h>
#include <IOKit/IOKitLib.h>
#include <mach/mach.h>
#include <net/if.h>
#include <net/route.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/sysctl.h>

int ztop_cpu(uint32_t ticks[4]) {
    host_cpu_load_info_data_t cpu;
    mach_msg_type_number_t count = HOST_CPU_LOAD_INFO_COUNT;
    mach_port_t host = mach_host_self();
    kern_return_t status = host_statistics(host, HOST_CPU_LOAD_INFO, (host_info_t)&cpu, &count);
    mach_port_deallocate(mach_task_self(), host);
    if (status != KERN_SUCCESS) return 0;
    ticks[0] = cpu.cpu_ticks[CPU_STATE_USER];
    ticks[1] = cpu.cpu_ticks[CPU_STATE_SYSTEM];
    ticks[2] = cpu.cpu_ticks[CPU_STATE_NICE];
    ticks[3] = cpu.cpu_ticks[CPU_STATE_IDLE];
    return 1;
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
        if (CFGetTypeID(stats) == CFDictionaryGetTypeID()) {
            CFTypeRef number = CFDictionaryGetValue(stats, CFSTR("Device Utilization %"));
            int value;
            if (number && CFGetTypeID(number) == CFNumberGetTypeID() &&
                CFNumberGetValue(number, kCFNumberIntType, &value) && value >= 0 && value <= 100 && value > busiest) {
                busiest = value;
            }
        }
        CFRelease(stats);
    }
    IOObjectRelease(devices);
    return busiest;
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

int ztop_disk(uint64_t *used, uint64_t *total) {
    struct statfs fs;
    if (statfs("/System/Volumes/Data", &fs) != 0 || !fs.f_blocks) return 0;
    *used = (fs.f_blocks - fs.f_bfree) * fs.f_bsize;
    *total = fs.f_blocks * fs.f_bsize;
    return 1;
}
