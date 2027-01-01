const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const oni = @import("oniguruma");
const inputpkg = @import("../input.zig");
const terminal = @import("../terminal/main.zig");
const link_extend = terminal.link_extend;
const point = terminal.point;
const Screen = terminal.Screen;
const Terminal = terminal.Terminal;

const log = std.log.scoped(.renderer_link);

/// The link configuration needed for renderers.
pub const Link = struct {
    /// The regular expression to match the link against.
    regex: oni.Regex,

    /// The situations in which the link should be highlighted.
    highlight: inputpkg.Link.Highlight,

    pub fn deinit(self: *Link) void {
        self.regex.deinit();
    }

    /// Returns true if this link's highlight condition matches the given mouse state.
    fn active(
        self: *const Link,
        mouse_viewport: ?point.Coordinate,
        mouse_mods: inputpkg.Mods,
    ) bool {
        return switch (self.highlight) {
            .always => true,
            .always_mods => |v| mouse_mods.equal(v),
            .hover => mouse_viewport != null,
            .hover_mods => |v| mouse_viewport != null and mouse_mods.equal(v),
        };
    }
};

/// A set of links. This provides a higher level API for renderers
/// to match against a viewport and determine if cells are part of
/// a link.
pub const Set = struct {
    links: []Link,
    link_osc8: bool = true,

    /// Returns the slice of links from the configuration.
    pub fn fromConfig(
        alloc: Allocator,
        config: []const inputpkg.Link,
    ) !Set {
        var links: std.ArrayList(Link) = .empty;
        defer links.deinit(alloc);

        for (config) |link| {
            var regex = try link.oniRegex();
            errdefer regex.deinit();
            try links.append(alloc, .{
                .regex = regex,
                .highlight = link.highlight,
            });
        }

        return .{ .links = try links.toOwnedSlice(alloc) };
    }

    pub fn deinit(self: *Set, alloc: Allocator) void {
        for (self.links) |*link| link.deinit();
        alloc.free(self.links);
    }

    /// Fills matches with the matches from regex link matches.
    pub fn renderCellMap(
        self: *const Set,
        alloc: Allocator,
        result: *terminal.RenderState.CellSet,
        render_state: *const terminal.RenderState,
        mouse_viewport: ?point.Coordinate,
        mouse_mods: inputpkg.Mods,
    ) !void {
        // Fast path, not very likely since we have default links.
        if (self.links.len == 0) return;

        // Determine if any links are active before building the string and
        // byte-to-cell map. Those buffers scale with viewport size and this
        // function runs during frame updates, so avoid allocating them when
        // the current mouse/modifier state can't highlight any regex links.
        for (self.links) |*link| {
            if (link.active(mouse_viewport, mouse_mods)) break;
        } else return;

        // Convert our render state to a string + byte map.
        var builder: std.Io.Writer.Allocating = .init(alloc);
        defer builder.deinit();
        var map: terminal.RenderState.StringMap = .empty;
        defer map.deinit(alloc);
        // Use the same cell encoding as continuation rows. Include captured
        // rows above the viewport so a URL can start just offscreen. Keep
        // row_data indices until we publish the visible cells.
        const rows = render_state.row_data.slice();
        const range = render_state.rowDataRange();
        if (render_state.cols == 0) return;
        const window: link_extend.ColumnWindow = .{ .left = 0, .right = render_state.cols - 1 };
        for (range.start..range.end) |y| {
            const cells = rows.items(.cells)[y].slice();
            const raw = cells.items(.raw);
            try link_extend.extractWindowText(
                &builder.writer,
                self.link_osc8,
                raw,
                cells.items(.grapheme),
                window,
                @intCast(y),
                .{ .alloc = alloc, .map = &map },
            );
            // Match Screen.selectLine for ordinary links, including paths
            // that wrap after a space. Only the TUI extension pass needs
            // to discount stale wrap flags left by a redraw.
            if (!rows.items(.raw)[y].wrap) {
                try builder.writer.writeByte('\n');
                try map.append(alloc, .{ .x = render_state.cols, .y = @intCast(y) });
            }
        }

        const str = builder.writer.buffered();
        var matches: Matches = .{
            .state = render_state,
        };
        if (mouse_viewport) |vp| {
            const start = render_state.viewportStart();
            if (vp.y < range.end - start) {
                const y = start + vp.y;
                const raw = rows.items(.cells)[y].slice().items(.raw);
                matches.mouse = .{ .x = link_extend.glyphColumn(raw, vp.x), .y = @intCast(y) };
            }
        }
        defer matches.continuations.deinit(alloc);
        for (self.links) |*link| {
            if (!link.active(mouse_viewport, mouse_mods)) continue;
            // Search in the same order as a click: regular matches then a
            // split scheme on each logical line before trying the next one.
            // Exhausting a regex budget only skips the rest of that line.
            var lines = std.mem.splitScalar(u8, str, '\n');
            var base: usize = 0;
            while (lines.next()) |line| {
                defer base += line.len + 1;
                if (line.len == 0) continue;
                const coords = map.items[base..][0..line.len];
                var offset: usize = 0;
                while (offset < line.len) {
                    var region = try terminal.StringMap.search(link.regex, line[offset..]) orelse break;
                    defer region.deinit();
                    const start = offset + @as(usize, @intCast(region.starts()[0]));
                    const end = offset + @as(usize, @intCast(region.ends()[0]));
                    if (end == offset) break;
                    offset = end;
                    try self.addMatch(alloc, result, link, line[start..end], coords[start..end], &matches);
                }

                offset = 0;
                while (std.mem.indexOfScalarPos(u8, line, offset, ':')) |i| {
                    offset = i + 1;
                    while (offset < line.len and line[offset] == '/') offset += 1;
                    if (offset < line.len and line[offset] > ' ' and line[offset] < 0x80) continue;
                    const scheme = link_extend.trailingScheme(line[0..offset]) orelse continue;
                    const start = offset - scheme.len;
                    try self.addMatch(alloc, result, link, scheme, coords[start..offset], &matches);
                }
            }
        }
        if (!matches.extended) try matches.record(alloc, result, matches.fallback);
    }

    const Matches = struct {
        state: *const terminal.RenderState,
        mouse: ?point.Coordinate = null,
        // A standalone path under the mouse only wins if no extended URL
        // matches. Borrow its coordinates from the viewport map.
        fallback: []const point.Coordinate = &.{},
        extended: bool = false,
        // Always-highlighted continuations can themselves match longer paths.
        continuations: terminal.RenderState.CellSet = .empty,

        fn record(self: *const Matches, alloc: Allocator, result: *terminal.RenderState.CellSet, coords: []const point.Coordinate) !void {
            const start: u32 = @intCast(self.state.viewportStart());
            const rows = self.state.row_data.slice().items(.cells);
            for (coords) |pt| {
                if (pt.y < start) continue;
                const y = pt.y - start;
                try result.put(alloc, .{ .x = pt.x, .y = y }, {});
                // The byte map only contains the lead cell. Underline the
                // other half too, without adding bytes to the matched URL.
                const raw = rows[pt.y].slice().items(.raw);
                if (raw[pt.x].wide == .wide and pt.x + 1 < raw.len and raw[pt.x + 1].wide == .spacer_tail)
                    try result.put(alloc, .{ .x = pt.x + 1, .y = y }, {});
            }
        }
    };

    /// Adds the cells of a match, including any rows it continues on, if the
    /// link is highlighted at the mouse position.
    fn addMatch(
        self: *const Set,
        alloc: Allocator,
        result: *terminal.RenderState.CellSet,
        link: *const Link,
        matched_text: []const u8,
        coords: []const point.Coordinate,
        matches: *Matches,
    ) !void {
        if (coords.len == 0) return;
        const on_hover = switch (link.highlight) {
            .always, .always_mods => false,
            .hover, .hover_mods => true,
        };
        if (on_hover and matches.extended) return;
        if (!on_hover and matches.continuations.contains(coords[0])) return;

        // Try to extend the match across non-soft-wrapped row
        // boundaries (e.g., tmux pane wrapping). This appends
        // coordinates for continuation cells to ext_coords.
        var ext_coords: terminal.RenderState.StringMap = .empty;
        defer ext_coords.deinit(alloc);
        const extended = extendMatchAcrossRows(
            alloc,
            link.regex,
            matches.state,
            self.link_osc8,
            matched_text,
            coords[coords.len - 1],
            &ext_coords,
        ) catch failed: {
            ext_coords.clearRetainingCapacity();
            break :failed false;
        };
        // A scheme isn't a link by itself.
        if (!extended) if (link_extend.trailingScheme(matched_text)) |scheme| {
            if (scheme.len == matched_text.len) return;
        };

        // Check hover against both original and extended cells.
        if (on_hover) {
            const vp = matches.mouse orelse return;
            for (coords) |pt| {
                if (pt.eql(vp)) break;
            } else {
                for (ext_coords.items) |pt| {
                    if (pt.eql(vp)) break;
                } else return;
            }
            if (!extended) {
                if (matches.fallback.len == 0) matches.fallback = coords;
                return;
            }
            matches.extended = true;
        } else if (extended) {
            for (ext_coords.items) |pt| try matches.continuations.put(alloc, pt, {});
        }
        try matches.record(alloc, result, coords);
        try matches.record(alloc, result, ext_coords.items);
    }
};

