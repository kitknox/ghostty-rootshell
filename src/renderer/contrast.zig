//! ROOTSHELL: color-preserving contrast for resolved terminal cells.
//! Only visited for dirty rows. No allocations, locks or per-frame GPU work.
const std = @import("std");
const RGB = @import("../terminal/main.zig").color.RGB;
const cell = @import("cell.zig");

pub const Ink = packed struct(u32) { rgb: RGB, alpha: u8 = 255 };

pub fn eligible(cp: u21) bool {
    if (cp < 0x80) return cp >= 0x20;
    return switch (cp) {
        // Technical symbols, geometric shapes, Braille, and pictographs.
        0x2300...0x23ff, 0x25a0...0x25ff, 0x2800...0x28ff, 0x1f900...0x1faff => false,
        else => !cell.noMinContrast(cp) and !cell.isSymbol(cp),
    };
}

const linear = blk: {
    @setEvalBranchQuota(200000);
    var table: [256]f64 = undefined;
    for (&table, 0..) |*slot, i| {
        const x = @as(f64, @floatFromInt(i)) / 255;
        slot.* = if (x <= 0.04045) x / 12.92 else std.math.pow(f64, (x + 0.055) / 1.055, 2.4);
    }
    break :blk table;
};

pub const Space = struct {
    p3: bool = false,
    linear_blend: bool = false,

    fn luminance(self: Space, c: RGB) f64 {
        const r = linear[c.r];
        const g = linear[c.g];
        const b = linear[c.b];
        return if (self.p3)
            0.2289745641 * r + 0.6917385218 * g + 0.0792869141 * b
        else
            0.2126 * r + 0.7152 * g + 0.0722 * b;
    }

    fn blend(self: Space, fg: u8, bg: u8, alpha: u8) u8 {
        const a: u32 = alpha;
        if (!self.linear_blend) return @intCast((fg * a + bg * (255 - a) + 127) / 255);
        const t = @as(f64, @floatFromInt(alpha)) / 255;
        const value = linear[bg] + (linear[fg] - linear[bg]) * t;
        // Invert the transfer table without a runtime pow.
        var lo: u8 = @min(fg, bg);
        var hi: u8 = @max(fg, bg);
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (value < (linear[mid] + linear[mid + 1]) * 0.5)
                hi = mid
            else
                lo = mid + 1;
        }
        return lo;
    }

    pub fn composite(self: Space, ink: Ink, bg: RGB) RGB {
        return switch (ink.alpha) {
            0 => bg,
            255 => ink.rgb,
            else => .{
                .r = self.blend(ink.rgb.r, bg.r, ink.alpha),
                .g = self.blend(ink.rgb.g, bg.g, ink.alpha),
                .b = self.blend(ink.rgb.b, bg.b, ink.alpha),
            },
        };
    }
};

/// Direct mapped, per renderer. All inputs are compared, including opacity
/// and output mode. A collision only evicts an entry. Zero alpha bypasses
/// the cache so the all-zero key always denotes an empty entry.
pub const Cache = struct {
    const Entry = struct { key: u64 = 0, ink: Ink = undefined };
    entries: [512]Entry = @splat(.{}),
    target: f64 = 4.5,

    pub fn resolve(self: *Cache, ink: Ink, bg: RGB, space: Space) Ink {
        if (ink.alpha == 0) return ink;
        const key = @as(u64, @as(u32, @bitCast(ink))) |
            (@as(u64, @as(u24, @bitCast(bg))) << 32) |
            (@as(u64, @intFromBool(space.p3)) << 56) |
            (@as(u64, @intFromBool(space.linear_blend)) << 57);
        const index = (key *% 0x9e3779b97f4a7c15) >> 55;
        const slot = &self.entries[index];
        if (slot.key != key) slot.* = .{ .key = key, .ink = adjust(ink, bg, space, self.target) };
        return slot.ink;
    }
};

fn meets(a: f64, b: f64, target: f64) bool {
    return @max(a, b) + 0.05 >= target * (@min(a, b) + 0.05);
}

// Linear blending commutes with the luminance dot product. Avoid three
// inverse transfer functions per probe on linear and EDR targets.
fn visibleY(ink: Ink, bg: RGB, space: Space, fg_y: f64, bg_y: f64) f64 {
    if (ink.alpha == 255) return fg_y;
    if (!space.linear_blend) return space.luminance(space.composite(ink, bg));
    const a = @as(f64, @floatFromInt(ink.alpha)) / 255;
    return bg_y + (fg_y - bg_y) * a;
}

fn adjust(ink: Ink, bg: RGB, space: Space, target: f64) Ink {
    const y = space.luminance(bg);
    const fg_y = space.luminance(ink.rgb);
    if (meets(visibleY(ink, bg, space, fg_y, y), y, target)) return ink;

    // Respect dim styling. If the original color can pass, increase only
    // its opacity, stopping at the first passing step of the search.
    if (ink.alpha < 255 and meets(fg_y, y, target)) {
        var low = ink.alpha;
        var high: u8 = 255;
        while (high - low > 1) {
            const mid = low + (high - low) / 2;
            const trial: Ink = .{ .rgb = ink.rgb, .alpha = mid };
            if (meets(visibleY(trial, bg, space, fg_y, y), y, target)) high = mid else low = mid;
        }
        return .{ .rgb = ink.rgb, .alpha = high };
    }

    const dark = meets(0, y, target);
    const light = meets(1, y, target);
    if (!dark and !light) {
        // Only possible for explicitly configured higher ratios.
        return .{ .rgb = if ((y + 0.05) * (y + 0.05) >= 1.05 * 0.05) .{} else white };
    }
    const darker = if (dark) search(ink.rgb, space, y, target, false) else null;
    const lighter = if (light) search(ink.rgb, space, y, target, true) else null;
    if (darker) |d| {
        if (lighter) |l| {
            if (distance(ink.rgb, l) < distance(ink.rgb, d)) return .{ .rgb = l };
        }
        return .{ .rgb = d };
    }
    return .{ .rgb = lighter.? };
}

