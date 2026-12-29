//! The parts of ztop that differ between systems. Each system's file has the same functions, which return null when
//! the system doesn't report a value.

const std = @import("std");
const builtin = @import("builtin");

pub const system = switch (builtin.os.tag) {
    .linux => @import("linux.zig"),
    .macos => @import("darwin.zig"),
    .windows => @import("windows.zig"),
    else => @compileError("ztop supports macOS, Linux and Windows"),
};

pub const has_neural_engine = builtin.os.tag == .macos;

pub const max_cpus = 256;
pub const max_temps = 64;

/// How many cores `cpus` measured, and how many the system has.
pub const Cores = struct { measured: usize = 0, total: usize = 0 };

/// Time that a core spent on user, system, low-priority and no work, in any unit. The counters may wrap.
pub const Ticks = [4]u32;

pub const Capacity = struct {
    used: u64 = 0,
    total: u64 = 0,

    pub fn percent(self: Capacity) ?f64 {
        return if (self.total == 0) null else ratio(self.used, self.total);
    }
};

pub const Temp = struct { name: []const u8, celsius: f64 };

pub const Disk = struct {
    name: []const u8,
    mount: []const u8,
    total: u64,
    free: u64,
    /// Bytes read and written since the system started.
    io: ?[2]u64 = null,
};

pub const Battery = struct {
    percent: f64,
    watts: ?f64 = null,
    /// How much of its original capacity it can still hold, in percent.
    health: ?f64 = null,
    /// Until it is empty or full.
    seconds: ?u64 = null,
    state: enum { unknown, charging, discharging, full, idle } = .unknown,
};

pub const Error = error{ Canceled, OutOfMemory };

/// Adds a sensor. Several can share a name, which keeps the hottest one.
pub fn addTemp(arena: std.mem.Allocator, temps: *std.ArrayList(Temp), name: []const u8, celsius: f64) !void {
    // Sensors that aren't connected report values such as -9201.
    if (!(celsius > 0 and celsius < 150)) return;
    for (temps.items) |*temp| {
        if (!std.mem.eql(u8, temp.name, name)) continue;
        temp.celsius = @max(temp.celsius, celsius);
        return;
    }
    if (temps.items.len < max_temps) try temps.append(arena, .{ .name = try arena.dupe(u8, name), .celsius = celsius });
}

pub fn ratio(used: u64, total: u64) f64 {
    return @min(100, 100 * @as(f64, @floatFromInt(used)) / @as(f64, @floatFromInt(total)));
}

test "sensors with the same name keep the hottest value" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var temps: std.ArrayList(Temp) = .empty;
    for ([_]f64{ 40, 52, 47, -9201, 0 }) |celsius| try addTemp(arena.allocator(), &temps, "die", celsius);
    try addTemp(arena.allocator(), &temps, "battery", 35);
    try std.testing.expectEqual(2, temps.items.len);
    try std.testing.expectEqual(52, temps.items[0].celsius);
}
