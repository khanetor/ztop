const std = @import("std");
const processes = @import("processes.zig");
const table = @import("table.zig");
const Row = table.Row;
const Value = table.Value;

pub const max_cpus = 64;

const Temp = extern struct { name: [64]u8, celsius: f64 };
const Disk = extern struct { name: [64]u8, mount: [256]u8, total: u64, free: u64, read: u64, written: u64, has_io: c_int };

extern fn ztop_cpus(ticks: *[max_cpus][4]u32, max: c_int) c_int;
extern fn ztop_memory(used: *u64, total: *u64) c_int;
extern fn ztop_swap(used: *u64, total: *u64) c_int;
extern fn ztop_gpu() c_int;
extern fn ztop_ane(active: *f64) c_int;
extern fn ztop_temps(out: [*]Temp, max: c_int) c_int;
extern fn ztop_disks(out: [*]Disk, max: c_int) c_int;
extern fn ztop_process_io(pid: c_int, counters: *[3]u64) c_int;
extern fn ztop_network(bytes: *[2]u64) c_int;
extern fn getloadavg(loads: *[3]f64, count: c_int) c_int;

pub const Capacity = struct {
    used: u64 = 0,
    total: u64 = 0,

    pub fn percent(self: Capacity) ?f64 {
        return if (self.total == 0) null else ratio(self.used, self.total);
    }
};

pub const Source = union(enum) { avg, core: usize, ram, swap, gpu, ane, rx, tx };

/// One point in time on the graphs. Loads are percentages, network rates are bits per second.
pub const Sample = struct {
    time: std.Io.Timestamp,
    avg: ?f64 = null,
    cores: [max_cpus]?f32 = @splat(null),
    ram: ?f64 = null,
    swap: ?f64 = null,
    gpu: ?f64 = null,
    ane: ?f64 = null,
    rx: ?f64 = null,
    tx: ?f64 = null,

    pub fn get(self: *const Sample, source: Source) ?f64 {
        return switch (source) {
            .core => |i| self.cores[i] orelse return null,
            inline else => |_, tag| @field(self, @tagName(tag)),
        };
    }
};

pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    sample: Sample,
    core_count: usize = 0,
    load: ?[3]f64 = null,
    ram: Capacity = .{},
    swap: Capacity = .{},
    net_total: [2]u64 = .{ 0, 0 },
    temps: []Row = &.{},
    disks: []Row = &.{},
    /// Null when `ps` failed.
    processes: ?[]Row = null,

    pub fn destroy(self: *Snapshot) void {
        const gpa = self.arena.child_allocator;
        self.arena.deinit();
        gpa.destroy(self);
    }
};

