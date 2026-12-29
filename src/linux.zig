//! Reads /proc and /sys.

const std = @import("std");
const linux = std.os.linux;
const platform = @import("platform.zig");
const stateName = @import("processes.zig").stateName;
const Process = @import("processes.zig").Process;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Error = platform.Error;

/// Reads the start of a file, as much as fits. Null when that fails or the file is empty.
fn read(io: Io, buffer: []u8, comptime path: []const u8, args: anytype) Io.Cancelable!?[]u8 {
    var name: [512]u8 = undefined;
    const full = std.fmt.bufPrint(&name, path, args) catch return null;
    const text = Io.Dir.cwd().readFile(io, full, buffer) catch |err| return if (err == error.Canceled) error.Canceled else null;
    return if (text.len == 0) null else text;
}

/// Reads a whole file. Files in /proc say that they are empty, which std's `readFileAlloc` believes.
fn readAll(arena: Allocator, io: Io, comptime path: []const u8) Error![]const u8 {
    var size: usize = 16 * 1024;
    while (true) : (size *= 2) {
        const text = try read(io, try arena.alloc(u8, size), path, .{}) orelse return "";
        if (text.len < size) return text;
    }
}

fn readLine(io: Io, buffer: []u8, comptime path: []const u8, args: anytype) Io.Cancelable!?[]const u8 {
    const text = try read(io, buffer, path, args) orelse return null;
    return std.mem.sliceTo(text, '\n');
}

fn readNumber(io: Io, comptime path: []const u8, args: anytype) Io.Cancelable!?f64 {
    var buffer: [64]u8 = undefined;
    return std.fmt.parseFloat(f64, try readLine(io, &buffer, path, args) orelse return null) catch null;
}

fn number(text: ?[]const u8) ?u64 {
    return std.fmt.parseInt(u64, text orelse return null, 10) catch null;
}

fn list(arena: Allocator, io: Io, path: []const u8) Error![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    const dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| return if (err == error.Canceled) error.Canceled else &.{};
    defer dir.close(io);
    var entries = dir.iterate();
    while (entries.next(io) catch |err| if (err == error.Canceled) return error.Canceled else null) |entry|
        try names.append(arena, try arena.dupe(u8, entry.name));
    return names.items;
}

pub fn cpus(io: Io, out: *[platform.max_cpus]platform.Ticks) Io.Cancelable!platform.Cores {
    var buffer: [64 * 1024]u8 = undefined;
    return parseCpus(try read(io, &buffer, "/proc/stat", .{}) orelse return .{}, out);
}

fn parseCpus(text: []const u8, out: []platform.Ticks) platform.Cores {
    var count: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "cpu")) break;
        if (line.len < 4 or !std.ascii.isDigit(line[3])) continue;
        defer count += 1;
        if (count >= out.len) continue;
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        _ = fields.next();
        var times: [8]u64 = @splat(0);
        for (&times) |*time| time.* = number(fields.next()) orelse break;
        const user, const nice, const system, const idle, const wait, const irq, const softirq, const steal = times;
        out[count] = .{ @truncate(user), @truncate(system + irq + softirq + steal), @truncate(nice), @truncate(idle + wait) };
    }
    return .{ .measured = @min(count, out.len), .total = count };
}

pub fn load(io: Io) Io.Cancelable!?[3]f64 {
    var buffer: [128]u8 = undefined;
    var fields = std.mem.tokenizeScalar(u8, try readLine(io, &buffer, "/proc/loadavg", .{}) orelse return null, ' ');
    var result: [3]f64 = undefined;
    for (&result) |*value| value.* = std.fmt.parseFloat(f64, fields.next() orelse return null) catch return null;
    return result;
}

pub fn memory(io: Io) Io.Cancelable!?platform.Capacity {
    var buffer: [8 * 1024]u8 = undefined;
    return parseMemory(try read(io, &buffer, "/proc/meminfo", .{}) orelse return null, "MemTotal:", "MemAvailable:");
}

