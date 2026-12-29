//! Asks macOS through its C interfaces.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");
const platform = @import("platform.zig");
const readPs = @import("processes.zig").readPs;
const Process = @import("processes.zig").Process;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Error = platform.Error;

// Apple doesn't publish headers for these.
const HidRef = ?*const anyopaque;
extern fn IOHIDEventSystemClientCreate(allocator: c.CFAllocatorRef) HidRef;
extern fn IOHIDEventSystemClientSetMatching(client: HidRef, matching: c.CFDictionaryRef) c_int;
extern fn IOHIDEventSystemClientCopyServices(client: HidRef) c.CFArrayRef;
extern fn IOHIDServiceClientCopyProperty(service: HidRef, key: c.CFStringRef) c.CFTypeRef;
extern fn IOHIDServiceClientCopyEvent(service: HidRef, kind: i64, options: i32, timestamp: i64) HidRef;
extern fn IOHIDEventGetFloatValue(event: HidRef, field: i32) f64;
const ReportSubscription = ?*opaque {};
extern fn IOReportCopyChannelsInGroup(group: c.CFStringRef, subgroup: c.CFStringRef, a: u64, b: u64, d: u64) c.CFMutableDictionaryRef;
extern fn IOReportCreateSubscription(a: ?*anyopaque, wanted: c.CFMutableDictionaryRef, channels: *c.CFMutableDictionaryRef, id: u64, b: c.CFTypeRef) ReportSubscription;
extern fn IOReportCreateSamples(subscription: ReportSubscription, channels: c.CFMutableDictionaryRef, a: c.CFTypeRef) c.CFDictionaryRef;
extern fn IOReportCreateSamplesDelta(before: c.CFDictionaryRef, after: c.CFDictionaryRef, a: c.CFTypeRef) c.CFDictionaryRef;
extern fn IOReportChannelGetChannelName(channel: c.CFDictionaryRef) c.CFStringRef;
extern fn IOReportStateGetCount(channel: c.CFDictionaryRef) c_int;
extern fn IOReportStateGetResidency(channel: c.CFDictionaryRef, state: c_int) i64;

/// A constant string. Core Foundation keeps one copy of each, so it needs no release.
fn string(comptime text: [:0]const u8) c.CFStringRef {
    return c.__CFStringMakeConstantString(text.ptr);
}

fn number(dictionary: c.CFDictionaryRef, comptime key: [:0]const u8) ?i64 {
    const value = c.CFDictionaryGetValue(dictionary, string(key)) orelse return null;
    if (c.CFGetTypeID(value) != c.CFNumberGetTypeID()) return null;
    var result: i64 = undefined;
    return if (c.CFNumberGetValue(@ptrCast(value), c.kCFNumberSInt64Type, &result) != 0) result else null;
}

fn isTrue(dictionary: c.CFDictionaryRef, comptime key: [:0]const u8) bool {
    return c.CFDictionaryGetValue(dictionary, string(key)) == @as(?*const anyopaque, @ptrCast(c.kCFBooleanTrue));
}

/// A dictionary in a device's properties. The caller releases it.
fn dictionaryOf(entry: c.io_registry_entry_t, comptime key: [:0]const u8) ?*const anyopaque {
    const value = c.IORegistryEntryCreateCFProperty(entry, string(key), c.kCFAllocatorDefault, 0) orelse return null;
    if (c.CFGetTypeID(value) == c.CFDictionaryGetTypeID()) return value;
    c.CFRelease(value);
    return null;
}

/// All devices of a class. The caller releases the iterator and each device.
fn devicesOf(comptime class: [:0]const u8) ?c.io_iterator_t {
    var devices: c.io_iterator_t = undefined;
    const matching = c.IOServiceMatching(class.ptr) orelse return null;
    return if (c.IOServiceGetMatchingServices(c.kIOMainPortDefault, matching, &devices) == c.KERN_SUCCESS) devices else null;
}

fn sysctl(comptime T: type, path: []const c_int) ?T {
    var result: T = undefined;
    var size: usize = @sizeOf(T);
    return if (std.c.sysctl(path.ptr, @intCast(path.len), &result, &size, null, 0) == 0 and size > 0) result else null;
}