/// Collects snapshots in a background task, because reading sensors and processes takes over 100 ms.
pub const Sampler = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    latest: std.atomic.Value(?*Snapshot) = .init(null),
    previous_time: ?std.Io.Timestamp = null,
    previous_ticks: [max_cpus][4]u32 = undefined,
    previous_cores: usize = 0,
    previous_net: ?[2]u64 = null,
    previous_disks: std.StringHashMapUnmanaged([2]u64) = .empty,
    previous_processes: std.AutoHashMapUnmanaged(u32, [3]u64) = .empty,
    previous_arena: std.heap.ArenaAllocator,

    pub fn init(gpa: std.mem.Allocator, io: std.Io) Sampler {
        return .{ .gpa = gpa, .io = io, .previous_arena = .init(gpa) };
    }

    pub fn deinit(self: *Sampler) void {
        if (self.take()) |snapshot| snapshot.destroy();
        self.previous_arena.deinit();
        self.previous_processes.deinit(self.gpa);
    }

    pub fn take(self: *Sampler) ?*Snapshot {
        return self.latest.swap(null, .acq_rel);
    }

    pub fn run(self: *Sampler) std.Io.Cancelable!void {
        while (true) {
            const start: std.Io.Timestamp = .now(self.io, .awake);
            // Rates need two samples, so take the second one early.
            const interval: std.Io.Duration = .fromMilliseconds(if (self.previous_time == null) 250 else 1000);
            if (self.collect(start)) |snapshot| {
                if (self.latest.swap(snapshot, .acq_rel)) |unread| unread.destroy();
            } else |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.OutOfMemory => {},
            }
            const spent = start.durationTo(.now(self.io, .awake));
            try self.io.sleep(.fromNanoseconds(@max(0, interval.nanoseconds - spent.nanoseconds)), .awake);
        }
    }

    fn collect(self: *Sampler, now: std.Io.Timestamp) !*Snapshot {
        const snapshot = try self.gpa.create(Snapshot);
        snapshot.* = .{ .arena = .init(self.gpa), .sample = .{ .time = now } };
        errdefer snapshot.destroy();
        const arena = snapshot.arena.allocator();
        const sample = &snapshot.sample;
        const elapsed: i96 = if (self.previous_time) |before| before.durationTo(now).nanoseconds else 0;
        self.previous_time = now;

        var ticks: [max_cpus][4]u32 = undefined;
        const cores: usize = @intCast(ztop_cpus(&ticks, max_cpus));
        if (cores == self.previous_cores) {
            var busy: u64 = 0;
            var total: u64 = 0;
            for (self.previous_ticks[0..cores], ticks[0..cores], sample.cores[0..cores]) |before, after, *core| {
                const load = tickDelta(before, after);
                busy += load.used;
                total += load.total;
                if (load.percent()) |p| core.* = @floatCast(p);
            }
            sample.avg = (Capacity{ .used = busy, .total = total }).percent();
        }
        self.previous_ticks = ticks;
        self.previous_cores = cores;
        snapshot.core_count = cores;

        var loads: [3]f64 = undefined;
        if (getloadavg(&loads, 3) == 3) snapshot.load = loads;
        if (ztop_memory(&snapshot.ram.used, &snapshot.ram.total) == 0) snapshot.ram = .{};
        if (ztop_swap(&snapshot.swap.used, &snapshot.swap.total) == 0) snapshot.swap = .{};
        sample.ram = snapshot.ram.percent();
        sample.swap = snapshot.swap.percent();

        const gpu = ztop_gpu();
        if (gpu >= 0) sample.gpu = @floatFromInt(gpu);
        var ane: f64 = undefined;
        if (ztop_ane(&ane) != 0) sample.ane = ane;

        var net: [2]u64 = undefined;
        if (ztop_network(&net) != 0) {
            snapshot.net_total = net;
            if (self.previous_net) |before| {
                if (rate(before[0], net[0], elapsed)) |bytes| sample.rx = 8 * @as(f64, @floatFromInt(bytes));
                if (rate(before[1], net[1], elapsed)) |bytes| sample.tx = 8 * @as(f64, @floatFromInt(bytes));
            }
            self.previous_net = net;
        } else self.previous_net = null;

        snapshot.temps = try readTemps(arena);
        snapshot.disks = try self.readDisks(arena, elapsed);
        snapshot.processes = self.readProcesses(arena, elapsed, snapshot) catch |err| blk: {
            self.previous_processes.clearRetainingCapacity();
            switch (err) {
                error.Canceled, error.OutOfMemory => |e| return e,
                else => break :blk null,
            }
        };
        return snapshot;
    }

    fn readDisks(self: *Sampler, arena: std.mem.Allocator, elapsed: i96) ![]Row {
        const disks = try arena.alloc(Disk, 64);
        const count: usize = @intCast(ztop_disks(disks.ptr, @intCast(disks.len)));
        const rows = try arena.alloc(Row, count);
        for (disks[0..count], rows) |*disk, *row| {
            const name = try processes.clean(arena, std.mem.sliceTo(&disk.name, 0));
            var io: [2]Value = .{ .none, .none };
            if (disk.has_io != 0) {
                const now: [2]u64 = .{ disk.read, disk.written };
                if (self.previous_disks.getPtr(name)) |before| {
                    io = rates(before.*, now, elapsed);
                    before.* = now;
                } else {
                    const allocator = self.previous_arena.allocator();
                    try self.previous_disks.put(allocator, try allocator.dupe(u8, name), now);
                }
            }
            const used: Capacity = .{ .used = disk.total -| disk.free, .total = disk.total };
            row.* = try arena.dupe(Value, &.{
                .{ .text = name },
                .{ .text = try processes.clean(arena, std.mem.sliceTo(&disk.mount, 0)) },
                .{ .bytes = used.used },
                .{ .bytes = disk.free },
                .{ .bytes = disk.total },
                .{ .percent = used.percent() orelse 0 },
                io[0],
                io[1],
            });
        }
        return rows;
    }

    fn readProcesses(self: *Sampler, arena: std.mem.Allocator, elapsed: i96, snapshot: *const Snapshot) ![]Row {
        const list = try processes.read(arena, self.io);
        const rows = try arena.alloc(Row, list.len);
        var seen: std.AutoHashMapUnmanaged(u32, [3]u64) = .empty;
        errdefer seen.deinit(self.gpa);
        for (list, rows) |process, *row| {
            var io: [2]Value = .{ .none, .none };
            var total: [2]Value = .{ .none, .none };
            var now: [3]u64 = undefined;
            if (ztop_process_io(@intCast(process.pid), &now) != 0) {
                total = .{ .{ .bytes = now[0] }, .{ .bytes = now[1] } };
                if (self.previous_processes.get(process.pid)) |before| {
                    if (before[2] == now[2]) io = rates(before[0..2].*, now[0..2].*, elapsed);
                }
                try seen.put(self.gpa, process.pid, now);
            }
            row.* = try arena.dupe(Value, &.{
                .{ .int = process.pid },
                .{ .text = process.name },
                .{ .percent = process.cpu / @as(f64, @floatFromInt(@max(1, snapshot.core_count))) },
                .{ .percent = if (snapshot.ram.total == 0) 0 else ratio(process.rss, snapshot.ram.total) },
                io[0],
                io[1],
                total[0],
                total[1],
                .{ .text = process.user },
                .{ .text = process.state },
            });
        }
        self.previous_processes.deinit(self.gpa);
        self.previous_processes = seen;
        return rows;
    }
};