pub fn swap(io: Io) Io.Cancelable!?platform.Capacity {
    var buffer: [8 * 1024]u8 = undefined;
    return parseMemory(try read(io, &buffer, "/proc/meminfo", .{}) orelse return null, "SwapTotal:", "SwapFree:");
}

fn parseMemory(text: []const u8, total_key: []const u8, free_key: []const u8) ?platform.Capacity {
    const total = keyValue(text, total_key) orelse return null;
    const free = keyValue(text, free_key) orelse return null;
    return .{ .used = (total -| free) * 1024, .total = total * 1024 };
}

/// The number after a key at the start of a line.
fn keyValue(text: []const u8, key: []const u8) ?u64 {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, std.mem.cutPrefix(u8, line, key) orelse continue, ' ');
        return number(fields.next());
    }
    return null;
}

// shortcut: only AMD drivers publish this file, use NVML when adding NVIDIA.
pub fn gpu(io: Io) Io.Cancelable!?f64 {
    var busiest: ?f64 = null;
    for (0..16) |card| {
        const value = try readNumber(io, "/sys/class/drm/card{d}/device/gpu_busy_percent", .{card}) orelse continue;
        if (value >= 0 and value <= 100) busiest = @max(busiest orelse 0, value);
    }
    return busiest;
}

pub fn temps(arena: Allocator, io: Io) Error![]platform.Temp {
    var result: std.ArrayList(platform.Temp) = .empty;
    var chip_buffer: [64]u8 = undefined;
    var label_buffer: [64]u8 = undefined;
    for (try list(arena, io, "/sys/class/hwmon")) |directory| {
        const chip = try readLine(io, &chip_buffer, "/sys/class/hwmon/{s}/name", .{directory}) orelse continue;
        for (1..33) |sensor| {
            const value = try readNumber(io, "/sys/class/hwmon/{s}/temp{d}_input", .{ directory, sensor }) orelse continue;
            const label = try readLine(io, &label_buffer, "/sys/class/hwmon/{s}/temp{d}_label", .{ directory, sensor }) orelse
                std.fmt.bufPrint(&label_buffer, "temp{d}", .{sensor}) catch unreachable;
            try platform.addTemp(arena, &result, try std.fmt.allocPrint(arena, "{s} {s}", .{ chip, label }), value / 1000);
        }
    }
    if (result.items.len > 0) return result.items;
    for (try list(arena, io, "/sys/class/thermal")) |zone| {
        const value = try readNumber(io, "/sys/class/thermal/{s}/temp", .{zone}) orelse continue;
        const name = try readLine(io, &label_buffer, "/sys/class/thermal/{s}/type", .{zone}) orelse continue;
        try platform.addTemp(arena, &result, name, value / 1000);
    }
    return result.items;
}

// shortcut: lists filesystems on a /dev device, add the others when someone needs ZFS.
pub fn disks(arena: Allocator, io: Io) Error![]platform.Disk {
    var result: std.ArrayList(platform.Disk) = .empty;
    const text = try readAll(arena, io, "/proc/self/mounts");
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    next: while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        const name = try unescape(arena, fields.next() orelse continue);
        const mount = try unescape(arena, fields.next() orelse continue);
        if (!std.mem.startsWith(u8, name, "/dev/") or std.mem.startsWith(u8, name, "/dev/loop")) continue;
        // Bind mounts and subvolumes repeat a device.
        for (result.items) |disk| if (std.mem.eql(u8, disk.name, name)) continue :next;
        var fs: Statfs = undefined;
        if (linux.errno(linux.syscall2(.statfs, @intFromPtr(mount.ptr), @intFromPtr(&fs))) != .SUCCESS or fs.blocks == 0) continue;
        const device = stat(name);
        try result.append(arena, .{
            .name = name,
            .mount = mount,
            .total = fs.blocks * fs.fragment_size,
            .free = fs.available * fs.fragment_size,
            .io = if (device) |d| try blockIo(io, "/sys/dev/block/{d}:{d}/stat", .{ d.rdev_major, d.rdev_minor }) else null,
        });
    }
    return result.items;
}