fn sysctlNamed(comptime T: type, name: [:0]const u8) ?T {
    var result: T = undefined;
    var size: usize = @sizeOf(T);
    return if (std.c.sysctlbyname(name.ptr, &result, &size, null, 0) == 0) result else null;
}

pub fn cpus(_: Io, out: *[platform.max_cpus]platform.Ticks) Io.Cancelable!usize {
    var cores: c.natural_t = undefined;
    var info: c.processor_info_array_t = undefined;
    var count: c.mach_msg_type_number_t = undefined;
    const host = c.mach_host_self();
    defer _ = c.mach_port_deallocate(c.mach_task_self_, host);
    if (c.host_processor_info(host, c.PROCESSOR_CPU_LOAD_INFO, &cores, &info, &count) != c.KERN_SUCCESS) return 0;
    defer _ = c.vm_deallocate(c.mach_task_self_, @intFromPtr(info), count * @sizeOf(c.integer_t));
    const n = @min(cores, out.len);
    const loads: [*]const [c.CPU_STATE_MAX]u32 = @ptrCast(info);
    for (loads[0..n], out[0..n]) |core, *ticks|
        ticks.* = .{ core[c.CPU_STATE_USER], core[c.CPU_STATE_SYSTEM], core[c.CPU_STATE_NICE], core[c.CPU_STATE_IDLE] };
    return n;
}

pub fn load(_: Io) Io.Cancelable!?[3]f64 {
    var result: [3]f64 = undefined;
    return if (c.getloadavg(&result, 3) == 3) result else null;
}

pub fn memory(_: Io) Io.Cancelable!?platform.Capacity {
    const total = sysctlNamed(u64, "hw.memsize") orelse return null;
    var vm: c.vm_statistics64_data_t = undefined;
    var count: c.mach_msg_type_number_t = @sizeOf(c.vm_statistics64_data_t) / @sizeOf(c.integer_t);
    const host = c.mach_host_self();
    defer _ = c.mach_port_deallocate(c.mach_task_self_, host);
    if (c.host_statistics64(host, c.HOST_VM_INFO64, @ptrCast(&vm), &count) != c.KERN_SUCCESS) return null;
    const pages = @as(u64, vm.internal_page_count) + vm.wire_count + vm.compressor_page_count;
    return .{ .used = (pages -| vm.purgeable_count) * std.heap.pageSize(), .total = total };
}

pub fn swap(_: Io) Io.Cancelable!?platform.Capacity {
    const usage = sysctlNamed(c.struct_xsw_usage, "vm.swapusage") orelse return null;
    return .{ .used = usage.xsu_used, .total = usage.xsu_total };
}

// shortcut: reports the busiest GPU, split out devices when adding a GPU list.
pub fn gpu(_: Io) Io.Cancelable!?f64 {
    const devices = devicesOf("IOAccelerator") orelse return null;
    defer _ = c.IOObjectRelease(devices);
    var busiest: ?f64 = null;
    while (true) {
        const device = c.IOIteratorNext(devices);
        if (device == 0) return busiest;
        defer _ = c.IOObjectRelease(device);
        const stats = dictionaryOf(device, "PerformanceStatistics") orelse continue;
        defer c.CFRelease(stats);
        const value = number(@ptrCast(stats), "Device Utilization %") orelse continue;
        if (value >= 0 and value <= 100) busiest = @max(busiest orelse 0, @as(f64, @floatFromInt(value)));
    }
}

const ane = struct {
    var ready = false;
    var subscription: ReportSubscription = null;
    var channels: c.CFMutableDictionaryRef = null;
    var previous: c.CFDictionaryRef = null;
};