fn readTemps(arena: std.mem.Allocator) ![]Row {
    const temps = try arena.alloc(Temp, 128);
    const count: usize = @intCast(ztop_temps(temps.ptr, @intCast(temps.len)));
    const rows = try arena.alloc(Row, count);
    for (temps[0..count], rows) |*temp, *row| row.* = try arena.dupe(Value, &.{
        .{ .text = try processes.clean(arena, std.mem.sliceTo(&temp.name, 0)) },
        .{ .celsius = temp.celsius },
    });
    return rows;
}

fn ratio(used: u64, total: u64) f64 {
    return @min(100, 100 * @as(f64, @floatFromInt(used)) / @as(f64, @floatFromInt(total)));
}

fn tickDelta(before: [4]u32, after: [4]u32) Capacity {
    var busy: u64 = 0;
    for (before[0..3], after[0..3]) |a, b| busy += b -% a;
    return .{ .used = busy, .total = busy + (after[3] -% before[3]) };
}

fn rate(before: u64, after: u64, elapsed: i96) ?u64 {
    if (elapsed <= 0 or after < before) return null;
    return std.math.lossyCast(u64, @as(u128, after - before) * std.time.ns_per_s / @as(u128, @intCast(elapsed)));
}

fn rates(before: [2]u64, after: [2]u64, elapsed: i96) [2]Value {
    var out: [2]Value = undefined;
    for (before, after, &out) |a, b, *value| value.* = if (rate(a, b, elapsed)) |r| .{ .rate = r } else .none;
    return out;
}

test "CPU load uses tick deltas, including wraparound" {
    try std.testing.expectEqual(40, tickDelta(.{ 8, 1, 0, 100 }, .{ 11, 2, 0, 106 }).percent());
    try std.testing.expectEqual(50, tickDelta(.{ 0xffffffff, 0, 0, 0 }, .{ 1, 0, 0, 2 }).percent());
    try std.testing.expectEqual(null, tickDelta(.{ 1, 0, 0, 0 }, .{ 1, 0, 0, 0 }).percent());
}

test "rates use elapsed time and drop reset counters" {
    try std.testing.expectEqual(500, rate(90, 1090, 2 * std.time.ns_per_s));
    try std.testing.expectEqual(null, rate(200, 0, std.time.ns_per_s));
    try std.testing.expectEqual(null, rate(0, 100, 0));
}

test "a live snapshot has sane values" {
    var sampler: Sampler = .init(std.testing.allocator, std.testing.io);
    defer sampler.deinit();
    (try sampler.collect(.now(std.testing.io, .awake))).destroy();
    try std.testing.io.sleep(.fromMilliseconds(100), .awake);
    const snapshot = try sampler.collect(.now(std.testing.io, .awake));
    defer snapshot.destroy();
    try std.testing.expect(snapshot.core_count > 0);
    try std.testing.expect(snapshot.sample.avg != null and snapshot.sample.ram != null and snapshot.sample.rx != null);
    try std.testing.expect(snapshot.disks.len > 0 and snapshot.processes.?.len > 1);
}
