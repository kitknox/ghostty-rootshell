/// Utilities for extending URL/link detection across non-soft-wrapped row
/// boundaries, such as tmux pane wrapping.
///
/// When terminal multiplexers like tmux render pane content, they use explicit
/// cursor positioning instead of letting text flow naturally. This means the
/// terminal never sets the `row.wrap` flag, and URLs that span multiple visual
/// rows appear as separate fragments on each row. These utilities detect
/// "logical windows" (column ranges bounded by box-drawing dividers or terminal
/// edges) and support extending regex matches across rows within a window.
const link_extend = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const page = @import("page.zig");
const size = @import("size.zig");
const point = @import("point.zig");
const ScreenSet = @import("ScreenSet.zig");
const Style = @import("style.zig").Style;
const url = @import("../config/url.zig");

/// A detected logical column window within the terminal grid.
/// Represents the content area between vertical dividers (or terminal edges).
pub const ColumnWindow = struct {
    /// The leftmost column of the content window (inclusive).
    left: size.CellCountInt,
    /// The rightmost column of the content window (inclusive).
    right: size.CellCountInt,
};

/// Returns true if the codepoint is a vertical box-drawing character
/// that could be a terminal multiplexer pane divider.
///
/// Only includes Unicode box-drawing characters. ASCII `|` is excluded
/// because it commonly appears in URLs, shell pipelines, and command output.
pub fn isVerticalDivider(cp: u21) bool {
    return switch (cp) {
        // Box Drawing vertical lines
        0x2502, // │ BOX DRAWINGS LIGHT VERTICAL
        0x2503, // ┃ BOX DRAWINGS HEAVY VERTICAL
        0x2506, // ┆ BOX DRAWINGS LIGHT TRIPLE DASH VERTICAL
        0x2507, // ┇ BOX DRAWINGS HEAVY TRIPLE DASH VERTICAL
        0x250A, // ┊ BOX DRAWINGS LIGHT QUADRUPLE DASH VERTICAL
        0x250B, // ┋ BOX DRAWINGS HEAVY QUADRUPLE DASH VERTICAL
        // Left T-junctions
        0x251C, // ├ BOX DRAWINGS LIGHT VERTICAL AND RIGHT
        0x251D, // ┝
        0x251E, // ┞
        0x251F, // ┟
        0x2520, // ┠
        0x2521, // ┡
        0x2522, // ┢
        0x2523, // ┣ BOX DRAWINGS HEAVY VERTICAL AND RIGHT
        // Right T-junctions
        0x2524, // ┤ BOX DRAWINGS LIGHT VERTICAL AND LEFT
        0x2525, // ┥
        0x2526, // ┦
        0x2527, // ┧
        0x2528, // ┨
        0x2529, // ┩
        0x252A, // ┪
        0x252B, // ┫ BOX DRAWINGS HEAVY VERTICAL AND LEFT
        // Crosses
        0x253C, // ┼ BOX DRAWINGS LIGHT VERTICAL AND HORIZONTAL
        0x253D, // ┽
        0x253E, // ┾
        0x253F, // ┿
        0x2540, // ╀
        0x2541, // ╁
        0x2542, // ╂
        0x2543, // ╃
        0x2544, // ╄
        0x2545, // ╅
        0x2546, // ╆
        0x2547, // ╇
        0x2548, // ╈
        0x2549, // ╉
        0x254A, // ╊
        0x254B, // ╋ BOX DRAWINGS HEAVY VERTICAL AND HORIZONTAL
        // Double-line variants
        0x2551, // ║ BOX DRAWINGS DOUBLE VERTICAL
        0x2560, // ╠ BOX DRAWINGS DOUBLE VERTICAL AND RIGHT
        0x2563, // ╣ BOX DRAWINGS DOUBLE VERTICAL AND LEFT
        0x256C, // ╬ BOX DRAWINGS DOUBLE VERTICAL AND HORIZONTAL
        // Mixed double/single junctions
        0x255E, // ╞ BOX DRAWINGS UP SINGLE AND RIGHT DOUBLE
        0x255F, // ╟ BOX DRAWINGS UP DOUBLE AND RIGHT SINGLE
        0x2561, // ╡ BOX DRAWINGS UP SINGLE AND LEFT DOUBLE
        0x2562, // ╢ BOX DRAWINGS UP DOUBLE AND LEFT SINGLE
        0x256A, // ╪ BOX DRAWINGS VERTICAL SINGLE AND HORIZONTAL DOUBLE
        0x256B, // ╫ BOX DRAWINGS VERTICAL DOUBLE AND HORIZONTAL SINGLE
        => true,
        else => false,
    };
}

