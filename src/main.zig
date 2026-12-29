const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const metrics = @import("metrics.zig");
const processes = @import("processes.zig");

pub const std_options: std.Options = .{ .log_level = .warn };

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 1) {
        if (args.len != 2 or (!std.mem.eql(u8, args[1], "--help") and !std.mem.eql(u8, args[1], "-h")))
            return error.InvalidArgument;
        try std.Io.File.stdout().writeStreamingAll(init.io, "Usage: ztop\nLive system monitor. Press q or Ctrl-C to quit.\n");
        return;
    }
    var buffer: [4096]u8 = undefined;
    var app = try vxfw.App.init(init.io, init.gpa, init.environ_map, &buffer);
    defer app.deinit();
    var dashboard: Dashboard = .{ .process_arena = .init(init.gpa) };
    defer dashboard.process_arena.deinit();
    try app.run(dashboard.widget(), .{ .framerate = 30 });
}

const accent: vaxis.Cell.Style = .{ .fg = .{ .index = 6 }, .bold = true };
const muted: vaxis.Cell.Style = .{ .dim = true };

const Dashboard = struct {
    stats: metrics.Metrics = .{},
    cpu: History = .{},
    gpu: History = .{},
    ram: History = .{},
    process_arena: std.heap.ArenaAllocator,
    process_list: ?[]processes.Process = null,
    order: processes.Order = .cpu,
    offset: usize = 0,

    fn widget(self: *Dashboard) vxfw.Widget {
        return .{ .userdata = self, .eventHandler = event, .drawFn = draw };
    }

    fn event(ptr: *anyopaque, ctx: *vxfw.EventContext, evt: vxfw.Event) !void {
        const self: *Dashboard = @ptrCast(@alignCast(ptr));
        switch (evt) {
            .init, .tick => {
                self.stats.sample(ctx.now());
                self.cpu.push(self.stats.cpu);
                self.gpu.push(self.stats.gpu);
                self.ram.push(if (self.stats.memory) |mem| mem.percent() else null);
                _ = self.process_arena.reset(.retain_capacity);
                self.process_list = processes.read(self.process_arena.allocator(), ctx.io) catch null;
                if (self.process_list) |items| {
                    processes.sort(items, self.order);
                    self.offset = @min(self.offset, items.len -| 1);
                }
                try ctx.tick(1000, self.widget());
                ctx.consumeAndRedraw();
            },
            .key_press => |key| {
                if (key.matches('q', .{}) or key.matches('c', .{ .ctrl = true })) {
                    ctx.quit = true;
                } else if (key.matchesAny(&.{ 'j', vaxis.Key.down }, .{})) {
                    if (self.process_list) |items| self.offset = @min(self.offset + 1, items.len -| 1);
                    ctx.consumeAndRedraw();
                } else if (key.matchesAny(&.{ 'k', vaxis.Key.up }, .{})) {
                    self.offset -|= 1;
                    ctx.consumeAndRedraw();
                } else {
                    const order: processes.Order = if (key.matches('c', .{})) .cpu else if (key.matches('m', .{})) .ram else if (key.matches('p', .{})) .pid else return;
                    self.order = order;
                    self.offset = 0;
                    if (self.process_list) |items| processes.sort(items, order);
                    ctx.consumeAndRedraw();
                }
            },
            else => {},
        }
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *Dashboard = @ptrCast(@alignCast(ptr));
        const surface = try vxfw.Surface.init(ctx.arena, self.widget(), ctx.max.size());
        var screen: vaxis.Screen = undefined;
        const win = surface.window(ctx, &screen);
        if (win.height == 0) return surface;
        line(win, 0, 0, " ZTOP  /  SYSTEM MONITOR", accent);
        if (win.height > 1) line(win, 0, win.height - 1, " q Quit   j/k Scroll   c CPU   m RAM   p PID", muted);
        if (win.height > 3) try metricLine(win, ctx.arena, 2, "CPU", self.stats.cpu, null, &self.cpu);
        if (win.height > 4) try metricLine(win, ctx.arena, 3, "RAM", null, self.stats.memory, &self.ram);
        if (win.height > 5) try metricLine(win, ctx.arena, 4, "GPU", self.stats.gpu, null, &self.gpu);
        if (win.height > 6) try metricLine(win, ctx.arena, 5, "Disk", null, self.stats.disk, null);
        if (win.height > 7) {
            line(win, 1, 6, "Net", accent);
            const net = if (self.stats.net) |rate| try std.fmt.allocPrint(ctx.arena, "RX {Bi:.1}/s   TX {Bi:.1}/s", .{ rate[0], rate[1] }) else "--";
            line(win, 8, 6, net, .{});
        }
        const process_start = 10;
        if (win.height <= process_start + 1) return surface;

        const items = self.process_list orelse {
            line(win, 1, process_start - 2, "Processes unavailable", muted);
            return surface;
        };
        const visible = @min(win.height - process_start - 1, items.len - self.offset);
        const title = try std.fmt.allocPrint(ctx.arena, "PROCESSES  /  {s}  /  {d}–{d} of {d}", .{
            switch (self.order) {
                .cpu => "CPU",
                .ram => "RAM",
                .pid => "PID",
            },
            self.offset + 1,
            self.offset + visible,
            items.len,
        });
        line(win, 1, process_start - 2, title, accent);
        line(win, 1, process_start - 1, "     PID    CPU%     RAM MiB   COMMAND", muted);
        for (items[self.offset..][0..visible], process_start..) |item, row| {
            const record = try std.fmt.allocPrint(ctx.arena, "{d:>8} {d:>7.1} {d:>11.1}   {s}", .{
                item.pid, item.cpu, @as(f64, @floatFromInt(item.rss)) / 1024, item.name,
            });
            line(win, 1, @intCast(row), record, .{});
        }
        return surface;
    }
};