/// Attempt to extend a regex match across non-soft-wrapped row boundaries.
///
/// When terminal multiplexers like tmux render pane content using explicit
/// cursor positioning, the terminal never sets soft-wrap flags. URLs that
/// span multiple visual rows within a pane appear as separate fragments.
///
/// TUIs that wrap text inside their own margins do the same.
///
/// This function takes a match that reaches the end of its row's text within
/// a column window (bounded by box-drawing dividers or terminal edges),
/// concatenates the rows below that `UrlRow.join` accepts, and re-runs the
/// regex to find a longer match.
///
/// Extended cell coordinates are appended to `ext_coords`. Returns true
/// if the match was successfully extended.
fn extendMatchAcrossRows(
    alloc: Allocator,
    regex: oni.Regex,
    render_state: *const terminal.RenderState,
    link_osc8: bool,
    initial_text: []const u8,
    end_coord: point.Coordinate,
    ext_coords: *terminal.RenderState.StringMap,
) !bool {
    const range = render_state.rowDataRange();
    const rows = range.end;
    if (end_coord.y + 1 >= rows) return false;

    const row_slice = render_state.row_data.slice();
    const row_raws = row_slice.items(.raw);
    const row_cells_all = row_slice.items(.cells);
    const end_row_cells = row_cells_all[end_coord.y].slice().items(.raw);

    // Detect the logical column window around the match end position.
    const window = link_extend.detectColumnWindow(
        end_row_cells,
        end_coord.x,
        render_state.cols,
    );

    // Don't extend if the row is part of a soft-wrap chain; the standard
    // logical line search handles that case.
    // Must match the Surface-side guard (inSoftWrap) to keep highlight and
    // activation consistent.
    if (link_extend.softWraps(render_state.screen, row_raws[end_coord.y], end_row_cells, window)) return false;
    if (end_coord.y > range.start and link_extend.softWraps(
        render_state.screen,
        row_raws[end_coord.y - 1],
        row_cells_all[end_coord.y - 1].slice().items(.raw),
        window,
    )) return false;

    // Only extend scheme-based URLs (https://, ftp://, etc.), NOT file
    // path matches. The path branches of the URL regex are too broad
    // (allow spaces, bare relatives) and would stitch unrelated text.
    if (!link_extend.hasUrlScheme(initial_text) and
        link_extend.trailingScheme(initial_text) == null) return false;

    // Build the extended string: initial match text + continuation rows.
    var ext_builder: std.Io.Writer.Allocating = .init(alloc);
    defer ext_builder.deinit();
    var ext_map: std.ArrayList(point.Coordinate) = .empty;
    defer ext_map.deinit(alloc);

    // Prepend the initial match text (coordinates already tracked in the
    // caller's map, so we only track continuation coordinates).
    try ext_builder.writer.writeAll(initial_text);
    // Rows are written once we know where each one ends. The first starts
    // after the match, which may have dropped trailing punctuation.
    var previous = link_extend.UrlRow.init(
        end_row_cells,
        window,
        row_cells_all[end_coord.y].slice().items(.style),
        link_osc8,
    );
    var pending: ?link_extend.ColumnWindow = null;
    var first_row_len: usize = initial_text.len;

    // Extend across subsequent rows within the same column window.
    const max_y: usize = @min(
        @as(usize, end_coord.y) + link_extend.max_extend_rows + 1,
        rows,
    );

    var next_y: usize = @as(usize, end_coord.y) + 1;
    while (next_y < max_y) : (next_y += 1) {
        const next_slice = row_cells_all[next_y].slice();
        const next_cells_raw = next_slice.items(.raw);

        // Stop at a row that soft-wraps to avoid mixing contexts. The row
        // above doesn't wrap, or we would have stopped there.
        if (link_extend.softWraps(render_state.screen, row_raws[next_y], next_cells_raw, window)) break;

        // Verify that the same column window exists on this row.
        const next_window = link_extend.detectColumnWindow(
            next_cells_raw,
            window.left,
            render_state.cols,
        );
        if (next_window.left != window.left or next_window.right != window.right) break;
        const candidate = link_extend.UrlRow.init(next_cells_raw, next_window, next_slice.items(.style), link_osc8);
        const join = previous.join(candidate, render_state.screen, row_raws[next_y - 1].wrap) orelse break;

        if (pending) |*bounds| {
            bounds.right = join.right;
            try link_extend.extractWindowText(
                &ext_builder.writer,
                link_osc8,
                previous.cells,
                row_cells_all[next_y - 1].slice().items(.grapheme),
                bounds.*,
                @intCast(next_y - 1),
                .{ .alloc = alloc, .map = &ext_map },
            );
        } else {
            // The match must reach the end of the first row.
            if (end_coord.x > join.right) return false;
            for (previous.cells[@as(usize, end_coord.x) + 1 .. @as(usize, join.right) + 1]) |cell| {
                if ((link_extend.urlCodepoint(cell, link_osc8) orelse continue) <= ' ') return false;
            }
            if (end_coord.x < join.right) try link_extend.extractWindowText(
                &ext_builder.writer,
                link_osc8,
                previous.cells,
                row_cells_all[end_coord.y].slice().items(.grapheme),
                .{ .left = end_coord.x + 1, .right = join.right },
                @intCast(end_coord.y),
                .{ .alloc = alloc, .map = &ext_map },
            );
            first_row_len = ext_builder.writer.buffered().len;
        }
        pending = .{ .left = join.left, .right = window.right };
        previous = candidate;
    }

    // The last row continues to the edge. The regex finds the URL's end.
    const last = pending orelse return false;
    try link_extend.extractWindowText(
        &ext_builder.writer,
        link_osc8,
        previous.cells,
        row_cells_all[next_y - 1].slice().items(.grapheme),
        last,
        @intCast(next_y - 1),
        .{ .alloc = alloc, .map = &ext_map },
    );

    if (ext_map.items.len == 0) return false;

    // Re-run the regex on the extended string to find the full match.
    const ext_str = ext_builder.writer.buffered();
    var ext_region = try terminal.StringMap.search(regex, ext_str) orelse return false;
    defer ext_region.deinit();

    // The match must start at position 0 (continuation of the same URL).
    if (ext_region.starts()[0] != 0) return false;

    // Check that the match extends beyond the initial text.
    const match_end: usize = @intCast(ext_region.ends()[0]);
    if (match_end <= first_row_len) return false;

    // The extended portion covers bytes initial_text.len..match_end.
    // ext_map tracks coordinates starting from the first continuation byte.
    const ext_byte_count = @min(match_end - initial_text.len, ext_map.items.len);
    if (ext_byte_count == 0) return false;

    for (ext_map.items[0..ext_byte_count]) |pt| {
        try ext_coords.append(alloc, pt);
    }

    return true;
}

