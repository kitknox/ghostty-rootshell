//! ROOTSHELL-DAMAGE: which grid rows really changed between frames, so a
//! frame can redraw only those rows, or nothing at all.
//!
//! A row is damaged when the GPU cells built for it differ from the ones
//! built before. Glyphs can overflow their row, so the damage of a row also
//! covers the rows its old and new glyphs reach into. Everything inside a
//! damaged strip is then redrawn in the usual order, which reproduces a full
//! redraw of that strip exactly.
const std = @import("std");
const assert = @import("../quirks.zig").inlineAssert;

/// Grids taller than this always redraw in full.
pub const max_rows = 512;

/// The most strips one frame draws. More than this redraws in full.
pub const max_spans = 8;

/// An inclusive range of grid rows.
pub const Span = struct { lo: u16, hi: u16 };

/// A set of damaged rows. Starts out as "everything".
pub const Rows = struct {
    full: bool = true,
    bits: std.StaticBitSet(max_rows) = .empty,

    pub const empty: Rows = .{ .full = false };

    pub fn markFull(self: *Rows) void {
        self.full = true;
    }

    /// Damage rows `lo` through `hi`, both clamped to the grid.
    pub fn mark(self: *Rows, lo: usize, hi: usize, rows: usize) void {
        if (self.full) return;
        if (rows == 0) return;
        if (rows > max_rows) {
            self.full = true;
            return;
        }
        const last = @min(hi, rows - 1);
        if (lo > last) return;
        self.bits.setRangeValue(.{ .start = lo, .end = last + 1 }, true);
    }

    pub fn merge(self: *Rows, other: *const Rows) void {
        if (self.full) return;
        if (other.full) {
            self.full = true;
            return;
        }
        self.bits.setUnion(other.bits);
    }

    pub fn clear(self: *Rows) void {
        self.* = .empty;
    }

    pub fn isEmpty(self: *const Rows) bool {
        return !self.full and self.bits.findFirstSet() == null;
    }

    pub fn count(self: *const Rows) usize {
        assert(!self.full);
        return self.bits.count();
    }

    /// The damaged rows as contiguous runs, or null when the damage is
    /// "everything" or would need more than `buf.len` runs.
    pub fn spans(self: *const Rows, buf: []Span) ?[]Span {
        if (self.full) return null;
        var n: usize = 0;
        var it = self.bits.iterator(.{});
        while (it.next()) |row| {
            if (n > 0 and buf[n - 1].hi + 1 == row) {
                buf[n - 1].hi = @intCast(row);
                continue;
            }
            if (n == buf.len) return null;
            buf[n] = .{ .lo = @intCast(row), .hi = @intCast(row) };
            n += 1;
        }
        return buf[0..n];
    }
};

/// What a row's cells looked like when last built: a hash of the cells and
/// how many rows its glyphs overflow, above and below.
pub const Fingerprint = struct {
    hash: u64 = 0,
    above: u8 = 0,
    below: u8 = 0,

    /// Folds one glyph quad into the overflow. `top` and `bottom` are pixel
    /// offsets from the top of the glyph's own row.
    pub fn extend(self: *Fingerprint, top: i64, bottom: i64, cell_height: u32) void {
        if (cell_height == 0) return;
        const h: i64 = cell_height;
        if (top < 0) {
            const rows = @divFloor(-top + h - 1, h);
            self.above = @max(self.above, std.math.cast(u8, rows) orelse 255);
        }
        if (bottom > h) {
            const rows = @divFloor(bottom - h + h - 1, h);
            self.below = @max(self.below, std.math.cast(u8, rows) orelse 255);
        }
    }

    /// Damage the rows this fingerprint and `old` cover around row `y`.
    pub fn damage(self: Fingerprint, old: Fingerprint, y: usize, rows: usize, out: *Rows) void {
        const above: usize = @max(self.above, old.above);
        const below: usize = @max(self.below, old.below);
        out.mark(y -| above, y + below, rows);
    }
};

