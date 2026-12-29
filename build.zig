const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const vaxis = b.dependency("vaxis", .{ .target = target, .optimize = optimize });
    const app = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "vaxis", .module = vaxis.module("vaxis") }},
    });
    const options = b.addOptions();
    options.addOption([]const u8, "version", @import("build.zig.zon").version);
    app.addOptions("build", options);
    switch (target.result.os.tag) {
        .macos => {
            const c = importC(b, app, &.{
                "CoreFoundation/CoreFoundation.h",
                "IOKit/IOBSD.h",
                "IOKit/IOKitLib.h",
                "libproc.h",
                "mach/mach.h",
                "net/if.h",
                "net/if_mib.h",
                "sys/mount.h",
                "sys/socket.h",
                "sys/sysctl.h",
            });
            // Zig only finds the SDK by itself when the target has no macOS version.
            const sdk = std.mem.trim(u8, b.run(&.{ "xcrun", "--show-sdk-path" }), "\n");
            const frameworks: std.Build.LazyPath = .{ .cwd_relative = b.pathJoin(&.{ sdk, "System/Library/Frameworks" }) };
            c.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr/include" }) });
            c.addSystemFrameworkPath(frameworks);
            app.addSystemFrameworkPath(frameworks);
            app.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr/lib" }) });
            app.linkFramework("CoreFoundation", .{});
            app.linkFramework("IOKit", .{});
            app.linkSystemLibrary("IOReport", .{});
        },
        .linux => {},
        .windows => {
            _ = importC(b, app, &.{
                "winsock2.h",
                "ws2ipdef.h",
                "windows.h",
                "iphlpapi.h",
                "netioapi.h",
                "powrprof.h",
                "psapi.h",
                "tlhelp32.h",
                "winioctl.h",
                "winternl.h",
            });
            for ([_][]const u8{ "advapi32", "iphlpapi", "ntdll", "powrprof" }) |library| app.linkSystemLibrary(library, .{});
        },
        else => @panic("ztop supports macOS, Linux and Windows"),
    }
    const exe = b.addExecutable(.{ .name = "ztop", .root_module = app });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Run the app").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = app });
    b.step("test", "Run tests").dependOn(&b.addRunArtifact(tests).step);
}

/// Makes system headers available as `@import("c")`.
fn importC(b: *std.Build, module: *std.Build.Module, headers: []const []const u8) *std.Build.Step.TranslateC {
    var source: []const u8 = "";
    for (headers) |header| source = b.fmt("{s}#include <{s}>\n", .{ source, header });
    const translated = b.addTranslateC(.{
        .root_source_file = b.addWriteFiles().add("c.h", source),
        .target = module.resolved_target.?,
        .optimize = module.optimize.?,
    });
    module.addImport("c", translated.createModule());
    return translated;
}
