const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const metrics = @import("metrics.zig");
const chart = @import("chart.zig");
const table = @import("table.zig");
const Theme = @import("theme.zig");
const Color = vaxis.Cell.Color;
const Table = table.Table;
const Value = table.Value;

pub const std_options: std.Options = .{ .log_level = .warn };

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const mode = switch (parseArgs(args[@min(1, args.len)..])) {
        .run => |mode| mode,
        .help => return std.Io.File.stdout().writeStreamingAll(init.io, usage),
        .invalid => {
            try std.Io.File.stderr().writeStreamingAll(init.io, usage);
            std.process.exit(2);
        },
    };
    var sampler = metrics.Sampler.init(init.gpa, init.io);
    defer sampler.deinit();
    var collect = try init.io.concurrent(metrics.Sampler.run, .{&sampler});
    defer collect.cancel(init.io) catch {};

    var buffer: [4096]u8 = undefined;
    var app = try vxfw.App.init(init.io, init.gpa, init.environ_map, &buffer);
    defer app.deinit();
    var dashboard: Dashboard = .{ .sampler = &sampler, .mode = mode };
    defer if (dashboard.snapshot) |snapshot| snapshot.destroy();
    try app.run(dashboard.widget(), .{ .framerate = 30 });
}

const usage =
    \\Usage: ztop [--theme auto|dark|light]
    \\
    \\  --theme  Colors for a dark or light terminal. The default, auto, follows the terminal's background.
    \\
    \\Tab: select panel   e/Esc: expand/restore   /: search processes by name   q: quit
    \\
;

const Args = union(enum) { run: Theme.Mode, help, invalid };

