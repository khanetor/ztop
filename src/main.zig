const std = @import("std");
const vaxis = @import("vaxis");
const metrics = @import("metrics.zig");
const platform = @import("platform.zig");
const chart = @import("chart.zig");
const headless = @import("headless.zig");
const processes = @import("processes.zig");
const table = @import("table.zig");
const update = @import("update.zig");
const view = @import("view.zig");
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
        .version => return std.Io.File.stdout().writeStreamingAll(init.io, "ztop " ++ update.version ++ "\n"),
        .update, .uninstall => |_, command| {
            const change = if (command == .update) &update.update else &update.uninstall;
            switch (try change(init.arena.allocator(), init.io, init.environ_map.get("TEMP"))) {
                .ok => |message| return std.Io.File.stdout().writeStreamingAll(init.io, message),
                .failed => |message| {
                    try std.Io.File.stderr().writeStreamingAll(init.io, message);
                    std.process.exit(1);
                },
            }
        },
        .headless => |parts| {
            var buffer: [4096]u8 = undefined;
            var output = std.Io.File.stdout().writer(init.io, &buffer);
            headless.run(init.gpa, init.io, parts, &output.interface) catch |err| {
                // The reader has seen enough, as with `ztop headless | head`.
                if (output.err) |cause| if (cause == error.BrokenPipe) return;
                return err;
            };
            return;
        },
        .unknown_part => |name| {
            try std.Io.File.stderr().writeStreamingAll(init.io, try std.fmt.allocPrint(init.arena.allocator(), "Unknown name in --filter: '{s}'. Choose from {s}.\n", .{ name, part_names }));
            std.process.exit(2);
        },
        .invalid => {
            try std.Io.File.stderr().writeStreamingAll(init.io, usage);
            std.process.exit(2);
        },
    };
    const gpa = init.gpa;
    var buffer: [4096]u8 = undefined;
    var tty: vaxis.Tty = try .init(init.io, &buffer);
    defer tty.deinit();
    const writer = tty.writer();
    var vx = try vaxis.init(init.io, gpa, init.environ_map, .{});
    defer vx.deinit(gpa, writer);
    var sampler: metrics.Sampler = .init(gpa, init.io);
    defer sampler.deinit();
    var dashboard: Dashboard = .init(gpa, &sampler, mode, try .init(gpa));
    defer dashboard.deinit();
    var frame: std.heap.ArenaAllocator = .init(gpa);
    defer frame.deinit();

    var loop: Loop = .init(init.io, &tty, &vx);
    // Comes before the loop reads the size, because a new window can still change its size a moment later.
    try loop.installResizeHandler();
    defer loop.uninstallResizeHandler();
    try loop.start();
    defer loop.stop();
    var collector = try init.io.concurrent(collect, .{ &sampler, &loop });
    defer collector.cancel(init.io) catch {};

    try vx.enterAltScreen(writer);
    try vx.queryTerminal(writer, .fromSeconds(1));
    // Without this, a terminal types pasted text as keys, which could stop a process.
    vx.setPasteAllocator(gpa);
    try vx.setBracketedPaste(writer, true);
    try vx.subscribeToColorSchemeUpdates(writer);
    try vx.queryColor(writer, .bg);
    vx.caps.sgr_pixels = false;
    try vx.setMouseMode(writer, true);

    while (true) {
        var next: ?Event = loop.nextEvent() catch |err| return ended(err);
        // Handles everything that has arrived before it draws, so that a burst of keys draws once.
        while (next) |event| : (next = loop.tryEvent() catch |err| return ended(err)) {
            switch (event) {
                .winsize => |size| {
                    try vx.resize(gpa, writer, size);
                    dashboard.redraw = true;
                },
                else => try dashboard.handle(event),
            }
            if (event == .color_scheme) try vx.queryColor(writer, .bg);
            if (dashboard.quit) return;
        }
        if (!dashboard.redraw) continue;
        dashboard.redraw = false;
        _ = frame.reset(.retain_capacity);
        const win = vx.window();
        win.clear();
        win.hideCursor();
        try dashboard.draw(win, frame.allocator());
        try vx.render(writer);
    }
}

const Event = union(enum) {
    key_press: vaxis.Key,
    mouse: vaxis.Mouse,
    winsize: vaxis.Winsize,
    color_report: vaxis.Color.Report,
    color_scheme: vaxis.Color.Scheme,
    snapshot,
    no_snapshot,
};
const Loop = vaxis.Loop(Event);

fn collect(sampler: *metrics.Sampler, loop: *Loop) std.Io.Cancelable!void {
    return sampler.run(loop);
}

/// Closing the terminal ends the input, which isn't an error.
fn ended(err: anyerror) anyerror!void {
    if (err != error.EndOfStream) return err;
}

const part_names = blk: {
    var names: []const u8 = "";
    for (std.enums.values(headless.Part)) |part| names = names ++ (if (names.len > 0) ", " else "") ++ @tagName(part);
    break :blk names;
};

const usage =
    \\Usage: ztop [--theme auto|dark|light]
    \\       ztop headless [--filter=NAMES]
    \\       ztop update      install the newest version
    \\       ztop uninstall   remove ztop
    \\       ztop --version
    \\
    \\  --theme  Colors for a dark or light terminal. The default, auto, follows the terminal's background.
    \\
    \\  headless  Print one snapshot as JSON, for scripts and AI agents. It takes about two seconds.
    \\  --filter  Only these parts, separated by commas:
++ " " ++ part_names ++
    \\
    \\
    \\Press ? while ztop runs to see all keys, and q to quit.
    \\
;

const help =
    \\MOVING AROUND
    \\  Tab, Shift-Tab          next or previous panel
    \\  Shift or Ctrl + arrows  panel in that direction
    \\  H J K L                 panel to the left, below, above, right
    \\  j k, Down Up            next or previous row
    \\  g g, Home               first row
    \\  G, End                  last row
    \\  Ctrl-d, Ctrl-u          half a page down or up
    \\  PgDn, PgUp              a page down or up
    \\  h l, Left Right         other tab in Disks and Temperatures
    \\  Mouse                   click a panel, row, tab or column title
    \\
    \\SCREEN
    \\  e                       expand the panel, or go back
    \\  Esc                     close, clear the search, or go back
    \\  f                       freeze or continue
    \\  + -, mouse wheel        zoom the graph in or out
    \\  =                       reset the zoom
    \\  ?                       this help
    \\  q, Ctrl-C               quit
    \\
    \\PROCESSES
    \\  /                       search by name
    \\  c m n p                 sort by CPU, memory, name or PID
    \\  I                       reverse the order
    \\  t                       tree
    \\  h l, Left Right         fold or unfold a branch of the tree
    \\  Space                   fold or unfold
    \\  a                       one row per app name
    \\  %                       memory in percent or bytes
    \\  P                       full commands instead of names
    \\  w                       read the selected command
    \\  d d, F9                 stop the selected process
    \\
    \\OTHER LISTS
    \\  d m u n t p r w         sort Disks by each column
    \\  s t                     sort Temperatures by sensor or value
;

const Args = union(enum) { run: Theme.Mode, help, version, update, uninstall, headless: headless.Parts, unknown_part: []const u8, invalid };