/// How often the Neural Engine moved data since the last call: the percentage of samples in which its bandwidth was
/// above the lowest step. Its energy counter would be the obvious source, but stays at 0 on an M4 Pro under load.
pub fn neuralEngine() ?f64 {
    if (!ane.ready) {
        ane.ready = true;
        const wanted = IOReportCopyChannelsInGroup(string("PMP"), string("AF BW"), 0, 0, 0) orelse return null;
        defer c.CFRelease(wanted);
        ane.subscription = IOReportCreateSubscription(null, wanted, &ane.channels, 0, null);
    }
    if (ane.subscription == null or ane.channels == null) return null;
    const current = IOReportCreateSamples(ane.subscription, ane.channels, null) orelse return null;
    const before = ane.previous;
    ane.previous = current;
    if (before == null) return null;
    defer c.CFRelease(before);
    const delta = IOReportCreateSamplesDelta(before, current, null) orelse return null;
    defer c.CFRelease(delta);

    const list: c.CFArrayRef = @ptrCast(c.CFDictionaryGetValue(delta, string("IOReportChannels")) orelse return null);
    var active: ?f64 = null;
    var i: c.CFIndex = 0;
    while (i < c.CFArrayGetCount(list)) : (i += 1) {
        const channel: c.CFDictionaryRef = @ptrCast(c.CFArrayGetValueAtIndex(list, i));
        const name = IOReportChannelGetChannelName(channel) orelse continue;
        if (c.CFStringHasPrefix(name, string("ANE")) == 0 or c.CFStringHasSuffix(name, string("RD+WR")) == 0) continue;
        var total: i64 = 0;
        var busy: i64 = 0;
        var step: c_int = 0;
        while (step < IOReportStateGetCount(channel)) : (step += 1) {
            const samples = @max(0, IOReportStateGetResidency(channel, step));
            total += samples;
            if (step > 0) busy += samples;
        }
        active = @max(active orelse 0, if (total == 0) 0 else 100 * @as(f64, @floatFromInt(busy)) / @as(f64, @floatFromInt(total)));
    }
    return active;
}

var hid_client: HidRef = null;

pub fn temps(arena: Allocator, _: Io) Error![]platform.Temp {
    const temperature = 15;
    if (hid_client == null) {
        const page: c_int = 0xff00;
        const usage: c_int = 5;
        const matching = c.CFDictionaryCreateMutable(null, 2, &c.kCFTypeDictionaryKeyCallBacks, &c.kCFTypeDictionaryValueCallBacks) orelse return &.{};
        defer c.CFRelease(matching);
        inline for (.{ "PrimaryUsagePage", "PrimaryUsage" }, .{ &page, &usage }) |key, value| {
            const boxed = c.CFNumberCreate(null, c.kCFNumberIntType, value) orelse return &.{};
            defer c.CFRelease(boxed);
            c.CFDictionarySetValue(matching, string(key), boxed);
        }
        hid_client = IOHIDEventSystemClientCreate(null) orelse return &.{};
        _ = IOHIDEventSystemClientSetMatching(hid_client, matching);
    }
    const services = IOHIDEventSystemClientCopyServices(hid_client) orelse return &.{};
    defer c.CFRelease(services);
    var result: std.ArrayList(platform.Temp) = .empty;
    var i: c.CFIndex = 0;
    while (i < c.CFArrayGetCount(services)) : (i += 1) {
        const service = c.CFArrayGetValueAtIndex(services, i);
        const event = IOHIDServiceClientCopyEvent(service, temperature, 0, 0) orelse continue;
        defer c.CFRelease(event);
        const product = IOHIDServiceClientCopyProperty(service, string("Product")) orelse continue;
        defer c.CFRelease(product);
        var name: [64]u8 = undefined;
        if (c.CFGetTypeID(product) != c.CFStringGetTypeID() or
            c.CFStringGetCString(@ptrCast(product), &name, name.len, c.kCFStringEncodingUTF8) == 0) continue;
        try platform.addTemp(arena, &result, std.mem.sliceTo(&name, 0), IOHIDEventGetFloatValue(event, temperature << 16));
    }
    return result.items;
}

/// Bytes read and written by a disk driver.
fn driverIo(driver: c.io_registry_entry_t) ?[2]u64 {
    const stats = dictionaryOf(driver, "Statistics") orelse return null;
    defer c.CFRelease(stats);
    return .{
        std.math.cast(u64, number(@ptrCast(stats), "Bytes (Read)") orelse return null) orelse return null,
        std.math.cast(u64, number(@ptrCast(stats), "Bytes (Write)") orelse return null) orelse return null,
    };
}