/// The kernel's `struct statfs`. std doesn't have it.
// shortcut: the layout for 64-bit x86, ARM and RISC-V, add others when ztop is built for them.
const Statfs = extern struct {
    type: u64,
    block_size: u64,
    blocks: u64,
    unused_blocks: u64,
    available: u64,
    files: u64,
    unused_files: u64,
    id: [2]i32,
    name_length: u64,
    fragment_size: u64,
    flags: u64,
    spare: [4]u64,

    comptime {
        std.debug.assert(@sizeOf(usize) == 8 and @sizeOf(Statfs) == 120);
    }
};

fn stat(path: [:0]const u8) ?linux.Statx {
    var result: linux.Statx = undefined;
    return if (linux.errno(linux.statx(linux.AT.FDCWD, path, 0, .BASIC_STATS, &result)) == .SUCCESS) result else null;
}

/// Spaces and a few other characters are written as a backslash and three octal digits.
fn unescape(arena: Allocator, text: []const u8) Error![:0]const u8 {
    var result: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const code = if (text[i] == '\\' and i + 4 <= text.len) std.fmt.parseInt(u8, text[i + 1 ..][0..3], 8) catch null else null;
        try result.append(arena, code orelse text[i]);
        if (code != null) i += 3;
    }
    return result.toOwnedSliceSentinel(arena, 0);
}

fn blockIo(io: Io, comptime path: []const u8, args: anytype) Io.Cancelable!?[2]u64 {
    var buffer: [256]u8 = undefined;
    var fields = std.mem.tokenizeScalar(u8, try readLine(io, &buffer, path, args) orelse return null, ' ');
    var values: [7]u64 = undefined;
    for (&values) |*value| value.* = number(fields.next()) orelse return null;
    return .{ values[2] * 512, values[6] * 512 };
}

pub fn diskTotal(io: Io) Io.Cancelable!?[2]u64 {
    var buffer: [64 * 1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    const blocks = list(fixed.allocator(), io, "/sys/block") catch |err| return if (err == error.Canceled) error.Canceled else null;
    var total: ?[2]u64 = null;
    next: for (blocks) |name| {
        // These sit on top of other disks, so counting them would count the same bytes twice.
        for ([_][]const u8{ "loop", "ram", "zram", "dm-", "md", "nbd", "sr" }) |virtual| if (std.mem.startsWith(u8, name, virtual)) continue :next;
        const bytes = try blockIo(io, "/sys/block/{s}/stat", .{name}) orelse continue;
        const sum = total orelse .{ 0, 0 };
        total = .{ sum[0] + bytes[0], sum[1] + bytes[1] };
    }
    return total;
}

pub fn network(io: Io) Io.Cancelable!?[2]u64 {
    var buffer: [64 * 1024]u8 = undefined;
    return parseNetwork(try read(io, &buffer, "/proc/net/dev", .{}) orelse return null);
}

fn parseNetwork(text: []const u8) [2]u64 {
    var total: [2]u64 = .{ 0, 0 };
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    next: while (lines.next()) |line| {
        // The two title lines have no colon.
        const name, const rest = std.mem.cutScalar(u8, line, ':') orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, name, " "), "lo")) continue;
        var fields = std.mem.tokenizeScalar(u8, rest, ' ');
        var values: [9]u64 = undefined;
        for (&values) |*value| value.* = number(fields.next()) orelse continue :next;
        // shortcut: bridged and VPN traffic can count twice, split the totals by interface when adding a network view.
        total[0] += values[0];
        total[1] += values[8];
    }
    return total;
}

