const std = @import("std");
const builtin = @import("builtin");
const is_mac = builtin.os.tag == .macos;

pub const Process = struct {
    pid: u32,
    parent: u32 = 0,
    /// Tells a process apart from an earlier one with the same pid.
    start: u64 = 0,
    cpu_ns: u64 = 0,
    rss: u64 = 0,
    virt: u64 = 0,
    priority: ?i32 = null,
    threads: ?u32 = null,
    uptime: ?u64 = null,
    /// Bytes read from and written to disk.
    io: ?[2]u64 = null,
    state: ?[]const u8 = null,
    user: ?[]const u8 = null,
    name: []const u8,
    command: []const u8 = "",
    /// Share of all cores in percent, and disk rates in bytes per second. These need two samples.
    cpu: ?f64 = null,
    io_rate: [2]?u64 = .{ null, null },
};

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

extern fn getpid() c_int;
extern fn ztop_clock() u64;
extern fn ztop_start(pid: c_int, start: *u64) c_int;
extern fn ztop_process_details(process: *Raw) void;
extern fn ztop_processes(out: [*]Raw, max: c_int) c_int;
extern fn ztop_command(pid: c_int, buffer: [*]u8, size: c_int) c_int;
extern fn ztop_terminate(pid: c_int, start: u64) c_int;

pub fn read(arena: std.mem.Allocator, io: std.Io) error{ Canceled, OutOfMemory, ProcessListUnavailable }![]Process {
    if (!is_mac) return readNative(arena);
    return readPs(arena, io) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => |e| e,
        else => error.ProcessListUnavailable,
    };
}

fn readNative(arena: std.mem.Allocator) ![]Process {
    var max: usize = 1024;
    const raw = while (true) : (max *= 2) {
        const buffer = try arena.alloc(Raw, max);
        const count: usize = @intCast(ztop_processes(buffer.ptr, @intCast(max)));
        if (count < max) break buffer[0..count];
    };
    if (raw.len == 0) return error.ProcessListUnavailable;
    const command = try arena.alloc(u8, 64 * 1024);
    const items = try arena.alloc(Process, raw.len);
    for (raw, items) |*from, *item| {
        const length: usize = @intCast(ztop_command(from.pid, command.ptr, @intCast(command.len)));
        item.* = try fromRaw(arena, from, command[0..length]);
    }
    return items;
}

// `ps` can read every user's processes without `sudo`, which macOS doesn't allow other programs to do.
fn readPs(arena: std.mem.Allocator, io: std.Io) ![]Process {
    var env: std.process.Environ.Map = .init(arena);
    try env.put("LC_CTYPE", "en_US.UTF-8");
    const result = try std.process.run(arena, io, .{
        .argv = &.{ "/bin/ps", "-A", "-ww", "-o", "pid=", "-o", "ppid=", "-o", "time=", "-o", "rss=", "-o", "vsz=", "-o", "pri=", "-o", "state=", "-o", "user=", "-o", "args=" },
        .environ_map = &env,
        .stdout_limit = .limited(16 * 1024 * 1024),
        .stderr_limit = .limited(4096),
        .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } },
    });
    if (result.term != .exited or result.term.exited != 0) return error.ProcessListUnavailable;
    var items: std.ArrayList(Process) = .empty;
    var lines = std.mem.tokenizeScalar(u8, result.stdout, '\n');
    while (lines.next()) |line| {
        var raw, const command = parsePs(line) orelse continue;
        ztop_process_details(&raw);
        try items.append(arena, try fromRaw(arena, &raw, command));
    }
    if (items.items.len == 0) return error.ProcessListUnavailable;
    return items.items;
}

fn parsePs(line: []const u8) ?struct { Raw, []const u8 } {
    var fields = std.mem.tokenizeAny(u8, line, " \t");
    var raw: Raw = .{ .pid = std.fmt.parseInt(u31, fields.next() orelse return null, 10) catch return null };
    raw.parent = std.fmt.parseInt(u31, fields.next() orelse return null, 10) catch return null;
    raw.cpu_ns = parseCpuTime(fields.next() orelse return null) orelse return null;
    raw.rss = (std.fmt.parseInt(u64, fields.next() orelse return null, 10) catch return null) *| 1024;
    raw.virt = (std.fmt.parseInt(u64, fields.next() orelse return null, 10) catch return null) *| 1024;
    raw.priority = std.fmt.parseInt(c_int, fields.next() orelse return null, 10) catch return null;
    raw.state = (fields.next() orelse return null)[0];
    const user = fields.next() orelse return null;
    const user_len = @min(user.len, raw.user.len - 1);
    @memcpy(raw.user[0..user_len], user[0..user_len]);
    const command = std.mem.trimEnd(u8, fields.rest(), " ");
    // Used when macOS doesn't tell the path of the program.
    const program = std.fs.path.basename(command[0 .. std.mem.findScalar(u8, command, ' ') orelse command.len]);
    const name_len = @min(program.len, raw.name.len - 1);
    @memcpy(raw.name[0..name_len], program[0..name_len]);
    return .{ raw, command };
}

/// Parses `[[days-]hours:]minutes:seconds.hundredths`.
fn parseCpuTime(text: []const u8) ?u64 {
    const dash = std.mem.findScalar(u8, text, '-');
    var seconds: f64 = if (dash) |i| 24 * (std.fmt.parseFloat(f64, text[0..i]) catch return null) else 0;
    var factor: f64 = 1;
    var parts = std.mem.splitScalar(u8, if (dash) |i| text[i + 1 ..] else text, ':');
    while (parts.next()) |part| : (factor = 60) {
        const value = std.fmt.parseFloat(f64, part) catch return null;
        if (!std.math.isFinite(value) or value < 0) return null;
        seconds = seconds * factor + value;
    }
    return std.math.lossyCast(u64, @round(seconds * std.time.ns_per_s));
}

