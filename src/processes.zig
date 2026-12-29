const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform.zig");
const system = platform.system;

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

extern fn getpid() c_int;

pub fn read(arena: std.mem.Allocator, io: std.Io) error{ Canceled, OutOfMemory, ProcessListUnavailable }![]Process {
    const list = try system.processes(arena, io);
    if (list.len == 0) return error.ProcessListUnavailable;
    for (list) |*process| {
        process.name = try clean(arena, process.name);
        process.command = if (process.command.len == 0) process.name else try clean(arena, process.command);
        if (process.user) |user| process.user = try clean(arena, user);
    }
    return list;
}

// `ps` can read every user's processes without `sudo`, which macOS doesn't allow other programs to do.
pub fn readPs(arena: std.mem.Allocator, io: std.Io) platform.Error![]Process {
    return runPs(arena, io) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => |e| e,
        // An empty list means that it isn't available.
        else => &.{},
    };
}

fn runPs(arena: std.mem.Allocator, io: std.Io) ![]Process {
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
        if (parsePs(line)) |process| try items.append(arena, process);
    }
    return items.items;
}

fn parsePs(line: []const u8) ?Process {
    var fields = std.mem.tokenizeAny(u8, line, " \t");
    var process: Process = .{ .pid = number(u32, fields.next()) orelse return null, .name = "" };
    process.parent = number(u32, fields.next()) orelse return null;
    process.cpu_ns = parseCpuTime(fields.next() orelse return null) orelse return null;
    process.rss = (number(u64, fields.next()) orelse return null) *| 1024;
    process.virt = (number(u64, fields.next()) orelse return null) *| 1024;
    process.priority = number(i32, fields.next()) orelse return null;
    process.state = stateName((fields.next() orelse return null)[0]);
    process.user = fields.next() orelse return null;
    process.command = std.mem.trimEnd(u8, fields.rest(), " ");
    // Used when macOS doesn't tell the path of the program.
    process.name = std.fs.path.basename(process.command[0 .. std.mem.findScalar(u8, process.command, ' ') orelse process.command.len]);
    return process;
}

fn number(comptime T: type, text: ?[]const u8) ?T {
    return std.fmt.parseInt(T, text orelse return null, 10) catch null;
}

/// The state letters of `ps` and Linux.
pub fn stateName(letter: u8) []const u8 {
    return switch (letter) {
        'R' => "Running",
        'S' => "Sleeping",
        'I' => "Idle",
        'T', 't' => "Stopped",
        'U', 'D' => "Waiting",
        'Z' => "Zombie",
        else => "Unknown",
    };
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
pub fn send(io: std.Io, pid: u32, start: u64, signal: Signal) error{ Canceled, ProcessNotFound, PermissionDenied, Unexpected }!void {
    if (builtin.os.tag == .windows) return system.terminate(pid, start);
    if (builtin.os.tag == .linux) return system.signal(io, pid, start, signal.value);
    // macOS can only signal a pid, so another process could still take it between these two lines.
    if (try system.start(io, pid) != start) return error.ProcessNotFound;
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
    const process = parsePs(" 42  1  61:02.50  2048 4096 31 Ss   kha      /bin/Hello World").?;
    try std.testing.expectEqual(42, process.pid);
    try std.testing.expectEqual(1, process.parent);
    try std.testing.expectEqual(3662500 * std.time.ns_per_ms, process.cpu_ns);
    try std.testing.expectEqual(2048 * 1024, process.rss);
    try std.testing.expectEqual(4096 * 1024, process.virt);
    try std.testing.expectEqual(31, process.priority);
    try std.testing.expectEqualStrings("Sleeping", process.state.?);
    try std.testing.expectEqualStrings("kha", process.user.?);
    try std.testing.expectEqualStrings("Hello", process.name);
    try std.testing.expectEqualStrings("/bin/Hello World", process.command);
    try std.testing.expectEqual(null, parsePs("1 0 nan 0 0 0 S root bogus"));
    try std.testing.expectEqual(null, parsePs("1 0"));
}

test "CPU time accepts hours and days" {
    try std.testing.expectEqual(90 * std.time.ns_per_ms, parseCpuTime("0:00.09"));
    try std.testing.expectEqual(3723 * std.time.ns_per_s, parseCpuTime("1:02:03"));
    try std.testing.expectEqual((2 * 24 + 1) * 3600 * std.time.ns_per_s, parseCpuTime("2-01:00:00"));
}

test "stopping only reaches the process it was meant for" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const windows = builtin.os.tag == .windows;
    var child = try std.process.spawn(io, .{
        .argv = if (windows) &.{ "ping", "-n", "60", "127.0.0.1" } else &.{ "sleep", "60" },
        .stdout = .ignore,
    });
    defer child.kill(io);
    const pid: u32 = if (windows) GetProcessId(child.id.?) else @intCast(child.id.?);
    const start = for (try read(arena.allocator(), io)) |process| {
        if (process.pid == pid) break process.start;
    } else return error.ProcessNotFound;
    try std.testing.expectError(error.ProcessNotFound, send(io, pid, start + 1, signals[0]));
    try send(io, pid, start, signals[0]);
    const term = try child.wait(io);
    if (windows) try std.testing.expectEqual(1, term.exited) else try std.testing.expectEqual(.TERM, term.signal);
}

extern "kernel32" fn GetProcessId(process: *anyopaque) callconv(.winapi) u32;

test "names keep valid UTF-8 but lose terminal controls" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("Café", try clean(arena.allocator(), "Café"));
    try std.testing.expectEqualStrings("a??b?", try clean(arena.allocator(), "a\u{9b}b\x1b"));
    try std.testing.expectEqualStrings("a?b", try clean(arena.allocator(), "a\xffb"));
}