test "renderCellMap includes a wrapped URL starting in captured scrollback" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var t = try Terminal.init(testing.io, alloc, .{
        .cols = 25,
        .rows = 2,
        .max_scrollback_bytes = 1_000_000,
    });
    defer t.deinit(alloc);
    var stream = t.vtStream();
    defer stream.deinit();
    stream.nextSlice("  \x1b[36mhttps://example.com/\r\n  chapter\x1b[0m\r\n");

    var state: terminal.RenderState = .empty;
    defer state.deinit(alloc);
    // Only one of the three requested rows is populated.
    state.overscan_request = .{ .above = 3 };
    try state.update(alloc, &t);
    try testing.expectEqual(1, state.overscan.above);
    var set = try Set.fromConfig(alloc, &.{.{
        .regex = @import("../config/url.zig").regex,
        .action = .open,
        .highlight = .hover,
    }});
    defer set.deinit(alloc);
    var result: terminal.RenderState.CellSet = .empty;
    defer result.deinit(alloc);
    try set.renderCellMap(alloc, &result, &state, .{ .x = 3, .y = 0 }, .{});
    try testing.expectEqual("chapter".len, result.count());
    for (2..9) |x| try testing.expect(result.contains(.{ .x = @intCast(x), .y = 0 }));
}

test "renderCellMap" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var t: terminal.Terminal = try .init(testing.io, alloc, .{
        .cols = 5,
        .rows = 3,
    });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();
    const str = "1ABCD2EFGH\r\n3IJKL";
    s.nextSlice(str);

    var state: terminal.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);

    // Get a set
    var set = try Set.fromConfig(alloc, &.{
        .{
            .regex = "AB",
            .action = .{ .open = {} },
            .highlight = .{ .always = {} },
        },

        .{
            .regex = "EF",
            .action = .{ .open = {} },
            .highlight = .{ .always = {} },
        },
    });
    defer set.deinit(alloc);

    // Get our matches
    var result: terminal.RenderState.CellSet = .empty;
    defer result.deinit(alloc);
    try set.renderCellMap(
        alloc,
        &result,
        &state,
        null,
        .{},
    );
    try testing.expect(!result.contains(.{ .x = 0, .y = 0 }));
    try testing.expect(result.contains(.{ .x = 1, .y = 0 }));
    try testing.expect(result.contains(.{ .x = 2, .y = 0 }));
    try testing.expect(!result.contains(.{ .x = 3, .y = 0 }));
    try testing.expect(result.contains(.{ .x = 1, .y = 1 }));
    try testing.expect(!result.contains(.{ .x = 1, .y = 2 }));
}

