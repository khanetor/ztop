//! Turns the list of processes into table rows: a plain list, one row per name, or a tree.

const std = @import("std");
const metrics = @import("metrics.zig");
const table = @import("table.zig");
const Process = @import("processes.zig").Process;
const Value = table.Value;

pub const Mode = enum { list, group, tree };

pub const Options = struct {
    mode: Mode = .list,
    query: []const u8 = "",
    /// Show and search commands instead of names.
    full_command: bool = false,
    memory_as_bytes: bool = false,
    memory_total: u64 = 0,
    /// Pids whose children are folded away in the tree.
    folded: *const Folded,
};

pub const Folded = std.AutoHashMapUnmanaged(u32, void);

pub const columns = [_]table.Column{
    .{ .title = "PID", .key = 'p', .width = 8 },
    .{ .title = "Name", .key = 'n', .width = 18, .flex = true },
    .{ .title = "CPU%", .key = 'c', .width = 9, .descending = true },
    .{ .title = "Mem%", .key = 'm', .width = 9, .descending = true },
    .{ .title = "R/s", .width = 11, .descending = true },
    .{ .title = "W/s", .width = 11, .descending = true },
    .{ .title = "T.Read", .width = 10, .descending = true },
    .{ .title = "T.Write", .width = 10, .descending = true },
    .{ .title = "User", .width = 10 },
    .{ .title = "State", .width = 10 },
    .{ .title = "Uptime", .width = 9, .descending = true },
    .{ .title = "Threads", .width = 9, .descending = true },
    .{ .title = "Virt", .width = 9, .descending = true },
    .{ .title = "Pri", .width = 5, .descending = true },
};
const name_column = 1;

pub fn columnsFor(options: Options) [columns.len]table.Column {
    var result = columns;
    if (options.mode == .group) {
        result[0].title = "Count";
        result[0].width = 10;
    }
    // Branches and commands need the space more than the last columns do.
    if (options.mode == .tree or options.full_command) result[name_column].width = 28;
    if (options.full_command) result[name_column].title = "Command";
    if (options.memory_as_bytes) result[3].title = "Mem";
    return result;
}

pub const Entry = struct {
    process: Process,
    count: u32 = 1,
    parent: ?usize = null,
    has_children: bool = false,
    hidden: bool = false,

    fn add(self: *Entry, other: Process) void {
        const p = &self.process;
        self.count += 1;
        p.cpu = sum(f64, p.cpu, other.cpu);
        p.rss = sum(u64, p.rss, other.rss);
        p.virt = sum(u64, p.virt, other.virt);
        p.threads = sum(u32, p.threads, other.threads);
        for (&p.io_rate, other.io_rate) |*a, b| a.* = sum(u64, a.*, b);
        if (p.io) |*a| {
            if (other.io) |b| for (a, b) |*x, y| {
                x.* +|= y;
            };
        } else p.io = other.io;
    }
};

fn sum(comptime T: type, a: ?T, b: ?T) ?T {
    return (a orelse return b) + (b orelse return a);
}

const Values = [columns.len + 1]Value;

/// Rows have one more value than there are columns: the index of their entry.
pub fn entryOf(row: table.Row) usize {
    return @intCast(row[columns.len].int);
}

pub const View = struct { entries: []Entry, rows: []table.Row };

pub fn build(arena: std.mem.Allocator, list: []const Process, options: Options, sorter: *const table.Table) !View {
    const entries = switch (options.mode) {
        .list => try listEntries(arena, list, options),
        .group => try groupEntries(arena, list, options),
        .tree => try treeEntries(arena, list, options),
    };
    const values = try arena.alloc(Values, entries.len);
    var rows: std.ArrayList(table.Row) = try .initCapacity(arena, entries.len);
    for (entries, values, 0..) |*entry, *value, i| {
        if (entry.hidden) continue;
        value.* = rowValues(entry, i, options);
        rows.appendAssumeCapacity(value);
    }
    sorter.sortRows(rows.items);
    if (options.mode == .tree) try arrangeTree(arena, entries, values, rows.items, options.folded);
    return .{ .entries = entries, .rows = rows.items };
}

fn text(process: *const Process, options: Options) []const u8 {
    return if (options.full_command) process.command else process.name;
}

fn matches(process: *const Process, options: Options) bool {
    return std.ascii.findIgnoreCase(text(process, options), options.query) != null;
}

