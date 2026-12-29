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
    switch (target.result.os.tag) {
        .macos => {
            app.addCSourceFile(.{ .file = b.path("src/darwin.c") });
            app.linkFramework("CoreFoundation", .{});
            app.linkFramework("IOKit", .{});
            app.linkSystemLibrary("IOReport", .{});
        },
        else => @panic("ztop currently supports only macOS"),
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