const white: RGB = .{ .r = 255, .g = 255, .b = 255 };

fn distance(a: RGB, b: RGB) u32 {
    const r = @as(i32, a.r) - b.r;
    const g = @as(i32, a.g) - b.g;
    const bl = @as(i32, a.b) - b.b;
    return @intCast(r * r + g * g + bl * bl);
}

fn invert(c: RGB) RGB {
    return .{ .r = 255 - c.r, .g = 255 - c.g, .b = 255 - c.b };
}

/// Work in distances from the desired endpoint. Move all channels by
/// the same amount while in gamut (constant RGB chroma and hue). Once
/// one hits the boundary, shrink the remaining span without hue clipping.
/// The largest channel distance is an integer, so eight probes suffice.
fn search(rgb: RGB, space: Space, y: f64, target: f64, lighten: bool) RGB {
    const c = if (lighten) invert(rgb) else rgb;
    const min = @min(c.r, c.g, c.b);
    const max = @max(c.r, c.g, c.b);
    const span = max - min;
    var low: u8 = 0;
    var high = max;
    var best: RGB = if (lighten) white else .{};
    while (high - low > 1) {
        const mid = low + (high - low) / 2;
        var trial: RGB = undefined;
        inline for (.{ "r", "g", "b" }) |name| {
            const v = @field(c, name);
            @field(trial, name) = if (mid >= span)
                v - (max - mid)
            else
                @intCast((@as(u32, v - min) * mid + span / 2) / span);
        }
        if (lighten) trial = invert(trial);
        if (meets(space.luminance(trial), y, target)) {
            low = mid;
            best = trial;
        } else high = mid;
    }
    return best;
}

test "text contrast preserves color, graphics and readable ink" {
    const expect = std.testing.expect;
    var cache: Cache = .{};
    const blue: Ink = .{ .rgb = .{ .r = 55, .g = 90, .b = 130 } };
    const bg: RGB = .{ .r = 30, .g = 30, .b = 30 };
    const fixed = cache.resolve(blue, bg, .{});
    try expect(fixed.rgb.contrast(bg) >= 4.5);
    try expect(fixed.rgb.b - fixed.rgb.r == 75);
    try expect(cache.resolve(blue, white, .{}).rgb == blue.rgb);
    try expect(cache.resolve(blue, bg, .{}) == fixed);
    try expect(cache.resolve(fixed, bg, .{}) == fixed);
    try expect(eligible('A') and eligible('漢') and eligible('λ'));
    for ([_]u21{ 0, 0x2500, 0x2588, 0x2801, 0xe0b0, 0xf101, 0x1f600, 0x1fb00 }) |cp|
        try expect(!eligible(cp));
}

test "text contrast faint and transparent ink" {
    var cache: Cache = .{};
    const faint: Ink = .{ .rgb = white, .alpha = 32 };
    const native = cache.resolve(faint, .{}, .{});
    const blended = cache.resolve(faint, .{}, .{ .linear_blend = true });
    try std.testing.expect(native.alpha == 117 and blended.alpha == 45);
    try std.testing.expect(cache.resolve(.{ .rgb = white, .alpha = 0 }, .{}, .{}).alpha == 0);
    try std.testing.expect(cache.resolve(native, .{}, .{}) == native);
}

test "text contrast threshold, cache churn and gamut edges" {
    var cache: Cache = .{};
    for ([_]bool{ false, true }) |p3| {
        const space: Space = .{ .p3 = p3 };
        for (0..256) |i| {
            const x: u8 = @intCast(i);
            const bg: RGB = .{ .r = x, .g = x, .b = x };
            for (0..256) |j| {
                const v: u8 = @intCast(j);
                const rgb: RGB = .{ .r = v, .g = v, .b = v };
                const ink: Ink = .{ .rgb = if (p3) .{ .r = v, .g = x, .b = 255 - v } else rgb };
                const result = cache.resolve(ink, bg, space);
                try std.testing.expect(meets(space.luminance(result.rgb), space.luminance(bg), 4.5));
                if (meets(space.luminance(ink.rgb), space.luminance(bg), 4.5))
                    try std.testing.expect(result == ink);
            }
        }
    }
}

test "text contrast maintains the floor across color spaces, opacity and collisions" {
    var cache: Cache = .{};
    var seed: u32 = 42;
    for (0..20000) |i| {
        seed = seed *% 1664525 +% 1013904223;
        const bg: RGB = @bitCast(@as(u24, @truncate(seed >> 8)));
        seed = seed *% 1664525 +% 1013904223;
        const ink: Ink = @bitCast(seed | 0x01000000);
        const space: Space = .{ .linear_blend = i & 1 != 0, .p3 = i & 2 != 0 };
        const output = cache.resolve(ink, bg, space);
        const y = space.luminance(bg);
        try std.testing.expect(meets(visibleY(output, bg, space, space.luminance(output.rgb), y), y, 4.5));
        try std.testing.expect(cache.resolve(output, bg, space) == output);
        try std.testing.expect(output.alpha >= ink.alpha);
    }
}

test "text contrast high minimum chooses the most legible endpoint when impossible" {
    var cache: Cache = .{ .target = 21 };
    const gray: RGB = .{ .r = 128, .g = 128, .b = 128 };
    try std.testing.expect(cache.resolve(.{ .rgb = gray }, gray, .{}).rgb == RGB{});
    try std.testing.expect(cache.resolve(.{ .rgb = gray }, .{}, .{}).rgb == white);
}
