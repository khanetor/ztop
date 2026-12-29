//! Asks Windows through its C interfaces.

const std = @import("std");
const c = @import("c");
const platform = @import("platform.zig");
const Process = @import("processes.zig").Process;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Error = platform.Error;

const invalid_handle: c.HANDLE = @ptrFromInt(std.math.maxInt(usize));

/// Windows counts time in steps of 100 ns.
fn ticksOf(time: c.FILETIME) u64 {
    return @as(u64, time.dwHighDateTime) << 32 | time.dwLowDateTime;
}

fn toUtf8(arena: Allocator, text: []const u16) Allocator.Error![]const u8 {
    return std.unicode.wtf16LeToWtf8Alloc(arena, text);
}

/// Formats a path, which can only have ASCII characters.
fn path(buffer: *[32:0]u16, comptime format: []const u8, args: anytype) [*:0]const u16 {
    var ascii: [32]u8 = undefined;
    const text = std.fmt.bufPrint(&ascii, format, args) catch unreachable;
    for (text, buffer[0..text.len]) |from, *to| to.* = from;
    buffer[text.len] = 0;
    return buffer;
}

pub fn cpus(_: Io, out: *[platform.max_cpus]platform.Ticks) Io.Cancelable!platform.Cores {
    // shortcut: measures one processor group of 64 threads, use NtQuerySystemInformationEx for bigger machines.
    var cores: [64]c.SYSTEM_PROCESSOR_PERFORMANCE_INFORMATION = undefined;
    var size: c.ULONG = 0;
    if (c.NtQuerySystemInformation(c.SystemProcessorPerformanceInformation, &cores, @sizeOf(@TypeOf(cores)), &size) != 0) return .{};
    const count = @min(size / @sizeOf(c.SYSTEM_PROCESSOR_PERFORMANCE_INFORMATION), cores.len);
    for (cores[0..count], out[0..count]) |core, *ticks| {
        // In milliseconds. Kernel time includes idle time.
        const user: u64 = @intCast(core.UserTime.QuadPart);
        const kernel: u64 = @intCast(core.KernelTime.QuadPart);
        const idle: u64 = @intCast(core.IdleTime.QuadPart);
        ticks.* = .{ @truncate(user / 10_000), @truncate((kernel -| idle) / 10_000), 0, @truncate(idle / 10_000) };
    }
    return .{ .measured = count, .total = @max(count, c.GetActiveProcessorCount(c.ALL_PROCESSOR_GROUPS)) };
}

pub fn load(_: Io) Io.Cancelable!?[3]f64 {
    return null;
}

pub fn memory(_: Io) Io.Cancelable!?platform.Capacity {
    var status: c.MEMORYSTATUSEX = undefined;
    status.dwLength = @sizeOf(c.MEMORYSTATUSEX);
    if (c.GlobalMemoryStatusEx(&status) == 0) return null;
    return .{ .used = status.ullTotalPhys -| status.ullAvailPhys, .total = status.ullTotalPhys };
}

pub fn swap(_: Io) Io.Cancelable!?platform.Capacity {
    const page_file_class = 18;
    var buffer: [8 * 1024]u8 align(@alignOf(c.SYSTEM_PAGEFILE_INFORMATION)) = undefined;
    var size: c.ULONG = 0;
    if (c.NtQuerySystemInformation(page_file_class, &buffer, buffer.len, &size) != 0) return null;
    var result: platform.Capacity = .{};
    var at: usize = 0;
    while (at + @sizeOf(c.SYSTEM_PAGEFILE_INFORMATION) <= size) {
        const file: *const c.SYSTEM_PAGEFILE_INFORMATION = @ptrCast(@alignCast(&buffer[at]));
        result.used += @as(u64, file.TotalUsed) * std.heap.pageSize();
        result.total += @as(u64, file.CurrentSize) * std.heap.pageSize();
        if (file.NextEntryOffset == 0) break;
        at += file.NextEntryOffset;
    }
    return result;
}

pub fn gpu(_: Io) Io.Cancelable!?f64 {
    return null;
}

pub fn temps(_: Allocator, _: Io) Error![]platform.Temp {
    return &.{};
}

