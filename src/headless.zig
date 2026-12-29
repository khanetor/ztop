//! `ztop headless` prints one snapshot as JSON, for scripts and AI agents.

const std = @import("std");
const metrics = @import("metrics.zig");
const Process = @import("processes.zig").Process;
const Snapshot = metrics.Snapshot;
pub const Part = metrics.Part;
pub const Parts = metrics.Parts;

/// How many processes each list has. All of them would be too much for an AI agent to read.
const top_count = 10;

/// Reads names separated by commas. Returns the first one that isn't a part.
pub fn parseFilter(text: []const u8) union(enum) { parts: Parts, unknown: []const u8 } {
    var parts: Parts = .empty;
    var names = std.mem.splitScalar(u8, text, ',');
    while (names.next()) |name| {
        const trimmed = std.mem.trim(u8, name, " ");
        parts.insert(std.meta.stringToEnum(Part, trimmed) orelse return .{ .unknown = trimmed });
    }
    return .{ .parts = parts };
}

pub fn run(gpa: std.mem.Allocator, io: std.Io, parts: Parts, writer: *std.Io.Writer) !void {
    var sampler: metrics.Sampler = .init(gpa, io);
    defer sampler.deinit();
    sampler.parts = parts.intersectWith(metrics.compared);
    if (sampler.parts.count() > 0) {
        (try sampler.collect(.now(io, .awake))).destroy();
        try io.sleep(.fromMilliseconds(1000), .awake);
    }
    sampler.parts = parts;
    const snapshot = try sampler.collect(.now(io, .awake));
    defer snapshot.destroy();
    try print(snapshot, parts, writer);
}

fn print(snapshot: *Snapshot, parts: Parts, writer: *std.Io.Writer) !void {
    const arena = snapshot.arena.allocator();
    const sample = &snapshot.sample;
    var json: std.json.Stringify = .{ .writer = writer, .options = .{} };
    try json.beginObject();
    var wanted = parts.iterator();
    while (wanted.next()) |part| {
        try json.objectField(@tagName(part));
        switch (part) {
            .cpu => {
                const cores = try arena.alloc(?f64, snapshot.core_count);
                for (cores, sample.cores[0..cores.len]) |*core, value| core.* = if (value) |percent| short(percent) else null;
                var load = snapshot.load;
                if (load) |*values| for (values) |*value| {
                    value.* = @round(value.* * 100) / 100;
                };
                try json.write(.{ .percent = short(sample.avg), .cores_percent = cores, .load_average = load });
            },
            .memory => try json.write(.{
                .percent = short(sample.ram),
                .used_bytes = if (snapshot.ram) |ram| ram.used else null,
                .total_bytes = if (snapshot.ram) |ram| ram.total else null,
                .swap_used_bytes = if (snapshot.swap) |swap| swap.used else null,
                .swap_total_bytes = if (snapshot.swap) |swap| swap.total else null,
            }),
            .gpu => try json.write(.{ .percent = short(sample.gpu), .neural_engine_bandwidth_active_percent = short(sample.ane) }),
            .temperatures => {
                try json.beginArray();
                for (snapshot.temps) |row| try json.write(.{ .sensor = row[0].text, .celsius = short(row[1].celsius) });
                try json.endArray();
            },
            .disks => {
                try json.beginObject();
                try json.objectField("read_bytes_per_second");
                try json.write(whole(sample.read, 1));
                try json.objectField("written_bytes_per_second");
                try json.write(whole(sample.written, 1));
                try json.objectField("mounts");
                try json.beginArray();
                for (snapshot.disks) |row| try json.write(.{
                    .device = row[0].text,
                    .mount = row[1].text,
                    .percent = short(row[5].percent),
                    .used_bytes = row[2].bytes,
                    .free_bytes = row[3].bytes,
                    .total_bytes = row[4].bytes,
                });
                try json.endArray();
                try json.endObject();
            },
            .network => try json.write(.{
                .received_bytes_per_second = whole(sample.rx, 8),
                .sent_bytes_per_second = whole(sample.tx, 8),
                .received_bytes = if (snapshot.net_total) |total| total[0] else null,
                .sent_bytes = if (snapshot.net_total) |total| total[1] else null,
            }),
            .battery => if (snapshot.battery) |battery| try json.write(.{
                .percent = short(battery.percent),
                .state = battery.state,
                .watts = short(battery.watts),
                .seconds_until_empty_or_full = battery.seconds,
                .health_percent = short(battery.health),
            }) else try json.write(null),
            .processes => if (snapshot.processes) |list| {
                try json.beginObject();
                try json.objectField("count");
                try json.write(list.len);
                for ([_][]const u8{ "top_cpu", "top_memory" }, [_]Order{ .cpu, .memory }) |name, order| {
                    std.mem.sortUnstable(Process, list, order, Order.before);
                    try json.objectField(name);
                    try json.beginArray();
                    // Commands stay out, because they can contain passwords.
                    for (list[0..@min(top_count, list.len)]) |process| try json.write(.{
                        .pid = process.pid,
                        .name = process.name,
                        .user = process.user,
                        .cpu_percent = short(process.cpu),
                        .memory_bytes = process.rss,
                        .state = process.state,
                        .threads = process.threads,
                        .uptime_seconds = process.uptime,
                    });
                    try json.endArray();
                }
                try json.endObject();
            } else try json.write(null),
        }
    }
    try json.endObject();
    try writer.writeByte('\n');
    try writer.flush();
}