/// Detect the logical column window around a given x position in a row.
///
/// Scans left and right from `x` to find vertical divider characters.
/// Returns the column range between dividers (or terminal edges).
/// The returned window excludes the divider columns themselves.
pub fn detectColumnWindow(
    cells: []const page.Cell,
    x: size.CellCountInt,
    total_cols: size.CellCountInt,
) ColumnWindow {
    const len = @min(cells.len, total_cols);

    // Scan left from x to find a divider or the terminal left edge.
    var left: size.CellCountInt = 0;
    if (x > 0) {
        var i: size.CellCountInt = x;
        while (i > 0) {
            i -= 1;
            if (isVerticalDivider(cells[i].codepoint())) {
                left = i + 1;
                break;
            }
        }
    }

    // Scan right from x to find a divider or the terminal right edge.
    var right: size.CellCountInt = @intCast(len -| 1);
    {
        var i: size.CellCountInt = x + 1;
        while (i < len) : (i += 1) {
            if (isVerticalDivider(cells[i].codepoint())) {
                right = i - 1;
                break;
            }
        }
    }

    return .{ .left = left, .right = right };
}

/// Maximum number of rows to extend a match across.
pub const max_extend_rows: usize = 15;

/// Returns true if the text starts with a URL scheme (e.g., "https://",
/// "ftp://", "mailto:", etc.). Multi-row extension should only apply to
/// scheme-based URLs, not file path matches, because the path regex
/// branches are too broad and can stitch unrelated text across rows.
pub fn hasUrlScheme(text: []const u8) bool {
    for (url.scheme_prefixes) |scheme| {
        if (text.len >= scheme.len and
            std.ascii.eqlIgnoreCase(text[0..scheme.len], scheme)) return true;
    }
    return false;
}

/// Returns true if text in `window` soft-wraps from this row to the next.
///
/// The row's flag isn't enough. A program that draws too wide while the
/// terminal shrinks sets it, and it stays set when the row is redrawn. Text
/// that really wrapped reaches the edge of the screen.
pub fn softWraps(row: page.Row, cells: []const page.Cell, window: ColumnWindow) bool {
    if (!row.wrap or @as(usize, window.right) + 1 < cells.len) return false;
    const last = cells[cells.len - 1];
    return last.wide == .spacer_head or last.codepoint() > ' ';
}

/// Returns the scheme that `text` ends with, such as "https://", if a URL can
/// break there. TUIs also break before the slashes. The URL regex needs more
/// than a scheme, so it can't find these.
pub fn trailingScheme(text: []const u8) ?[]const u8 {
    const slashes = text.len - std.mem.trimEnd(u8, text, "/").len;
    if (slashes > 2) return null;
    for (url.scheme_prefixes) |scheme| {
        if (!std.mem.endsWith(u8, scheme, "://")) continue;
        const prefix = scheme[0 .. scheme.len - 2 + slashes];
        // Without the slashes this is a scheme too, so any text could follow.
        if (slashes < 2 and std.mem.eql(u8, scheme, "ssh://")) continue;
        if (text.len < prefix.len) continue;
        const start = text.len - prefix.len;
        if (start > 0 and std.ascii.isAlphanumeric(text[start - 1])) continue;
        if (std.ascii.eqlIgnoreCase(text[start..], prefix)) return text[start..];
    }
    return null;
}