fn rowValues(entry: *const Entry, index: usize, options: Options) Values {
    const p = &entry.process;
    const grouped = options.mode == .group;
    return .{
        .{ .int = if (grouped) entry.count else p.pid },
        .{ .text = text(p, options) },
        if (p.cpu) |cpu| .{ .percent = cpu } else .none,
        if (p.rss) |rss| if (options.memory_as_bytes) .{ .bytes = rss } else if (options.memory_total == 0) .none else .{ .percent = metrics.ratio(rss, options.memory_total) } else .none,
        if (p.io_rate[0]) |x| .{ .rate = x } else .none,
        if (p.io_rate[1]) |x| .{ .rate = x } else .none,
        if (p.io) |io| .{ .bytes = io[0] } else .none,
        if (p.io) |io| .{ .bytes = io[1] } else .none,
        if (p.user) |x| .{ .text = x } else .none,
        if (p.state) |x| .{ .text = x } else .none,
        if (p.uptime) |x| .{ .seconds = x } else .none,
        if (p.threads) |x| .{ .int = x } else .none,
        if (p.virt) |x| .{ .bytes = x } else .none,
        if (p.priority) |x| .{ .int = x } else .none,
        .{ .int = @intCast(index) },
    };
}

fn listEntries(arena: std.mem.Allocator, list: []const Process, options: Options) ![]Entry {
    var entries: std.ArrayList(Entry) = .empty;
    for (list) |*process| if (matches(process, options)) try entries.append(arena, .{ .process = process.* });
    return entries.items;
}

fn groupEntries(arena: std.mem.Allocator, list: []const Process, options: Options) ![]Entry {
    var entries: std.ArrayList(Entry) = .empty;
    var by_name: std.StringHashMapUnmanaged(usize) = .empty;
    for (list) |*process| {
        if (!matches(process, options)) continue;
        const found = try by_name.getOrPut(arena, text(process, options));
        if (!found.found_existing) {
            found.value_ptr.* = entries.items.len;
            try entries.append(arena, .{ .process = process.* });
            continue;
        }
        const entry = &entries.items[found.value_ptr.*];
        entry.add(process.*);
        const p = &entry.process;
        // These have no single value for a group. Its uptime is that of the oldest process.
        p.state = null;
        p.priority = null;
        p.uptime = @max(p.uptime orelse 0, process.uptime orelse 0);
        if (p.user) |a| if (process.user == null or !std.mem.eql(u8, a, process.user.?)) {
            p.user = "(several)";
        };
    }
    return entries.items;
}

fn treeEntries(arena: std.mem.Allocator, list: []const Process, options: Options) ![]Entry {
    const entries = try arena.alloc(Entry, list.len);
    var by_pid: std.AutoHashMapUnmanaged(u32, usize) = .empty;
    for (list, entries, 0..) |process, *entry, i| {
        entry.* = .{ .process = process, .hidden = true };
        try by_pid.put(arena, process.pid, i);
    }
    for (entries) |*entry| {
        const p = &entry.process;
        const parent = by_pid.get(p.parent) orelse continue;
        // The system can reuse the pid of a parent that is gone. A real parent is older, which also rules out loops.
        const other = &list[parent];
        if (other.start < p.start or (other.start == p.start and other.pid < p.pid)) entry.parent = parent;
    }
    // Keep the parents of each match, so that it shows in its place.
    for (list, 0..) |*process, i| {
        if (!matches(process, options)) continue;
        var next: ?usize = i;
        while (next) |at| : (next = entries[at].parent) {
            if (!entries[at].hidden) break;
            entries[at].hidden = false;
        }
    }
    for (entries) |*entry| if (!entry.hidden) if (entry.parent) |parent| {
        entries[parent].has_children = true;
    };
    // A folded process shows what its whole branch uses.
    for (entries, list) |*entry, process| {
        if (entry.hidden) continue;
        var top: ?usize = null;
        var next = entry.parent;
        while (next) |at| : (next = entries[at].parent) {
            if (options.folded.contains(list[at].pid)) top = at;
        }
        const at = top orelse continue;
        entry.hidden = true;
        entries[at].add(process);
    }
    return entries;
}

/// Orders sorted rows so that children follow their parent, and draws the branches in front of the names.
fn arrangeTree(arena: std.mem.Allocator, entries: []const Entry, values: []Values, rows: []table.Row, folded: *const Folded) !void {
    const first = try arena.alloc(?usize, entries.len);
    const next = try arena.alloc(?usize, entries.len);
    @memset(first, null);
    @memset(next, null);
    var root: ?usize = null;
    var i = rows.len;
    while (i > 0) {
        i -= 1;
        const entry = entryOf(rows[i]);
        const head = if (entries[entry].parent) |parent| &first[parent] else &root;
        next[entry] = head.*;
        head.* = entry;
    }
    const Step = struct { entry: usize, indent: []const u8 };
    var stack: std.ArrayList(Step) = .empty;
    if (root) |entry| try stack.append(arena, .{ .entry = entry, .indent = "" });
    var row: usize = 0;
    while (stack.pop()) |step| : (row += 1) {
        const at = step.entry;
        const is_root = entries[at].parent == null;
        const last = next[at] == null;
        const branch = if (is_root) "" else if (last) "└─ " else "├─ ";
        const mark = if (entries[at].has_children and folded.contains(entries[at].process.pid)) "+ " else "";
        const name = &values[at][name_column];
        name.* = .{ .text = try std.mem.concat(arena, u8, &.{ step.indent, branch, mark, name.text }) };
        rows[row] = &values[at];
        if (next[at]) |sibling| try stack.append(arena, .{ .entry = sibling, .indent = step.indent });
        if (first[at]) |child| {
            const indent = if (is_root) "" else if (last) "   " else "│  ";
            try stack.append(arena, .{ .entry = child, .indent = try std.mem.concat(arena, u8, &.{ step.indent, indent }) });
        }
    }
    std.debug.assert(row == rows.len);
}