fn parseArgs(args: []const []const u8) Args {
    if (args.len == 0) return .{ .run = .auto };
    if (args.len == 1 and (std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h"))) return .help;
    const name = if (args.len == 2 and std.mem.eql(u8, args[0], "--theme"))
        args[1]
    else if (args.len == 1 and std.mem.startsWith(u8, args[0], "--theme="))
        args[0]["--theme=".len..]
    else
        return .invalid;
    return .{ .run = std.meta.stringToEnum(Theme.Mode, name) orelse return .invalid };
}

const dim: vaxis.Cell.Style = .{ .dim = true };

const cpu_columns: []const table.Column = &.{
    .{ .title = "CPU", .width = 4, .flex = true },
    .{ .title = "Use", .width = 7 },
};
const temp_columns: []const table.Column = &.{
    .{ .title = "Sensor", .key = 's', .width = 9, .flex = true },
    .{ .title = "Temp", .key = 't', .width = 10, .descending = true },
};
const disk_columns: []const table.Column = &.{
    .{ .title = "Disk", .key = 'd', .width = 10 },
    .{ .title = "Mount", .key = 'm', .width = 10, .flex = true },
    .{ .title = "Used", .key = 'u', .width = 9, .descending = true },
    .{ .title = "Free", .key = 'n', .width = 10 },
    .{ .title = "Total", .key = 't', .width = 10 },
    .{ .title = "Used%", .width = 7, .descending = true },
    .{ .title = "R/s", .width = 12, .descending = true },
    .{ .title = "W/s", .width = 12, .descending = true },
};
const proc_columns: []const table.Column = &.{
    .{ .title = "PID", .key = 'p', .width = 8 },
    .{ .title = "Name", .key = 'n', .width = 11, .flex = true },
    .{ .title = "CPU%", .key = 'c', .width = 9, .descending = true },
    .{ .title = "Mem%", .key = 'm', .width = 9, .descending = true },
    .{ .title = "R/s", .width = 11, .descending = true },
    .{ .title = "W/s", .width = 11, .descending = true },
    .{ .title = "T.Read", .width = 10, .descending = true },
    .{ .title = "T.Write", .width = 10, .descending = true },
    .{ .title = "User", .width = 10 },
    .{ .title = "State", .width = 10 },
};

const Panel = enum { cpu, memory, accelerators, temperatures, disks, network, processes };
const panels = std.enums.values(Panel);
const Rect = struct {
    x: u16 = 0,
    y: u16 = 0,
    w: u16 = 0,
    h: u16 = 0,

    fn contains(self: Rect, x: i16, y: i16) bool {
        return x >= self.x and x < @as(i32, self.x) + self.w and y >= self.y and y < @as(i32, self.y) + self.h;
    }
};

fn layout(w: u16, h: u16) [panels.len]Rect {
    const top = @max(6, h * @as(u32, 3) / 10);
    const bottom = @max(6, h * @as(u32, 3) / 10);
    const middle: u16 = @intCast(h - top - bottom);
    const left: u16 = @intCast(@as(u32, w) * 57 / 100);
    const half = w / 2;
    return .{
        .{ .w = w, .h = @intCast(top) },
        .{ .y = @intCast(top), .w = left / 2, .h = middle },
        .{ .x = left / 2, .y = @intCast(top), .w = left - left / 2, .h = middle },
        .{ .x = left, .y = @intCast(top), .w = w - left, .h = middle / 2 },
        .{ .x = left, .y = @intCast(top + middle / 2), .w = w - left, .h = middle - middle / 2 },
        .{ .y = h - @as(u16, @intCast(bottom)), .w = half, .h = @intCast(bottom) },
        .{ .x = half, .y = h - @as(u16, @intCast(bottom)), .w = w - half, .h = @intCast(bottom) },
    };
}

const Dashboard = struct {
    sampler: *metrics.Sampler,
    mode: Theme.Mode = .auto,
    dark_background: bool = true,
    snapshot: ?*metrics.Snapshot = null,
    history: chart.History = .{},
    focus: Panel = .processes,
    expanded: bool = false,
    rects: [panels.len]Rect = @splat(.{}),
    cpu_names: [metrics.max_cpus][8]u8 = undefined,
    cpu_values: [metrics.max_cpus + 2][2]Value = undefined,
    cpu_rows: [metrics.max_cpus + 2]table.Row = undefined,
    cpus: Table = .{ .columns = cpu_columns },
    temps: Table = .{ .columns = temp_columns, .sort = 0 },
    disks: Table = .{ .columns = disk_columns, .sort = 0 },
    procs: Table = .{ .columns = proc_columns, .sort = 2, .descending = true },
    searching: bool = false,
    query_buffer: [64]u8 = undefined,
    query_len: usize = 0,

    fn widget(self: *Dashboard) vxfw.Widget {
        return .{ .userdata = self, .eventHandler = event, .drawFn = draw };
    }

    fn theme(self: *const Dashboard) *const Theme {
        const dark = if (self.mode == .auto) self.dark_background else self.mode == .dark;
        return if (dark) &Theme.dark else &Theme.light;
    }

    fn activeTable(self: *Dashboard) ?*Table {
        return switch (self.focus) {
            .cpu => &self.cpus,
            .temperatures => &self.temps,
            .disks => &self.disks,
            .processes => &self.procs,
            else => null,
        };
    }

    fn refresh(self: *Dashboard, snapshot: *metrics.Snapshot) void {
        if (self.snapshot) |previous| previous.destroy();
        self.snapshot = snapshot;
        self.history.push(snapshot.sample);
        self.cpu_values[0] = .{ .{ .text = "All" }, .{ .text = "" } };
        self.cpu_values[1] = .{ .{ .text = "AVG" }, percentage(snapshot.sample.avg) };
        for (0..snapshot.core_count) |i| {
            const name = std.fmt.bufPrint(&self.cpu_names[i], "CPU{d}", .{i}) catch unreachable;
            self.cpu_values[i + 2] = .{ .{ .text = name }, percentage(snapshot.sample.get(.{ .core = i })) };
        }
        const count = snapshot.core_count + 2;
        for (self.cpu_rows[0..count], self.cpu_values[0..count]) |*row, *values| row.* = values;
        self.cpus.setRows(self.cpu_rows[0..count]);
        self.temps.setRows(snapshot.temps);
        self.disks.setRows(snapshot.disks);
        self.filterProcesses();
    }

    /// Moves the processes that match the search to the front and shows only those.
    fn filterProcesses(self: *Dashboard) void {
        const snapshot = self.snapshot orelse return;
        const all: []table.Row = snapshot.processes orelse &.{};
        var found: usize = 0;
        for (all) |*row| {
            if (std.ascii.findIgnoreCase(row.*[1].text, self.query_buffer[0..self.query_len]) == null) continue;
            const match = row.*;
            row.* = all[found];
            all[found] = match;
            found += 1;
        }
        self.procs.setRows(all[0..found]);
    }

    fn setQueryLen(self: *Dashboard, len: usize) void {
        self.query_len = len;
        self.procs.selected = 0;
        self.filterProcesses();
    }

    /// Returns false for keys that keep their usual meaning while typing a search.
    fn searchKey(self: *Dashboard, key: vaxis.Key) bool {
        if (key.matches(vaxis.Key.enter, .{}) or key.matches(vaxis.Key.escape, .{})) {
            self.searching = false;
        } else if (key.matches(vaxis.Key.backspace, .{})) {
            var len = self.query_len -| 1;
            while (len > 0 and self.query_buffer[len] & 0xc0 == 0x80) len -= 1;
            self.setQueryLen(len);
        } else if (key.matches('u', .{ .ctrl = true })) {
            self.setQueryLen(0);
        } else {
            const typed = key.text orelse return false;
            if (key.mods.ctrl or key.mods.alt or key.mods.super or typed.len == 0 or std.ascii.isControl(typed[0])) return false;
            if (typed.len > self.query_buffer.len - self.query_len) return true;
            @memcpy(self.query_buffer[self.query_len..][0..typed.len], typed);
            self.setQueryLen(self.query_len + typed.len);
        }
        return true;
    }

    fn event(ptr: *anyopaque, ctx: *vxfw.EventContext, evt: vxfw.Event) !void {
        const self: *Dashboard = @ptrCast(@alignCast(ptr));
        switch (evt) {
            .init => {
                // libvaxis only asks for the background on truecolor terminals.
                try ctx.queryColor(.bg);
                try ctx.tick(0, self.widget());
            },
            .color_scheme => |scheme| {
                self.dark_background = scheme == .dark;
                try ctx.queryColor(.bg);
                ctx.consumeAndRedraw();
            },
            .color_report => |report| if (report.kind == .bg) {
                self.dark_background = Theme.isDark(report.value);
                ctx.consumeAndRedraw();
            },
            .tick => {
                if (self.sampler.take()) |snapshot| {
                    self.refresh(snapshot);
                    ctx.consumeAndRedraw();
                }
                try ctx.tick(100, self.widget());
            },
            .key_press => |key| {
                if (key.matches('c', .{ .ctrl = true })) {
                    ctx.quit = true;
                } else if (self.searching and self.searchKey(key)) {
                    // The search used the key.
                } else if (key.matchesAny(&.{ 'q', 'Q' }, .{})) {
                    ctx.quit = true;
                } else if (key.matches('/', .{})) {
                    self.focus = .processes;
                    self.searching = true;
                } else if (key.matches(vaxis.Key.tab, .{}) or key.matches(vaxis.Key.tab, .{ .shift = true })) {
                    self.searching = false;
                    self.focus = panels[(@backingInt(self.focus) + @as(usize, if (key.mods.shift) panels.len - 1 else 1)) % panels.len];
                } else if (key.matches('e', .{})) {
                    self.expanded = !self.expanded;
                } else if (key.matches(vaxis.Key.escape, .{})) {
                    if (self.focus == .processes and self.query_len > 0) self.setQueryLen(0) else self.expanded = false;
                } else if (self.activeTable()) |t| {
                    if (key.matchesAny(&.{ 'j', vaxis.Key.down }, .{})) t.move(1) else if (key.matchesAny(&.{ 'k', vaxis.Key.up }, .{})) t.move(-1) else if (key.matches(vaxis.Key.page_down, .{})) t.move(@intCast(t.visible)) else if (key.matches(vaxis.Key.page_up, .{})) t.move(-@as(isize, @intCast(t.visible))) else if (!t.sortKey(key)) return;
                } else return;
                ctx.consumeAndRedraw();
            },
            .mouse => |mouse| {
                if (mouse.type != .press) return;
                for (self.rects, panels) |rect, panel| {
                    if (!rect.contains(mouse.col, mouse.row)) continue;
                    self.focus = panel;
                    self.searching = self.searching and panel == .processes;
                    if (self.activeTable()) |t| switch (mouse.button) {
                        .left => t.click(mouse.col, mouse.row),
                        .wheel_up => t.move(-3),
                        .wheel_down => t.move(3),
                        else => {},
                    };
                    ctx.consumeAndRedraw();
                    break;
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
        self.rects = @splat(.{});
        const snapshot = self.snapshot orelse {
            table.text(win, 0, 0, win.width, "ztop: collecting system metrics…", .{});
            return surface;
        };
        if (self.expanded and win.width >= 24 and win.height >= 5) {
            self.rects[@backingInt(self.focus)] = .{ .w = win.width, .h = win.height };
            try self.drawPanel(win, ctx.arena, snapshot, self.focus);
        } else if (win.width >= 64 and win.height >= 20) {
            self.rects = layout(win.width, win.height);
            for (panels) |panel| try self.drawPanel(win, ctx.arena, snapshot, panel);
        } else {
            const cpu = try label(ctx.arena, "CPU", snapshot.sample.avg);
            const ram = try label(ctx.arena, "RAM", snapshot.sample.ram);
            const gpu = try label(ctx.arena, "GPU", snapshot.sample.gpu);
            table.text(win, 0, 0, win.width, try std.fmt.allocPrint(ctx.arena, "{s}  {s}", .{ cpu, ram }), .{});
            table.text(win, 0, 1, win.width, gpu, .{});
            table.text(win, 0, 2, win.width, "Enlarge for graphs (64×20)", dim);
            if (win.height >= 7) {
                self.focus = .processes;
                self.rects[@backingInt(Panel.processes)] = .{ .y = 3, .w = win.width, .h = win.height - 3 };
                try self.drawPanel(win, ctx.arena, snapshot, .processes);
            }
        }
        return surface;
    }

    fn drawPanel(self: *Dashboard, root: vaxis.Window, arena: std.mem.Allocator, snapshot: *const metrics.Snapshot, panel: Panel) !void {
        const rect = self.rects[@backingInt(panel)];
        if (rect.w < 3 or rect.h < 3) return;
        const outer = root.child(.{ .x_off = rect.x, .y_off = rect.y, .width = rect.w, .height = rect.h });
        const focused = self.focus == panel;
        const palette = self.theme();
        const color = if (focused) palette.highlight else palette.text;
        const win = outer.child(.{ .border = .{ .where = .all, .glyphs = .single_square, .style = .{ .fg = color } } });
        const title = switch (panel) {
            .cpu => if (snapshot.load) |load| try std.fmt.allocPrint(arena, "CPU ─ {d:.2} {d:.2} {d:.2}", .{ load[0], load[1], load[2] }) else "CPU",
            .memory => "Memory",
            .accelerators => "GPU / Neural Engine",
            .temperatures => "Temperatures",
            .disks => "Disks",
            .network => "Network",
            .processes => "Processes",
        };
        borderLabel(outer, 1, title, color);
        if (self.expanded and outer.width > 44) borderLabel(outer, outer.width - 19, "Esc to go back", color);
        switch (panel) {
            .cpu => try self.drawCpu(win, arena, snapshot, focused),
            .memory => {
                const ram = if (snapshot.ram.total > 0 and win.width >= 27)
                    try std.fmt.allocPrint(arena, "RAM: {d:.0}%  {Bi:.1}/{Bi:.1}", .{ snapshot.sample.ram orelse 0, snapshot.ram.used, snapshot.ram.total })
                else
                    try label(arena, "RAM", snapshot.sample.ram);
                const swap = try label(arena, "Swap", snapshot.sample.swap);
                const series = [_]chart.Series{ .{ .source = .ram, .color = palette.ram }, .{ .source = .swap, .color = palette.swap } };
                const legends: []const []const u8 = if (snapshot.swap.total > 0 and win.height >= 6) &.{ ram, swap } else &.{ram};
                try self.drawGraph(win, arena, &series, 100, "100%", legends);
            },
            .accelerators => {
                const gpu = try label(arena, "GPU", snapshot.sample.gpu);
                const ane = try label(arena, "ANE BW", snapshot.sample.ane);
                const series = [_]chart.Series{ .{ .source = .gpu, .color = palette.gpu }, .{ .source = .ane, .color = palette.ane } };
                const legends: []const []const u8 = if (win.height >= 5) &.{ gpu, ane } else &.{try std.fmt.allocPrint(arena, "{s}  {s}", .{ gpu, ane })};
                try self.drawGraph(win, arena, &series, 100, "100%", legends);
            },
            .network => {
                const series = [_]chart.Series{ .{ .source = .rx, .color = palette.rx }, .{ .source = .tx, .color = palette.tx } };
                const upper = self.history.peak(&series);
                const rx = try netLabel(arena, "RX", snapshot.sample.rx, snapshot.net_total[0]);
                const tx = try netLabel(arena, "TX", snapshot.sample.tx, snapshot.net_total[1]);
                const max = try bitRate(arena, upper);
                const legend: []const []const u8 = if (win.height >= 4) &.{ rx, tx } else &.{};
                try self.drawGraph(win, arena, &series, upper, max, legend);
            },
            .temperatures => if (snapshot.temps.len == 0) table.text(win, 0, 0, win.width, "No temperature sensors", dim) else try self.temps.draw(win, arena, palette, focused, &.{}),
            .disks => if (snapshot.disks.len == 0) table.text(win, 0, 0, win.width, "No local disks", dim) else try self.disks.draw(win, arena, palette, focused, &.{}),
            .processes => if (snapshot.processes == null) table.text(win, 0, 0, win.width, "Process list unavailable", dim) else {
                const search = self.searching or self.query_len > 0;
                const list = win.child(.{ .height = win.height -| @intFromBool(search) });
                try self.procs.draw(list, arena, palette, focused, &.{});
                if (!search) return;
                if (self.procs.rows.len == 0) table.text(list, 0, 1, list.width, "No matching processes", dim);
                const prompt = try std.fmt.allocPrint(arena, "> {s}", .{self.query_buffer[0..self.query_len]});
                const row = win.height - 1;
                table.text(win, 0, row, win.width -| 1, prompt, .{ .fg = palette.highlight });
                if (self.searching) win.writeCell(@min(win.gwidth(prompt), win.width - 1), row, .{ .style = .{ .bg = palette.highlight } });
            },
        }
    }

    fn drawCpu(self: *Dashboard, win: vaxis.Window, arena: std.mem.Allocator, snapshot: *const metrics.Snapshot, focused: bool) !void {
        const width = @min(win.width / 3, @max(14, win.width * @as(u32, 15) / 100));
        const legend_width: u16 = @intCast(width);
        const graph_width = win.width -| legend_width -| 1;
        const plot = win.child(.{ .width = graph_width });
        const legend = win.child(.{ .x_off = graph_width, .width = legend_width + 1, .border = .{ .where = .left, .style = dim } });
        var series: [metrics.max_cpus + 1]chart.Series = undefined;
        var colors: [metrics.max_cpus + 2]Color = undefined;
        const palette = self.theme();
        colors[0] = palette.all;
        colors[1] = palette.avg;
        for (0..snapshot.core_count) |i| {
            colors[i + 2] = palette.cores[i % palette.cores.len];
            series[i] = .{ .source = .{ .core = i }, .color = colors[i + 2] };
        }
        series[snapshot.core_count] = .{ .source = .avg, .color = palette.avg };
        const n = snapshot.core_count;
        const shown = if (self.cpus.selected == 0) series[0 .. n + 1] else if (self.cpus.selected == 1) series[n .. n + 1] else series[self.cpus.selected - 2 ..][0..1];
        try chart.draw(plot, arena, &self.history, shown, 100, "100%");
        try self.cpus.draw(legend, arena, palette, focused or self.cpus.selected != 0, colors[0 .. n + 2]);
    }

    fn drawGraph(self: *const Dashboard, win: vaxis.Window, arena: std.mem.Allocator, series: []const chart.Series, max: f64, top: []const u8, legends: []const []const u8) !void {
        const legend_rows: u16 = @intCast(legends.len);
        const plot = win.child(.{ .y_off = legend_rows, .height = win.height -| legend_rows });
        try chart.draw(plot, arena, &self.history, series, max, top);
        for (legends, series[0..legends.len], 0..) |text, s, i| table.text(win, 0, @intCast(i), win.width, text, .{ .fg = s.color });
    }
};

fn borderLabel(win: vaxis.Window, x: u16, title: []const u8, color: Color) void {
    const text_width = @min(win.gwidth(title), win.width -| x -| 3);
    if (text_width == 0) return;
    win.writeCell(x, 0, .{ .char = .{ .grapheme = " ", .width = 1 } });
    table.text(win, x + 1, 0, text_width, title, .{ .fg = color, .bold = true });
    win.writeCell(x + text_width + 1, 0, .{ .char = .{ .grapheme = " ", .width = 1 } });
}

fn percentage(value: ?f64) Value {
    return if (value) |p| .{ .percent = p } else .none;
}

fn label(arena: std.mem.Allocator, name: []const u8, value: ?f64) ![]const u8 {
    return if (value) |p| std.fmt.allocPrint(arena, "{s}: {d:.0}%", .{ name, p }) else std.fmt.allocPrint(arena, "{s}: N/A", .{name});
}

fn bitRate(arena: std.mem.Allocator, bits: f64) ![]const u8 {
    if (bits >= 1e9) return std.fmt.allocPrint(arena, "{d:.1}Gb/s", .{bits / 1e9});
    if (bits >= 1e6) return std.fmt.allocPrint(arena, "{d:.1}Mb/s", .{bits / 1e6});
    if (bits >= 1e3) return std.fmt.allocPrint(arena, "{d:.1}Kb/s", .{bits / 1e3});
    return std.fmt.allocPrint(arena, "{d:.0}b/s", .{bits});
}

fn netLabel(arena: std.mem.Allocator, name: []const u8, rate: ?f64, total: u64) ![]const u8 {
    const speed = if (rate) |bits| try bitRate(arena, bits) else "N/A";
    return std.fmt.allocPrint(arena, "{s}: {s}   All: {s}", .{ name, speed, try table.formatBytes(arena, total) });
}

test "every dashboard cell belongs to one panel at minimum size" {
    const rects = layout(64, 20);
    for (0..20) |y| for (0..64) |x| {
        var count: usize = 0;
        for (rects) |r| count += @intFromBool(r.contains(@intCast(x), @intCast(y)));
        try std.testing.expectEqual(1, count);
    };
}

test "theme arguments" {
    try std.testing.expectEqual(Args{ .run = .auto }, parseArgs(&.{}));
    try std.testing.expectEqual(Args{ .run = .light }, parseArgs(&.{ "--theme", "light" }));
    try std.testing.expectEqual(Args{ .run = .dark }, parseArgs(&.{"--theme=dark"}));
    try std.testing.expectEqual(Args.help, parseArgs(&.{"-h"}));
    try std.testing.expectEqual(Args.invalid, parseArgs(&.{ "--theme", "sepia" }));
    try std.testing.expectEqual(Args.invalid, parseArgs(&.{"--theme"}));
}

test "an explicit theme overrides the detected background" {
    var dashboard: Dashboard = .{ .sampler = undefined };
    try std.testing.expectEqual(&Theme.dark, dashboard.theme());
    dashboard.dark_background = false;
    try std.testing.expectEqual(&Theme.light, dashboard.theme());
    dashboard.mode = .dark;
    try std.testing.expectEqual(&Theme.dark, dashboard.theme());
}

test "searching filters processes by name while typing" {
    const names = [_][]const u8{ "Google Chrome", "launchd", "Café", "chrome_crashpad" };
    var values: [names.len][3]Value = undefined;
    var rows: [names.len]table.Row = undefined;
    for (names, &values, &rows, 1..) |name, *value, *row, pid| {
        value.* = .{ .{ .int = pid }, .{ .text = name }, .{ .percent = 0 } };
        row.* = value;
    }
    var snapshot: metrics.Snapshot = .{ .arena = undefined, .sample = .{ .time = .{ .nanoseconds = 0 } }, .processes = &rows };
    var dashboard: Dashboard = .{ .sampler = undefined, .snapshot = &snapshot, .searching = true };
    dashboard.procs.selected = 3;

    for ("CHROME") |*c| try std.testing.expect(dashboard.searchKey(.{ .codepoint = c.*, .text = c[0..1] }));
    try std.testing.expectEqual(2, dashboard.procs.rows.len);
    try std.testing.expectEqual(0, dashboard.procs.selected);
    try std.testing.expectEqualStrings("Google Chrome", dashboard.procs.rows[0][1].text);
    try std.testing.expectEqualStrings("chrome_crashpad", dashboard.procs.rows[1][1].text);

    try std.testing.expect(dashboard.searchKey(.{ .codepoint = 'u', .mods = .{ .ctrl = true } }));
    try std.testing.expectEqual(names.len, dashboard.procs.rows.len);

    try std.testing.expect(dashboard.searchKey(.{ .codepoint = 'é', .text = "é" }));
    try std.testing.expectEqual(1, dashboard.procs.rows.len);
    try std.testing.expect(dashboard.searchKey(.{ .codepoint = vaxis.Key.backspace }));
    try std.testing.expectEqual(0, dashboard.query_len);

    for (0..100) |_| try std.testing.expect(dashboard.searchKey(.{ .codepoint = 'q', .text = "q" }));
    try std.testing.expectEqual(0, dashboard.procs.rows.len);
    try std.testing.expect(dashboard.searching);
    try std.testing.expect(dashboard.searchKey(.{ .codepoint = vaxis.Key.enter }));
    try std.testing.expect(!dashboard.searching and dashboard.query_len == 64);
}

test {
    _ = Theme;
    _ = chart;
    _ = metrics;
    _ = table;
    _ = @import("processes.zig");
}