test "renderCellMap hover links" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var t: terminal.Terminal = try .init(testing.io, alloc, .{
        .cols = 5,
        .rows = 3,
    });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();
    const str = "1ABCD2EFGH\r\n3IJKL";
    s.nextSlice(str);

    var state: terminal.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);

    // Get a set
    var set = try Set.fromConfig(alloc, &.{
        .{
            .regex = "AB",
            .action = .{ .open = {} },
            .highlight = .{ .hover = {} },
        },

        .{
            .regex = "EF",
            .action = .{ .open = {} },
            .highlight = .{ .always = {} },
        },
    });
    defer set.deinit(alloc);

    // Not hovering over the first link
    {
        var result: terminal.RenderState.CellSet = .empty;
        defer result.deinit(alloc);
        try set.renderCellMap(
            alloc,
            &result,
            &state,
            null,
            .{},
        );

        // Test our matches
        try testing.expect(!result.contains(.{ .x = 0, .y = 0 }));
        try testing.expect(!result.contains(.{ .x = 1, .y = 0 }));
        try testing.expect(!result.contains(.{ .x = 2, .y = 0 }));
        try testing.expect(!result.contains(.{ .x = 3, .y = 0 }));
        try testing.expect(result.contains(.{ .x = 1, .y = 1 }));
        try testing.expect(!result.contains(.{ .x = 1, .y = 2 }));
    }

    // Hovering over the first link
    {
        var result: terminal.RenderState.CellSet = .empty;
        defer result.deinit(alloc);
        try set.renderCellMap(
            alloc,
            &result,
            &state,
            .{ .x = 1, .y = 0 },
            .{},
        );

        // Test our matches
        try testing.expect(!result.contains(.{ .x = 0, .y = 0 }));
        try testing.expect(result.contains(.{ .x = 1, .y = 0 }));
        try testing.expect(result.contains(.{ .x = 2, .y = 0 }));
        try testing.expect(!result.contains(.{ .x = 3, .y = 0 }));
        try testing.expect(result.contains(.{ .x = 1, .y = 1 }));
        try testing.expect(!result.contains(.{ .x = 1, .y = 2 }));
    }
}