/// One row of a column window, used to decide whether a URL continues from
/// one row to the next. The click and highlight paths must share this rule.
pub const UrlRow = struct {
    cells: []const page.Cell,
    window: ColumnWindow,
    /// The first and last runs of adjacent, non-blank, same-style cells.
    first: ?Run,
    last: ?Run,

    /// The widest right margin to allow for in text that a TUI indents.
    const max_margin = 4;

    const Run = struct {
        left: size.CellCountInt,
        right: size.CellCountInt,
        style: ?Style,
    };

    /// The column where the URL leaves one row and resumes on the next.
    pub const Join = struct {
        right: size.CellCountInt,
        left: size.CellCountInt,
    };

    /// `source` resolves styles: a Pin on this row or a slice of styles.
    pub fn init(cells: []const page.Cell, window: ColumnWindow, source: anytype) UrlRow {
        var result: UrlRow = .{ .cells = cells, .window = window, .first = null, .last = null };
        var left = window.left;
        while (left < window.right and isBlank(cells[left])) left += 1;
        if (isBlank(cells[left])) return result;
        var right = window.right;
        while (isBlank(cells[right])) right -= 1;

        const id = cells[left].style_id;
        var first_right = left;
        while (first_right < right and sameRun(cells[first_right + 1], id)) first_right += 1;
        result.first = .{ .left = left, .right = first_right, .style = styleAt(cells, left, source) };

        const last_id = cells[right].style_id;
        var last_left = right;
        while (last_left > left and sameRun(cells[last_left - 1], last_id)) last_left -= 1;
        result.last = .{ .left = last_left, .right = right, .style = styleAt(cells, right, source) };
        return result;
    }

    /// Returns where the rows join if `next` continues a URL in `self`.
    /// Neither row may be soft-wrapped.
    pub fn join(self: UrlRow, next: UrlRow, screen: ScreenSet.Key) ?Join {
        const from = self.last orelse return null;
        const to = next.first orelse return null;
        if (startsWithScheme(next.cells[to.left .. @as(usize, next.window.right) + 1])) return null;

        // A full-screen program can position each row itself, so text that
        // fills the window may continue below. On the primary screen we'd have
        // the soft-wrap flag, so there the line ended exactly at the edge.
        // tmux keeps the flag in some redraws, but not when scrolling back.
        if (screen == .alternate and
            from.right == self.window.right and to.left == next.window.left)
        {
            return .{ .right = self.window.right, .left = next.window.left };
        }

        // TUIs wrap text themselves, inside their own margins. Require the
        // same explicit style, and a position that a wrapped line can have:
        // from the indent of the row above up to the start of the URL.
        const style = from.style orelse return null;
        if (!std.meta.eql(style, to.style orelse return null)) return null;
        const indent = self.first.?.left;
        if (to.left < indent or to.left > from.left) return null;

        // The right margin isn't visible, and can be wider than the left.
        const margin: size.CellCountInt = if (indent > self.window.left) max_margin else 0;
        const gap = self.window.right - from.right;
        if (isBreak(self.cells[from.right])) {
            // Wrapped after a separator, if the next chunk wouldn't have fit.
            var end = to.left;
            while (end < to.right and !isBreak(next.cells[end])) end += 1;
            while (end < to.right and isBreak(next.cells[end + 1])) end += 1;
            if (end - to.left + 1 + margin <= gap) return null;
        } else {
            // Split mid-word, so the row must be full. If the style doesn't
            // set the URL apart from other words, this could be a new word.
            if (gap > margin) return null;
            if (from.left > self.window.left and
                self.cells[from.left - 1].style_id == self.cells[from.left].style_id) return null;
            if (to.right < next.window.right and
                next.cells[to.right + 1].style_id == next.cells[to.right].style_id) return null;
        }
        return .{ .right = from.right, .left = to.left };
    }

    fn isBlank(cell: page.Cell) bool {
        return cell.codepoint() <= ' ';
    }

    fn sameRun(cell: page.Cell, id: anytype) bool {
        return !isBlank(cell) and cell.style_id == id;
    }

    fn styleAt(cells: []const page.Cell, x: size.CellCountInt, source: anytype) ?Style {
        if (cells[x].style_id == 0) return null;
        if (@typeInfo(@TypeOf(source)) == .pointer) return source[x];
        return source.style(&cells[x]);
    }

    /// Characters in a URL that TUI word wrapping commonly breaks after.
    fn isBreak(cell: page.Cell) bool {
        return switch (cell.codepoint()) {
            '/', '?', '-', '.', ':', '!', ',', ';' => true,
            else => false,
        };
    }

    fn startsWithScheme(cells: []const page.Cell) bool {
        for (url.scheme_prefixes) |scheme| {
            if (cells.len < scheme.len) continue;
            for (scheme, cells[0..scheme.len]) |ch, cell| {
                const cp = cell.codepoint();
                if (cp > 127 or std.ascii.toLower(@intCast(cp)) != ch) break;
            } else return true;
        }
        return false;
    }
};

/// Extract text from cells within a column window into a writer,
/// and optionally record coordinate mappings.
///
/// For each cell in [window.left .. window.right], writes the codepoint
/// (and any grapheme data) to the writer. Skips null (0) codepoints.
///
/// If `coord_map` is provided, appends one coordinate entry per UTF-8
/// byte written, mapping back to the viewport (x, y) position.
pub fn extractWindowText(
    writer: anytype,
    cells_raw: []const page.Cell,
    cells_grapheme: []const []const u21,
    window: ColumnWindow,
    y: u32,
    coord_map: ?struct {
        alloc: Allocator,
        map: *std.ArrayList(point.Coordinate),
    },
) !void {
    const end: size.CellCountInt = @min(window.right + 1, @as(size.CellCountInt, @intCast(cells_raw.len)));
    var x: size.CellCountInt = window.left;
    while (x < end) : (x += 1) {
        const cell = cells_raw[x];
        const cp = cell.codepoint();
        if (cp == 0) continue;

        // Write the main codepoint.
        var len: usize = std.unicode.utf8CodepointSequenceLength(cp) catch continue;
        try writer.print("{u}", .{cp});

        // Write grapheme data if present.
        if (cell.hasGrapheme()) {
            for (cells_grapheme[x]) |gcp| {
                len += std.unicode.utf8CodepointSequenceLength(gcp) catch continue;
                try writer.print("{u}", .{gcp});
            }
        }

        // Record coordinate mapping.
        if (coord_map) |m| {
            try m.map.appendNTimes(m.alloc, .{
                .x = x,
                .y = y,
            }, len);
        }
    }
}