// shortcut: reads the first battery, add a list for laptops with two.
pub fn battery(io: Io) Io.Cancelable!?platform.Battery {
    var names: [16 * 1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&names);
    const supplies = list(fixed.allocator(), io, "/sys/class/power_supply") catch |err| return if (err == error.Canceled) error.Canceled else null;
    for (supplies) |supply| {
        const root = "/sys/class/power_supply/{s}/";
        var buffer: [64]u8 = undefined;
        if (!std.mem.eql(u8, try readLine(io, &buffer, root ++ "type", .{supply}) orelse continue, "Battery")) continue;
        // Mice and keyboards report their own batteries.
        if (try readLine(io, &buffer, root ++ "scope", .{supply})) |scope| if (std.mem.eql(u8, scope, "Device")) continue;
        var result: platform.Battery = .{ .percent = try readNumber(io, root ++ "capacity", .{supply}) orelse continue };
        const states = std.StaticStringMap(@FieldType(platform.Battery, "state")).initComptime(.{
            .{ "Charging", .charging }, .{ "Discharging", .discharging }, .{ "Full", .full }, .{ "Not charging", .idle },
        });
        if (try readLine(io, &buffer, root ++ "status", .{supply})) |status| result.state = states.get(status) orelse .unknown;

        // Batteries report either energy and power, or charge and current.
        const energy = try readNumber(io, root ++ "energy_now", .{supply});
        const now = energy orelse try readNumber(io, root ++ "charge_now", .{supply});
        const full = if (energy != null) try readNumber(io, root ++ "energy_full", .{supply}) else try readNumber(io, root ++ "charge_full", .{supply});
        const design = if (energy != null) try readNumber(io, root ++ "energy_full_design", .{supply}) else try readNumber(io, root ++ "charge_full_design", .{supply});
        const flow = @abs(if (energy != null) try readNumber(io, root ++ "power_now", .{supply}) orelse 0 else try readNumber(io, root ++ "current_now", .{supply}) orelse 0);
        if (full) |a| if (design) |b| if (b > 0) {
            result.health = @min(100, 100 * a / b);
        };
        if (flow > 0) {
            if (energy != null) {
                result.watts = flow / 1e6;
            } else if (try readNumber(io, root ++ "voltage_now", .{supply})) |volts| result.watts = flow * volts / 1e12;
            const left = switch (result.state) {
                .discharging => now,
                .charging => if (now != null and full != null) full.? - now.? else null,
                else => null,
            };
            if (left) |amount| if (amount > 0) {
                result.seconds = std.math.lossyCast(u64, amount / flow * 3600);
            };
        }
        return result;
    }
    return null;
}

/// When a process started, in microseconds since the system started.
pub fn start(io: Io, pid: u32) Io.Cancelable!?u64 {
    var buffer: [1024]u8 = undefined;
    const process = parseStat(pid, try read(io, &buffer, "/proc/{d}/stat", .{pid}) orelse return null) orelse return null;
    return process.start;
}

/// Linux gives process times in hundredths of a second, whatever the kernel uses itself.
const clock_ticks = 100;

fn parseStat(pid: u32, text: []const u8) ?Process {
    // The name is in parentheses and can contain some itself.
    const open = std.mem.findScalar(u8, text, '(') orelse return null;
    const close = std.mem.findScalarLast(u8, text, ')') orelse return null;
    if (close < open) return null;
    var fields: [22][]const u8 = undefined;
    var rest = std.mem.tokenizeAny(u8, text[close + 1 ..], " \n");
    for (&fields) |*field| field.* = rest.next() orelse return null;
    return .{
        .pid = pid,
        .name = text[open + 1 .. close],
        .state = stateName(fields[0][0]),
        .parent = std.fmt.parseInt(u32, fields[1], 10) catch return null,
        .cpu_ns = ((number(fields[11]) orelse return null) +| (number(fields[12]) orelse return null)) *| (std.time.ns_per_s / clock_ticks),
        .priority = std.fmt.parseInt(i32, fields[15], 10) catch return null,
        .threads = std.fmt.parseInt(u32, fields[17], 10) catch return null,
        .start = (number(fields[19]) orelse return null) *| (std.time.us_per_s / clock_ticks),
        .virt = number(fields[20]) orelse return null,
        .rss = (number(fields[21]) orelse 0) *| std.heap.pageSize(),
    };
}