fn parseArgs(args: []const []const u8) Args {
    if (args.len == 0) return .{ .run = .auto };
    const commands = std.StaticStringMap(Args).initComptime(.{
        .{ "--help", .help },       .{ "-h", .help },
        .{ "--version", .version }, .{ "-V", .version },
        .{ "update", .update },     .{ "uninstall", .uninstall },
    });
    if (args.len == 1) if (commands.get(args[0])) |command| return command;
    if (std.mem.eql(u8, args[0], "headless")) {
        if (args.len == 1) return .{ .headless = .full };
        return switch (headless.parseFilter(option(args[1..], "--filter") orelse return .invalid)) {
            .parts => |parts| .{ .headless = parts },
            .unknown => |name| .{ .unknown_part = name },
        };
    }
    return .{ .run = std.meta.stringToEnum(Theme.Mode, option(args, "--theme") orelse return .invalid) orelse return .invalid };
}

/// The value of the only option, written as `--name value` or `--name=value`.
fn option(args: []const []const u8, comptime name: []const u8) ?[]const u8 {
    if (args.len == 2 and std.mem.eql(u8, args[0], name)) return args[1];
    return if (args.len == 1) std.mem.cutPrefix(u8, args[0], name ++ "=") else null;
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
    .{ .title = "Used%", .key = 'p', .width = 10, .descending = true },
    .{ .title = "R/s", .key = 'r', .width = 11, .descending = true },
    .{ .title = "W/s", .key = 'w', .width = 11, .descending = true },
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
    const top: u16 = @intCast(@max(6, h * @as(u32, 3) / 10));
    const middle = h - 2 * top;
    const left: u16 = @intCast(@as(u32, w) * 57 / 100);
    const half = w / 2;
    return .{
        .{ .w = w, .h = top },
        .{ .y = top, .w = left / 2, .h = middle },
        .{ .x = left / 2, .y = top, .w = left - left / 2, .h = middle },
        .{ .x = left, .y = top, .w = w - left, .h = middle / 2 },
        .{ .x = left, .y = top + middle / 2, .w = w - left, .h = middle - middle / 2 },
        .{ .y = h - top, .w = half, .h = top },
        .{ .x = half, .y = h - top, .w = w - half, .h = top },
    };
}

const Direction = enum { left, down, up, right };

/// The closest panel in a direction, preferring the one that shares the longest edge.
fn neighbor(rects: [panels.len]Rect, from: Panel, direction: Direction) ?Panel {
    const a = rects[@backingInt(from)];
    var best: ?Panel = null;
    var best_gap: i32 = std.math.maxInt(i32);
    var best_shared: i32 = 0;
    for (rects, panels) |b, panel| {
        if (b.w == 0 or panel == from) continue;
        const gap: i32 = switch (direction) {
            .left => @as(i32, a.x) - b.x - b.w,
            .right => @as(i32, b.x) - a.x - a.w,
            .up => @as(i32, a.y) - b.y - b.h,
            .down => @as(i32, b.y) - a.y - a.h,
        };
        const shared: i32 = switch (direction) {
            .left, .right => @as(i32, @min(a.y + a.h, b.y + b.h)) - @max(a.y, b.y),
            .up, .down => @as(i32, @min(a.x + a.w, b.x + b.w)) - @max(a.x, b.x),
        };
        if (gap < 0 or shared <= 0 or gap > best_gap or (gap == best_gap and shared <= best_shared)) continue;
        best = panel;
        best_gap = gap;
        best_shared = shared;
    }
    return best;
}

const Tab = enum { list, graph };

const Target = struct { pid: u32, start: u64 };

const Overlay = union(enum) {
    text: struct { title: []const u8, body: []const u8 },
    stop: struct { name: []const u8, targets: []const Target, choice: usize = 0 },
};

