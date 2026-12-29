#include <mach/mach.h>
#include <stdint.h>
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

int ztop_disk(uint64_t *used, uint64_t *total) {
    struct statfs fs;
    if (statfs("/System/Volumes/Data", &fs) != 0 || !fs.f_blocks) return 0;
    *used = (fs.f_blocks - fs.f_bfree) * fs.f_bsize;
    *total = fs.f_blocks * fs.f_bsize;
    return 1;
}