fn deviceIo(name: [*:0]const u16) ?[2]u64 {
    const device = c.CreateFileW(name, 0, c.FILE_SHARE_READ | c.FILE_SHARE_WRITE, null, c.OPEN_EXISTING, 0, null);
    if (device == invalid_handle) return null;
    defer _ = c.CloseHandle(device);
    var counters: c.DISK_PERFORMANCE = undefined;
    var size: c.DWORD = undefined;
    if (c.DeviceIoControl(device, @intCast(c.IOCTL_DISK_PERFORMANCE), null, 0, &counters, @sizeOf(c.DISK_PERFORMANCE), &size, null) == 0) return null;
    return .{ @intCast(counters.BytesRead.QuadPart), @intCast(counters.BytesWritten.QuadPart) };
}

pub fn disks(arena: Allocator, _: Io) Error![]platform.Disk {
    // Without this, an empty card reader opens a dialog.
    _ = c.SetErrorMode(c.SEM_FAILCRITICALERRORS);
    var result: std.ArrayList(platform.Disk) = .empty;
    const drives = c.GetLogicalDrives();
    for (0..26) |i| {
        if (drives >> @intCast(i) & 1 == 0) continue;
        const letter: u8 = @intCast('A' + i);
        var buffer: [32:0]u16 = undefined;
        const root = path(&buffer, "{c}:\\", .{letter});
        const kind = c.GetDriveTypeW(root);
        if (kind != c.DRIVE_FIXED and kind != c.DRIVE_REMOVABLE) continue;
        var free: c.ULARGE_INTEGER = undefined;
        var total: c.ULARGE_INTEGER = undefined;
        if (c.GetDiskFreeSpaceExW(root, &free, &total, null) == 0) continue;
        try result.append(arena, .{
            .name = try std.fmt.allocPrint(arena, "{c}:", .{letter}),
            .mount = try std.fmt.allocPrint(arena, "{c}:\\", .{letter}),
            .total = total.QuadPart,
            .free = free.QuadPart,
            .io = deviceIo(path(&buffer, "\\\\.\\{c}:", .{letter})),
        });
    }
    return result.items;
}

pub fn diskTotal(_: Io) Io.Cancelable!?[2]u64 {
    var total: ?[2]u64 = null;
    for (0..32) |i| {
        var buffer: [32:0]u16 = undefined;
        const bytes = deviceIo(path(&buffer, "\\\\.\\PhysicalDrive{d}", .{i})) orelse continue;
        const sum = total orelse .{ 0, 0 };
        total = .{ sum[0] + bytes[0], sum[1] + bytes[1] };
    }
    return total;
}

/// `MIB_IF_ROW2`. It has bit fields, which Zig can't translate from the header.
const Interface = extern struct {
    luid: u64,
    index: u32,
    guid: [16]u8,
    alias: [257]u16,
    description: [257]u16,
    address_length: u32,
    address: [32]u8,
    permanent_address: [32]u8,
    mtu: u32,
    type: u32,
    tunnel_type: u32,
    media_type: u32,
    physical_medium: u32,
    access_type: u32,
    direction: u32,
    flags: packed struct(u8) { hardware: bool, filter: bool, rest: u6 },
    operational_status: u32,
    administrative_status: u32,
    connect_state: u32,
    network_guid: [16]u8,
    connection_type: u32,
    transmit_speed: u64,
    receive_speed: u64,
    in_bytes: u64,
    in_details: [8]u64,
    out_bytes: u64,
    out_details: [8]u64,

    comptime {
        std.debug.assert(@sizeOf(Interface) == 1352 and @offsetOf(Interface, "type") == 1128 and @offsetOf(Interface, "flags") == 1152);
        std.debug.assert(@offsetOf(Interface, "in_bytes") == 1208 and @offsetOf(Interface, "out_bytes") == 1280);
    }
};
const InterfaceTable = extern struct { count: u32, first: Interface };
extern "iphlpapi" fn GetIfTable2(table: *?*InterfaceTable) callconv(.winapi) u32;