const Dashboard = struct {
    gpa: std.mem.Allocator,
    sampler: *metrics.Sampler,
    mode: Theme.Mode = .auto,
    dark_background: bool = true,
    snapshot: ?*metrics.Snapshot = null,
    history: chart.History,
    /// What arrives while the screen is frozen, so that it can't push out what the graphs show.
    recorded: chart.History = .{},
    frozen: bool = false,
    /// The last snapshot failed, so the screen shows older values.
    stale: bool = false,
    focus: Panel = .processes,
    expanded: bool = false,
    size: [2]u16 = .{ 0, 0 },
    rects: [panels.len]Rect = @splat(.{}),
    spans: [panels.len]u16 = @splat(chart.default_span),
    tabs: [panels.len]Tab = @splat(.list),
    /// Where the tab titles start on the screen, and where the last one ends.
    tab_edges: [panels.len][3]i32 = @splat(@splat(0)),
    cpu_names: [metrics.max_cpus][8]u8 = undefined,
    cpu_values: [metrics.max_cpus + 2][2]Value = undefined,
    cpu_rows: [metrics.max_cpus + 2]table.Row = undefined,
    cpus: Table = .{ .columns = cpu_columns },
    temps: Table = .{ .columns = temp_columns, .sort = 0 },
    disks: Table = .{ .columns = disk_columns, .sort = 0 },
    procs: Table = .{ .columns = &view.columns, .sort = 2, .descending = true },
    proc_columns: [view.columns.len]table.Column = view.columns,
    proc_entries: []view.Entry = &.{},
    proc_arena: std.heap.ArenaAllocator,
    proc_mode: view.Mode = .list,
    full_command: bool = false,
    memory_as_bytes: bool = false,
    folded: view.Folded = .empty,
    searching: bool = false,
    query_buffer: [64]u8 = undefined,
    query_len: usize = 0,
    /// The first key of `dd` or `gg`.
    pending: u21 = 0,
    overlay: ?Overlay = null,
    overlay_arena: std.heap.ArenaAllocator,
    overlay_scroll: usize = 0,
    /// The screen shows what will stop, and with which signal. Until then, Enter does nothing.
    stop_shown: bool = false,
    redraw: bool = true,
    quit: bool = false,

    fn init(gpa: std.mem.Allocator, sampler: *metrics.Sampler, mode: Theme.Mode, history: chart.History) Dashboard {
        return .{ .gpa = gpa, .sampler = sampler, .mode = mode, .history = history, .proc_arena = .init(gpa), .overlay_arena = .init(gpa) };
    }

    fn deinit(self: *Dashboard) void {
        if (self.snapshot) |snapshot| snapshot.destroy();
        self.history.deinit(self.gpa);
        self.recorded.deinit(self.gpa);
        self.folded.deinit(self.gpa);
        self.proc_arena.deinit();
        self.overlay_arena.deinit();
    }

    fn theme(self: *const Dashboard) *const Theme {
        const dark = if (self.mode == .auto) self.dark_background else self.mode == .dark;
        return if (dark) &Theme.dark else &Theme.light;
    }

    fn tab(self: *Dashboard, panel: Panel) ?*Tab {
        return if (panel == .disks or panel == .temperatures) &self.tabs[@backingInt(panel)] else null;
    }

    fn activeTable(self: *Dashboard) ?*Table {
        if (self.tab(self.focus)) |active| if (active.* == .graph) return null;
        return switch (self.focus) {
            .cpu => &self.cpus,
            .temperatures => &self.temps,
            .disks => &self.disks,
            .processes => &self.procs,
            else => null,
        };
    }

    fn refresh(self: *Dashboard, snapshot: *metrics.Snapshot) !void {
        if (self.snapshot) |previous| previous.destroy();
        self.snapshot = snapshot;
        self.stale = false;
        self.history.take(&self.recorded);
        self.history.push(snapshot.sample);
        self.history.end = snapshot.sample.time;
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
        try self.showProcesses();
    }

    fn showProcesses(self: *Dashboard) !void {
        const snapshot = self.snapshot orelse return;
        const options: view.Options = .{
            .mode = self.proc_mode,
            .query = self.query_buffer[0..self.query_len],
            .full_command = self.full_command,
            .memory_as_bytes = self.memory_as_bytes,
            .memory_total = if (snapshot.ram) |ram| ram.total else 0,
            .folded = &self.folded,
        };
        self.proc_columns = view.columnsFor(options);
        self.procs.columns = &self.proc_columns;
        _ = self.proc_arena.reset(.retain_capacity);
        const result = try view.build(self.proc_arena.allocator(), snapshot.processes orelse &.{}, options, &self.procs);
        self.proc_entries = result.entries;
        self.procs.setSortedRows(result.rows);
    }

    fn selectedProcess(self: *const Dashboard) ?*const view.Entry {
        if (self.procs.rows.len == 0) return null;
        return &self.proc_entries[view.entryOf(self.procs.rows[self.procs.selected])];
    }

    fn setQueryLen(self: *Dashboard, len: usize) !void {
        self.query_len = len;
        self.procs.selected = 0;
        try self.showProcesses();
    }

    /// Returns false for keys that keep their usual meaning while typing a search.
    fn searchKey(self: *Dashboard, key: vaxis.Key) !bool {
        if (key.matches(vaxis.Key.enter, .{})) {
            self.searching = false;
        } else if (key.matches(vaxis.Key.escape, .{})) {
            self.searching = false;
            try self.setQueryLen(0);
        } else if (key.matches(vaxis.Key.backspace, .{})) {
            var len = self.query_len -| 1;
            while (len > 0 and self.query_buffer[len] & 0xc0 == 0x80) len -= 1;
            try self.setQueryLen(len);
        } else if (key.matches('u', .{ .ctrl = true })) {
            try self.setQueryLen(0);
        } else {
            const typed = key.text orelse return false;
            if (key.mods.ctrl or key.mods.alt or key.mods.super or typed.len == 0 or std.ascii.isControl(typed[0])) return false;
            if (typed.len > self.query_buffer.len - self.query_len) return true;
            @memcpy(self.query_buffer[self.query_len..][0..typed.len], typed);
            try self.setQueryLen(self.query_len + typed.len);
        }
        return true;
    }

    fn handle(self: *Dashboard, event: Event) !void {
        switch (event) {
            .winsize => {},
            .color_scheme => |scheme| {
                self.dark_background = scheme == .dark;
                self.redraw = true;
            },
            .color_report => |report| if (report.kind == .bg) {
                self.dark_background = Theme.isDark(report.value);
                self.redraw = true;
            },
            .snapshot => {
                const snapshot = self.sampler.take() orelse return;
                if (self.frozen) {
                    self.recorded.push(snapshot.sample);
                    return snapshot.destroy();
                }
                try self.refresh(snapshot);
                self.redraw = true;
            },
            .no_snapshot => {
                self.stale = true;
                self.redraw = true;
            },
            .key_press => |key| {
                if (key.isModifier()) return;
                if (key.matches('c', .{ .ctrl = true })) self.quit = true else try self.press(key);
                self.redraw = true;
            },
            .mouse => |mouse| {
                if (mouse.type != .press) return;
                const wheel: isize = switch (mouse.button) {
                    .wheel_up => -1,
                    .wheel_down => 1,
                    else => 0,
                };
                if (self.overlay != null) {
                    self.moveOverlay(3 * wheel);
                    self.redraw = true;
                    return;
                }
                for (self.rects, panels) |rect, panel| {
                    if (!rect.contains(mouse.col, mouse.row)) continue;
                    self.select(panel);
                    if (wheel != 0) {
                        const over_cpu_graph = panel == .cpu and mouse.col < self.cpus.starts[0];
                        const list = if (over_cpu_graph) null else self.activeTable();
                        if (list) |t| t.move(3 * wheel) else self.zoom(15 * wheel);
                    } else if (mouse.button == .left) try self.click(panel, mouse.col, mouse.row);
                    self.redraw = true;
                    break;
                }
            },
        }
    }

    fn select(self: *Dashboard, panel: Panel) void {
        self.focus = panel;
        self.searching = self.searching and panel == .processes;
    }

    fn click(self: *Dashboard, panel: Panel, x: i32, y: i32) !void {
        const edges = self.tab_edges[@backingInt(panel)];
        if (self.tab(panel)) |active| if (y == self.rects[@backingInt(panel)].y) {
            if (x >= edges[0] and x < edges[2]) active.* = if (x < edges[1]) .list else .graph;
            return;
        };
        const t = self.activeTable() orelse return;
        t.click(x, y);
        if (panel == .processes and y == t.top) try self.showProcesses();
    }

    fn press(self: *Dashboard, key: vaxis.Key) !void {
        if (self.overlay != null) return self.pressOverlay(key);
        if (self.searching and try self.searchKey(key)) return;
        const pending = self.pending;
        self.pending = 0;
        const Key = vaxis.Key;
        if (key.matchesAny(&.{ 'q', 'Q' }, .{})) {
            self.quit = true;
        } else if (key.matches('?', .{})) {
            self.open(.{ .text = .{ .title = "Help", .body = help } });
        } else if (key.matches('/', .{})) {
            self.focus = .processes;
            self.searching = true;
        } else if (key.matches(Key.tab, .{}) or key.matches(Key.tab, .{ .shift = true })) {
            const step: usize = if (key.mods.shift) panels.len - 1 else 1;
            self.select(panels[(@backingInt(self.focus) + step) % panels.len]);
        } else if (panelDirection(key)) |direction| {
            if (neighbor(layout(@max(64, self.size[0]), @max(20, self.size[1])), self.focus, direction)) |panel| self.select(panel);
        } else if (key.matches('e', .{})) {
            self.expanded = !self.expanded;
        } else if (key.matches(Key.escape, .{})) {
            if (self.focus == .processes and self.query_len > 0) try self.setQueryLen(0) else self.expanded = false;
        } else if (key.matches('f', .{})) {
            if (self.recorded.samples.len == 0) self.recorded = try .init(self.gpa);
            self.frozen = !self.frozen;
        } else if (self.focus == .processes and try self.pressProcesses(key, pending)) {} else if (self.tab(self.focus) != null and (key.matchesAny(&.{ 'h', Key.left }, .{}) or key.matchesAny(&.{ 'l', Key.right }, .{}))) {
            self.tab(self.focus).?.* = if (key.matchesAny(&.{ 'h', Key.left }, .{})) .list else .graph;
        } else if (self.graphHasFocus() and key.matches('+', .{})) {
            self.zoom(-15);
        } else if (self.graphHasFocus() and key.matches('-', .{})) {
            self.zoom(15);
        } else if (self.graphHasFocus() and key.matches('=', .{})) {
            self.spans[@backingInt(self.focus)] = chart.default_span;
        } else if (self.activeTable()) |t| {
            if (key.matches('g', .{})) {
                if (pending == 'g') t.selected = 0 else self.pending = 'g';
            } else if (listMove(key, t.visible)) |delta| t.move(delta) else _ = t.sortKey(key);
        }
    }

    /// Returns false for keys that work the same in every list.
    fn pressProcesses(self: *Dashboard, key: vaxis.Key, pending: u21) !bool {
        const Key = vaxis.Key;
        if (key.matches(Key.f9, .{}) or (key.matches('d', .{}) and pending == 'd')) {
            try self.askToStop();
        } else if (key.matches('d', .{})) {
            self.pending = 'd';
        } else if (key.matches('w', .{})) {
            const entry = self.selectedProcess() orelse return true;
            const arena = self.overlay_arena.allocator();
            self.open(.{ .text = .{
                .title = try std.fmt.allocPrint(arena, "Command of {s} ({d})", .{ entry.process.name, entry.process.pid }),
                .body = try arena.dupe(u8, entry.process.command),
            } });
        } else {
            const fold = key.matchesAny(&.{ 'h', Key.left }, .{});
            const unfold = key.matchesAny(&.{ 'l', Key.right }, .{});
            if (key.matches('t', .{})) {
                self.proc_mode = if (self.proc_mode == .tree) .list else .tree;
            } else if (key.matches('a', .{})) {
                self.proc_mode = if (self.proc_mode == .group) .list else .group;
            } else if (key.matches('P', .{})) {
                self.full_command = !self.full_command;
            } else if (key.matches('%', .{})) {
                self.memory_as_bytes = !self.memory_as_bytes;
            } else if (key.matches('I', .{})) {
                self.procs.descending = !self.procs.descending;
            } else if (fold or unfold or key.matches(Key.space, .{})) {
                const entry = self.selectedProcess() orelse return true;
                if (self.proc_mode != .tree or !entry.has_children) return true;
                const pid = entry.process.pid;
                if (fold or (!unfold and !self.folded.contains(pid))) try self.folded.put(self.gpa, pid, {}) else _ = self.folded.remove(pid);
            } else if (!self.procs.sortKey(key)) return false;
            try self.showProcesses();
        }
        return true;
    }

    fn graphHasFocus(self: *Dashboard) bool {
        return switch (self.focus) {
            .cpu, .memory, .accelerators, .network => true,
            .disks, .temperatures => self.tab(self.focus).?.* == .graph,
            .processes => false,
        };
    }

    fn zoom(self: *Dashboard, seconds: isize) void {
        if (!self.graphHasFocus()) return;
        const span = &self.spans[@backingInt(self.focus)];
        span.* = @intCast(std.math.clamp(span.* + seconds, chart.min_span, chart.max_span));
    }

    fn open(self: *Dashboard, overlay: Overlay) void {
        self.overlay = overlay;
        self.overlay_scroll = 0;
        self.stop_shown = false;
    }

    fn closeOverlay(self: *Dashboard) void {
        self.overlay = null;
        _ = self.overlay_arena.reset(.free_all);
    }

    fn moveOverlay(self: *Dashboard, delta: isize) void {
        switch (self.overlay.?) {
            .text => self.overlay_scroll = @intCast(@max(0, @as(isize, @intCast(self.overlay_scroll)) +| delta)),
            .stop => |*stop| stop.choice = @intCast(std.math.clamp(@as(isize, @intCast(stop.choice)) +| delta, 0, @as(isize, processes.signals.len - 1))),
        }
    }

    fn pressOverlay(self: *Dashboard, key: vaxis.Key) !void {
        if (key.matchesAny(&.{ vaxis.Key.escape, 'q', '?' }, .{})) return self.closeOverlay();
        if (self.stop_shown and key.matches(vaxis.Key.enter, .{})) return self.stopProcesses();
        const page = self.size[1] -| 6;
        if (key.matches('g', .{})) self.moveOverlay(std.math.minInt(isize)) else if (listMove(key, page)) |delta| self.moveOverlay(delta);
    }

    fn askToStop(self: *Dashboard) !void {
        const entry = self.selectedProcess() orelse return;
        const arena = self.overlay_arena.allocator();
        var targets: std.ArrayList(Target) = .empty;
        if (self.proc_mode == .group) {
            const name = self.procs.rows[self.procs.selected][1].text;
            for (self.snapshot.?.processes.?) |process| {
                if (std.mem.eql(u8, name, if (self.full_command) process.command else process.name))
                    try targets.append(arena, .{ .pid = process.pid, .start = process.start });
            }
        } else try targets.append(arena, .{ .pid = entry.process.pid, .start = entry.process.start });
        for (targets.items) |target| if (target.pid == processes.self())
            return self.open(.{ .text = .{ .title = "Stop process", .body = "This is ztop itself. Press q to quit." } });
        const name = if (targets.items.len == 1)
            try std.fmt.allocPrint(arena, "{s} ({d})", .{ entry.process.name, targets.items[0].pid })
        else
            try std.fmt.allocPrint(arena, "all {d} processes named {s}", .{ targets.items.len, entry.process.name });
        self.open(.{ .stop = .{ .name = name, .targets = targets.items } });
    }

    fn stopProcesses(self: *Dashboard) !void {
        const stop = self.overlay.?.stop;
        var failed: usize = 0;
        var reason: []const u8 = "";
        for (stop.targets) |target| processes.send(self.sampler.io, target.pid, target.start, processes.signals[stop.choice]) catch |err| {
            // Someone else stopping it first is what the user wanted anyway.
            if (err == error.ProcessNotFound and stop.targets.len > 1) continue;
            if (err == error.Canceled) return err;
            failed += 1;
            reason = switch (err) {
                error.ProcessNotFound => "It has already ended.",
                error.PermissionDenied => "You don't have permission. It belongs to another user or to the system.",
                else => @errorName(err),
            };
        };
        if (failed == 0) return self.closeOverlay();
        const arena = self.overlay_arena.allocator();
        const body = if (stop.targets.len == 1)
            try std.fmt.allocPrint(arena, "Couldn't stop {s}. {s}", .{ stop.name, reason })
        else
            try std.fmt.allocPrint(arena, "Couldn't stop {d} of {d}. {s}", .{ failed, stop.targets.len, reason });
        self.open(.{ .text = .{ .title = "Stop process", .body = body } });
    }

    fn draw(self: *Dashboard, win: vaxis.Window, arena: std.mem.Allocator) !void {
        self.rects = @splat(.{});
        self.size = .{ win.width, win.height };
        const snapshot = self.snapshot orelse {
            table.text(win, 0, 0, win.width, "ztop: collecting system metrics…", .{});
            return;
        };
        if (self.expanded and win.width >= 24 and win.height >= 5) {
            self.rects[@backingInt(self.focus)] = .{ .w = win.width, .h = win.height };
            try self.drawPanel(win, arena, snapshot, self.focus);
        } else if (win.width >= 64 and win.height >= 20) {
            self.rects = layout(win.width, win.height);
            for (panels) |panel| try self.drawPanel(win, arena, snapshot, panel);
        } else {
            const cpu = try label(arena, "CPU", snapshot.sample.avg);
            const ram = try label(arena, "RAM", snapshot.sample.ram);
            const gpu = try label(arena, "GPU", snapshot.sample.gpu);
            table.text(win, 0, 0, win.width, try std.fmt.allocPrint(arena, "{s}  {s}", .{ cpu, ram }), .{});
            table.text(win, 0, 1, win.width, gpu, .{});
            table.text(win, 0, 2, win.width, "Enlarge for graphs (64×20)", dim);
            if (win.height >= 7) {
                self.focus = .processes;
                self.rects[@backingInt(Panel.processes)] = .{ .y = 3, .w = win.width, .h = win.height - 3 };
                try self.drawPanel(win, arena, snapshot, .processes);
            }
        }
        try self.drawOverlay(win, arena);
    }

    fn drawOverlay(self: *Dashboard, win: vaxis.Window, arena: std.mem.Allocator) !void {
        self.stop_shown = false;
        const overlay = self.overlay orelse return;
        if (win.width < 12 or win.height < 3) return;
        const palette = self.theme();
        const width = @min(win.width - 2, 76);
        const lines = try wrap(arena, win, switch (overlay) {
            .text => |text| text.body,
            .stop => |stop| try std.fmt.allocPrint(arena, "Stop {s}?", .{stop.name}),
        }, width - 3);
        const extra: usize = if (overlay == .stop) processes.signals.len + 1 else 0;
        const height: u16 = @intCast(@min(win.height, lines.len + extra + 2));
        const outer = win.child(.{ .x_off = @intCast((win.width - width) / 2), .y_off = @intCast((win.height - height) / 2), .width = width, .height = height });
        outer.clear();
        const inner = outer.child(.{ .border = .{ .where = .all, .glyphs = .single_square, .style = .{ .fg = palette.highlight } } });
        borderLabel(outer, 1, switch (overlay) {
            .text => |text| text.title,
            .stop => "Stop process",
        }, palette.highlight);
        const hint = if (overlay == .stop) "Enter to send, Esc to cancel" else "Esc to close";
        if (outer.width > 60) borderLabel(outer, outer.width - @as(u16, @intCast(hint.len)) - 4, hint, palette.highlight);

        const text_height = if (overlay == .stop) @min(lines.len, @max(1, inner.height -| 1)) else inner.height;
        self.overlay_scroll = @min(self.overlay_scroll, lines.len -| text_height);
        const shown = lines[self.overlay_scroll..][0..@min(text_height, lines.len - self.overlay_scroll)];
        for (shown, 0..) |line, y| table.text(inner, 1, @intCast(y), inner.width - 1, line, .{ .fg = palette.text });
        if (lines.len > text_height and inner.height > 1) {
            if (self.overlay_scroll > 0) table.text(inner, inner.width - 1, 0, 1, "▲", .{ .fg = palette.highlight });
            if (self.overlay_scroll + text_height < lines.len) table.text(inner, inner.width - 1, inner.height - 1, 1, "▼", .{ .fg = palette.highlight });
        }
        if (overlay != .stop) return;
        const choices = @min(inner.height -| text_height, processes.signals.len);
        self.stop_shown = choices > 0 and text_height == lines.len;
        const first = overlay.stop.choice -| (choices -| 1);
        for (processes.signals[first..][0..choices], first..) |signal, i| {
            const chosen = i == overlay.stop.choice;
            const row = inner.child(.{ .y_off = @intCast(inner.height - choices + i - first), .height = 1 });
            const style: vaxis.Cell.Style = if (chosen) .{ .fg = palette.selected_text, .bg = palette.highlight } else .{ .fg = palette.text };
            row.fill(.{ .style = style });
            table.text(row, 1, 0, row.width - 1, try std.fmt.allocPrint(arena, "{s:<9}  {s}", .{ signal.name, signal.description }), style);
        }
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
            .accelerators => if (platform.has_neural_engine) "GPU / Neural Engine" else "GPU",
            .temperatures => "Temperatures",
            .disks => "Disks",
            .network => "Network",
            .processes => "Processes",
        };
        borderLabel(outer, 1, title, color);
        const title_end = 3 + outer.gwidth(title);
        if (self.tab(panel)) |active| self.drawTabs(outer, title_end, panel, active.*, color);
        var right = outer.width - 2;
        if (self.expanded and outer.width > 60) rightLabel(outer, title_end, &right, "Esc to go back", color);
        if ((self.frozen or self.stale) and (self.expanded or panel == .cpu)) {
            rightLabel(outer, title_end, &right, if (self.frozen) "Frozen (f)" else "Out of memory", palette.swap);
        }
        if (panel == .cpu) if (snapshot.battery) |battery| {
            const charge: Color = .{ .index = if (battery.percent < 15) 1 else if (battery.percent < 40) 3 else 2 };
            rightLabel(outer, title_end, &right, try batteryLabel(arena, battery, right -| title_end -| 3), charge);
        };
        switch (panel) {
            .cpu => try self.drawCpu(win, arena, snapshot, focused),
            .memory => {
                const ram = if (snapshot.ram != null and win.width >= 27)
                    try std.fmt.allocPrint(arena, "RAM: {d:.0}%  {Bi:.1}/{Bi:.1}", .{ snapshot.sample.ram orelse 0, snapshot.ram.?.used, snapshot.ram.?.total })
                else
                    try label(arena, "RAM", snapshot.sample.ram);
                const swap = try label(arena, "Swap", snapshot.sample.swap);
                const series = [_]chart.Series{ .{ .source = .ram, .color = palette.ram }, .{ .source = .swap, .color = palette.swap } };
                const legends: []const []const u8 = if (snapshot.sample.swap != null and win.height >= 6) &.{ ram, swap } else &.{ram};
                try self.drawGraph(win, arena, panel, &series, 100, "100%", legends);
            },
            .accelerators => {
                const gpu = try label(arena, "GPU", snapshot.sample.gpu);
                const ane = try label(arena, "ANE BW", snapshot.sample.ane);
                const series = [_]chart.Series{ .{ .source = .gpu, .color = palette.gpu }, .{ .source = .ane, .color = palette.ane } };
                const legends: []const []const u8 = if (!platform.has_neural_engine)
                    &.{gpu}
                else if (win.height >= 5)
                    &.{ gpu, ane }
                else
                    &.{try std.fmt.allocPrint(arena, "{s}  {s}", .{ gpu, ane })};
                try self.drawGraph(win, arena, panel, &series, 100, "100%", legends);
            },
            .network => {
                const series = [_]chart.Series{ .{ .source = .rx, .color = palette.rx }, .{ .source = .tx, .color = palette.tx } };
                const upper = self.history.peak(&series, self.spans[@backingInt(panel)]);
                const rx = try netLabel(arena, "RX", snapshot.sample.rx, if (snapshot.net_total) |total| total[0] else null);
                const tx = try netLabel(arena, "TX", snapshot.sample.tx, if (snapshot.net_total) |total| total[1] else null);
                const max = try bitRate(arena, upper);
                const legend: []const []const u8 = if (win.height >= 4) &.{ rx, tx } else &.{};
                try self.drawGraph(win, arena, panel, &series, upper, max, legend);
            },
            .temperatures => if (snapshot.temps.len == 0) {
                table.text(win, 0, 0, win.width, "No temperature sensors", dim);
            } else if (self.tab(panel).?.* == .graph) {
                var series: [metrics.max_temps]chart.Series = undefined;
                for (&series, 0..) |*line, i| line.* = .{ .source = .{ .temp = i }, .color = palette.cores[i % palette.cores.len] };
                var hottest = snapshot.temps[0];
                for (snapshot.temps) |row| if (row[1].celsius > hottest[1].celsius) {
                    hottest = row;
                };
                const upper = @max(100, self.history.peak(&series, self.spans[@backingInt(panel)]));
                const legend = try std.fmt.allocPrint(arena, "Hottest: {s} {d:.0}°C", .{ hottest[0].text, hottest[1].celsius });
                try self.drawGraph(win, arena, panel, &series, upper, try std.fmt.allocPrint(arena, "{d:.0}°C", .{upper}), &.{});
                table.text(win, 0, 0, win.width, legend, .{ .fg = palette.text });
            } else try self.temps.draw(win, arena, palette, focused, &.{}),
            .disks => if (self.tab(panel).?.* == .graph) {
                const series = [_]chart.Series{ .{ .source = .read, .color = palette.rx }, .{ .source = .written, .color = palette.tx } };
                const upper = self.history.peak(&series, self.spans[@backingInt(panel)]);
                const read = try diskLabel(arena, "Read", snapshot.sample.read);
                const written = try diskLabel(arena, "Write", snapshot.sample.written);
                const legend: []const []const u8 = if (win.height >= 4) &.{ read, written } else &.{};
                try self.drawGraph(win, arena, panel, &series, upper, try diskRate(arena, upper), legend);
            } else if (snapshot.disks.len == 0) {
                table.text(win, 0, 0, win.width, "No local disks", dim);
            } else try self.disks.draw(win, arena, palette, focused, &.{}),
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
        try chart.draw(plot, arena, &self.history, shown, self.spans[@backingInt(Panel.cpu)], 100, "100%");
        try self.cpus.draw(legend, arena, palette, focused or self.cpus.selected != 0, colors[0 .. n + 2]);
    }

    fn drawTabs(self: *Dashboard, outer: vaxis.Window, x: u16, panel: Panel, active: Tab, color: Color) void {
        const names = [_][]const u8{ "List", if (panel == .disks) "Activity" else "Graph" };
        const edges = &self.tab_edges[@backingInt(panel)];
        var at = x;
        for (names, std.enums.values(Tab), 0..) |name, value, i| {
            edges[i] = @as(i32, outer.x_off) + at;
            const width: u16 = @intCast(name.len);
            if (at + width + 2 >= outer.width) break;
            table.text(outer, at, 0, width, name, .{ .fg = color, .reverse = value == active });
            outer.writeCell(at + width, 0, .{ .char = .{ .grapheme = " ", .width = 1 } });
            at += width + 1;
        }
        edges[2] = @as(i32, outer.x_off) + at;
    }

    fn drawGraph(self: *const Dashboard, win: vaxis.Window, arena: std.mem.Allocator, panel: Panel, series: []const chart.Series, max: f64, top: []const u8, legends: []const []const u8) !void {
        // The temperature graph writes its own legend.
        const legend_rows: u16 = @intCast(if (panel == .temperatures) 1 else legends.len);
        const plot = win.child(.{ .y_off = legend_rows, .height = win.height -| legend_rows });
        try chart.draw(plot, arena, &self.history, series, self.spans[@backingInt(panel)], max, top);
        for (legends, series[0..legends.len], 0..) |text, s, i| table.text(win, 0, @intCast(i), win.width, text, .{ .fg = s.color });
    }
};