const Order = enum {
    cpu,
    memory,

    fn before(order: Order, a: Process, b: Process) bool {
        return switch (order) {
            .cpu => more(a.cpu, b.cpu),
            .memory => more(a.rss, b.rss),
        };
    }

    fn more(a: anytype, b: @TypeOf(a)) bool {
        return (a orelse return false) > (b orelse return true);
    }
};

/// One decimal is all that the readings are good for.
fn short(value: ?f64) ?f64 {
    return @round((value orelse return null) * 10) / 10;
}

fn whole(value: ?f64, divisor: f64) ?u64 {
    return std.math.lossyCast(u64, @round((value orelse return null) / divisor));
}

test "filters accept known names and report the first unknown one" {
    try std.testing.expect(parseFilter("gpu, cpu").parts.eql(.initMany(&.{ .cpu, .gpu })));
    try std.testing.expectEqualStrings("fan", parseFilter("cpu,fan,x").unknown);
    try std.testing.expectEqualStrings("", parseFilter("").unknown);
}

test "headless prints valid JSON with only the wanted parts" {
    const gpa = std.testing.allocator;
    const snapshot = try gpa.create(Snapshot);
    snapshot.* = .{ .arena = .init(gpa), .sample = .{ .time = .{ .nanoseconds = 0 }, .avg = 12.345, .rx = 800 }, .core_count = 2, .ram = .{ .used = 1, .total = 4 } };
    defer snapshot.destroy();
    snapshot.sample.cores[1] = 50;
    const list = try snapshot.arena.allocator().alloc(Process, 30);
    for (list, 0..) |*process, i| process.* = .{ .pid = @intCast(i), .name = "a \"quoted\" name", .command = "--password=x", .cpu = if (i == 0) null else @floatFromInt(i), .rss = if (i == 1) null else 100 - i };
    snapshot.processes = list;

    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    try print(snapshot, .full, &output.writer);
    try std.testing.expect(std.mem.find(u8, output.written(), "password") == null);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, output.written(), .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqual(std.enums.values(Part).len, root.count());
    try std.testing.expectEqual(12.3, root.get("cpu").?.object.get("percent").?.float);
    try std.testing.expectEqual(.null, std.meta.activeTag(root.get("cpu").?.object.get("cores_percent").?.array.items[0]));
    try std.testing.expectEqual(100, root.get("network").?.object.get("received_bytes_per_second").?.integer);
    try std.testing.expectEqual(.null, std.meta.activeTag(root.get("battery").?));
    const processes = root.get("processes").?.object;
    try std.testing.expectEqual(30, processes.get("count").?.integer);
    try std.testing.expectEqual(top_count, processes.get("top_cpu").?.array.items.len);
    try std.testing.expectEqual(29, processes.get("top_cpu").?.array.items[0].object.get("pid").?.integer);
    const top_memory = processes.get("top_memory").?.array.items;
    try std.testing.expectEqual(0, top_memory[0].object.get("pid").?.integer);
    try std.testing.expectEqual(2, top_memory[1].object.get("pid").?.integer);

    output.clearRetainingCapacity();
    try print(snapshot, .initOne(.memory), &output.writer);
    try std.testing.expectEqualStrings("{\"memory\":{\"percent\":null,\"used_bytes\":1,\"total_bytes\":4,\"swap_used_bytes\":null,\"swap_total_bytes\":null}}\n", output.written());
}
