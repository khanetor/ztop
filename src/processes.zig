const std = @import("std");

pub const Order = enum { cpu, ram, pid };

pub const Process = struct {
    pid: u32,
    cpu: f32,
    rss: u64,
    name: []const u8,

    fn lessThan(order: Order, a: Process, b: Process) bool {
        return switch (order) {
            .cpu => if (a.cpu == b.cpu) a.pid < b.pid else a.cpu > b.cpu,
            .ram => if (a.rss == b.rss) a.pid < b.pid else a.rss > b.rss,
            .pid => a.pid < b.pid,
        };
    }
};

pub fn sort(items: []Process, order: Order) void {
    std.mem.sortUnstable(Process, items, order, Process.lessThan);
}

pub fn read(arena: std.mem.Allocator, io: std.Io) ![]Process {
    var env: std.process.Environ.Map = .init(arena);
    try env.put("LC_ALL", "C");
    const result = try std.process.run(arena, io, .{
        .argv = &.{ "/bin/ps", "-A", "-c", "-o", "pid=", "-o", "pcpu=", "-o", "rss=", "-o", "comm=" },
        .environ_map = &env,
        .stdout_limit = .limited(2 * 1024 * 1024),
        .stderr_limit = .limited(4096),
        .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(250) } },
    });
    if (result.term != .exited or result.term.exited != 0) return error.ProcessListUnavailable;
    var items: std.ArrayList(Process) = .empty;
    var lines = std.mem.tokenizeScalar(u8, result.stdout, '\n');
    while (lines.next()) |row| {
        if (parse(@constCast(row))) |item| try items.append(arena, item);
    }
    if (items.items.len == 0) return error.ProcessListUnavailable;
    return items.items;
}

fn parse(row: []u8) ?Process {
    var fields = std.mem.tokenizeAny(u8, row, " \t");
    const pid = std.fmt.parseInt(u32, fields.next() orelse return null, 10) catch return null;
    const cpu = std.fmt.parseFloat(f32, fields.next() orelse return null) catch return null;
    const rss = std.fmt.parseInt(u64, fields.next() orelse return null, 10) catch return null;
    if (!std.math.isFinite(cpu) or cpu < 0) return null;
    const name = row[row.len - fields.rest().len ..];
    for (name) |*c| if (!std.ascii.isPrint(c.*)) {
        c.* = '?';
    };
    return .{ .pid = pid, .cpu = cpu, .rss = rss, .name = name };
}

test "parse ps rows, preserve spaces, and neutralize control bytes" {
    var row = " 42  12.3  2048  Hello World\x1b".*;
    const item = parse(&row).?;
    try std.testing.expectEqual(@as(u32, 42), item.pid);
    try std.testing.expectEqual(@as(f32, 12.3), item.cpu);
    try std.testing.expectEqual(@as(u64, 2048), item.rss);
    try std.testing.expectEqualStrings("Hello World?", item.name);
    var bad = "1 nan 0 bogus".*;
    try std.testing.expect(parse(&bad) == null);
}

test "process sorts use PID to break ties" {
    var items = [_]Process{
        .{ .pid = 3, .cpu = 3, .rss = 5, .name = "first" },
        .{ .pid = 2, .cpu = 3, .rss = 0, .name = "second" },
        .{ .pid = 1, .cpu = 0, .rss = 5, .name = "third" },
    };
    sort(&items, .cpu);
    try std.testing.expectEqual(@as(u32, 2), items[0].pid);
    sort(&items, .ram);
    try std.testing.expectEqual(@as(u32, 1), items[0].pid);
    try std.testing.expectEqual(@as(u32, 3), items[1].pid);
}