test "renderCellMap inactive links don't allocate" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    var t: terminal.Terminal = try .init(io, alloc, .{
        .cols = 5,
        .rows = 3,
    });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();
    const str = "1ABCD2EFGH\r\n3IJKL";
    s.nextSlice(str);

    var state: terminal.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);

    var set = try Set.fromConfig(alloc, &.{
        .{
            .regex = "AB",
            .action = .{ .open = {} },
            .highlight = .{ .hover = {} },
        },

        .{
            .regex = "EF",
            .action = .{ .open = {} },
            .highlight = .{ .always_mods = .{ .ctrl = true } },
        },

        .{
            .regex = "IJ",
            .action = .{ .open = {} },
            .highlight = .{ .hover_mods = .{ .shift = true } },
        },
    });
    defer set.deinit(alloc);

    var failing = std.testing.FailingAllocator.init(
        alloc,
        .{ .fail_index = 0 },
    );
    const failing_alloc = failing.allocator();

    var result: terminal.RenderState.CellSet = .empty;
    defer result.deinit(failing_alloc);
    try set.renderCellMap(
        failing_alloc,
        &result,
        &state,
        null,
        .{},
    );

    try testing.expectEqual(@as(usize, 0), result.count());
}

test "renderCellMap mods no match" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var t: terminal.Terminal = try .init(testing.io, alloc, .{
        .cols = 5,
        .rows = 3,
    });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();
    const str = "1ABCD2EFGH\r\n3IJKL";
    s.nextSlice(str);

    var state: terminal.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);

    // Get a set
    var set = try Set.fromConfig(alloc, &.{
        .{
            .regex = "AB",
            .action = .{ .open = {} },
            .highlight = .{ .always = {} },
        },

        .{
            .regex = "EF",
            .action = .{ .open = {} },
            .highlight = .{ .always_mods = .{ .ctrl = true } },
        },
    });
    defer set.deinit(alloc);

    // Get our matches
    var result: terminal.RenderState.CellSet = .empty;
    defer result.deinit(alloc);
    try set.renderCellMap(
        alloc,
        &result,
        &state,
        null,
        .{},
    );

    // Test our matches
    try testing.expect(!result.contains(.{ .x = 0, .y = 0 }));
    try testing.expect(result.contains(.{ .x = 1, .y = 0 }));
    try testing.expect(result.contains(.{ .x = 2, .y = 0 }));
    try testing.expect(!result.contains(.{ .x = 3, .y = 0 }));
    try testing.expect(!result.contains(.{ .x = 1, .y = 1 }));
    try testing.expect(!result.contains(.{ .x = 1, .y = 2 }));
}
