const std = @import("std");

pub const Process = struct {
    pid: u32,
    cpu: f64,
    rss: u64,
    state: []const u8,
    user: []const u8,
    name: []const u8,
};

pub fn read(arena: std.mem.Allocator, io: std.Io) ![]Process {
    var env: std.process.Environ.Map = .init(arena);
    try env.put("LC_CTYPE", "en_US.UTF-8");
    const result = try std.process.run(arena, io, .{
        .argv = &.{ "/bin/ps", "-A", "-c", "-o", "pid=", "-o", "pcpu=", "-o", "rss=", "-o", "state=", "-o", "user=", "-o", "comm=" },
        .environ_map = &env,
        .stdout_limit = .limited(2 * 1024 * 1024),
        .stderr_limit = .limited(4096),
        .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } },
    });
    if (result.term != .exited or result.term.exited != 0) return error.ProcessListUnavailable;
    var items: std.ArrayList(Process) = .empty;
    var lines = std.mem.tokenizeScalar(u8, result.stdout, '\n');
    while (lines.next()) |row| {
        if (try parse(arena, row)) |item| try items.append(arena, item);
    }
    if (items.items.len == 0) return error.ProcessListUnavailable;
    return items.items;
}

fn parse(arena: std.mem.Allocator, row: []const u8) !?Process {
    var fields = std.mem.tokenizeAny(u8, row, " \t");
    const pid = std.fmt.parseInt(u32, fields.next() orelse return null, 10) catch return null;
    const cpu = std.fmt.parseFloat(f64, fields.next() orelse return null) catch return null;
    const rss = std.fmt.parseInt(u64, fields.next() orelse return null, 10) catch return null;
    const state = fields.next() orelse return null;
    const user = fields.next() orelse return null;
    if (!std.math.isFinite(cpu) or cpu < 0) return null;
    return .{
        .pid = pid,
        .cpu = cpu,
        .rss = rss *| 1024,
        .state = switch (state[0]) {
            'R' => "Running",
            'S' => "Sleeping",
            'I' => "Idle",
            'T' => "Stopped",
            'U' => "Waiting",
            'Z' => "Zombie",
            else => "Unknown",
        },
        .user = try clean(arena, user),
        .name = try clean(arena, std.mem.trimEnd(u8, fields.rest(), " ")),
    };
}

/// Copies a name from outside the program with everything a terminal could act on replaced.
pub fn clean(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    const copy = try arena.dupe(u8, name);
    const valid = std.unicode.utf8ValidateSlice(copy);
    for (copy, 0..) |*c, i| {
        const c1_control = c.* == 0xc2 and i + 1 < copy.len and copy[i + 1] < 0xa0;
        if (c1_control) copy[i + 1] = '?';
        if (c1_control or std.ascii.isControl(c.*) or (!valid and c.* >= 0x80)) c.* = '?';
    }
    return copy;
}

test "parse ps rows, preserve spaces, and reject malformed numbers" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const item = (try parse(arena.allocator(), " 42  12.3  2048 Ss   kha      Hello World\x1b")).?;
    try std.testing.expectEqual(42, item.pid);
    try std.testing.expectEqual(12.3, item.cpu);
    try std.testing.expectEqual(2048 * 1024, item.rss);
    try std.testing.expectEqualStrings("Sleeping", item.state);
    try std.testing.expectEqualStrings("kha", item.user);
    try std.testing.expectEqualStrings("Hello World?", item.name);
    try std.testing.expectEqual(null, try parse(arena.allocator(), "1 nan 0 S root bogus"));
    try std.testing.expectEqual(null, try parse(arena.allocator(), "1 0.0"));
}

test "names keep valid UTF-8 but lose terminal controls" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("Café", try clean(arena.allocator(), "Café"));
    try std.testing.expectEqualStrings("a??b?", try clean(arena.allocator(), "a\u{9b}b\x1b"));
    try std.testing.expectEqualStrings("a?b", try clean(arena.allocator(), "a\xffb"));
}