fn fromRaw(arena: std.mem.Allocator, raw: *const Raw, command: []const u8) !Process {
    const name = try clean(arena, std.mem.sliceTo(&raw.name, 0));
    const user = std.mem.sliceTo(&raw.user, 0);
    return .{
        .pid = @intCast(raw.pid),
        .parent = @intCast(raw.parent),
        .start = raw.start,
        .cpu_ns = raw.cpu_ns,
        .rss = raw.rss,
        .virt = raw.virt,
        .priority = raw.priority,
        .threads = if (raw.threads > 0) @intCast(raw.threads) else null,
        .uptime = if (raw.start == 0) null else (ztop_clock() -| raw.start) / std.time.us_per_s,
        .io = if (raw.has_io != 0) .{ raw.read, raw.written } else null,
        .state = switch (raw.state) {
            0 => null,
            'R' => "Running",
            'S' => "Sleeping",
            'I' => "Idle",
            'T', 't' => "Stopped",
            'U', 'D' => "Waiting",
            'Z' => "Zombie",
            else => "Unknown",
        },
        .user = if (user.len == 0) null else try clean(arena, user),
        .name = name,
        .command = if (command.len == 0) name else try clean(arena, command),
    };
}

pub fn self() u32 {
    return @intCast(getpid());
}

pub const Signal = struct { name: []const u8, description: []const u8, value: if (builtin.os.tag == .windows) void else std.posix.SIG };

pub const signals: []const Signal = if (builtin.os.tag == .windows) &.{
    .{ .name = "Terminate", .description = "stop it now", .value = {} },
} else &.{
    .{ .name = "TERM", .description = "ask it to quit", .value = .TERM },
    .{ .name = "KILL", .description = "stop it now, without saving", .value = .KILL },
    .{ .name = "INT", .description = "interrupt, like Ctrl-C", .value = .INT },
    .{ .name = "HUP", .description = "hang up, or reload settings", .value = .HUP },
    .{ .name = "QUIT", .description = "quit with a crash report", .value = .QUIT },
    .{ .name = "STOP", .description = "pause", .value = .STOP },
    .{ .name = "CONT", .description = "continue after a pause", .value = .CONT },
    .{ .name = "USR1", .description = "defined by the program", .value = .USR1 },
    .{ .name = "USR2", .description = "defined by the program", .value = .USR2 },
};

/// Sends a signal, unless the pid now belongs to a different process than the one with this start time.
pub fn send(pid: u32, start: u64, signal: Signal) error{ ProcessNotFound, PermissionDenied, Unexpected }!void {
    if (builtin.os.tag == .windows) return switch (ztop_terminate(@intCast(pid), start)) {
        0 => {},
        1 => error.ProcessNotFound,
        else => error.PermissionDenied,
    };
    var now: u64 = undefined;
    if (ztop_start(@intCast(pid), &now) == 0 or now != start) return error.ProcessNotFound;
    try std.posix.kill(@intCast(pid), signal.value);
}

/// Copies text from outside the program with everything a terminal could act on replaced.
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
    const raw, const command = parsePs(" 42  1  61:02.50  2048 4096 31 Ss   kha      /bin/Hello World").?;
    try std.testing.expectEqual(42, raw.pid);
    try std.testing.expectEqual(1, raw.parent);
    try std.testing.expectEqual(3662500 * std.time.ns_per_ms, raw.cpu_ns);
    try std.testing.expectEqual(2048 * 1024, raw.rss);
    try std.testing.expectEqual(4096 * 1024, raw.virt);
    try std.testing.expectEqual(31, raw.priority);
    try std.testing.expectEqual('S', raw.state);
    try std.testing.expectEqualStrings("kha", std.mem.sliceTo(&raw.user, 0));
    try std.testing.expectEqualStrings("Hello", std.mem.sliceTo(&raw.name, 0));
    try std.testing.expectEqualStrings("/bin/Hello World", command);
    try std.testing.expectEqual(null, parsePs("1 0 nan 0 0 0 S root bogus"));
    try std.testing.expectEqual(null, parsePs("1 0"));
}

test "CPU time accepts hours and days" {
    try std.testing.expectEqual(90 * std.time.ns_per_ms, parseCpuTime("0:00.09"));
    try std.testing.expectEqual(3723 * std.time.ns_per_s, parseCpuTime("1:02:03"));
    try std.testing.expectEqual((2 * 24 + 1) * 3600 * std.time.ns_per_s, parseCpuTime("2-01:00:00"));
}

test "signals only reach the process they were meant for" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const argv: []const []const u8 = &.{ "sleep", "60" };
    var child = try std.process.spawn(std.testing.io, .{ .argv = argv });
    defer child.kill(std.testing.io);
    const pid: u32 = @intCast(child.id.?);
    var start: u64 = undefined;
    try std.testing.expect(ztop_start(@intCast(pid), &start) != 0);
    try std.testing.expectError(error.ProcessNotFound, send(pid, start + 1, signals[0]));
    try send(pid, start, signals[0]);
    const term = try child.wait(std.testing.io);
    try std.testing.expect(term == .signal and term.signal == .TERM);
}

test "names keep valid UTF-8 but lose terminal controls" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("Café", try clean(arena.allocator(), "Café"));
    try std.testing.expectEqualStrings("a??b?", try clean(arena.allocator(), "a\u{9b}b\x1b"));
    try std.testing.expectEqualStrings("a?b", try clean(arena.allocator(), "a\xffb"));
}