fn panelDirection(key: vaxis.Key) ?Direction {
    const Key = vaxis.Key;
    for ([_]vaxis.Key.Modifiers{ .{ .shift = true }, .{ .ctrl = true } }) |mods| {
        for ([_]u21{ Key.left, Key.down, Key.up, Key.right }, std.enums.values(Direction)) |arrow, direction|
            if (key.matches(arrow, mods)) return direction;
    }
    for ("HJKL", std.enums.values(Direction)) |letter, direction| if (key.matches(letter, .{})) return direction;
    return null;
}

/// How far a key moves in a list, for the keys that every list shares.
fn listMove(key: vaxis.Key, page: usize) ?isize {
    const Key = vaxis.Key;
    const size: isize = @intCast(@max(1, page));
    const half: isize = @max(1, @divTrunc(size, 2));
    if (key.matchesAny(&.{ 'j', Key.down }, .{})) return 1;
    if (key.matchesAny(&.{ 'k', Key.up }, .{})) return -1;
    if (key.matches(Key.page_down, .{})) return size;
    if (key.matches(Key.page_up, .{})) return -size;
    if (key.matches('d', .{ .ctrl = true })) return half;
    if (key.matches('u', .{ .ctrl = true })) return -half;
    if (key.matches(Key.home, .{})) return std.math.minInt(isize);
    if (key.matches(Key.end, .{}) or key.matches('G', .{})) return std.math.maxInt(isize);
    return null;
}

