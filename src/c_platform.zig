//! Wraps the C files that aren't converted yet.

const std = @import("std");
const platform = @import("platform.zig");
const processes_zig = @import("processes.zig");
const Process = processes_zig.Process;
const Io = std.Io;
const Error = platform.Error;

const Temp = extern struct { name: [64]u8, celsius: f64 };
const Disk = extern struct { name: [64]u8, mount: [256]u8, total: u64, free: u64, read: u64, written: u64, has_io: c_int };
const Battery = extern struct { percent: f64, watts: f64, health: f64, seconds: i64, state: c_int };
const Raw = extern struct {
    pid: c_int,
    parent: c_int = 0,
    priority: c_int = 0,
    threads: c_int = 0,
    start: u64 = 0,
    cpu_ns: u64 = 0,
    rss: u64 = 0,
    virt: u64 = 0,
    read: u64 = 0,
    written: u64 = 0,
    has_io: c_int = 0,
    state: u8 = 0,
    user: [64]u8 = @splat(0),
    name: [256]u8 = @splat(0),
};

extern fn ztop_cpus(ticks: *[platform.max_cpus][4]u32, max: c_int) c_int;
extern fn ztop_memory(used: *u64, total: *u64) c_int;
extern fn ztop_swap(used: *u64, total: *u64) c_int;
extern fn ztop_gpu() c_int;
extern fn ztop_ane(active: *f64) c_int;
extern fn ztop_temps(out: [*]Temp, max: c_int) c_int;
extern fn ztop_disks(out: [*]Disk, max: c_int) c_int;
extern fn ztop_disk_total(bytes: *[2]u64) c_int;
extern fn ztop_battery(out: *Battery) c_int;
extern fn ztop_network(bytes: *[2]u64) c_int;
extern fn ztop_load(loads: *[3]f64) c_int;
extern fn ztop_clock() u64;
extern fn ztop_start(pid: c_int, start: *u64) c_int;
extern fn ztop_process_details(process: *Raw) void;
extern fn ztop_processes(out: [*]Raw, max: c_int) c_int;
extern fn ztop_command(pid: c_int, buffer: [*]u8, size: c_int) c_int;
extern fn ztop_terminate(pid: c_int, start: u64) c_int;

