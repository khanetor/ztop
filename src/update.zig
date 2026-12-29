//! `ztop update` and `ztop uninstall`. They work on the program that runs, wherever it is installed.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const version = @import("build").version;

const releases = "https://github.com/khanetor/ztop/releases";
const windows = builtin.os.tag == .windows;
const program = if (windows) "ztop.exe" else "ztop";

/// The file of a release for this system, or null when releases have none.
const archive: ?[]const u8 = switch (builtin.os.tag) {
    .macos => if (builtin.cpu.arch == .aarch64) "ztop-macos-arm64.tar.gz" else null,
    .linux => if (builtin.cpu.arch == .x86_64) "ztop-linux-x86_64.tar.gz" else null,
    .windows => if (builtin.cpu.arch == .x86_64) "ztop-windows-x86_64.tar.gz" else null,
    else => null,
};

pub const Outcome = union(enum) { ok: []const u8, failed: []const u8 };

/// `temp` is a directory for the old program on Windows.
pub fn update(arena: Allocator, io: Io, temp: ?[]const u8) !Outcome {
    const file = archive orelse return .{ .failed = "There is no ready-made ztop for this system. Build it from " ++ releases[0 .. releases.len - "/releases".len] ++ "\n" };
    const page = switch (try run(arena, io, .cwd(), &.{ try tool(arena, "curl"), "-fsSL", "--max-time", "30", "-o", if (windows) "NUL" else "/dev/null", "-w", "%{url_effective}", releases ++ "/latest" })) {
        .ok => |output| output,
        .failed => |message| return .{ .failed = message },
    };
    const newest = versionOf(page) orelse return .{ .failed = "Couldn't find the newest version on " ++ releases ++ "\n" };
    if (newest.order(try .parse(version)) != .gt) return .{ .ok = "ztop " ++ version ++ " is the newest version.\n" };

    const path = try installedPath(arena, io);
    const home = std.fs.path.dirname(path).?;
    if (windows) for ([_]?[]const u8{ home, temp }) |directory| deleteOld(io, directory orelse continue);
    // On the same disk as the program, so that it can take its place in one step.
    const work_path = try std.fmt.allocPrint(arena, "{s}{c}.ztop-update-{d}", .{ home, std.fs.path.sep, Io.Timestamp.now(io, .real).nanoseconds });
    // Fails when it exists, so that the cleanup only ever deletes ztop's own files.
    Io.Dir.cwd().createDir(io, work_path, .default_dir) catch |err| return refused(arena, "change", home, err);
    defer Io.Dir.cwd().deleteTree(io, work_path) catch {};
    const work = try Io.Dir.cwd().openDir(io, work_path, .{});
    defer work.close(io);
    const link = try std.fmt.allocPrint(arena, "{s}/download/v{f}/{s}", .{ releases, newest, file });
    switch (try run(arena, io, work, &.{ try tool(arena, "curl"), "-fsSL", "--max-time", "300", "-o", file, link })) {
        .ok => {},
        .failed => |message| return .{ .failed = message },
    }
    if (try install(arena, io, work, file, path, temp)) |failed| return failed;
    return .{ .ok = try std.fmt.allocPrint(arena, "Updated ztop from {s} to {f}.\n", .{ version, newest }) };
}

/// Unpacks the program and puts it in the place of the old one. Returns null when that worked.
fn install(arena: Allocator, io: Io, work: Io.Dir, file: []const u8, path: []const u8, temp: ?[]const u8) !?Outcome {
    switch (try run(arena, io, work, &.{ try tool(arena, "tar"), "-xzf", file, program })) {
        .ok => {},
        .failed => |message| return .{ .failed = message },
    }
    const old: ?[]const u8 = if (windows) moveAway(arena, io, path, temp) catch |err| return try refused(arena, "replace", path, err) else null;
    work.rename(program, .cwd(), path, io) catch |err| {
        if (old) |away| move(arena, away, path) catch
            return .{ .failed = try std.fmt.allocPrint(arena, "Couldn't replace {s}: {t}. The old ztop is now {s}. Move it back to keep using it.\n", .{ path, err, away }) };
        return try refused(arena, "replace", path, err);
    };
    return null;
}

/// Where the program is, after following links.
fn installedPath(arena: Allocator, io: Io) ![]const u8 {
    return Io.Dir.cwd().realPathFileAlloc(io, try std.process.executablePathAlloc(io, arena), arena);
}

pub fn uninstall(arena: Allocator, io: Io, temp: ?[]const u8) !Outcome {
    const path = try installedPath(arena, io);
    if (windows) {
        const away = moveAway(arena, io, path, temp) catch |err| return refused(arena, "remove", path, err);
        return .{ .ok = try std.fmt.allocPrint(arena, "Removed {s}. Windows can't delete a program while it runs, so you can still delete {s}.\n", .{ path, away }) };
    } else Io.Dir.cwd().deleteFile(io, path) catch |err| return refused(arena, "remove", path, err);
    return .{ .ok = try std.fmt.allocPrint(arena, "Removed {s}. ztop keeps no other files.\n", .{path}) };
}

/// Windows starts programs from the current directory first, and anyone could have put a `curl.exe` there.
fn tool(arena: Allocator, comptime name: []const u8) ![]const u8 {
    if (!windows) return name;
    var directory: [260]u16 = undefined;
    const length = GetSystemDirectoryW(&directory, directory.len);
    if (length == 0 or length > directory.len) return error.Unexpected;
    return std.fmt.allocPrint(arena, "{f}\\" ++ name ++ ".exe", .{std.unicode.fmtUtf16Le(directory[0..length])});
}
extern "kernel32" fn GetSystemDirectoryW(buffer: [*]u16, size: u32) callconv(.winapi) u32;

const old_prefix = "ztop-old-";