/// Splits text into lines that fit. Long commands have few spaces, so it breaks anywhere.
fn wrap(arena: std.mem.Allocator, win: vaxis.Window, body: []const u8, width: u16) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var paragraphs = std.mem.splitScalar(u8, body, '\n');
    while (paragraphs.next()) |paragraph| {
        var start: usize = 0;
        var used: u16 = 0;
        var graphemes = vaxis.unicode.graphemeIterator(paragraph);
        while (graphemes.next()) |grapheme| {
            const cells = win.gwidth(grapheme.bytes(paragraph));
            if (used + cells > width) {
                try lines.append(arena, paragraph[start..grapheme.start]);
                start = grapheme.start;
                used = 0;
            }
            used += cells;
        }
        try lines.append(arena, paragraph[start..]);
    }
    return lines.items;
}

fn borderLabel(win: vaxis.Window, x: u16, title: []const u8, color: Color) void {
    const text_width = @min(win.gwidth(title), win.width -| x -| 3);
    if (text_width == 0) return;
    win.writeCell(x, 0, .{ .char = .{ .grapheme = " ", .width = 1 } });
    table.text(win, x + 1, 0, text_width, title, .{ .fg = color, .bold = true });
    win.writeCell(x + text_width + 1, 0, .{ .char = .{ .grapheme = " ", .width = 1 } });
}