pub fn network(_: Io) Io.Cancelable!?[2]u64 {
    var table: ?*InterfaceTable = null;
    if (GetIfTable2(&table) != 0) return null;
    defer c.FreeMibTable(table);
    const interfaces: [*]const Interface = @ptrCast(&table.?.first);
    var total: [2]u64 = .{ 0, 0 };
    for (interfaces[0..table.?.count]) |interface| {
        // Filter drivers repeat the traffic of the adapter below them.
        if (interface.type == c.IF_TYPE_SOFTWARE_LOOPBACK or interface.flags.filter) continue;
        total[0] += interface.in_bytes;
        total[1] += interface.out_bytes;
    }
    return total;
}

pub fn battery(_: Io) Io.Cancelable!?platform.Battery {
    var state: c.SYSTEM_BATTERY_STATE = undefined;
    if (c.CallNtPowerInformation(c.SystemBatteryState, null, 0, &state, @sizeOf(c.SYSTEM_BATTERY_STATE)) != 0) return null;
    if (state.BatteryPresent == 0 or state.MaxCapacity == 0) return null;
    const left: f64 = @floatFromInt(state.RemainingCapacity);
    const full: f64 = @floatFromInt(state.MaxCapacity);
    var result: platform.Battery = .{ .percent = @min(100, 100 * left / full) };
    result.state = if (state.Charging != 0) .charging else if (state.Discharging != 0) .discharging else if (left >= full) .full else .idle;
    const unknown_rate = 0x80000000;
    if (state.Rate != unknown_rate) {
        const milliwatts: f64 = @floatFromInt(@abs(@as(i32, @bitCast(state.Rate))));
        result.watts = milliwatts / 1000;
        if (result.state == .charging and milliwatts > 0) result.seconds = @intFromFloat(@max(0, full - left) / milliwatts * 3600);
    }
    if (result.state == .discharging and state.EstimatedTime != std.math.maxInt(u32)) result.seconds = state.EstimatedTime;
    return result;
}

/// The times of a process: when it started, in microseconds, and how long it kept a core busy, in nanoseconds.
fn timesOf(process: c.HANDLE) ?struct { start: u64, cpu_ns: u64 } {
    var created: c.FILETIME = undefined;
    var exited: c.FILETIME = undefined;
    var kernel: c.FILETIME = undefined;
    var user: c.FILETIME = undefined;
    if (c.GetProcessTimes(process, &created, &exited, &kernel, &user) == 0) return null;
    return .{ .start = ticksOf(created) / 10, .cpu_ns = (ticksOf(kernel) + ticksOf(user)) * 100 };
}

/// Stops a process, unless its pid now belongs to a different one than the one with this start time.
pub fn terminate(pid: u32, started: u64) error{ ProcessNotFound, PermissionDenied }!void {
    const process = c.OpenProcess(c.PROCESS_TERMINATE | c.PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) orelse
        return if (c.GetLastError() == c.ERROR_INVALID_PARAMETER) error.ProcessNotFound else error.PermissionDenied;
    defer _ = c.CloseHandle(process);
    const times = timesOf(process) orelse return error.ProcessNotFound;
    if (times.start != started) return error.ProcessNotFound;
    if (c.TerminateProcess(process, 1) == 0) return error.PermissionDenied;
}

