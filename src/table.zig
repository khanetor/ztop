const std = @import("std");
const vaxis = @import("vaxis");
const Theme = @import("theme.zig");
const Color = vaxis.Cell.Color;
const Style = vaxis.Cell.Style;

pub const Value = union(enum) {
    none,
    text: []const u8,
    int: i64,
    seconds: u64,
    bytes: u64,
    rate: u64,
    percent: f64,
    celsius: f64,

    fn order(a: Value, b: Value) std.math.Order {
        if (std.meta.activeTag(a) != std.meta.activeTag(b))
            return std.math.order(@intFromBool(a != .none), @intFromBool(b != .none));
        return switch (a) {
            .none => .eq,
            .text => |x| std.ascii.orderIgnoreCase(x, b.text),
            .int => |x| std.math.order(x, b.int),
            .seconds => |x| std.math.order(x, b.seconds),
            .bytes => |x| std.math.order(x, b.bytes),
            .rate => |x| std.math.order(x, b.rate),
            .percent => |x| std.math.order(x, b.percent),
            .celsius => |x| std.math.order(x, b.celsius),
        };
    }

    fn format(self: Value, arena: std.mem.Allocator) ![]const u8 {
        return switch (self) {
            .none => "N/A",
            .text => |x| x,
            .int => |x| std.fmt.allocPrint(arena, "{d}", .{x}),
            .seconds => |x| formatSeconds(arena, x),
            .bytes => |x| formatBytes(arena, x),
            .rate => |x| std.fmt.allocPrint(arena, "{s}/s", .{try formatBytes(arena, x)}),
            .percent => |x| std.fmt.allocPrint(arena, "{d:.1}%", .{x}),
            .celsius => |x| std.fmt.allocPrint(arena, "{d:.0}°C", .{x}),
        };
    }
};

/// std's `{B}` changes unit from 512 up, which turns 90GB into "0.1TB".
pub fn formatBytes(arena: std.mem.Allocator, value: u64) ![]const u8 {
    if (value < 1000) return std.fmt.allocPrint(arena, "{d}B", .{value});
    const units = "KMGTPE";
    var scaled = @as(f64, @floatFromInt(value)) / 1000;
    var unit: usize = 0;
    while (scaled >= 999.95) : (unit += 1) scaled /= 1000;
    return std.fmt.allocPrint(arena, "{d:.1}{c}B", .{ scaled, units[unit] });
}

/// The two largest units of a duration.
pub fn formatSeconds(arena: std.mem.Allocator, value: u64) ![]const u8 {
    if (value < 60) return std.fmt.allocPrint(arena, "{d}s", .{value});
    if (value < 60 * 60) return std.fmt.allocPrint(arena, "{d}m {d}s", .{ value / 60, value % 60 });
    if (value < 24 * 60 * 60) return std.fmt.allocPrint(arena, "{d}h {d}m", .{ value / 3600, value / 60 % 60 });
    return std.fmt.allocPrint(arena, "{d}d {d}h", .{ value / 86400, value / 3600 % 24 });
}

pub const Row = []const Value;

pub const Column = struct {
    title: []const u8,
    key: u8 = 0,
    width: u16,
    flex: bool = false,
    descending: bool = false,
};