/// Puts a label at the end of the top border, before the ones that are already there. Leaves it out when it doesn't fit.
fn rightLabel(win: vaxis.Window, title_end: u16, right: *u16, title: []const u8, color: Color) void {
    const width = win.gwidth(title) + 2;
    if (title_end + 1 + width > right.*) return;
    right.* -= width;
    borderLabel(win, right.*, title, color);
    right.* -= 1;
}

/// As much about the battery as fits, with the most important first.
fn batteryLabel(arena: std.mem.Allocator, battery: metrics.Battery, width: usize) ![]const u8 {
    const moving = battery.state == .charging or battery.state == .discharging;
    const parts = [_][]const u8{
        try std.fmt.allocPrint(arena, "Battery {d:.0}%", .{std.math.clamp(battery.percent, 0, 100)}),
        switch (battery.state) {
            .charging => ", charging",
            .discharging => "",
            .full => ", full",
            .idle => ", plugged in",
            .unknown => "",
        },
        if (battery.seconds) |seconds| try std.fmt.allocPrint(arena, ", {s} {s}", .{ try table.formatSeconds(arena, seconds), if (battery.state == .charging) "to full" else "left" }) else "",
        if (moving and (battery.watts orelse 0) >= 0.05) try std.fmt.allocPrint(arena, ", {d:.1}W", .{battery.watts.?}) else "",
        if (battery.health) |health| try std.fmt.allocPrint(arena, ", health {d:.0}%", .{health}) else "",
    };
    var label_text: []const u8 = "";
    for (parts) |part| {
        if (label_text.len + part.len > width) break;
        label_text = try std.mem.concat(arena, u8, &.{ label_text, part });
    }
    return label_text;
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

fn diskRate(arena: std.mem.Allocator, bytes: f64) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/s", .{try table.formatBytes(arena, std.math.lossyCast(u64, bytes))});
}

fn diskLabel(arena: std.mem.Allocator, name: []const u8, rate: ?f64) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}: {s}", .{ name, if (rate) |bytes| try diskRate(arena, bytes) else "N/A" });
}

fn netLabel(arena: std.mem.Allocator, name: []const u8, rate: ?f64, total: ?u64) ![]const u8 {
    const speed = if (rate) |bits| try bitRate(arena, bits) else "N/A";
    return std.fmt.allocPrint(arena, "{s}: {s}   All: {s}", .{ name, speed, if (total) |bytes| try table.formatBytes(arena, bytes) else "N/A" });
}

test "every dashboard cell belongs to one panel at minimum size" {
    const rects = layout(64, 20);
    for (0..20) |y| for (0..64) |x| {
        var count: usize = 0;
        for (rects) |r| count += @intFromBool(r.contains(@intCast(x), @intCast(y)));
        try std.testing.expectEqual(1, count);
    };
}

test "direction keys reach every panel" {
    const rects = layout(120, 40);
    try std.testing.expectEqual(.temperatures, neighbor(rects, .cpu, .down).?);
    try std.testing.expectEqual(.accelerators, neighbor(rects, .memory, .right).?);
    try std.testing.expectEqual(.temperatures, neighbor(rects, .accelerators, .right).?);
    try std.testing.expectEqual(.disks, neighbor(rects, .temperatures, .down).?);
    try std.testing.expectEqual(.processes, neighbor(rects, .disks, .down).?);
    try std.testing.expectEqual(.network, neighbor(rects, .processes, .left).?);
    try std.testing.expectEqual(.memory, neighbor(rects, .network, .up).?);
    try std.testing.expectEqual(.cpu, neighbor(rects, .memory, .up).?);
    try std.testing.expectEqual(null, neighbor(rects, .memory, .left));
    try std.testing.expectEqual(null, neighbor(rects, .cpu, .right));
}

