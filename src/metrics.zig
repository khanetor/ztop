const std = @import("std");

extern fn ztop_cpu(ticks: *[4]u32) c_int;
extern fn ztop_gpu() c_int;
extern fn ztop_network(bytes: *[2]u64) c_int;
extern fn ztop_memory(used: *u64, total: *u64) c_int;
extern fn ztop_disk(used: *u64, total: *u64) c_int;

pub const Capacity = struct {
    used: u64,
    total: u64,

    pub fn percent(self: Capacity) u8 {
        return @intCast(@as(u128, @min(self.used, self.total)) * 100 / self.total);
    }
};

pub const Metrics = struct {
    previous_cpu: ?[4]u32 = null,
    cpu: ?u8 = null,
    gpu: ?u8 = null,
    memory: ?Capacity = null,
    disk: ?Capacity = null,
    previous_net: ?NetworkSample = null,
    net: ?[2]u64 = null,

    pub fn sample(self: *Metrics, now: std.Io.Timestamp) void {
        var ticks: [4]u32 = undefined;
        self.cpu = null;
        if (ztop_cpu(&ticks) != 0) {
            if (self.previous_cpu) |previous| self.cpu = cpuPercent(previous, ticks);
            self.previous_cpu = ticks;
        } else self.previous_cpu = null;
        self.memory = capacity(ztop_memory);
        self.disk = capacity(ztop_disk);
        const gpu = ztop_gpu();
        self.gpu = if (gpu >= 0 and gpu <= 100) @intCast(gpu) else null;
        var net: NetworkSample = .{ .time = now, .bytes = undefined };
        self.net = null;
        if (ztop_network(&net.bytes) != 0) {
            if (self.previous_net) |prev| self.net = networkRate(prev, net);
            self.previous_net = net;
        } else self.previous_net = null;
    }
};

const NetworkSample = struct { time: std.Io.Timestamp, bytes: [2]u64 };

fn networkRate(before: NetworkSample, after: NetworkSample) ?[2]u64 {
    const elapsed = before.time.durationTo(after.time).nanoseconds;
    if (elapsed <= 0) return null;
    var rate: [2]u64 = undefined;
    for (before.bytes, after.bytes, &rate) |a, b, *out| {
        if (b < a) return null;
        const per_second = @as(u128, b - a) * std.time.ns_per_s / @as(u128, @intCast(elapsed));
        out.* = @intCast(@min(per_second, std.math.maxInt(u64)));
    }
    return rate;
}

test "network rate uses elapsed time and drops reset counters" {
    const a: NetworkSample = .{ .time = .{ .nanoseconds = 100 }, .bytes = .{ 90, 200 } };
    var b: NetworkSample = .{ .time = .{ .nanoseconds = 100 + 2 * std.time.ns_per_s }, .bytes = .{ 1090, 2200 } };
    try std.testing.expectEqual(@as(?[2]u64, .{ 500, 1000 }), networkRate(a, b));
    b.bytes[1] = 0;
    try std.testing.expect(networkRate(a, b) == null);
    try std.testing.expect(networkRate(a, a) == null);
}

fn capacity(read: *const fn (*u64, *u64) callconv(.c) c_int) ?Capacity {
    var result: Capacity = undefined;
    if (read(&result.used, &result.total) == 0 or result.total == 0) return null;
    return result;
}

fn cpuPercent(before: [4]u32, after: [4]u32) ?u8 {
    var busy: u64 = 0;
    for (before[0..3], after[0..3]) |a, b| busy += b -% a;
    const total = busy + (after[3] -% before[3]);
    if (total == 0) return null;
    return @intCast(busy * 100 / total);
}

test "CPU load uses tick deltas, including wraparound" {
    try std.testing.expectEqual(@as(?u8, 40), cpuPercent(.{ 8, 1, 0, 100 }, .{ 11, 2, 0, 106 }));
    try std.testing.expectEqual(@as(?u8, 50), cpuPercent(.{ 0xffffffff, 0, 0, 0 }, .{ 1, 0, 0, 2 }));
    try std.testing.expectEqual(@as(?u8, null), cpuPercent(.{ 1, 0, 0, 0 }, .{ 1, 0, 0, 0 }));
}