pub fn cpus(_: Io, out: *[platform.max_cpus]platform.Ticks) Io.Cancelable!usize {
    return @intCast(ztop_cpus(out, platform.max_cpus));
}
pub fn load(_: Io) Io.Cancelable!?[3]f64 {
    var out: [3]f64 = undefined;
    return if (ztop_load(&out) != 0) out else null;
}
pub fn memory(_: Io) Io.Cancelable!?platform.Capacity {
    var out: platform.Capacity = .{};
    return if (ztop_memory(&out.used, &out.total) != 0) out else null;
}
pub fn swap(_: Io) Io.Cancelable!?platform.Capacity {
    var out: platform.Capacity = .{};
    return if (ztop_swap(&out.used, &out.total) != 0) out else null;
}
pub fn gpu(_: Io) Io.Cancelable!?f64 {
    const value = ztop_gpu();
    return if (value >= 0) @floatFromInt(value) else null;
}
pub fn neuralEngine() ?f64 {
    var out: f64 = undefined;
    return if (ztop_ane(&out) != 0) out else null;
}
pub fn temps(arena: std.mem.Allocator, _: Io) Error![]platform.Temp {
    const raw = try arena.alloc(Temp, platform.max_temps);
    var out: std.ArrayList(platform.Temp) = .empty;
    for (raw[0..@intCast(ztop_temps(raw.ptr, @intCast(raw.len)))]) |*temp|
        try platform.addTemp(arena, &out, std.mem.sliceTo(&temp.name, 0), temp.celsius);
    return out.items;
}
pub fn disks(arena: std.mem.Allocator, _: Io) Error![]platform.Disk {
    const raw = try arena.alloc(Disk, 64);
    const count: usize = @intCast(ztop_disks(raw.ptr, @intCast(raw.len)));
    const out = try arena.alloc(platform.Disk, count);
    for (raw[0..count], out) |*from, *to| to.* = .{
        .name = std.mem.sliceTo(&from.name, 0),
        .mount = std.mem.sliceTo(&from.mount, 0),
        .total = from.total,
        .free = from.free,
        .io = if (from.has_io != 0) .{ from.read, from.written } else null,
    };
    return out;
}
pub fn diskTotal(_: Io) Io.Cancelable!?[2]u64 {
    var out: [2]u64 = undefined;
    return if (ztop_disk_total(&out) != 0) out else null;
}
pub fn network(_: Io) Io.Cancelable!?[2]u64 {
    var out: [2]u64 = undefined;
    return if (ztop_network(&out) != 0) out else null;
}
pub fn battery(_: Io) Io.Cancelable!?platform.Battery {
    var raw: Battery = undefined;
    if (ztop_battery(&raw) == 0) return null;
    return .{
        .percent = raw.percent,
        .watts = if (raw.watts >= 0) raw.watts else null,
        .health = if (raw.health >= 0) raw.health else null,
        .seconds = if (raw.seconds >= 0) @intCast(raw.seconds) else null,
        .state = switch (raw.state) {
            1 => .charging,
            2 => .discharging,
            3 => .full,
            4 => .idle,
            else => .unknown,
        },
    };
}
pub fn start(_: Io, pid: u32) Io.Cancelable!?u64 {
    var out: u64 = undefined;
    return if (ztop_start(@intCast(pid), &out) != 0) out else null;
}
pub fn terminate(pid: u32, started: u64) error{ ProcessNotFound, PermissionDenied }!void {
    return switch (ztop_terminate(@intCast(pid), started)) {
        0 => {},
        1 => error.ProcessNotFound,
        else => error.PermissionDenied,
    };
}
pub fn processes(arena: std.mem.Allocator, io: Io) Error![]Process {
    if (@import("builtin").os.tag == .macos) {
        const list = try processes_zig.readPs(arena, io);
        for (list) |*process| {
            var raw: Raw = .{ .pid = @intCast(process.pid) };
            ztop_process_details(&raw);
            try finish(arena, process, &raw);
        }
        return list;
    }
    var max: usize = 1024;
    const raw = while (true) : (max *= 2) {
        const buffer = try arena.alloc(Raw, max);
        const count: usize = @intCast(ztop_processes(buffer.ptr, @intCast(max)));
        if (count < max) break buffer[0..count];
    };
    const command = try arena.alloc(u8, 64 * 1024);
    const out = try arena.alloc(Process, raw.len);
    for (raw, out) |*from, *to| {
        to.* = .{
            .pid = @intCast(from.pid),
            .parent = @intCast(from.parent),
            .cpu_ns = from.cpu_ns,
            .rss = from.rss,
            .virt = from.virt,
            .priority = from.priority,
            .state = processes_zig.stateName(from.state),
            .user = if (from.user[0] == 0) null else std.mem.sliceTo(&from.user, 0),
            .command = try arena.dupe(u8, command[0..@intCast(ztop_command(from.pid, command.ptr, @intCast(command.len)))]),
            .name = "",
        };
        try finish(arena, to, from);
    }
    return out;
}
fn finish(arena: std.mem.Allocator, process: *Process, raw: *const Raw) !void {
    if (raw.name[0] != 0) process.name = try arena.dupe(u8, std.mem.sliceTo(&raw.name, 0));
    process.start = raw.start;
    process.uptime = if (raw.start == 0) null else (ztop_clock() -| raw.start) / std.time.us_per_s;
    if (raw.threads > 0) process.threads = @intCast(raw.threads);
    if (raw.has_io != 0) process.io = .{ raw.read, raw.written };
}