test "the battery shows as much as fits" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const charging: metrics.Battery = .{ .percent = 28, .watts = 24, .health = 98, .seconds = 12960, .state = .charging };
    for ([_]usize{ 100, 48, 40, 12, 5 }, [_][]const u8{
        "Battery 28%, charging, 3h 36m to full, 24.0W, health 98%",
        "Battery 28%, charging, 3h 36m to full, 24.0W",
        "Battery 28%, charging, 3h 36m to full",
        "Battery 28%",
        "",
    }) |width, expected| try std.testing.expectEqualStrings(expected, try batteryLabel(arena.allocator(), charging, width));
    try std.testing.expectEqualStrings("Battery 100%, full", try batteryLabel(arena.allocator(), .{ .percent = 100, .watts = 0, .state = .full }, 100));
}

test "arguments" {
    try std.testing.expectEqual(Args{ .run = .auto }, parseArgs(&.{}));
    try std.testing.expectEqual(Args{ .run = .light }, parseArgs(&.{ "--theme", "light" }));
    try std.testing.expectEqual(Args{ .run = .dark }, parseArgs(&.{"--theme=dark"}));
    try std.testing.expectEqual(Args.help, parseArgs(&.{"-h"}));
    try std.testing.expectEqual(Args.version, parseArgs(&.{"--version"}));
    try std.testing.expectEqual(Args.update, parseArgs(&.{"update"}));
    try std.testing.expectEqual(Args.uninstall, parseArgs(&.{"uninstall"}));
    try std.testing.expectEqual(Args.invalid, parseArgs(&.{ "uninstall", "--help" }));
    try std.testing.expect(parseArgs(&.{"headless"}).headless.eql(.full));
    try std.testing.expect(parseArgs(&.{ "headless", "--filter=cpu,gpu" }).headless.eql(.initMany(&.{ .cpu, .gpu })));
    try std.testing.expect(parseArgs(&.{ "headless", "--filter", "memory" }).headless.eql(.initOne(.memory)));
    try std.testing.expectEqualStrings("fan", parseArgs(&.{ "headless", "--filter=fan" }).unknown_part);
    try std.testing.expectEqual(Args.invalid, parseArgs(&.{ "headless", "--theme=dark" }));
    try std.testing.expectEqual(Args.invalid, parseArgs(&.{ "--theme", "sepia" }));
    try std.testing.expectEqual(Args.invalid, parseArgs(&.{"--theme"}));
}

/// A dashboard with made-up data, and a way to press keys and draw it.
const TestDashboard = struct {
    sampler: metrics.Sampler,
    dashboard: Dashboard,

    fn init(self: *TestDashboard) !void {
        const gpa = std.testing.allocator;
        self.sampler = .init(gpa, std.testing.io);
        self.dashboard = .init(gpa, &self.sampler, .auto, try .init(gpa));
        const snapshot = try gpa.create(metrics.Snapshot);
        snapshot.* = .{ .arena = .init(gpa), .sample = .{ .time = .{ .nanoseconds = 0 }, .avg = 50, .rx = 1000 }, .core_count = 4, .ram = .{ .used = 1, .total = 2 } };
        errdefer snapshot.destroy();
        const arena = snapshot.arena.allocator();
        snapshot.battery = .{ .percent = 28, .watts = 24, .health = 98, .seconds = 12960, .state = .charging };
        snapshot.temps = try arena.dupe(table.Row, &.{try arena.dupe(Value, &.{ .{ .text = "die" }, .{ .celsius = 50 } })});
        snapshot.processes = try arena.dupe(processes.Process, &.{
            .{ .pid = 1, .start = 1, .name = "init", .cpu = 1, .command = "/sbin/init" },
            .{ .pid = 4000001, .parent = 1, .start = 2, .name = "Google Chrome", .cpu = 9, .command = "/opt/chrome --flag" },
            .{ .pid = 4000002, .parent = 4000001, .start = 3, .name = "Café", .cpu = 5, .command = "cafe" },
            .{ .pid = 4000003, .parent = 4000001, .start = 4, .name = "chrome_crashpad", .cpu = 0, .command = "crashpad" },
        });
        try self.dashboard.refresh(snapshot);
    }

    fn deinit(self: *TestDashboard) void {
        self.dashboard.deinit();
        self.sampler.deinit();
    }

    fn keys(self: *TestDashboard, text: []const u8) !void {
        var characters = (try std.unicode.Utf8View.init(text)).iterator();
        while (characters.nextCodepointSlice()) |bytes|
            try self.dashboard.press(.{ .codepoint = try std.unicode.utf8Decode(bytes), .text = bytes });
    }

    fn key(self: *TestDashboard, codepoint: u21, mods: vaxis.Key.Modifiers) !void {
        try self.dashboard.press(.{ .codepoint = codepoint, .mods = mods });
    }

    /// Draws one frame and returns its text.
    fn draw(self: *TestDashboard, arena: std.mem.Allocator, w: u16, h: u16) ![]const u8 {
        var screen: vaxis.Screen = try .init(arena, .{ .rows = h, .cols = w, .x_pixel = 0, .y_pixel = 0 });
        try self.dashboard.draw(.{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = w, .height = h, .screen = &screen }, arena);
        var text: std.ArrayList(u8) = .empty;
        for (0..h) |y| {
            for (0..w) |x| try text.appendSlice(arena, screen.readCell(@intCast(x), @intCast(y)).?.char.grapheme);
            try text.append(arena, '\n');
        }
        return text.items;
    }

    fn name(self: *TestDashboard, row: usize) []const u8 {
        return self.dashboard.procs.rows[row][1].text;
    }
};

test "an explicit theme overrides the detected background" {
    var t: TestDashboard = undefined;
    try t.init();
    defer t.deinit();
    try std.testing.expectEqual(&Theme.dark, t.dashboard.theme());
    t.dashboard.dark_background = false;
    try std.testing.expectEqual(&Theme.light, t.dashboard.theme());
    t.dashboard.mode = .dark;
    try std.testing.expectEqual(&Theme.dark, t.dashboard.theme());
}

test "searching filters processes by name while typing" {
    var t: TestDashboard = undefined;
    try t.init();
    defer t.deinit();
    t.dashboard.procs.selected = 3;
    try t.keys("/CHROME");
    try std.testing.expectEqual(2, t.dashboard.procs.rows.len);
    try std.testing.expectEqual(0, t.dashboard.procs.selected);
    try std.testing.expectEqualStrings("Google Chrome", t.name(0));
    try std.testing.expectEqualStrings("chrome_crashpad", t.name(1));

    try t.key('u', .{ .ctrl = true });
    try std.testing.expectEqual(4, t.dashboard.procs.rows.len);
    try t.keys("é");
    try std.testing.expectEqual(1, t.dashboard.procs.rows.len);
    try t.key(vaxis.Key.backspace, .{});
    try std.testing.expectEqual(0, t.dashboard.query_len);

    try t.keys(&@as([100]u8, @splat('q')));
    try std.testing.expect(!t.dashboard.quit);
    try std.testing.expectEqual(0, t.dashboard.procs.rows.len);
    // Nothing is selected, so these must not do anything.
    try t.key(vaxis.Key.enter, .{});
    try t.keys("ddwh ");
    try std.testing.expect(!t.dashboard.searching and t.dashboard.query_len == 64 and t.dashboard.overlay == null);
    try t.keys("/");
    try t.key(vaxis.Key.escape, .{});
    try std.testing.expect(!t.dashboard.searching and t.dashboard.query_len == 0);
    try std.testing.expectEqual(4, t.dashboard.procs.rows.len);
}