const testing = std.testing;
const test_list = [_]Process{
    .{ .pid = 1, .start = 1, .name = "init", .cpu = 1, .rss = 10, .user = "root", .command = "/sbin/init" },
    .{ .pid = 20, .parent = 1, .start = 5, .name = "shell", .cpu = 2, .rss = 20, .user = "kha", .command = "/bin/shell -l" },
    .{ .pid = 30, .parent = 20, .start = 6, .name = "worker", .cpu = 30, .rss = 5, .user = "kha", .threads = 2, .command = "worker --fast" },
    .{ .pid = 31, .parent = 20, .start = 7, .name = "worker", .cpu = 4, .rss = 5, .user = "root", .threads = 3, .command = "worker --slow" },
    .{ .pid = 40, .parent = 1, .start = 8, .name = "editor", .cpu = 9, .rss = 60, .user = "kha", .command = "editor" },
    // Its parent's pid was reused by a younger process.
    .{ .pid = 50, .parent = 40, .start = 2, .name = "orphan", .cpu = 0, .rss = 1, .user = "kha", .command = "orphan" },
};

fn expectRows(options: Options, comptime column: usize, expected: anytype) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var sorter: table.Table = .{ .columns = &columns, .sort = 2, .descending = true };
    const view = try build(arena.allocator(), &test_list, options, &sorter);
    try testing.expectEqual(expected.len, view.rows.len);
    for (expected, view.rows) |want, row| switch (row[column]) {
        .text => |x| try testing.expectEqualStrings(want, x),
        else => try testing.expect(false),
    };
}

test "the list searches names, or commands when it shows them" {
    const none: Folded = .empty;
    try expectRows(.{ .folded = &none, .query = "WORK" }, 1, [_][]const u8{ "worker", "worker" });
    try expectRows(.{ .folded = &none, .query = "slow" }, 1, [_][]const u8{});
    try expectRows(.{ .folded = &none, .query = "slow", .full_command = true }, 1, [_][]const u8{"worker --slow"});
}

test "groups add up their processes" {
    const none: Folded = .empty;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var sorter: table.Table = .{ .columns = &columns, .sort = 2, .descending = true };
    const view = try build(arena.allocator(), &test_list, .{ .folded = &none, .mode = .group, .memory_as_bytes = true }, &sorter);
    try testing.expectEqual(5, view.rows.len);
    const worker = view.rows[0];
    try testing.expectEqual(2, worker[0].int);
    try testing.expectEqualStrings("worker", worker[1].text);
    try testing.expectEqual(34, worker[2].percent);
    try testing.expectEqual(10, worker[3].bytes);
    try testing.expectEqualStrings("(several)", worker[8].text);
    try testing.expectEqual(5, worker[11].int);
}

test "the tree sorts siblings and keeps the parents of matches" {
    const none: Folded = .empty;
    try expectRows(.{ .folded = &none, .mode = .tree }, 1, [_][]const u8{
        "init",
        "├─ editor",
        "└─ shell",
        "   ├─ worker",
        "   └─ worker",
        "orphan",
    });
    try expectRows(.{ .folded = &none, .mode = .tree, .query = "worker" }, 1, [_][]const u8{
        "init",
        "└─ shell",
        "   ├─ worker",
        "   └─ worker",
    });
}

test "folding hides a branch and adds up what it uses" {
    var folded: Folded = .empty;
    defer folded.deinit(testing.allocator);
    try folded.put(testing.allocator, 20, {});
    try expectRows(.{ .folded = &folded, .mode = .tree }, 1, [_][]const u8{ "init", "├─ + shell", "└─ editor", "orphan" });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const sorter: table.Table = .{ .columns = &columns, .sort = 2, .descending = true };
    const shell = (try build(arena.allocator(), &test_list, .{ .folded = &folded, .mode = .tree, .memory_as_bytes = true }, &sorter)).rows[1];
    try testing.expectEqual(36, shell[2].percent);
    try testing.expectEqual(30, shell[3].bytes);
}