// ============================================================
// Tests
// ============================================================

test "isVerticalDivider" {
    const testing = std.testing;

    // Box-drawing vertical lines
    try testing.expect(isVerticalDivider(0x2502)); // │
    try testing.expect(isVerticalDivider(0x2503)); // ┃
    try testing.expect(isVerticalDivider(0x2551)); // ║

    // T-junctions
    try testing.expect(isVerticalDivider(0x251C)); // ├
    try testing.expect(isVerticalDivider(0x2524)); // ┤
    try testing.expect(isVerticalDivider(0x2523)); // ┣
    try testing.expect(isVerticalDivider(0x252B)); // ┫

    // Crosses
    try testing.expect(isVerticalDivider(0x253C)); // ┼
    try testing.expect(isVerticalDivider(0x254B)); // ╋

    // Double-line
    try testing.expect(isVerticalDivider(0x2560)); // ╠
    try testing.expect(isVerticalDivider(0x2563)); // ╣
    try testing.expect(isVerticalDivider(0x256C)); // ╬

    // NOT dividers
    try testing.expect(!isVerticalDivider('|')); // ASCII pipe
    try testing.expect(!isVerticalDivider(' '));
    try testing.expect(!isVerticalDivider('a'));
    try testing.expect(!isVerticalDivider(0x2500)); // ─ horizontal line
    try testing.expect(!isVerticalDivider(0x2550)); // ═ double horizontal
    try testing.expect(!isVerticalDivider(0));
}

test "detectColumnWindow no dividers" {
    const testing = std.testing;

    // 10 columns, no dividers — should return full width
    var cells: [10]page.Cell = undefined;
    for (&cells) |*c| c.* = page.Cell.init('a');

    const window = detectColumnWindow(&cells, 5, 10);
    try testing.expectEqual(@as(size.CellCountInt, 0), window.left);
    try testing.expectEqual(@as(size.CellCountInt, 9), window.right);
}

test "detectColumnWindow single divider" {
    const testing = std.testing;

    // 10 columns with divider at col 4: [a a a a │ a a a a a]
    var cells: [10]page.Cell = undefined;
    for (&cells) |*c| c.* = page.Cell.init('a');
    cells[4] = page.Cell.init(0x2502); // │

    // Click in right window (col 6)
    const right_window = detectColumnWindow(&cells, 6, 10);
    try testing.expectEqual(@as(size.CellCountInt, 5), right_window.left);
    try testing.expectEqual(@as(size.CellCountInt, 9), right_window.right);

    // Click in left window (col 2)
    const left_window = detectColumnWindow(&cells, 2, 10);
    try testing.expectEqual(@as(size.CellCountInt, 0), left_window.left);
    try testing.expectEqual(@as(size.CellCountInt, 3), left_window.right);
}

test "detectColumnWindow two dividers" {
    const testing = std.testing;

    // 15 columns with dividers at col 4 and col 10:
    // [a a a a │ a a a a a │ a a a a]
    var cells: [15]page.Cell = undefined;
    for (&cells) |*c| c.* = page.Cell.init('a');
    cells[4] = page.Cell.init(0x2502); // │
    cells[10] = page.Cell.init(0x2502); // │

    // Click in middle window (col 7)
    const mid_window = detectColumnWindow(&cells, 7, 15);
    try testing.expectEqual(@as(size.CellCountInt, 5), mid_window.left);
    try testing.expectEqual(@as(size.CellCountInt, 9), mid_window.right);
}

test "trailingScheme" {
    const testing = std.testing;

    try testing.expectEqualStrings("https://", trailingScheme("see https://").?);
    try testing.expectEqualStrings("HTTP://", trailingScheme("(HTTP://").?);
    try testing.expectEqualStrings("https:", trailingScheme("see https:").?);
    // More text, part of another word, or not a URL scheme.
    try testing.expect(trailingScheme("https://a") == null);
    try testing.expect(trailingScheme("xhttps://") == null);
    try testing.expect(trailingScheme("std://") == null);
    try testing.expect(trailingScheme("mailto:") == null);
    try testing.expect(trailingScheme("via ssh:") == null);
    try testing.expect(trailingScheme("https:///") == null);
    try testing.expect(trailingScheme("") == null);
}