test "process views react to their keys" {
    var t: TestDashboard = undefined;
    try t.init();
    defer t.deinit();
    try t.keys("t");
    try std.testing.expectEqualStrings("init", t.name(0));
    try std.testing.expectEqualStrings("└─ Google Chrome", t.name(1));
    try t.keys("jh");
    try std.testing.expectEqual(2, t.dashboard.procs.rows.len);
    try std.testing.expectEqualStrings("└─ + Google Chrome", t.name(1));
    try t.keys(" ");
    try std.testing.expectEqual(4, t.dashboard.procs.rows.len);
    try t.keys("tP");
    try std.testing.expectEqualStrings("/opt/chrome --flag", t.name(0));
    try t.keys("PI");
    try std.testing.expectEqualStrings("chrome_crashpad", t.name(0));
    try t.keys("G");
    try std.testing.expectEqual(3, t.dashboard.procs.selected);
    try t.keys("gg");
    try std.testing.expectEqual(0, t.dashboard.procs.selected);
}

test "stopping asks first and reports processes that are gone" {
    var t: TestDashboard = undefined;
    try t.init();
    defer t.deinit();
    try t.keys("d");
    try std.testing.expectEqual(null, t.dashboard.overlay);
    // Another key in between starts over.
    try t.keys("jd");
    try std.testing.expectEqual(null, t.dashboard.overlay);
    try t.keys("kdd");
    const stop = t.dashboard.overlay.?.stop;
    try std.testing.expectEqualStrings("Google Chrome (4000001)", stop.name);
    try std.testing.expectEqual(1, stop.targets.len);
    try t.key(vaxis.Key.escape, .{});
    try std.testing.expectEqual(null, t.dashboard.overlay);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try t.keys("dd");
    try t.key(vaxis.Key.enter, .{});
    try std.testing.expect(t.dashboard.overlay.? == .stop);
    _ = try t.draw(arena.allocator(), 80, 24);
    // No system has a process with this pid and start time.
    try t.key(vaxis.Key.enter, .{});
    try std.testing.expect(std.mem.endsWith(u8, t.dashboard.overlay.?.text.body, "It has already ended."));
}

test "Enter only stops a process that the screen names" {
    var t: TestDashboard = undefined;
    try t.init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for (0..30) |h| for ([_]u16{ 1, 11, 12, 20, 45, 80 }) |w| {
        _ = arena.reset(.retain_capacity);
        try t.keys("dd");
        const screen = try t.draw(arena.allocator(), w, @intCast(h));
        try t.key(vaxis.Key.enter, .{});
        const sent = t.dashboard.overlay.? == .text;
        const named = std.mem.find(u8, screen, "Stop Google Chrome (4000001)?") != null and std.mem.find(u8, screen, processes.signals[0].name) != null;
        if (w >= 45) try std.testing.expectEqual(h >= 4, sent);
        if (w >= 45 and sent) try std.testing.expect(named);
        if (w < 12) try std.testing.expect(!sent);
        try t.key(vaxis.Key.escape, .{});
    };
}

test "tabs, zoom and freeze" {
    var t: TestDashboard = undefined;
    try t.init();
    defer t.deinit();
    t.dashboard.focus = .disks;
    try t.keys("+");
    try std.testing.expectEqual(60, t.dashboard.spans[@backingInt(Panel.disks)]);
    try t.keys("l+++++");
    try std.testing.expectEqual(chart.min_span, t.dashboard.spans[@backingInt(Panel.disks)]);
    try t.keys(&@as([100]u8, @splat('-')));
    try std.testing.expectEqual(chart.max_span, t.dashboard.spans[@backingInt(Panel.disks)]);
    try t.keys("=h");
    try std.testing.expectEqual(60, t.dashboard.spans[@backingInt(Panel.disks)]);
    try std.testing.expect(t.dashboard.activeTable() != null);
    try t.key(vaxis.Key.up, .{ .ctrl = true });
    try std.testing.expectEqual(.temperatures, t.dashboard.focus);
}

test "freezing keeps the graphs, and continuing fills them in" {
    var t: TestDashboard = undefined;
    try t.init();
    defer t.deinit();
    try t.keys("f");
    const wrapped = t.dashboard.history.samples.len + 5;
    for (1..wrapped) |i| {
        const snapshot = try std.testing.allocator.create(metrics.Snapshot);
        snapshot.* = .{ .arena = .init(std.testing.allocator), .sample = .{ .time = .{ .nanoseconds = @as(i96, i) * std.time.ns_per_s }, .rx = 2000 } };
        t.sampler.latest.store(snapshot, .release);
        try t.dashboard.handle(.snapshot);
    }
    const rx = [_]chart.Series{.{ .source = .rx, .color = .default }};
    try std.testing.expectEqual(1000, t.dashboard.history.peak(&rx, chart.max_span));
    try t.keys("f");
    const snapshot = try std.testing.allocator.create(metrics.Snapshot);
    snapshot.* = .{ .arena = .init(std.testing.allocator), .sample = .{ .time = .{ .nanoseconds = @as(i96, wrapped) * std.time.ns_per_s } } };
    t.sampler.latest.store(snapshot, .release);
    try t.dashboard.handle(.snapshot);
    try std.testing.expectEqual(2000, t.dashboard.history.peak(&rx, chart.max_span));
    try std.testing.expectEqual(t.dashboard.history.samples.len, t.dashboard.history.count);
}

test "the mouse wheel zooms the CPU graph and scrolls its list" {
    var t: TestDashboard = undefined;
    try t.init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    _ = try t.draw(arena.allocator(), 120, 40);
    var wheel: vaxis.Mouse = .{ .col = 10, .row = 4, .button = .wheel_down, .mods = .{}, .type = .press };
    try t.dashboard.handle(.{ .mouse = wheel });
    try std.testing.expectEqual(75, t.dashboard.spans[@backingInt(Panel.cpu)]);
    try std.testing.expectEqual(0, t.dashboard.cpus.selected);
    wheel.col = @intCast(t.dashboard.cpus.starts[0] + 1);
    try t.dashboard.handle(.{ .mouse = wheel });
    try std.testing.expectEqual(75, t.dashboard.spans[@backingInt(Panel.cpu)]);
    try std.testing.expectEqual(3, t.dashboard.cpus.selected);
}

test "every view draws at every size" {
    var t: TestDashboard = undefined;
    try t.init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "", "?", "\x1bdd", "\x1bt/x", "\x1b\x1bf", "e", "e" }, 0..) |text, step| {
        for (text) |c| if (c == '\x1b') try t.key(vaxis.Key.escape, .{}) else try t.keys(&.{c});
        if (step == 4) t.dashboard.tabs = @splat(.graph);
        for (0..44) |h| for ([_]u16{ 0, 1, 2, 5, 11, 12, 20, 24, 40, 63, 64, 65, 80, 100, 160, 260 }) |w| for (panels) |panel| {
            if (t.dashboard.expanded) t.dashboard.focus = panel else if (panel != .cpu) continue;
            _ = arena.reset(.retain_capacity);
            _ = try t.draw(arena.allocator(), w, @intCast(h));
        };
    }
}

test {
    _ = Theme;
    _ = chart;
    _ = headless;
    _ = metrics;
    _ = platform;
    _ = processes;
    _ = table;
    _ = update;
    _ = view;
}
