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
/// Trust the primary screen even when the last cell is a space. On the
/// alternate screen a TUI can leave stale flags after a resize and redraw.
pub fn softWraps(screen: ScreenSet.Key, row: page.Row, cells: []const page.Cell, window: ColumnWindow) bool {
    if (!row.wrap or @as(usize, window.right) + 1 < cells.len) return false;
    if (screen == .primary) return true;
    const last = cells[cells.len - 1];
    return last.wide == .spacer_head or last.wide == .spacer_tail or last.codepoint() > ' ';
}

/// Both halves of a wide glyph map to the codepoint in its first cell.
pub fn glyphColumn(cells: []const page.Cell, x: size.CellCountInt) size.CellCountInt {
    if (x > 0 and x < cells.len and cells[x].wide == .spacer_tail and cells[x - 1].wide == .wide)
        return x - 1;
    return x;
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
    link_osc8: bool,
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
    pub fn init(cells: []const page.Cell, window: ColumnWindow, source: anytype, link_osc8: bool) UrlRow {
        var result: UrlRow = .{ .cells = cells, .window = window, .link_osc8 = link_osc8, .first = null, .last = null };
        var left = window.left;
        while (left < window.right and isBlank(cells[left])) left += 1;
        if (isBlank(cells[left])) return result;
        var right = window.right;
        while (isBlank(cells[right])) right -= 1;

        const id = cells[left].style_id;
        var first_right = left;
        while (first_right < right and sameRun(cells[first_right + 1], id, link_osc8)) first_right += 1;
        result.first = .{ .left = left, .right = first_right, .style = styleAt(cells, left, source) };

        const last_id = cells[right].style_id;
        var last_left = right;
        while (last_left > left and sameRun(cells[last_left - 1], last_id, link_osc8)) last_left -= 1;
        result.last = .{ .left = last_left, .right = right, .style = styleAt(cells, right, source) };
        return result;
    }

    /// Returns where the rows join if `next` continues a URL in `self`.
    /// Neither row may be soft-wrapped.
    pub fn join(self: UrlRow, next: UrlRow, screen: ScreenSet.Key, wrap: bool) ?Join {
        const from = self.last orelse return null;
        const to = next.first orelse return null;
        // A trailing space in the same run can be a real word boundary.
        // Only veto this seam. A padded row with a stale wrap flag can
        // still receive a URL from above or precede a new one below.
        if (wrap and self.window.right + 1 == self.cells.len and from.right < self.window.right) {
            const padding = self.cells[from.right + 1];
            if (padding.codepoint() == ' ' and padding.style_id == self.cells[from.right].style_id) return null;
        }
        // An explicit hyperlink owns its label even at a pane boundary.
        if (self.link_osc8 and (self.cells[from.right].hyperlink or next.cells[to.left].hyperlink)) return null;
        if (startsWithScheme(next.cells[to.left .. @as(usize, next.window.right) + 1])) return null;

        // The regex drops sentence punctuation. Only put it back if it
        // belongs to the same styled run as the preceding URL text. The
        // surrounding prose can share a color across the line break.
        var x = from.right;
        while (x > self.window.left) : (x -= 1) {
            const cp = self.cells[x].codepoint();
            if (cp > 127 or std.mem.indexOfScalar(u8, url.trailing_punctuation, @intCast(cp)) == null) break;
            if (!sameStyle(self.cells[x - 1], self.cells[x].style_id, self.link_osc8)) return null;
        }

        // A word in a paragraph can look like a continuation, including
        // after a slash or period. Ignore indentation and trailing padding
        // when checking whether the surrounding prose shares the style.
        const indent = self.first.?.left;
        const full_width = screen == .alternate and
            from.right == self.window.right and to.left == next.window.left;
        const separator = self.cells[from.right].codepoint();
        const sentence_end = x < from.right and !next.continuesSeparator(separator);
        // "com/path" after a hostname dot and "path/here" after a slash
        // provide evidence of a URL even when the following prose shares
        // its color. Still require the normal margin and fit checks below.
        const continues_path = (separator == '/' or (separator == '.' and self.endsInHost())) and
            next.hasPathSeparator();
        if ((!full_width or sentence_end) and !continues_path) {
            if (from.left > indent and
                sameStyle(self.cells[from.left - 1], self.cells[from.left].style_id, self.link_osc8)) return null;
            if (to.right < next.last.?.right and
                sameStyle(next.cells[to.right + 1], next.cells[to.right].style_id, self.link_osc8)) return null;
        }

        // A full-screen program can position each row itself, so text that
        // fills the window may continue below. On the primary screen we'd have
        // the soft-wrap flag, so there the line ended exactly at the edge.
        // tmux keeps the flag in some redraws, but not when scrolling back.
        if (full_width) {
            return .{ .right = self.window.right, .left = next.window.left };
        }

        // TUIs wrap text themselves, inside their own margins. Require the
        // same explicit style, and a position that a wrapped line can have:
        // from the indent of the row above up to the start of the URL.
        const style = from.style orelse return null;
        if (!std.meta.eql(style, to.style orelse return null)) return null;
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
            // A mid-word split needs a full row.
            if (gap > margin) return null;
        }
        return .{ .right = from.right, .left = to.left };
    }

    fn isBlank(cell: page.Cell) bool {
        // A wide glyph occupies both columns even though only its first
        // cell contributes bytes to the URL.
        return cell.wide != .spacer_tail and cell.codepoint() <= ' ';
    }

    fn sameRun(cell: page.Cell, id: anytype, link_osc8: bool) bool {
        return !isBlank(cell) and sameStyle(cell, id, link_osc8);
    }

    fn sameStyle(cell: page.Cell, id: anytype, link_osc8: bool) bool {
        return !(link_osc8 and cell.hyperlink) and cell.style_id == id;
    }

    // A dot after a path or query is more likely to end a sentence.
    fn endsInHost(self: UrlRow) bool {
        const run = self.last.?;
        var i = run.right;
        while (i > run.left) {
            i -= 1;
            switch (self.cells[i].codepoint()) {
                '/' => return i - run.left >= 2 and self.cells[i - 1].codepoint() == '/' and
                    self.cells[i - 2].codepoint() == ':',
                '?', '#', ':' => return false,
                else => {},
            }
        }
        return false;
    }

    fn hasPathSeparator(self: UrlRow) bool {
        const run = self.first.?;
        for (self.cells[run.left .. @as(usize, run.right) + 1], 0..) |cell, i| {
            if (cell.codepoint() == '/') return i > 0;
        }
        return false;
    }

    // A scheme, port or query can split right after punctuation even
    // when the whole command has the same foreground/background color.
    fn continuesSeparator(self: UrlRow, separator: u21) bool {
        const run = self.first.?;
        const first = self.cells[run.left].codepoint();
        if (separator == ':') return first == '/' or (first >= '0' and first <= '9');
        if (separator == '?') {
            for (self.cells[run.left .. @as(usize, run.right) + 1]) |cell| {
                if (cell.codepoint() == '=' or cell.codepoint() == '&') return true;
            }
        }
        return false;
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

/// Cursor movement can leave gaps without printing spaces. Keep these
/// gaps and explicit OSC 8 labels as separators in both matchers. Wide
/// character spacers have no text of their own.
pub fn urlCodepoint(cell: page.Cell, link_osc8: bool) ?u21 {
    if (cell.wide == .spacer_head or cell.wide == .spacer_tail) return null;
    if (link_osc8 and cell.hyperlink) return 0; // Even a path containing spaces must stop here.
    if (cell.codepoint() == 0) return ' ';
    return cell.codepoint();
}

/// Extract text from cells within a column window into a writer,
/// and optionally record coordinate mappings.
///
/// For each cell in [window.left .. window.right], writes the codepoint
/// (and any grapheme data) to the writer.
///
/// If `coord_map` is provided, appends one coordinate entry per UTF-8
/// byte written, mapping back to the viewport (x, y) position.
pub fn extractWindowText(
    writer: anytype,
    link_osc8: bool,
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
        const cp = urlCodepoint(cell, link_osc8) orelse continue;

        // Write the main codepoint.
        var len: usize = std.unicode.utf8CodepointSequenceLength(cp) catch continue;
        try writer.print("{u}", .{cp});

        // Write grapheme data if present.
        if (cp != 0 and cell.hasGrapheme()) {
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

test "extractWindowText preserves gaps but skips wide character spacers" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var wide = page.Cell.init('界');
    wide.wide = .wide;
    const cells = [_]page.Cell{
        wide, .{ .wide = .spacer_tail }, page.Cell.init('a'), .{}, page.Cell.init('b'),
    };
    const graphemes: [cells.len][]const u21 = @splat(&.{});
    var text: std.Io.Writer.Allocating = .init(alloc);
    defer text.deinit();
    var map: std.ArrayList(point.Coordinate) = .empty;
    defer map.deinit(alloc);
    try extractWindowText(&text.writer, true, &cells, &graphemes, .{
        .left = 0,
        .right = cells.len - 1,
    }, 0, .{ .alloc = alloc, .map = &map });
    try testing.expectEqualStrings("界a b", text.writer.buffered());
    try testing.expectEqual(text.writer.buffered().len, map.items.len);
    try testing.expectEqual(2, map.items["界".len].x);
    try testing.expectEqual(4, map.items["界a ".len].x);
}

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