pub const Table = struct {
    columns: []const Column,
    sort: ?usize = null,
    descending: bool = false,
    rows: []Row = &.{},
    selected: usize = 0,
    offset: usize = 0,
    visible: usize = 0,
    top: i32 = 0,
    body: i32 = 0,
    starts: [16]i32 = @splat(std.math.maxInt(i32)),

    pub fn setRows(self: *Table, rows: []Row) void {
        self.sortRows(rows);
        self.setSortedRows(rows);
    }

    pub fn setSortedRows(self: *Table, rows: []Row) void {
        self.rows = rows;
        self.selected = @min(self.selected, rows.len -| 1);
    }

    pub fn sortRows(self: *const Table, rows: []Row) void {
        const column = self.sort orelse return;
        std.mem.sortUnstable(Row, rows, Sort{ .column = column, .descending = self.descending }, Sort.lessThan);
    }

    pub fn sortBy(self: *Table, column: usize) void {
        self.descending = if (self.sort == column) !self.descending else self.columns[column].descending;
        self.sort = column;
        self.setRows(self.rows);
    }

    pub fn sortKey(self: *Table, key: vaxis.Key) bool {
        for (self.columns, 0..) |column, i| {
            if (column.key == 0 or !key.matches(column.key, .{})) continue;
            self.sortBy(i);
            return true;
        }
        return false;
    }

    pub fn move(self: *Table, delta: isize) void {
        const max: isize = @intCast(self.rows.len -| 1);
        self.selected = @intCast(std.math.clamp(@as(isize, @intCast(self.selected)) +| delta, 0, max));
    }

    pub fn click(self: *Table, x: i32, y: i32) void {
        if (x < self.starts[0]) return;
        if (y == self.top and self.sort != null) {
            var hit: ?usize = null;
            for (self.starts[0..self.columns.len], 0..) |start, i| if (x >= start) {
                hit = i;
            };
            if (hit) |column| self.sortBy(column);
        } else if (y >= self.body and y < self.body + @as(i32, @intCast(self.visible))) {
            const row = self.offset + @as(usize, @intCast(y - self.body));
            if (row < self.rows.len) self.selected = row;
        }
    }

    pub fn draw(self: *Table, win: vaxis.Window, arena: std.mem.Allocator, theme: *const Theme, highlight: bool, colors: []const Color) !void {
        const body: u16 = if (win.height >= 6) 2 else 1;
        self.visible = win.height -| body;
        self.top = win.y_off;
        self.body = self.top + body;
        self.starts = @splat(std.math.maxInt(i32));
        self.offset = @min(self.offset, self.rows.len -| self.visible, self.selected);
        if (self.visible > 0 and self.selected >= self.offset + self.visible)
            self.offset = self.selected - self.visible + 1;

        const available = win.width -| 2;
        var used: u16 = 0;
        var shown: usize = 0;
        var flexible: u16 = 0;
        for (self.columns) |column| {
            if (shown > 0 and used + column.width > available) break;
            used += column.width;
            shown += 1;
            flexible += @intFromBool(column.flex);
        }
        const extra = if (flexible > 0) (available -| used) / flexible else 0;

        const rows = self.rows[self.offset..][0..@min(self.visible, self.rows.len - self.offset)];
        if (highlight and rows.len > 0) {
            const row = win.child(.{ .y_off = @intCast(body + self.selected - self.offset), .width = win.width -| 1, .height = 1 });
            row.fill(.{ .style = .{ .bg = theme.highlight } });
        }
        var x: u16 = 0;
        for (self.columns[0..shown], 0..) |column, i| {
            const width = column.width + if (column.flex) extra else 0;
            self.starts[i] = @as(i32, win.x_off) + x;
            const arrow = if (self.sort != i) "" else if (self.descending) "▼" else "▲";
            const title = if (column.key == 0)
                try std.fmt.allocPrint(arena, "{s}{s}", .{ column.title, arrow })
            else
                try std.fmt.allocPrint(arena, "{s}({c}){s}", .{ column.title, column.key, arrow });
            text(win, x, 0, width -| 1, title, .{ .fg = theme.header, .bold = true });
            for (rows, 0..) |row, r| {
                const index = self.offset + r;
                const style: Style = if (highlight and index == self.selected)
                    .{ .fg = theme.selected_text, .bg = theme.highlight }
                else
                    .{ .fg = if (index < colors.len) colors[index] else theme.text };
                text(win, x, @intCast(body + r), width -| 1, try row[i].format(arena), style);
            }
            x += width;
        }
        self.scrollbar(win, body, theme.text);
    }

    fn scrollbar(self: *const Table, win: vaxis.Window, body: u16, color: Color) void {
        if (self.rows.len <= self.visible or self.visible < 3) return;
        const track = self.visible - 2;
        const thumb = @max(1, track * self.visible / self.rows.len);
        const start = self.offset * (track - thumb) / (self.rows.len - self.visible);
        const x = win.width -| 1;
        text(win, x, body, 1, "▲", .{ .fg = color });
        for (start..start + thumb) |i| text(win, x, @intCast(body + 1 + i), 1, "█", .{ .fg = color });
        text(win, x, win.height - 1, 1, "▼", .{ .fg = color });
    }
};