/// Volumes have no counters, so this climbs to the driver of the disk they are on.
fn volumeIo(bsd_name: [*:0]const u8) ?[2]u64 {
    var entry = c.IOServiceGetMatchingService(c.kIOMainPortDefault, c.IOBSDNameMatching(c.kIOMainPortDefault, 0, bsd_name));
    while (entry != 0) {
        const current = entry;
        defer _ = c.IOObjectRelease(current);
        if (c.IOObjectConformsTo(current, "IOBlockStorageDriver") != 0) return driverIo(current);
        entry = 0;
        _ = c.IORegistryEntryGetParentEntry(current, "IOService", &entry);
    }
    return null;
}

/// On Intel, the plain name is an older function with another layout. The header says so in a way that Zig can't translate.
const getmntinfo = @extern(*const @TypeOf(c.getmntinfo), .{
    .name = if (builtin.cpu.arch == .x86_64) "getmntinfo$INODE64" else "getmntinfo",
});

pub fn disks(arena: Allocator, _: Io) Error![]platform.Disk {
    // Doesn't wait for network drives that don't answer.
    var mounts: [*c]c.struct_statfs = undefined;
    const count: usize = @intCast(@max(0, getmntinfo(&mounts, c.MNT_NOWAIT)));
    var result: std.ArrayList(platform.Disk) = .empty;
    for (mounts[0..count]) |*mount| {
        const name = std.mem.sliceTo(&mount.f_mntfromname, 0);
        if (!std.mem.startsWith(u8, name, "/dev/") or mount.f_blocks == 0) continue;
        try result.append(arena, .{
            .name = try arena.dupe(u8, name),
            .mount = try arena.dupe(u8, std.mem.sliceTo(&mount.f_mntonname, 0)),
            .total = mount.f_blocks * mount.f_bsize,
            .free = mount.f_bavail * mount.f_bsize,
            .io = volumeIo(@ptrCast(mount.f_mntfromname["/dev/".len..])),
        });
    }
    return result.items;
}

/// Volumes share the counters of their disk, so the total comes from the drivers.
pub fn diskTotal(_: Io) Io.Cancelable!?[2]u64 {
    const drivers = devicesOf("IOBlockStorageDriver") orelse return null;
    defer _ = c.IOObjectRelease(drivers);
    var total: ?[2]u64 = null;
    while (true) {
        const driver = c.IOIteratorNext(drivers);
        if (driver == 0) return total;
        defer _ = c.IOObjectRelease(driver);
        const bytes = driverIo(driver) orelse continue;
        const sum = total orelse .{ 0, 0 };
        total = .{ sum[0] + bytes[0], sum[1] + bytes[1] };
    }
}

pub fn network(_: Io) Io.Cancelable!?[2]u64 {
    const highest = sysctl(c_int, &.{ c.CTL_NET, c.PF_LINK, c.NETLINK_GENERIC, c.IFMIB_SYSTEM, c.IFMIB_IFCOUNT }) orelse return null;
    var total: [2]u64 = .{ 0, 0 };
    var i: c_int = 1;
    while (i <= highest) : (i += 1) {
        // The interface list of `NET_RT_IFLIST2` is easier to read, but its counters wrap at 4 GiB.
        const interface = sysctl(c.struct_ifmibdata, &.{ c.CTL_NET, c.PF_LINK, c.NETLINK_GENERIC, c.IFMIB_IFDATA, i, c.IFDATA_GENERAL }) orelse continue;
        if (interface.ifmd_flags & c.IFF_LOOPBACK != 0) continue;
        // shortcut: VPN traffic can count twice, split the totals by interface when adding a network view.
        total[0] += interface.ifmd_data.ifi_ibytes;
        total[1] += interface.ifmd_data.ifi_obytes;
    }
    return total;
}

