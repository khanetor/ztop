const std = @import("std");
const vaxis = @import("vaxis");
const metrics = @import("metrics.zig");
const table = @import("table.zig");
const Color = vaxis.Cell.Color;

const span = 60 * std.time.ns_per_s;
const dim: vaxis.Cell.Style = .{ .dim = true };

pub const History = struct {
    samples: [64]metrics.Sample = undefined,
    next: usize = 0,
    count: usize = 0,

    pub fn push(self: *History, sample: metrics.Sample) void {
        self.samples[self.next] = sample;
        self.next = (self.next + 1) % self.samples.len;
        self.count = @min(self.count + 1, self.samples.len);
    }

    fn at(self: *const History, i: usize) *const metrics.Sample {
        return &self.samples[(self.next + self.samples.len - self.count + i) % self.samples.len];
    }

    pub fn peak(self: *const History, sources: []const Series) f64 {
        var limit: f64 = 1;
        if (self.count == 0) return limit;
        const newest = self.at(self.count - 1).time;
        for (0..self.count) |i| {
            const sample = self.at(i);
            if (sample.time.durationTo(newest).nanoseconds > span) continue;
            for (sources) |series| if (sample.get(series.source)) |value| {
                limit = @max(limit, value);
            };
        }
        return limit;
    }
};

pub const Series = struct { source: metrics.Source, color: Color };
const Dot = struct { mask: u8 = 0, color: Color = .default };
const Point = struct { x: i32, y: i32 };

pub fn draw(win: vaxis.Window, arena: std.mem.Allocator, history: *const History, sources: []const Series, limit: f64, top_label: []const u8) !void {
    if (win.width < 9 or win.height < 2) return;
    const axis = @min(win.gwidth(top_label) +| 1, win.width - 5);
    const height = if (win.height >= 4) win.height - 2 else win.height;
    table.text(win, 0, 0, axis - 1, top_label, dim);
    table.text(win, 0, height - 1, axis - 1, "0", dim);
    for (0..height) |y| glyph(win, axis - 1, @intCast(y), "│", dim);
    if (win.height >= 4) {
        glyph(win, axis - 1, height, "└", dim);
        for (axis..win.width) |x| glyph(win, @intCast(x), height, "─", dim);
        table.text(win, axis, height + 1, 3, "60s", dim);
        table.text(win, win.width - 2, height + 1, 2, "0s", dim);
    }
    if (history.count == 0) return;
    const newest = history.at(history.count - 1).time;
    const width: usize = win.width - axis;
    const dots = try arena.alloc(Dot, width * height);
    @memset(dots, .{});
    for (sources) |series| {
        var previous: ?Point = null;
        for (0..history.count) |i| {
            const sample = history.at(i);
            const age = sample.time.durationTo(newest).nanoseconds;
            const value = sample.get(series.source) orelse {
                previous = null;
                continue;
            };
            if (age > span) continue;
            const x_max = @as(i32, @intCast(width)) * 2 - 1;
            const y_max = @as(i32, height) * 4 - 1;
            const p: Point = .{
                .x = @intCast(@divTrunc(@as(i96, span - @max(0, age)) * x_max, span)),
                .y = y_max - @as(i32, @intFromFloat(@round(std.math.clamp(value / limit, 0, 1) * @as(f64, @floatFromInt(y_max))))),
            };
            stroke(dots, width, previous orelse p, p, series.color);
            previous = p;
        }
    }
    for (dots, 0..) |dot, i| {
        if (dot.mask == 0) continue;
        const buf = try arena.alloc(u8, 3);
        _ = std.unicode.utf8Encode(@as(u21, 0x2800) + dot.mask, buf) catch unreachable;
        glyph(win, axis + @as(u16, @intCast(i % width)), @intCast(i / width), buf, .{ .fg = dot.color });
    }
}

fn stroke(dots: []Dot, width: usize, from: Point, to: Point, color: Color) void {
    const masks = [4][2]u8{ .{ 1, 8 }, .{ 2, 16 }, .{ 4, 32 }, .{ 64, 128 } };
    var p = from;
    const dx: i32 = @intCast(@abs(to.x - from.x));
    const dy: i32 = -@as(i32, @intCast(@abs(to.y - from.y)));
    const sx: i32 = if (from.x < to.x) 1 else -1;
    const sy: i32 = if (from.y < to.y) 1 else -1;
    var err = dx + dy;
    while (true) {
        const x: usize = @intCast(p.x);
        const y: usize = @intCast(p.y);
        const cell = &dots[y / 4 * width + x / 2];
        cell.mask |= masks[y % 4][x % 2];
        cell.color = color;
        if (p.x == to.x and p.y == to.y) break;
        const step = 2 * err;
        if (step >= dy) {
            err += dy;
            p.x += sx;
        }
        if (step <= dx) {
            err += dx;
            p.y += sy;
        }
    }
}

fn glyph(win: vaxis.Window, x: u16, y: u16, value: []const u8, style: vaxis.Cell.Style) void {
    win.writeCell(x, y, .{ .char = .{ .grapheme = value, .width = 1 }, .style = style });
}

test "a diagonal joins all four rows of a Braille cell" {
    var dots = [_]Dot{.{}};
    stroke(&dots, 1, .{ .x = 0, .y = 0 }, .{ .x = 1, .y = 3 }, .default);
    try std.testing.expectEqual(1 | 2 | 32 | 128, dots[0].mask);
}

test "history remains in chronological order after wrapping" {
    var history: History = .{};
    for (0..65) |i| history.push(.{ .time = .{ .nanoseconds = @intCast(i) } });
    try std.testing.expectEqual(1, history.at(0).time.nanoseconds);
    try std.testing.expectEqual(64, history.at(63).time.nanoseconds);
}