pub fn processes(arena: Allocator, _: Io) Error![]Process {
    const list = c.CreateToolhelp32Snapshot(c.TH32CS_SNAPPROCESS, 0);
    if (list == invalid_handle) return &.{};
    defer _ = c.CloseHandle(list);
    var now: c.FILETIME = undefined;
    c.GetSystemTimeAsFileTime(&now);
    const buffer = try arena.alignedAlloc(u8, .of(c.UNICODE_STRING), @sizeOf(c.UNICODE_STRING) + 64 * 1024);
    var result: std.ArrayList(Process) = .empty;
    var entry: c.PROCESSENTRY32W = undefined;
    entry.dwSize = @sizeOf(c.PROCESSENTRY32W);
    var more = c.Process32FirstW(list, &entry);
    while (more != 0) : (more = c.Process32NextW(list, &entry)) {
        // Process 0 stands for idle time.
        if (entry.th32ProcessID == 0) continue;
        var process: Process = .{
            .pid = entry.th32ProcessID,
            .parent = entry.th32ParentProcessID,
            .priority = entry.pcPriClassBase,
            .threads = entry.cntThreads,
            .name = try toUtf8(arena, std.mem.sliceTo(&entry.szExeFile, 0)),
        };
        // Windows doesn't let normal users open the processes of others.
        if (c.OpenProcess(c.PROCESS_QUERY_LIMITED_INFORMATION, 0, process.pid)) |handle| {
            defer _ = c.CloseHandle(handle);
            if (timesOf(handle)) |times| {
                process.start = times.start;
                process.cpu_ns = times.cpu_ns;
                process.uptime = (ticksOf(now) / 10 -| times.start) / std.time.us_per_s;
            }
            var usage: c.PROCESS_MEMORY_COUNTERS = undefined;
            if (c.K32GetProcessMemoryInfo(handle, &usage, @sizeOf(c.PROCESS_MEMORY_COUNTERS)) != 0) {
                process.rss = usage.WorkingSetSize;
                process.virt = usage.PagefileUsage;
            }
            var io: c.IO_COUNTERS = undefined;
            if (c.GetProcessIoCounters(handle, &io) != 0) process.io = .{ io.ReadTransferCount, io.WriteTransferCount };
            process.user = try userName(arena, handle);
            process.command = try commandOf(arena, handle, buffer);
        }
        try result.append(arena, process);
    }
    return result.items;
}

fn commandOf(arena: Allocator, process: c.HANDLE, buffer: []align(@alignOf(c.UNICODE_STRING)) u8) Allocator.Error![]const u8 {
    const command_line_class = 60;
    var used: c.ULONG = undefined;
    if (c.NtQueryInformationProcess(process, command_line_class, buffer.ptr, @intCast(buffer.len), &used) != 0) return "";
    const text: *const c.UNICODE_STRING = @ptrCast(buffer.ptr);
    if (text.Buffer == null) return "";
    return toUtf8(arena, text.Buffer[0 .. text.Length / 2]);
}

/// Looking up a name can ask a domain server, so ztop remembers each one.
const known_users = struct {
    const User = struct { sid: [c.SECURITY_MAX_SID_SIZE]u8, name: [64]u8, name_len: usize };
    var list: [64]User = undefined;
    var count: usize = 0;
};

fn userName(arena: Allocator, process: c.HANDLE) Allocator.Error!?[]const u8 {
    var token: c.HANDLE = undefined;
    if (c.OpenProcessToken(process, c.TOKEN_QUERY, &token) == 0) return null;
    defer _ = c.CloseHandle(token);
    var info: [@sizeOf(c.TOKEN_USER) + c.SECURITY_MAX_SID_SIZE]u8 align(@alignOf(c.TOKEN_USER)) = undefined;
    var length: c.DWORD = undefined;
    if (c.GetTokenInformation(token, c.TokenUser, &info, info.len, &length) == 0) return null;
    const sid = @as(*const c.TOKEN_USER, @ptrCast(&info)).User.Sid;
    for (known_users.list[0..known_users.count]) |*user|
        if (c.EqualSid(sid, &user.sid) != 0) return try arena.dupe(u8, user.name[0..user.name_len]);

    var name: [256]u16 = undefined;
    var domain: [256]u16 = undefined;
    var name_length: c.DWORD = name.len;
    var domain_length: c.DWORD = domain.len;
    var kind: c.SID_NAME_USE = undefined;
    if (c.LookupAccountSidW(null, sid, &name, &name_length, &domain, &domain_length, &kind) == 0) return null;
    const text = try toUtf8(arena, name[0..name_length]);
    if (known_users.count == known_users.list.len) known_users.count = 0;
    const user = &known_users.list[known_users.count];
    if (c.CopySid(user.sid.len, &user.sid, sid) != 0) {
        user.name_len = @min(text.len, user.name.len);
        @memcpy(user.name[0..user.name_len], text[0..user.name_len]);
        known_users.count += 1;
    }
    return text;
}
