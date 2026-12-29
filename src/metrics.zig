const std = @import("std");
const processes = @import("processes.zig");
const table = @import("table.zig");
const Process = processes.Process;
const Row = table.Row;
const Value = table.Value;

pub const max_cpus = 256;
pub const max_temps = 64;

const Temp = extern struct { name: [64]u8, celsius: f64 };
const Disk = extern struct { name: [64]u8, mount: [256]u8, total: u64, free: u64, read: u64, written: u64, has_io: c_int };

pub const Battery = extern struct {
    /// Unknown numbers are negative.
    percent: f64,
    watts: f64,
    health: f64,
    seconds: i64,
    state: enum(c_int) { unknown, charging, discharging, full, idle, _ },
};

extern fn ztop_cpus(ticks: *[max_cpus][4]u32, max: c_int) c_int;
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

pub const Capacity = struct {
    used: u64 = 0,
    total: u64 = 0,

    pub fn percent(self: Capacity) ?f64 {
        return if (self.total == 0) null else ratio(self.used, self.total);
    }
};

pub const Source = union(enum) { avg, core: usize, ram, swap, gpu, ane, rx, tx, read, written, temp: usize };

/// One point in time on the graphs. Loads are percentages, network rates are bits and disk rates bytes per second.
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
    read: ?f64 = null,
    written: ?f64 = null,
    /// Each sensor keeps its place for as long as ztop runs.
    temps: [max_temps]?f32 = @splat(null),

    pub fn get(self: *const Sample, source: Source) ?f64 {
        return switch (source) {
            .core => |i| self.cores[i] orelse return null,
            .temp => |i| self.temps[i] orelse return null,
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
    battery: ?Battery = null,
    /// Null when the system didn't list them.
    processes: ?[]Process = null,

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
    previous_disk_total: ?[2]u64 = null,
    previous_processes: std.AutoHashMapUnmanaged(u32, Usage) = .empty,
    previous_processes_time: std.Io.Timestamp = .{ .nanoseconds = 0 },
    temp_places: std.StringHashMapUnmanaged(usize) = .empty,
    previous_arena: std.heap.ArenaAllocator,

    const Usage = struct { start: u64, cpu_ns: u64, io: ?[2]u64 };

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

    /// Posts a `snapshot` event to the loop whenever `take` has something new.
    pub fn run(self: *Sampler, loop: anytype) std.Io.Cancelable!void {
        while (true) {
            const start: std.Io.Timestamp = .now(self.io, .awake);
            // Rates need two samples, so take the second one early.
            const interval: std.Io.Duration = .fromMilliseconds(if (self.previous_time == null) 250 else 1000);
            if (self.collect(start)) |snapshot| {
                if (self.latest.swap(snapshot, .acq_rel)) |unread| unread.destroy();
                // A full queue needs no reminder, and a closed one means that ztop is quitting.
                _ = loop.tryPostEvent(.snapshot) catch |err| if (err == error.Canceled) return error.Canceled;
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
        if (ztop_load(&loads) != 0) snapshot.load = loads;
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

        var total: [2]u64 = undefined;
        if (ztop_disk_total(&total) != 0) {
            if (self.previous_disk_total) |before| {
                if (rate(before[0], total[0], elapsed)) |bytes| sample.read = @floatFromInt(bytes);
                if (rate(before[1], total[1], elapsed)) |bytes| sample.written = @floatFromInt(bytes);
            }
            self.previous_disk_total = total;
        } else self.previous_disk_total = null;

        var battery: Battery = undefined;
        if (ztop_battery(&battery) != 0) snapshot.battery = battery;
        snapshot.temps = try self.readTemps(arena, sample);
        snapshot.disks = try self.readDisks(arena, elapsed);
        snapshot.processes = self.readProcesses(arena, snapshot.core_count) catch |err| blk: {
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

    fn readTemps(self: *Sampler, arena: std.mem.Allocator, sample: *Sample) ![]Row {
        const temps = try arena.alloc(Temp, max_temps);
        const count: usize = @intCast(ztop_temps(temps.ptr, @intCast(temps.len)));
        const rows = try arena.alloc(Row, count);
        for (temps[0..count], rows) |*temp, *row| {
            const name = try processes.clean(arena, std.mem.sliceTo(&temp.name, 0));
            row.* = try arena.dupe(Value, &.{ .{ .text = name }, .{ .celsius = temp.celsius } });
            const place = self.temp_places.get(name) orelse new: {
                const place = self.temp_places.count();
                const allocator = self.previous_arena.allocator();
                if (place < max_temps) try self.temp_places.put(allocator, try allocator.dupe(u8, name), place);
                break :new place;
            };
            if (place < max_temps) sample.temps[place] = @floatCast(temp.celsius);
        }
        return rows;
    }

    fn readProcesses(self: *Sampler, arena: std.mem.Allocator, core_count: usize) ![]Process {
        const now: std.Io.Timestamp = .now(self.io, .awake);
        const elapsed = self.previous_processes_time.durationTo(now).nanoseconds;
        const list = try processes.read(arena, self.io);
        var seen: std.AutoHashMapUnmanaged(u32, Usage) = .empty;
        errdefer seen.deinit(self.gpa);
        try seen.ensureTotalCapacity(self.gpa, @intCast(list.len));
        for (list) |*process| {
            const usage: Usage = .{ .start = process.start, .cpu_ns = process.cpu_ns, .io = process.io };
            seen.putAssumeCapacity(process.pid, usage);
            const before = self.previous_processes.get(process.pid) orelse continue;
            if (before.start != usage.start) continue;
            if (rate(before.cpu_ns, usage.cpu_ns, elapsed)) |busy|
                process.cpu = @min(100, @as(f64, @floatFromInt(busy)) / std.time.ns_per_s * 100 / @as(f64, @floatFromInt(@max(1, core_count))));
            if (before.io) |old| if (usage.io) |new| {
                process.io_rate = .{ rate(old[0], new[0], elapsed), rate(old[1], new[1], elapsed) };
            };
        }
        self.previous_processes.deinit(self.gpa);
        self.previous_processes = seen;
        self.previous_processes_time = now;
        return list;
    }
};

pub fn ratio(used: u64, total: u64) f64 {
    return @min(100, 100 * @as(f64, @floatFromInt(used)) / @as(f64, @floatFromInt(total)));
}

fn tickDelta(before: [4]u32, after: [4]u32) Capacity {
    var busy: u64 = 0;
    for (before[0..3], after[0..3]) |a, b| busy += ticksSince(a, b);
    return .{ .used = busy, .total = busy + ticksSince(before[3], after[3]) };
}

/// Counters wrap, and Linux sometimes lowers one a little.
fn ticksSince(before: u32, after: u32) u32 {
    return @intCast(@max(0, @as(i32, @bitCast(after -% before))));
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
    try std.testing.expectEqual(100, tickDelta(.{ 0, 0, 0, 5 }, .{ 4, 0, 0, 3 }).percent());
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
    try std.testing.expect(snapshot.disks.len > 0 and snapshot.sample.read != null);

    var found = false;
    for (snapshot.processes.?) |process| {
        if (process.pid != processes.self()) continue;
        found = true;
        try std.testing.expect(process.rss > 0 and process.virt > 0 and process.cpu != null and process.threads.? > 0);
        try std.testing.expect(process.user != null and process.name.len > 0 and process.command.len >= process.name.len);
        try std.testing.expect(process.uptime.? < 600 and process.io != null);
    }
    try std.testing.expect(found);
}
