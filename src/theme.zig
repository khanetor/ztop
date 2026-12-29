const std = @import("std");
const vaxis = @import("vaxis");
const Color = vaxis.Cell.Color;

pub const Mode = enum { auto, dark, light };

text: Color,
highlight: Color,
selected_text: Color,
header: Color,
avg: Color,
all: Color,
ram: Color,
swap: Color,
gpu: Color,
ane: Color,
rx: Color,
tx: Color,
cores: []const Color,

const Theme = @This();

/// The palettes follow bottom's `default` and `default-light` themes, apart from the GPU and ANE colors.
pub const dark: Theme = .{
    .text = ansi(7),
    .highlight = ansi(12),
    .selected_text = ansi(0),
    .header = ansi(12),
    .avg = ansi(1),
    .all = ansi(2),
    .ram = ansi(13),
    .swap = ansi(11),
    .gpu = ansi(10),
    .ane = ansi(14),
    .rx = ansi(13),
    .tx = ansi(11),
    .cores = &.{ ansi(13), ansi(11), ansi(14), ansi(10), ansi(12), ansi(6), ansi(2), ansi(4) },
};

pub const light: Theme = .{
    .text = ansi(0),
    .highlight = ansi(12),
    .selected_text = ansi(15),
    .header = ansi(0),
    .avg = ansi(1),
    .all = ansi(2),
    .ram = ansi(4),
    .swap = ansi(1),
    .gpu = ansi(2),
    .ane = ansi(5),
    .rx = ansi(4),
    .tx = ansi(1),
    .cores = &.{ ansi(13), ansi(12), ansi(9), ansi(6), ansi(2), ansi(4), ansi(1) },
};

fn ansi(index: u8) Color {
    return .{ .index = index };
}

pub fn isDark(background: [3]u8) bool {
    const r, const g, const b = background;
    return @as(u32, r) * 299 + @as(u32, g) * 587 + @as(u32, b) * 114 < 128 * 1000;
}

test "backgrounds are classified by perceived brightness" {
    try std.testing.expect(isDark(.{ 0, 0, 0 }));
    try std.testing.expect(isDark(.{ 0x28, 0x2c, 0x34 }));
    try std.testing.expect(isDark(.{ 0, 0, 255 }));
    try std.testing.expect(!isDark(.{ 255, 255, 255 }));
    try std.testing.expect(!isDark(.{ 0xfd, 0xf6, 0xe3 }));
}