/// The vertical pixel range of a set of rows in the target, given where the
/// grid starts for backgrounds and for text. The first and last row reach
/// the target's edge, because their colors can extend into the padding.
pub fn stripPixels(
    span: Span,
    rows: usize,
    cell_height: u32,
    bg_top: i64,
    text_top: i64,
    scroll_offset: i64,
    target_height: u32,
) ?struct { y: u32, height: u32 } {
    const h: i64 = cell_height;
    const height: i64 = target_height;
    var top = @min(bg_top, text_top) + @as(i64, span.lo) * h - scroll_offset;
    var bottom = @max(bg_top, text_top) + (@as(i64, span.hi) + 1) * h - scroll_offset;
    if (span.lo == 0) top = 0;
    if (span.hi + 1 >= rows) bottom = height;
    top = std.math.clamp(top, 0, height);
    bottom = std.math.clamp(bottom, 0, height);
    if (bottom <= top) return null;
    return .{ .y = @intCast(top), .height = @intCast(bottom - top) };
}

test "rows: mark, merge, spans" {
    const testing = std.testing;
    var rows: Rows = .empty;
    try testing.expect(rows.isEmpty());

    rows.mark(3, 4, 50);
    rows.mark(10, 10, 50);
    rows.mark(48, 60, 50); // clamped to the grid
    rows.mark(70, 80, 50); // outside the grid
    try testing.expect(!rows.isEmpty());

    var buf: [max_spans]Span = undefined;
    const got = rows.spans(&buf).?;
    try testing.expectEqual(3, got.len);
    try testing.expectEqual(Span{ .lo = 3, .hi = 4 }, got[0]);
    try testing.expectEqual(Span{ .lo = 10, .hi = 10 }, got[1]);
    try testing.expectEqual(Span{ .lo = 48, .hi = 49 }, got[2]);

    var other: Rows = .empty;
    other.mark(5, 9, 50);
    rows.merge(&other);
    try testing.expectEqual(2, rows.spans(&buf).?.len);

    other.markFull();
    rows.merge(&other);
    try testing.expect(rows.full);
    try testing.expect(rows.spans(&buf) == null);
}

test "rows: too many spans or rows is full" {
    const testing = std.testing;
    var rows: Rows = .empty;
    for (0..max_spans + 1) |i| rows.mark(i * 2, i * 2, 100);
    var buf: [max_spans]Span = undefined;
    try testing.expect(rows.spans(&buf) == null);

    var tall: Rows = .empty;
    tall.mark(1, 1, max_rows + 1);
    try testing.expect(tall.full);
}

test "fingerprint: glyph overflow widens the damage" {
    const testing = std.testing;
    var fp: Fingerprint = .{};
    fp.extend(0, 20, 20); // fits the row
    try testing.expectEqual(0, fp.above);
    try testing.expectEqual(0, fp.below);
    fp.extend(-1, 21, 20); // one pixel over on both sides
    try testing.expectEqual(1, fp.above);
    try testing.expectEqual(1, fp.below);
    fp.extend(-25, 20, 20);
    try testing.expectEqual(2, fp.above);

    var rows: Rows = .empty;
    fp.damage(.{ .below = 3 }, 5, 50, &rows);
    var buf: [max_spans]Span = undefined;
    try testing.expectEqual(Span{ .lo = 3, .hi = 8 }, rows.spans(&buf).?[0]);
}

test "stripPixels" {
    const testing = std.testing;
    // 10 rows of 20 px under 4 px of padding in a 210 px target.
    const mid = stripPixels(.{ .lo = 2, .hi = 3 }, 10, 20, 4, 4, 0, 210).?;
    try testing.expectEqual(44, mid.y);
    try testing.expectEqual(40, mid.height);

    // The first and last rows reach the edges.
    const first = stripPixels(.{ .lo = 0, .hi = 0 }, 10, 20, 4, 4, 0, 210).?;
    try testing.expectEqual(0, first.y);
    try testing.expectEqual(24, first.height);
    const last = stripPixels(.{ .lo = 9, .hi = 9 }, 10, 20, 4, 4, 0, 210).?;
    try testing.expectEqual(184, last.y);
    try testing.expectEqual(26, last.height);

    // Scrolled off the top.
    try testing.expect(stripPixels(.{ .lo = 1, .hi = 1 }, 10, 20, 4, 4, 100, 210) == null);
}