/// The kernel cuts names to 15 bytes. The first argument usually has all of it, but a program can write its other
/// arguments in there too. Those can contain passwords, so text with a space isn't used.
fn wholeName(name: []const u8, arguments: []const u8) []const u8 {
    const first = std.mem.sliceTo(arguments, 0);
    const program = std.fs.path.basename(first);
    const usable = name.len == 15 and std.mem.startsWith(u8, program, name) and std.mem.findScalar(u8, first, ' ') == null;
    return if (usable) program else name;
}

/// Sends a signal through a handle of the process, because its pid could belong to another one a moment later.
pub fn signal(io: Io, pid: u32, started: u64, value: linux.SIG) error{ Canceled, ProcessNotFound, PermissionDenied, Unexpected }!void {
    const opened = linux.pidfd_open(@intCast(pid), 0);
    const handle: ?linux.fd_t = switch (linux.errno(opened)) {
        .SUCCESS => @intCast(opened),
        .SRCH => return error.ProcessNotFound,
        // Linux before 5.3 and some containers don't have it.
        else => null,
    };
    defer if (handle) |fd| {
        _ = linux.close(fd);
    };
    if (try start(io, pid) != started) return error.ProcessNotFound;
    const fd = handle orelse return std.posix.kill(@intCast(pid), value);
    return switch (linux.errno(linux.pidfd_send_signal(fd, value, null, 0))) {
        .SUCCESS => {},
        .SRCH => error.ProcessNotFound,
        .PERM => error.PermissionDenied,
        else => error.Unexpected,
    };
}

pub fn processes(arena: Allocator, io: Io) Error![]Process {
    var result: std.ArrayList(Process) = .empty;
    var users: std.AutoHashMapUnmanaged(linux.uid_t, []const u8) = .empty;
    const buffer = try arena.alloc(u8, 64 * 1024);
    const now: u64 = @intCast(@divTrunc(Io.Timestamp.now(io, .boot).nanoseconds, std.time.ns_per_us));
    for (try list(arena, io, "/proc")) |entry| {
        const pid = std.fmt.parseInt(u32, entry, 10) catch continue;
        var process = parseStat(pid, try read(io, buffer, "/proc/{d}/stat", .{pid}) orelse continue) orelse continue;
        process.name = try arena.dupe(u8, process.name);
        process.uptime = (now -| process.start) / std.time.us_per_s;
        if (try read(io, buffer, "/proc/{d}/cmdline", .{pid})) |text| {
            process.name = try arena.dupe(u8, wholeName(process.name, text));
            const command = std.mem.trimEnd(u8, text, "\x00");
            std.mem.replaceScalar(u8, text, 0, ' ');
            process.command = try arena.dupe(u8, command);
        }
        if (try read(io, buffer, "/proc/{d}/io", .{pid})) |text| if (keyValue(text, "read_bytes:")) |bytes_read| if (keyValue(text, "write_bytes:")) |written| {
            process.io = .{ bytes_read, written };
        };
        process.user = try userName(arena, &users, pid);
        try result.append(arena, process);
    }
    return result.items;
}

fn userName(arena: Allocator, users: *std.AutoHashMapUnmanaged(linux.uid_t, []const u8), pid: u32) Error!?[]const u8 {
    var path: [32]u8 = undefined;
    const owner = (stat(std.fmt.bufPrintSentinel(&path, "/proc/{d}", .{pid}, 0) catch unreachable) orelse return null).uid;
    const user = try users.getOrPut(arena, owner);
    if (!user.found_existing) {
        user.value_ptr.* = if (std.c.getpwuid(owner)) |entry|
            try arena.dupe(u8, std.mem.span(entry.name orelse return null))
        else
            try std.fmt.allocPrint(arena, "{d}", .{owner});
    }
    return user.value_ptr.*;
}