/// Deletes programs that earlier updates moved away.
fn deleteOld(io: Io, directory: []const u8) void {
    const dir = Io.Dir.cwd().openDir(io, directory, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var entries = dir.iterate();
    while (entries.next(io) catch return) |entry|
        if (std.mem.startsWith(u8, entry.name, old_prefix)) dir.deleteFile(io, entry.name) catch {};
}

/// Windows can't delete a program that runs, but it can move it.
fn moveAway(arena: Allocator, io: Io, path: []const u8, temp: ?[]const u8) ![]const u8 {
    const name = try std.fmt.allocPrint(arena, old_prefix ++ "{d}.exe", .{Io.Timestamp.now(io, .real).nanoseconds});
    if (temp) |directory| {
        const away = try std.fs.path.join(arena, &.{ directory, name });
        // Fails when the temporary directory is on another disk.
        if (move(arena, path, away)) return away else |_| {}
    }
    const away = try std.fs.path.join(arena, &.{ std.fs.path.dirname(path).?, name });
    try move(arena, path, away);
    return away;
}

/// std's `rename` fails with `FileBusy` for a program that runs, at least in Wine.
fn move(arena: Allocator, from: []const u8, to: []const u8) !void {
    const wide_from = try std.unicode.wtf8ToWtf16LeAllocZ(arena, from);
    const wide_to = try std.unicode.wtf8ToWtf16LeAllocZ(arena, to);
    if (MoveFileExW(wide_from, wide_to, 0) != 0) return;
    const access_denied = 5;
    return if (GetLastError() == access_denied) error.AccessDenied else error.MoveFailed;
}
extern "kernel32" fn MoveFileExW(from: [*:0]const u16, to: [*:0]const u16, flags: u32) callconv(.winapi) i32;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;

fn refused(arena: Allocator, action: []const u8, path: []const u8, err: anyerror) !Outcome {
    const advice = if (windows) "Try again in a terminal that runs as administrator." else "Try again with sudo.";
    return .{ .failed = switch (err) {
        error.AccessDenied, error.PermissionDenied => try std.fmt.allocPrint(arena, "You don't have permission to {s} {s}. {s}\n", .{ action, path, advice }),
        else => try std.fmt.allocPrint(arena, "Couldn't {s} {s}: {t}\n", .{ action, path, err }),
    } };
}

/// The version at the end of a release's address. Only accepts plain numbers, because it becomes part of a link.
fn versionOf(page: []const u8) ?std.SemanticVersion {
    const tag = "/releases/tag/v";
    const start = std.mem.find(u8, page, tag) orelse return null;
    const found = std.SemanticVersion.parse(std.mem.trim(u8, page[start + tag.len ..], " \r\n")) catch return null;
    return if (found.pre == null and found.build == null) found else null;
}

fn run(arena: Allocator, io: Io, directory: Io.Dir, argv: []const []const u8) !Outcome {
    const result = std.process.run(arena, io, .{
        .argv = argv,
        .cwd = if (directory.handle == Io.Dir.cwd().handle) .inherit else .{ .dir = directory },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch |err| return switch (err) {
        error.FileNotFound => .{ .failed = try std.fmt.allocPrint(arena, "This needs {s}, which isn't installed.\n", .{argv[0]}) },
        else => err,
    };
    if (result.term == .exited and result.term.exited == 0) return .{ .ok = result.stdout };
    return .{ .failed = try std.fmt.allocPrint(arena, "{s} failed. {s}\n", .{ argv[0], std.mem.trim(u8, result.stderr, " \r\n") }) };
}

test "the newest version comes from the address of the release" {
    const found = versionOf("https://github.com/khanetor/ztop/releases/tag/v0.10.2\n").?;
    try std.testing.expectEqual(.gt, found.order(try .parse("0.9.9")));
    for ([_][]const u8{ "", releases, releases ++ "/tag/v", releases ++ "/tag/v1.0.0-rc1", releases ++ "/tag/v1/../../x" }) |page|
        try std.testing.expectEqual(null, versionOf(page));
}

test "only old programs get deleted" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    for ([_][]const u8{ old_prefix ++ "1.exe", "ztop.exe", "notes.txt" }) |name| try temporary.dir.writeFile(io, .{ .sub_path = name, .data = "" });
    const root = try temporary.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    deleteOld(io, root);
    try std.testing.expectError(error.FileNotFound, temporary.dir.access(io, old_prefix ++ "1.exe", .{}));
    try temporary.dir.access(io, "ztop.exe", .{});
    try temporary.dir.access(io, "notes.txt", .{});
}

test "an update replaces the program, and a broken download keeps it" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(io, ".", arena);
    const path = try std.fs.path.join(arena, &.{ root, "installed" });
    try temporary.dir.createDirPath(io, "work");
    const work = try temporary.dir.openDir(io, "work", .{});
    defer work.close(io);

    try temporary.dir.writeFile(io, .{ .sub_path = "installed", .data = "old" });
    try work.writeFile(io, .{ .sub_path = "broken.tar.gz", .data = "not an archive" });
    try std.testing.expect(try install(arena, io, work, "broken.tar.gz", path, root) != null);
    try std.testing.expectEqualStrings("old", try temporary.dir.readFileAlloc(io, "installed", arena, .limited(100)));

    try work.writeFile(io, .{ .sub_path = program, .data = "new" });
    try std.testing.expect(try run(arena, io, work, &.{ try tool(arena, "tar"), "-czf", "good.tar.gz", program }) == .ok);
    try work.deleteFile(io, program);
    try std.testing.expectEqual(null, try install(arena, io, work, "good.tar.gz", path, root));
    try std.testing.expectEqualStrings("new", try temporary.dir.readFileAlloc(io, "installed", arena, .limited(100)));
}