fn line(win: vaxis.Window, col: u16, row: u16, text: []const u8, style: vaxis.Cell.Style) void {
    if (col >= win.width) return;
    _ = win.printSegment(.{ .text = text, .style = style }, .{ .col_offset = col, .row_offset = row, .wrap = .none });
}

fn metricLine(win: vaxis.Window, arena: std.mem.Allocator, row: u16, label: []const u8, load: ?u8, cap: ?metrics.Capacity, history: ?*const History) !void {
    line(win, 1, row, label, accent);
    const value = if (cap) |c| try std.fmt.allocPrint(arena, "{d}%   {Bi:.1} / {Bi:.1}", .{ c.percent(), c.used, c.total }) else if (load) |p| try std.fmt.allocPrint(arena, "{d}%", .{p}) else "--";
    line(win, 8, row, value, .{});
    if (history) |h| if (win.width > 40) {
        try h.draw(win, arena, 40, row);
    };
}

const History = struct {
    values: [60]?u8 = @splat(null),
    next: usize = 0,

    fn push(self: *History, value: ?u8) void {
        self.values[self.next] = value;
        self.next = (self.next + 1) % self.values.len;
    }

    fn draw(self: *const History, win: vaxis.Window, arena: std.mem.Allocator, col: u16, row: u16) !void {
        const blocks = [_][]const u8{ "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█" };
        const count = @min(win.width - col, self.values.len);
        const buf = try arena.alloc(u8, @as(usize, count) * 3);
        var len: usize = 0;
        for (self.values.len - count..self.values.len) |i| {
            const glyph = if (self.values[(self.next + i) % self.values.len]) |p| blocks[@as(usize, p) * 7 / 100] else " ";
            @memcpy(buf[len..][0..glyph.len], glyph);
            len += glyph.len;
        }
        line(win, col, row, buf[0..len], accent);
    }
};

test {
    _ = metrics;
    _ = processes;
}

test "history wraps at one minute" {
    var history: History = .{};
    for (0..61) |i| history.push(@intCast(i));
    try std.testing.expectEqual(@as(usize, 1), history.next);
    try std.testing.expectEqual(@as(?u8, 60), history.values[0]);
    try std.testing.expectEqual(@as(?u8, 1), history.values[history.next]);
}