// shortcut: reads the first battery, add a list when a Mac has more than one.
pub fn battery(_: Io) Io.Cancelable!?platform.Battery {
    const service = c.IOServiceGetMatchingService(c.kIOMainPortDefault, c.IOServiceMatching("AppleSmartBattery"));
    if (service == 0) return null;
    defer _ = c.IOObjectRelease(service);
    var properties: c.CFMutableDictionaryRef = null;
    if (c.IORegistryEntryCreateCFProperties(service, &properties, c.kCFAllocatorDefault, 0) != c.KERN_SUCCESS) return null;
    const info: c.CFDictionaryRef = properties orelse return null;
    defer c.CFRelease(info);

    const now = number(info, "CurrentCapacity") orelse return null;
    const full = number(info, "MaxCapacity") orelse return null;
    if (full <= 0) return null;
    var result: platform.Battery = .{ .percent = 100 * @as(f64, @floatFromInt(now)) / @as(f64, @floatFromInt(full)) };
    if (number(info, "Voltage")) |millivolts| if (number(info, "Amperage")) |milliamps| {
        result.watts = @as(f64, @floatFromInt(@abs(milliamps))) * @as(f64, @floatFromInt(millivolts)) / 1e6;
    };
    // Newer systems keep these two in a dictionary of their own.
    const nested = c.CFDictionaryGetValue(info, string("BatteryData"));
    const data: c.CFDictionaryRef = if (nested != null and c.CFGetTypeID(nested) == c.CFDictionaryGetTypeID()) @ptrCast(nested) else info;
    if (number(info, "DesignCapacity") orelse number(data, "DesignCapacity")) |design|
        if (number(info, "NominalChargeCapacity") orelse number(data, "NominalChargeCapacity")) |nominal| if (design > 0) {
            result.health = @min(100, 100 * @as(f64, @floatFromInt(nominal)) / @as(f64, @floatFromInt(design)));
        };
    result.state = if (isTrue(info, "IsCharging"))
        .charging
    else if (isTrue(info, "FullyCharged"))
        .full
    else if (isTrue(info, "ExternalConnected"))
        .idle
    else
        .discharging;
    if (result.state == .charging or result.state == .discharging) if (number(info, "TimeRemaining")) |minutes| {
        // 65535 means that the system is still estimating.
        if (minutes > 0 and minutes < 65535) result.seconds = @intCast(minutes * 60);
    };
    return result;
}

/// When a process started, in microseconds since 1970.
pub fn start(_: Io, pid: u32) Io.Cancelable!?u64 {
    return startOf(pid);
}

fn startOf(pid: u32) ?u64 {
    const info = sysctl(c.struct_kinfo_proc, &.{ c.CTL_KERN, c.KERN_PROC, c.KERN_PROC_PID, std.math.cast(c_int, pid) orelse return null }) orelse return null;
    const time = info.kp_proc.p_un.__p_starttime;
    return @as(u64, @intCast(time.tv_sec)) * std.time.us_per_s + @as(u64, @intCast(time.tv_usec));
}

pub fn processes(arena: Allocator, io: Io) Error![]Process {
    const list = try readPs(arena, io);
    const now: u64 = @intCast(@divTrunc(Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_us));
    for (list) |*process| {
        const pid: c_int = @intCast(process.pid);
        var path: [c.PROC_PIDPATHINFO_MAXSIZE]u8 = undefined;
        const length = c.proc_pidpath(pid, &path, path.len);
        if (length > 0) process.name = try arena.dupe(u8, std.fs.path.basename(path[0..@intCast(length)]));
        if (startOf(process.pid)) |started| {
            process.start = started;
            process.uptime = (now -| started) / std.time.us_per_s;
        }
        // macOS only tells these two about the user's own processes.
        var usage: c.struct_rusage_info_v2 = undefined;
        if (c.proc_pid_rusage(pid, c.RUSAGE_INFO_V2, @ptrCast(&usage)) == 0)
            process.io = .{ usage.ri_diskio_bytesread, usage.ri_diskio_byteswritten };
        var task: c.struct_proc_taskinfo = undefined;
        if (c.proc_pidinfo(pid, c.PROC_PIDTASKINFO, 0, &task, @sizeOf(c.struct_proc_taskinfo)) == @sizeOf(c.struct_proc_taskinfo))
            process.threads = std.math.cast(u32, task.pti_threadnum);
    }
    return list;
}
