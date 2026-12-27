//! ROOTSHELL-CURSOR: where the cursor is drawn in its cell. Rounded cursors
//! and the shapes with no font sprite are drawn by the text shader from this
//! geometry, so changing them never touches the font atlas.
const std = @import("std");
const font = @import("../font/main.zig");
const RGB = @import("../terminal/color.zig").RGB;
const CursorStyle = @import("cursor.zig").Style;

/// How the shader fills the cursor's rect. Matches CursorShape in
/// shaders.metal.
pub const Shape = enum(u32) {
    /// The cursor is a glyph from the font atlas, or there is none.
    none = 0,
    fill = 1,
    outline = 2,
    corners = 3,
    ibeam = 4,
};

pub const Options = struct {
    metrics: font.Metrics,

    /// Two cells wide.
    wide: bool = false,

    /// 0 is square and 1 is a full pill.
    roundness: f64 = 0,

    /// The user's `adjust-cursor-thickness`.
    thickness_adjust: ?font.Metrics.Modifier = null,

    /// Space left of the cell before the surface's edge.
    space_left: u32 = std.math.maxInt(u16),
};

/// Pixels, relative to the top left of the cell.
pub const Geometry = struct {
    shape: Shape,
    /// Whether the shader has to draw it. Otherwise the font sprite with the
    /// same rect does.
    drawn: bool,
    x: i32,
    y: i32,
    width: u32,
    height: u32,
    radius: f32,
    thickness: u32,
};

/// Returns null for the cursors that are glyphs (the lock and `#`).
pub fn geometry(style: CursorStyle, opts: Options) ?Geometry {
    const metrics = opts.metrics;
    const roundness: f32 = @floatCast(std.math.clamp(opts.roundness, 0, 1));
    const drawn = roundness > 0 or style == .corners or style == .ibeam;

    // A sprite is one pixel thick by default, which is too thin to round.
    const thickness: u32 = if (drawn) thickness: {
        const cell_height: f64 = @floatFromInt(metrics.cell_height);
        // Outlines cross the letter in the cell, so they stay finer.
        const share: f64 = switch (style) {
            .block_hollow, .corners => 0.06,
            else => 0.09,
        };
        const base: u32 = @intFromFloat(@max(2, @round(cell_height * share)));
        const adjusted = if (opts.thickness_adjust) |m| m.apply(base) else base;
        break :thickness std.math.clamp(adjusted, 1, @max(1, metrics.cell_width / 2));
    } else metrics.cursor_thickness;

    const cell_width = metrics.cell_width * @as(u32, if (opts.wide) 2 else 1);
    const tall_y = @divTrunc(
        @as(i32, @intCast(metrics.cell_height)) - @as(i32, @intCast(metrics.cursor_height)),
        2,
    );

    var result: Geometry = switch (style) {
        .lock, .rootshell => return null,

        .block, .block_hollow, .corners => .{
            .shape = switch (style) {
                .block => .fill,
                .block_hollow => .outline,
                else => .corners,
            },
            .drawn = drawn,
            .x = 0,
            .y = tall_y,
            .width = cell_width,
            .height = metrics.cursor_height,
            .radius = 0,
            .thickness = thickness,
        },

        .bar, .ibeam => bar: {
            // The I-beam's serifs reach out on both sides of its stem.
            const width = if (style == .ibeam)
                thickness + 2 * @max(1, (metrics.cell_width + 2) / 5)
            else
                thickness;
            break :bar .{
                .shape = if (style == .ibeam) .ibeam else .fill,
                .drawn = drawn,
                // Centered on the edge between two cells.
                .x = -@as(i32, @intCast((width + 1) / 2)),
                .y = tall_y,
                .width = width,
                .height = metrics.cursor_height,
                .radius = 0,
                .thickness = thickness,
            };
        },

        .underline => .{
            .shape = .fill,
            .drawn = drawn,
            .x = 0,
            // A thick one stays inside the cell.
            .y = @intCast(if (drawn)
                @min(metrics.underline_position, metrics.cell_height -| thickness)
            else
                @min(
                    metrics.underline_position,
                    metrics.cell_height +| metrics.cell_height / 4 -| metrics.underline_thickness,
                )),
            .width = cell_width,
            .height = thickness,
            .radius = 0,
            .thickness = thickness,
        },
    };

    if (drawn) {
        // The first column has no cell on its left to reach into.
        result.x = @max(result.x, -@as(i32, @intCast(@min(opts.space_left, std.math.maxInt(u16)))));

        const side: f32 = @floatFromInt(switch (result.shape) {
            .ibeam => thickness,
            else => @min(result.width, result.height),
        });
        result.radius = roundness * side / 2;
    }

    return result;
}

/// `over` on `under` at `amount`, as the eye reads it.
pub fn mix(over: RGB, under: RGB, amount: f64) RGB {
    const channel = struct {
        fn f(o: u8, u: u8, t: f64) u8 {
            const o_f: f64 = @floatFromInt(o);
            const u_f: f64 = @floatFromInt(u);
            return @intFromFloat(@round(u_f + (o_f - u_f) * t));
        }
    }.f;
    return .{
        .r = channel(over.r, under.r, amount),
        .g = channel(over.g, under.g, amount),
        .b = channel(over.b, under.b, amount),
    };
}