const Sort = struct {
    column: usize,
    descending: bool,

    fn lessThan(self: Sort, a: Row, b: Row) bool {
        const left = a[self.column];
        const right = b[self.column];
        if ((left == .none) != (right == .none)) return right == .none;
        const order = left.order(right);
        if (order == .eq) return a[0].order(b[0]) == .lt;
        return order == if (self.descending) std.math.Order.gt else .lt;
    }
};

pub fn text(win: vaxis.Window, x: u16, y: u16, width: u16, value: []const u8, style: Style) void {
    if (x >= win.width or y >= win.height or width == 0) return;
    const max = @min(width, win.width - x);
    const fits = win.gwidth(value) <= max;
    const area = win.child(.{ .x_off = x, .y_off = y, .width = if (fits) max else max - 1, .height = 1 });
    _ = area.printSegment(.{ .text = value, .style = style }, .{ .wrap = .none });
    if (!fits) win.writeCell(x + max - 1, y, .{ .char = .{ .grapheme = "…", .width = 1 }, .style = style });
}

test "sorting toggles direction, breaks ties on the first column and keeps unknown values last" {
    const a = [_]Value{ .{ .int = 3 }, .{ .percent = 5 } };
    const b = [_]Value{ .{ .int = 1 }, .{ .percent = 5 } };
    const c = [_]Value{ .{ .int = 2 }, .none };
    const d = [_]Value{ .{ .int = 4 }, .{ .percent = 9 } };
    var rows = [_]Row{ &a, &b, &c, &d };
    var table: Table = .{ .columns = &.{ .{ .title = "PID", .width = 5 }, .{ .title = "CPU", .width = 5, .descending = true } } };
    table.rows = &rows;
    table.sortBy(1);
    try std.testing.expectEqualSlices(Row, &.{ &d, &b, &a, &c }, table.rows);
    table.sortBy(1);
    try std.testing.expectEqualSlices(Row, &.{ &b, &a, &d, &c }, table.rows);
}

test "durations show their two largest units" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]u64{ 5, 65, 3 * 3600 + 36 * 60, 50 * 3600 }, [_][]const u8{ "5s", "1m 5s", "3h 36m", "2d 2h" }) |value, expected|
        try std.testing.expectEqualStrings(expected, try formatSeconds(arena.allocator(), value));
}

test "selection stays inside the rows" {
    const a = [_]Value{.{ .int = 1 }};
    var rows = [_]Row{ &a, &a, &a };
    var table: Table = .{ .columns = &.{.{ .title = "PID", .width = 5 }} };
    table.move(5);
    try std.testing.expectEqual(0, table.selected);
    table.setRows(&rows);
    table.move(std.math.maxInt(isize));
    try std.testing.expectEqual(2, table.selected);
    table.setRows(rows[0..1]);
    try std.testing.expectEqual(0, table.selected);
}

test "byte sizes keep three digits before moving to the next unit" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]u64{ 0, 999, 1000, 499_000_000, 89_900_000_000, 387_100_000_000, 999_960_000, std.math.maxInt(u64) }, [_][]const u8{ "0B", "999B", "1.0KB", "499.0MB", "89.9GB", "387.1GB", "1.0GB", "18.4EB" }) |value, expected|
        try std.testing.expectEqualStrings(expected, try formatBytes(arena.allocator(), value));
}
