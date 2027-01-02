//! Bounds promised by the second header of rootshell's single-pixel cursor
//! shaders. Coordinates are Metal pixels. The cursor's y is its bottom edge.
const std = @import("std");
const damage = @import("damage.zig");

pub const Kind = enum {
    quad, // Warp, Sweep, Tail
    bloom, // Neon and Aurora
    radial, // Blaze's accent extends beyond its parallelogram
    strip, // tapered Blaze, Frozen and the two smears
    halo, // Blaze without a trail
    ribbon, // Silk
    arc, // Tesla Coil

    pub fn parse(src: []const u8) ?Kind {
        var lines = std.mem.splitScalar(u8, src, '\n');
        _ = lines.next();
        const line = lines.next() orelse return null;
        const prefix = "// rootshell: cursor-local ";
        if (!std.mem.startsWith(u8, line, prefix)) return null;
        return std.meta.stringToEnum(Kind, line[prefix.len..]);
    }

    /// Skip animation wakes for short moves the shader rejects. Stay a
    /// fraction of a pixel inside the threshold for normalized float math.
    pub fn animates(self: Kind, cur: Rect, prev: Rect) bool {
        const d = center(prev) - center(cur);
        return switch (self) {
            .quad, .bloom => length(d) + 0.01 >= 1.5 * cur[3],
            .radial => length(d) + 0.01 >= 1.5 * @max(cur[2], cur[3]),
            .arc => d[0] != 0 or d[1] != 0,
            else => cur[0] != prev[0] or cur[1] != prev[1],
        };
    }

    pub fn bounds(self: Kind, cur: Rect, prev: Rect, width: u32, height: u32, animating: bool) ?Bounds {
        const h: f32 = @floatFromInt(height);
        const unit = @max(cur[2], cur[3]);
        const size = @max(unit, prev[2], prev[3]);
        const a = center(cur);
        const delta = center(prev) - a;
        var b = center(prev);
        // Include changes of shape, antialiasing and pixel rounding.
        var pad: f32 = size + 3;
        switch (self) {
            .quad => {},
            .bloom => pad += 0.03 * h,
            .radial => {
                b = a;
                pad += length(delta);
            },
            .strip => {
                // The swept rectangles use origins, not centers.
                const move = Vec{ prev[0] - cur[0], prev[1] - cur[1] };
                b = a + move * splat(@min(1, 8 * unit / @max(0.5, length(move))));
            },
            .halo => b = a,
            .ribbon => {
                b = a + delta * splat(@min(1, 6 * unit / @max(0.5, length(delta))));
                // The ribbon's local box extends by its margin on both axes.
                pad += @max(2, 0.5 * unit);
            },
            .arc => {
                if (animating) {
                    b = a + delta * splat(2.5);
                    pad += 0.025 * h; // 0.04 noise + 0.008 thickness in NDC
                } else {
                    // Tesla tints the current cursor plus a 0.01 NDC fringe.
                    // Each target retains its own previous arc as damage.
                    b = a;
                    pad = 0.5 * unit + 0.005 * h + 1;
                }
            },
        }
        const limit = Vec{ @floatFromInt(width), h };
        const lo = @floor(@max(splat(0), @min(a, b) - splat(pad)));
        const hi = @ceil(@min(limit, @max(a, b) + splat(pad)));
        if (hi[0] <= lo[0] or hi[1] <= lo[1]) return null;
        return .{
            .x = @intFromFloat(lo[0]),
            .y = @intFromFloat(lo[1]),
            .width = @intFromFloat(hi[0] - lo[0]),
            .height = @intFromFloat(hi[1] - lo[1]),
        };
    }
};

const Rect = [4]f32;
const Vec = @Vector(2, f32);

fn splat(v: f32) Vec {
    return @splat(v);
}

fn center(rect: Rect) Vec {
    return .{ rect[0] + rect[2] * 0.5, rect[1] - rect[3] * 0.5 };
}

fn length(v: Vec) f32 {
    return @sqrt(@reduce(.Add, v * v));
}

pub const Bounds = struct {
    x: u32,
    y: u32,
    width: u32,
    height: u32,

    /// Inverse of damage.stripPixels. Include padding in the outer rows.
    pub fn mark(self: Bounds, dirty: *damage.Rows, rows: usize, cell_height: u32, top: i64) void {
        if (rows == 0 or cell_height == 0) return dirty.markFull();
        const first = @divFloor(@as(i64, self.y) - top, cell_height);
        const last = @divFloor(@as(i64, self.y + self.height - 1) - top, cell_height);
        dirty.mark(@min(rows - 1, @as(usize, @intCast(@max(0, first)))), @intCast(@max(0, last)), rows);
    }
};

test "cursor-local opt-in and movement thresholds" {
    const expect = std.testing.expect;
    try expect(Kind.parse("// rootshell: cursor-trail\n// rootshell: cursor-local quad\n") == .quad);
    try expect(Kind.parse("// rootshell: cursor-trail\n") == null);
    const cur: Rect = .{ 50, 100, 12, 24 };
    try expect(!Kind.quad.animates(cur, .{ 62, 100, 12, 24 }));
    try expect(Kind.bloom.animates(cur, .{ 98, 100, 12, 24 }));
    try expect(Kind.strip.animates(cur, .{ 62, 100, 12, 24 }));
    try expect(!Kind.ribbon.animates(cur, .{ 50, 100, 2, 24 }));
}

test "cursor-local bounds include caps, extended arc, radial accent and edge padding" {
    const expect = std.testing.expect;
    const cur: Rect = .{ 100, 100, 10, 20 };
    const prev: Rect = .{ 300, 100, 10, 20 };
    const arc = Kind.arc.bounds(cur, prev, 800, 600, true).?;
    try expect(arc.x + arc.width >= 605 + 15);
    const fire = Kind.radial.bounds(cur, prev, 800, 600, true).?;
    try expect(fire.y == 0 and fire.height >= 290);
    const halo = Kind.halo.bounds(cur, prev, 800, 600, true).?;
    try expect(halo.x + halo.width < 150);
    const strip = Kind.strip.bounds(cur, prev, 800, 600, true).?;
    try expect(strip.x + strip.width >= 265 and strip.x + strip.width < 300);
    var dirty: damage.Rows = .empty;
    fire.mark(&dirty, 25, 20, 40);
    try expect(dirty.bits.isSet(0) and dirty.bits.isSet(13));
    dirty.clear();
    const bottom: Bounds = .{ .x = 1, .y = 590, .width = 5, .height = 10 };
    bottom.mark(&dirty, 25, 20, 40);
    try expect(dirty.bits.isSet(24));
}

test "cursor-local expired arc only damages the tint, preserving the previous damage once" {
    const cur: Rect = .{ 30, 60, 10, 20 };
    const prev: Rect = .{ 740, 580, 50, 80 };
    const arc = Kind.arc.bounds(cur, prev, 800, 600, true).?;
    const tint = Kind.arc.bounds(cur, prev, 800, 600, false).?;
    try std.testing.expectEqual(Kind.arc.bounds(cur, cur, 800, 600, false).?, tint);
    try std.testing.expect(tint.y <= 37 and tint.y + tint.height >= 63);
    var dirty: damage.Rows = .empty;
    arc.mark(&dirty, 30, 20, 0);
    tint.mark(&dirty, 30, 20, 0);
    try std.testing.expect(dirty.bits.isSet(28));
    dirty.clear();
    tint.mark(&dirty, 30, 20, 0);
    try std.testing.expect(dirty.count() <= 3 and !dirty.bits.isSet(28));
}