test "CPU lines add up kinds of work and skip the total" {
    var ticks: [platform.max_cpus]platform.Ticks = undefined;
    const text = "cpu  9 9 9 9 9 9 9 9 0 0\ncpu0 1 2 3 4 5 6 7 8 0 0\ncpu1 10 0 0 90\nintr 5\ncpu9 1 1 1 1\n";
    try std.testing.expectEqual(platform.Cores{ .measured = 2, .total = 2 }, parseCpus(text, &ticks));
    try std.testing.expectEqual(platform.Cores{ .measured = 1, .total = 2 }, parseCpus(text, ticks[0..1]));
    try std.testing.expectEqual(platform.Ticks{ 1, 24, 2, 9 }, ticks[0]);
    try std.testing.expectEqual(platform.Ticks{ 10, 0, 0, 90 }, ticks[1]);
}

test "files in /proc are read whole" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const text = try readAll(arena.allocator(), std.testing.io, "/proc/self/mounts");
    try std.testing.expect(std.mem.endsWith(u8, text, "\n") and std.mem.find(u8, text, " /proc ") != null);
    try std.testing.expectEqualStrings("", try readAll(arena.allocator(), std.testing.io, "/proc/none"));
}

test "memory, network and mount formats" {
    const text = "MemTotal:       1000 kB\nMemFree: 1 kB\nMemAvailable:    400 kB\n";
    try std.testing.expectEqual(platform.Capacity{ .used = 600 * 1024, .total = 1000 * 1024 }, parseMemory(text, "MemTotal:", "MemAvailable:").?);
    try std.testing.expectEqual(null, parseMemory(text, "SwapTotal:", "SwapFree:"));
    try std.testing.expectEqual([2]u64{ 107, 209 }, parseNetwork(
        \\Inter-|   Receive  |  Transmit
        \\ face |bytes    packets|bytes
        \\    lo: 5 0 0 0 0 0 0 0 5 0 0 0 0 0 0 0
        \\  eth0:100 1 0 0 0 0 0 0 200 1 0 0 0 0 0 0
        \\ wlan0: 7 1 0 0 0 0 0 0 9 1 0 0 0 0 0 0
    ));
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("/media/My Disk\\", try unescape(arena.allocator(), "/media/My\\040Disk\\134"));
    try std.testing.expectEqualStrings("a\\04", try unescape(arena.allocator(), "a\\04"));
}

test "a cut name gets its end back, but never arguments" {
    try std.testing.expectEqualStrings("systemd-journald", wholeName("systemd-journal", "/usr/lib/systemd/systemd-journald\x00-x\x00"));
    try std.testing.expectEqualStrings("abcdefghijklmno", wholeName("abcdefghijklmno", "abcdefghijklmno --password=x\x00"));
    try std.testing.expectEqualStrings("abcdefghijklmno", wholeName("abcdefghijklmno", "/bin/sh\x00abcdefghijklmnopq\x00"));
    try std.testing.expectEqualStrings("short", wholeName("short", "shorter\x00"));
}

test "a process name can contain parentheses and spaces" {
    const process = parseStat(7, "7 (a) R (b) S 1 7 7 0 -1 4194560 1 1 1 0 200 50 0 0 20 0 3 0 1000 8192 2 1 1\n").?;
    try std.testing.expectEqualStrings("a) R (b", process.name);
    try std.testing.expectEqualStrings("Sleeping", process.state.?);
    try std.testing.expectEqual(1, process.parent);
    try std.testing.expectEqual(3, process.threads);
    try std.testing.expectEqual(20, process.priority);
    try std.testing.expectEqual(8192, process.virt);
    try std.testing.expectEqual(null, parseStat(7, "7 (short) S 1"));
}