/// The alpha that makes linear blending look like `mix`. Without this a faint
/// light tint on a dark background comes out several times too strong.
///
/// This is the closest point to the mix on the line between the two colors in
/// linear light. Every channel of the mix lies between theirs, so it never
/// falls outside of 0 to 1, however different the hues are.
pub fn linearAlpha(over: RGB, under: RGB, amount: f64) f64 {
    const wanted = linearized(mix(over, under, amount));
    const from = linearized(under);
    const span = linearized(over) - from;
    const length = @reduce(.Add, span * span);
    if (length < 1e-6) return amount;
    return std.math.clamp(@reduce(.Add, (wanted - from) * span) / length, 0, 1);
}

fn linearized(c: RGB) @Vector(3, f64) {
    const channel = struct {
        fn f(v: u8) f64 {
            const n = @as(f64, @floatFromInt(v)) / 255;
            return if (n <= 0.04045) n / 12.92 else std.math.pow(f64, (n + 0.055) / 1.055, 2.4);
        }
    }.f;
    return .{ channel(c.r), channel(c.g), channel(c.b) };
}

test "linear alpha gives the perceived mix" {
    const testing = std.testing;
    const dark: RGB = .{ .r = 0x1e, .g = 0x1e, .b = 0x2e };
    const light: RGB = .{ .r = 0xf5, .g = 0xe0, .b = 0xdc };
    // A light tint on dark needs far less, and a dark one on light more.
    try testing.expect(linearAlpha(light, dark, 0.09) < 0.045);
    try testing.expect(linearAlpha(dark, light, 0.09) > 0.12);
    try testing.expectEqual(0, linearAlpha(light, dark, 0));
    try testing.expectApproxEqAbs(1, linearAlpha(light, dark, 1), 0.001);
    try testing.expectEqual(0.3, linearAlpha(light, light, 0.3));

    // Hues whose mix is darker than both of them still show.
    const red: RGB = .{ .r = 255, .g = 0, .b = 0 };
    const green: RGB = .{ .r = 0, .g = 255, .b = 0 };
    const blue: RGB = .{ .r = 0, .g = 0, .b = 255 };
    const magenta: RGB = .{ .r = 255, .g = 0, .b = 255 };
    for ([_][2]RGB{
        .{ red, blue },    .{ blue, red },   .{ green, magenta }, .{ magenta, green },
        .{ green, light }, .{ blue, green }, .{ red, dark },      .{ red, green },
    }) |pair| {
        const alpha = linearAlpha(pair[0], pair[1], 0.36);
        try testing.expect(alpha > 0.05);
        try testing.expect(alpha < 0.75);
    }
}

const test_metrics: font.Metrics = .{
    .cell_width = 16,
    .cell_height = 32,
    .cell_baseline = 6,
    .underline_position = 28,
    .underline_thickness = 2,
    .strikethrough_position = 16,
    .strikethrough_thickness = 2,
    .overline_position = 0,
    .overline_thickness = 2,
    .box_thickness = 2,
    .cursor_height = 32,
    .icon_height = 32,
    .icon_height_single = 32,
    .face_width = 16,
    .face_height = 32,
    .face_y = 0,
};

test "cursor geometry: square cursors keep their sprites" {
    const testing = std.testing;
    for ([_]CursorStyle{ .block, .block_hollow, .bar, .underline }) |style| {
        const g = geometry(style, .{ .metrics = test_metrics }).?;
        try testing.expect(!g.drawn);
        try testing.expectEqual(0, g.radius);
        try testing.expectEqual(1, g.thickness);
    }
    const bar = geometry(.bar, .{ .metrics = test_metrics }).?;
    try testing.expectEqual(-1, bar.x);
    try testing.expectEqual(1, bar.width);
    try testing.expect(geometry(.lock, .{ .metrics = test_metrics }) == null);
}

test "cursor geometry: rounded" {
    const testing = std.testing;
    const block = geometry(.block, .{ .metrics = test_metrics, .roundness = 1 }).?;
    try testing.expect(block.drawn);
    try testing.expectEqual(8, block.radius);
    const wide = geometry(.block, .{ .metrics = test_metrics, .roundness = 1, .wide = true }).?;
    try testing.expectEqual(32, wide.width);
    try testing.expectEqual(16, wide.radius);

    const bar = geometry(.bar, .{ .metrics = test_metrics, .roundness = 1 }).?;
    try testing.expectEqual(3, bar.width);
    try testing.expectEqual(1.5, bar.radius);
    try testing.expectEqual(-2, bar.x);

    // At the surface's edge it stays on screen.
    const edge = geometry(.bar, .{ .metrics = test_metrics, .roundness = 1, .space_left = 0 }).?;
    try testing.expectEqual(0, edge.x);

    // Inside the cell, however thick.
    const under = geometry(.underline, .{
        .metrics = test_metrics,
        .roundness = 0.5,
        .thickness_adjust = .{ .absolute = 4 },
    }).?;
    try testing.expectEqual(7, under.thickness);
    try testing.expectEqual(25, under.y);
}

test "cursor geometry: thickness adjusts both ways" {
    const testing = std.testing;
    for ([_]struct { i32, u32 }{ .{ -10, 1 }, .{ -1, 2 }, .{ 0, 3 }, .{ 2, 5 }, .{ 100, 8 } }) |case| {
        const g = geometry(.ibeam, .{
            .metrics = test_metrics,
            .thickness_adjust = .{ .absolute = case[0] },
        }).?;
        try testing.expect(g.drawn);
        try testing.expectEqual(case[1], g.thickness);
    }
}
