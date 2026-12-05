//! ROOTSHELL-PREDICT: typing prediction for high-latency remote sessions.
//!
//! Typed input is drawn before the server echoes it. Each keystroke the user
//! sends becomes a set of conditional cell and cursor predictions in the
//! active area. As output arrives the predictions are checked against the
//! real screen: a confirmed prediction makes the rest of its epoch
//! displayable, a wrong one throws its epoch away. Predictions are display
//! only: the renderer patches its own row copies (`Overlay.apply`), page
//! memory is never touched.
//!
//! Anything the engine can't model (Enter, escape sequences, wide text, the
//! last column) starts a new epoch. A new epoch stays hidden until one of its
//! predictions is confirmed, so text typed at an echo-off prompt never shows.
//!
//! A mismatch only counts once the server has had the input. In `.acked`
//! mode the app reports server receipt through `ack`; in `.deadline` mode
//! receipt is assumed after the smoothed echo round trip plus slack.
//!
//! Display is adaptive: nothing is drawn until the measured echo round trip
//! is slow, or an echo stalls. Very slow links underline predictions.
//!
//! Threading: every method requires the renderer state mutex. Callers pass
//! `now` on the `.awake` clock (CLOCK_UPTIME_RAW on Darwin), the same clock
//! the app uses for `ack` timestamps.

const std = @import("std");
const Allocator = std.mem.Allocator;
const terminal = @import("../terminal/main.zig");
const unicode = @import("../unicode/main.zig");
const page = terminal.page;

const log = std.log.scoped(.renderer_predict);

/// Matches ghostty_prediction_mode_e.
pub const Mode = enum(c_int) {
    off = 0,
    deadline = 1,
    acked = 2,

    test "ghostty.h Mode" {
        try @import("../lib/main.zig").checkGhosttyHEnum(Mode, "GHOSTTY_PREDICTION_");
    }
};

const ms = std.time.ns_per_ms;

/// Time the server gets after receipt before a mismatch counts.
const echo_slack_ns = 50 * ms;
/// Bounds on the deadline-mode receipt estimate (before slack).
const deadline_min_ns = 100 * ms;
const deadline_max_ns = 2000 * ms;
/// Round trip assumed before the first sample.
const initial_rtt_ns = 250 * ms;

/// Show predictions above this round trip; hide again at or below the low mark.
const show_high_ns = 60 * ms;
const show_low_ns = 40 * ms;
/// Underline predictions above this round trip; stop at or below the low mark.
const flag_high_ns = 160 * ms;
const flag_low_ns = 100 * ms;

/// A prediction pending this long shows predictions regardless of round trip.
const glitch_threshold_ns = 250 * ms;
/// A prediction pending this long also underlines them.
const glitch_flag_threshold_ns = 5000 * ms;
/// Quick confirmations needed to clear the glitch trigger.
const glitch_repair_count = 10;
/// Minimum spacing between confirmations that count toward repair.
const glitch_repair_min_interval_ns = 150 * ms;

/// Style id for underlined predicted cells whose neighbor is unstyled. The
/// renderer only reads `style` for non-default ids; no page lookup uses it.
const overlay_style_id = std.math.maxInt(@FieldType(page.Cell, "style_id"));

const max_orig = 4;

/// A predicted cell or cursor, sorted by what the real screen says.
const Validity = enum {
    inactive,
    pending,
    correct,
    correct_no_credit,
    incorrect,
};

const CellPrediction = struct {
    active: bool = false,
    /// The content can't be predicted (e.g. text pushed past the last
    /// column). Never drawn; confirms nothing.
    unknown: bool = false,
    /// Predicted codepoint; 0 is blank.
    replacement: u21 = 0,
    epoch: u64 = 0,
    noted_ns: u64 = 0,
    /// A server receipt was requested for the write carrying this input;
    /// otherwise it is judged by timing.
    receipt: bool = false,
    /// Contents this cell held before (actual or previously predicted). The
    /// predicted text reappearing as one of these earns no credit.
    orig: [max_orig]u21 = @splat(0),
    orig_len: u8 = 0,
    orig_overflow: bool = false,

    fn reset(self: *CellPrediction) void {
        self.* = .{};
    }

    /// Prepare for a new prediction, keeping what this cell used to hold.
    fn resetWithOrig(self: *CellPrediction) void {
        if (!self.active or self.unknown) {
            self.reset();
            return;
        }
        self.pushOrig(self.replacement);
        self.active = false;
    }

    fn pushOrig(self: *CellPrediction, cp: u21) void {
        if (self.orig_len < max_orig) {
            self.orig[self.orig_len] = cp;
            self.orig_len += 1;
        } else {
            self.orig_overflow = true;
        }
    }

    fn origContains(self: *const CellPrediction, cp: u21) bool {
        for (self.orig[0..self.orig_len]) |o| if (sameText(o, cp)) return true;
        return self.orig_overflow;
    }
};

const CursorPrediction = struct {
    x: terminal.size.CellCountInt,
    y: terminal.size.CellCountInt,
    epoch: u64,
    noted_ns: u64,
    receipt: bool,
};

const Row = struct {
    y: terminal.size.CellCountInt,
    cells: []CellPrediction,
};

const Grid = struct {
    rows: terminal.size.CellCountInt,
    cols: terminal.size.CellCountInt,
    screen: terminal.ScreenSet.Key,
};

/// One typed-input token.
const Token = union(enum) {
    print: u21,
    backspace,
    execute: u8,
    /// Final byte of a CSI or SS3 sequence with no parameters.
    csi: u8,
    /// Anything else: escapes, parameterized CSI, invalid UTF-8.
    other,
};

/// Tokenizes the bytes the user sends. Only what the engine can model gets
/// its own token; state persists across calls like the remote parser's.
const InputParser = struct {
    state: enum { ground, esc, csi, ss3 } = .ground,
    csi_plain: bool = true,
    utf8: [4]u8 = undefined,
    utf8_len: u3 = 0,
    utf8_need: u3 = 0,

    fn next(self: *InputParser, c: u8) ?Token {
        switch (self.state) {
            .ground => {},
            .esc => switch (c) {
                '[' => {
                    self.state = .csi;
                    self.csi_plain = true;
                    return null;
                },
                'O' => {
                    self.state = .ss3;
                    return null;
                },
                else => {
                    self.state = .ground;
                    return .other;
                },
            },
            .csi => switch (c) {
                0x40...0x7e => {
                    self.state = .ground;
                    return if (self.csi_plain) .{ .csi = c } else .other;
                },
                0x20...0x3f => {
                    self.csi_plain = false;
                    return null;
                },
                else => {
                    self.state = .ground;
                    return .other;
                },
            },
            .ss3 => {
                // Application-mode cursor keys move like their CSI forms.
                self.state = .ground;
                return .{ .csi = c };
            },
        }

        if (self.utf8_need > 0) {
            if (c & 0xC0 != 0x80) {
                self.utf8_need = 0;
                self.utf8_len = 0;
                return .other;
            }
            self.utf8[self.utf8_len] = c;
            self.utf8_len += 1;
            if (self.utf8_len < self.utf8_need) return null;
            const seq = self.utf8[0..self.utf8_len];
            self.utf8_need = 0;
            self.utf8_len = 0;
            const cp = std.unicode.utf8Decode(seq) catch return .other;
            return .{ .print = cp };
        }

        switch (c) {
            0x1b => {
                self.state = .esc;
                return null;
            },
            0x7f => return .backspace,
            0x00...0x1a, 0x1c...0x1f => return .{ .execute = c },
            0x20...0x7e => return .{ .print = c },
            else => {
                const len = std.unicode.utf8ByteSequenceLength(c) catch return .other;
                self.utf8[0] = c;
                self.utf8_len = 1;
                self.utf8_need = len;
                return null;
            },
        }
    }
};

/// What the renderer draws for one frame, in active-area coordinates.
pub const Overlay = struct {
    cells: []const Cell,
    cursor: ?Pos,
    underline: bool,

    pub const Pos = struct {
        x: terminal.size.CellCountInt,
        y: terminal.size.CellCountInt,
    };

    pub const Cell = struct {
        x: terminal.size.CellCountInt,
        y: terminal.size.CellCountInt,
        /// 0 is blank.
        cp: u21,
    };

    /// Patch the render state's row copies. Only valid when the viewport is
    /// at the bottom (active == viewport), which `Engine.frame` guarantees.
    /// Removal relies on the renderer re-copying `Frame.refresh_rows`.
    pub fn apply(self: *const Overlay, state: *terminal.RenderState) void {
        const vp_start = state.viewportStart();
        const row_data = state.row_data.slice();
        const row_cells = row_data.items(.cells);
        const row_dirty = row_data.items(.dirty);
        const row_applied = row_data.items(.applied_styles);

        for (self.cells) |c| {
            if (c.y >= state.rows or c.x >= state.cols) continue;
            const idx = vp_start + c.y;
            if (idx >= row_cells.len) continue;
            const slice = row_cells[idx].slice();
            const raws = slice.items(.raw);
            const styles = slice.items(.style);
            if (c.x >= raws.len) continue;

            // Wide text and its spacers keep their real contents.
            if (raws[c.x].wide != .narrow) continue;

            var next = page.Cell.init(c.cp);
            var style: terminal.Style = .{};
            // Take the style of the text to the left, as typed text does.
            if (c.x > 0 and raws[c.x - 1].hasStyling()) {
                next.style_id = raws[c.x - 1].style_id;
                style = styles[c.x - 1];
            }
            if (self.underline) {
                style.flags.underline = .single;
                next.style_id = overlay_style_id;
            }

            const same = @as(u64, @bitCast(raws[c.x])) == @as(u64, @bitCast(next)) and
                (!next.hasStyling() or styles[c.x].eql(style));
            if (same) continue;

            raws[c.x] = next;
            if (next.hasStyling()) styles[c.x] = style;
            row_dirty[idx] = true;
            // The row's style cache no longer describes its cells; without
            // this the next endUpdate can skip the fill and keep our style.
            row_applied[idx].clearRetainingCapacity();
        }

        if (self.cursor) |pos| cursor: {
            if (pos.y >= state.rows or pos.x >= state.cols) break :cursor;
            const idx = vp_start + pos.y;
            if (idx >= row_cells.len) break :cursor;
            const raws = row_cells[idx].slice().items(.raw);
            if (pos.x >= raws.len) break :cursor;
            state.cursor.active = .{ .x = pos.x, .y = pos.y };
            state.cursor.viewport = .{ .x = pos.x, .y = pos.y, .wide_tail = false };
            state.cursor.cell = raws[pos.x];
        }
    }
};

/// Result of `Engine.frame`.
pub const Frame = struct {
    /// Null when nothing is drawn.
    overlay: ?Overlay,
    /// Viewport rows (active coordinates) drawn by the previous or this
    /// overlay; the renderer re-copies them from page memory before `apply`.
    /// Empty when the overlay did not change.
    refresh_rows: []const terminal.size.CellCountInt,
    /// When the engine next needs a frame without new output (`.awake` ns).
    next_deadline_ns: ?u64,
};

const max_ghosts = 16;

/// An expired timed prediction, kept to sample a late echo.
const Ghost = struct {
    x: terminal.size.CellCountInt,
    y: terminal.size.CellCountInt,
    cp: u21,
    noted_ns: u64,
};

pub const Engine = struct {
    alloc: Allocator,
    mode: Mode = .off,
    parser: InputParser = .{},

    rows: std.ArrayList(Row) = .empty,
    cursors: std.ArrayList(CursorPrediction) = .empty,

    prediction_epoch: u64 = 1,
    confirmed_epoch: u64 = 0,
    grid: ?Grid = null,

    srtt_ns: u64 = initial_rtt_ns,
    rttvar_ns: u64 = initial_rtt_ns / 2,
    rtt_sampled: bool = false,
    /// The estimate came from a receipt's round trip, before any echo was
    /// measured; the first echo sample replaces it.
    rtt_seeded: bool = false,

    /// Whether the input being noted had a receipt requested for its write.
    note_receipt: bool = false,

    /// Timed predictions that expired with nothing echoed. If the text shows
    /// up later the link slowed down: sample it, so the deadline catches up.
    /// Never drawn; a rejected key simply never matches.
    ghosts: [max_ghosts]Ghost = undefined,
    ghost_len: u8 = 0,

    /// Latest server receipt: input noted at or before `sent_before_ns`
    /// reached the server, as reported at `received_ns`.
    ack_sent_before_ns: u64 = 0,
    ack_received_ns: u64 = 0,

    srtt_trigger: bool = false,
    flagging: bool = false,
    /// Mirror of `wantsReceipts` for lock-free reads on the input path.
    receipts_wanted: std.atomic.Value(bool) = .init(true),
    glitch_trigger: u32 = 0,
    last_quick_confirmation_ns: u64 = 0,

    /// Hash of the last drawn overlay; 0 when nothing was drawn.
    overlay_hash: u64 = 0,
    /// Rows the last drawn overlay touched, including its cursor row.
    drawn_rows: std.ArrayList(terminal.size.CellCountInt) = .empty,

    /// Where the real cursor was when the engine last went idle. Input that
    /// starts elsewhere (a click into another field) starts a new epoch.
    idle_cursor: ?Overlay.Pos = null,
    /// While predictions are pending, where the real cursor may be: on the
    /// row typing started on, between the start and any predicted position
    /// (echo lags). Null when typing left that row.
    span: ?Span = null,

    const Span = struct {
        y: terminal.size.CellCountInt,
        lo: terminal.size.CellCountInt,
        hi: terminal.size.CellCountInt,
    };

    pub fn init(alloc: Allocator) Engine {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Engine) void {
        self.clearRows();
        self.rows.deinit(self.alloc);
        self.cursors.deinit(self.alloc);
        self.drawn_rows.deinit(self.alloc);
    }

    pub fn setMode(self: *Engine, mode: Mode) void {
        if (self.mode == mode) return;
        self.mode = mode;
        self.receipts_wanted.store(self.wantsReceipts(), .monotonic);
        self.parser = .{};
        self.ack_sent_before_ns = 0;
        self.ack_received_ns = 0;
        self.glitch_trigger = 0;
        self.ghost_len = 0;
        self.reset();
    }

    /// Server receipt of everything noted at or before `sent_before_ns`.
    /// Returns whether anything is waiting to be judged. `rtt_ns` (the
    /// receipt's round trip, or 0) only seeds the estimate until an echo is
    /// measured: display follows the echo, which includes hops past sshd.
    pub fn ack(self: *Engine, sent_before_ns: u64, rtt_ns: u64, now_ns: u64) bool {
        if (self.mode != .acked) return false;
        if (sent_before_ns > self.ack_sent_before_ns) {
            self.ack_sent_before_ns = sent_before_ns;
            self.ack_received_ns = now_ns;
        }
        if (rtt_ns > 0 and !self.rtt_sampled and !self.rtt_seeded) {
            self.srtt_ns = rtt_ns;
            self.rttvar_ns = rtt_ns / 2;
            self.rtt_seeded = true;
        } else if (rtt_ns > 0 and self.rtt_seeded) {
            // Still the only timing source: keep following the transport.
            self.srttUpdate(rtt_ns);
        }
        if (rtt_ns > 0 and self.rtt_seeded) {
            self.updateTriggers();
            self.receipts_wanted.store(self.wantsReceipts(), .monotonic);
        }
        return self.active();
    }

    /// Bytes the user sent to the remote side (keys, typed text; never paste
    /// or terminal replies), stamped before they were handed to the session.
    /// Returns whether a frame is worthwhile: predictions may be drawn, or
    /// the first one just became pending and its deadline needs arming.
    /// `receipt`: whether a server receipt was requested for the write
    /// carrying these bytes (decided before sending; see `wantsReceipts`).
    pub fn noteInput(
        self: *Engine,
        bytes: []const u8,
        t: *terminal.Terminal,
        now_ns: u64,
        receipt: bool,
    ) bool {
        if (self.mode == .off) return false;
        self.cull(t, now_ns);
        self.note_receipt = self.mode == .acked and receipt;

        // A known password prompt never shows typed text.
        if (t.flags.password_input) {
            self.reset();
            return false;
        }

        const real = t.screens.active.cursor;
        const was_idle = !self.active();
        if (was_idle) {
            // Input away from where the engine went idle (a click into
            // another field) earns no trust from earlier confirmations.
            const moved = if (self.idle_cursor) |p| p.x != real.x or p.y != real.y else true;
            if (moved) self.becomeTentative();
            self.span = .{ .y = real.y, .lo = real.x, .hi = real.x };
        } else if (self.span) |sp| {
            // The cursor went somewhere typing can't explain, e.g. the
            // application switched fields with input still unechoed.
            if (real.y != sp.y or real.x < sp.lo or real.x > sp.hi) {
                self.reset();
                self.span = .{ .y = real.y, .lo = real.x, .hi = real.x };
            }
        }

        for (bytes) |b| {
            const tok = self.parser.next(b) orelse continue;
            self.handle(tok, t, now_ns) catch |err| {
                log.warn("prediction dropped err={}", .{err});
                self.reset();
                return false;
            };
        }

        if (self.span) |*sp| {
            if (self.cursors.items.len > 0) {
                const c = self.cursor();
                if (c.y != sp.y) {
                    self.span = null;
                } else {
                    sp.lo = @min(sp.lo, c.x);
                    sp.hi = @max(sp.hi, c.x);
                }
            }
        }

        return self.srtt_trigger or self.glitch_trigger > 0 or
            (was_idle and self.active());
    }

    /// Input the engine can't see (too long to copy) starts a new epoch.
    pub fn noteUnmodeled(self: *Engine) void {
        if (self.mode == .off) return;
        self.becomeTentative();
    }

    /// Judge predictions against the screen, then build this frame's
    /// overlay in `alloc`.
    pub fn frame(
        self: *Engine,
        alloc: Allocator,
        t: *terminal.Terminal,
        now_ns: u64,
    ) Frame {
        var overlay: ?Overlay = null;
        if (self.mode != .off) {
            self.cull(t, now_ns);
            // A password prompt appeared: nothing typed before it may show.
            if (t.flags.password_input) {
                if (self.active()) self.reset();
            } else {
                overlay = self.snapshot(alloc, t) catch null;
            }
        }

        const hash = if (overlay) |o| hashOverlay(&o) else 0;
        var refresh: []const terminal.size.CellCountInt = &.{};
        if (hash != self.overlay_hash) {
            self.overlay_hash = hash;
            refresh = self.swapDrawnRows(alloc, overlay) catch rows: {
                // Can't track rows: drop the overlay this frame, refresh what
                // was drawn before.
                overlay = null;
                self.overlay_hash = 0;
                break :rows alloc.dupe(terminal.size.CellCountInt, self.drawn_rows.items) catch &.{};
            };
        }

        return .{
            .overlay = overlay,
            .refresh_rows = refresh,
            .next_deadline_ns = if (self.mode == .off) null else self.nextDeadline(now_ns),
        };
    }

    /// Record the rows `overlay` touches; return them plus the rows the
    /// previous overlay touched.
    fn swapDrawnRows(
        self: *Engine,
        alloc: Allocator,
        overlay: ?Overlay,
    ) Allocator.Error![]const terminal.size.CellCountInt {
        var refresh: std.ArrayList(terminal.size.CellCountInt) = .empty;
        try refresh.appendSlice(alloc, self.drawn_rows.items);

        self.drawn_rows.clearRetainingCapacity();
        if (overlay) |o| {
            for (o.cells) |c| try addRow(self.alloc, &self.drawn_rows, c.y);
            if (o.cursor) |p| try addRow(self.alloc, &self.drawn_rows, p.y);
        }
        for (self.drawn_rows.items) |y| try addRow(alloc, &refresh, y);
        return refresh.items;
    }

    fn handle(
        self: *Engine,
        tok: Token,
        t: *terminal.Terminal,
        now_ns: u64,
    ) Allocator.Error!void {
        switch (tok) {
            .print => |cp| {
                try self.initCursor(t, now_ns);
                if (unicode.codepointWidth(cp) != 1) {
                    self.becomeTentative();
                    return;
                }
                try self.predictPrint(cp, t, now_ns);
            },
            .backspace => {
                try self.initCursor(t, now_ns);
                try self.predictBackspace(t, now_ns);
            },
            .execute => |c| {
                self.becomeTentative();
                if (c == '\r') try self.newlineCarriageReturn(t, now_ns);
            },
            .csi => |final| switch (final) {
                'C' => {
                    try self.initCursor(t, now_ns);
                    const cur = self.cursor();
                    if (cur.x + 1 < t.cols) {
                        cur.x += 1;
                        cur.noted_ns = now_ns;
                        cur.receipt = self.note_receipt;
                    }
                },
                'D' => {
                    try self.initCursor(t, now_ns);
                    const cur = self.cursor();
                    if (cur.x > 0) {
                        cur.x -= 1;
                        cur.noted_ns = now_ns;
                        cur.receipt = self.note_receipt;
                    }
                },
                else => self.becomeTentative(),
            },
            .other => self.becomeTentative(),
        }
    }

    /// Insert at the predicted cursor, shifting the rest of the row right.
    fn predictPrint(
        self: *Engine,
        cp: u21,
        t: *terminal.Terminal,
        now_ns: u64,
    ) Allocator.Error!void {
        const cols = t.cols;
        const cur_x = self.cursor().x;
        const cur_y = self.cursor().y;
        const row = try self.getOrMakeRow(cur_y, cols);
        const actual = rowCells(t, cur_y);

        // The last column wraps differently per application.
        if (cur_x + 1 >= cols) self.becomeTentative();
        const epoch = self.prediction_epoch;

        // Right to left so each cell reads its left neighbor's old state.
        // Blank past the row's content stays blank: shift only what's there.
        var i: usize = if (occupiedEnd(row, actual, cur_x)) |end| @min(cols - 1, end + 1) else cur_x;
        while (i > cur_x) : (i -= 1) {
            const prev = row.cells[i - 1];
            const cell = &row.cells[i];
            cell.resetWithOrig();
            cell.active = true;
            cell.epoch = epoch;
            cell.noted_ns = now_ns;
            cell.receipt = self.note_receipt;
            cell.pushOrig(actualAt(actual, i));
            if (i == cols - 1) {
                cell.unknown = true;
            } else if (prev.active) {
                cell.unknown = prev.unknown;
                if (!prev.unknown) cell.replacement = prev.replacement;
            } else {
                cell.unknown = false;
                cell.replacement = actualAt(actual, i - 1);
            }
        }

        const cell = &row.cells[cur_x];
        cell.resetWithOrig();
        cell.active = true;
        cell.unknown = false;
        cell.epoch = epoch;
        cell.noted_ns = now_ns;
        cell.receipt = self.note_receipt;
        cell.replacement = cp;
        cell.pushOrig(actualAt(actual, cur_x));

        const cur = self.cursor();
        cur.noted_ns = now_ns;
        cur.receipt = self.note_receipt;
        if (cur.x + 1 < cols) {
            cur.x += 1;
        } else {
            self.becomeTentative();
            try self.newlineCarriageReturn(t, now_ns);
        }
    }

    /// Delete left of the predicted cursor, shifting the rest of the row left.
    fn predictBackspace(
        self: *Engine,
        t: *terminal.Terminal,
        now_ns: u64,
    ) Allocator.Error!void {
        const cols = t.cols;
        const cur = self.cursor();
        if (cur.x == 0) return;
        const actual = rowCells(t, cur.y);
        // The shell marked this cell as prompt (OSC 133): backspace won't
        // delete it, so don't predict that it does.
        if (actual) |a| if (cur.x - 1 < a.len and a[cur.x - 1].semantic_content == .prompt) {
            self.becomeTentative();
            return;
        };
        cur.x -= 1;
        cur.noted_ns = now_ns;
        cur.receipt = self.note_receipt;
        const start = cur.x;
        const row = try self.getOrMakeRow(cur.y, cols);

        // Left to right so each cell reads its right neighbor's old state.
        // Blank past the row's content stays blank: shift only what's there.
        const end = occupiedEnd(row, actual, start) orelse return;
        var i: usize = start;
        while (i <= end) : (i += 1) {
            const cell = &row.cells[i];
            cell.resetWithOrig();
            cell.active = true;
            cell.epoch = self.prediction_epoch;
            cell.noted_ns = now_ns;
            cell.receipt = self.note_receipt;
            cell.pushOrig(actualAt(actual, i));
            if (i + 1 < cols) {
                const next = row.cells[i + 1];
                if (next.active) {
                    cell.unknown = next.unknown;
                    if (!next.unknown) cell.replacement = next.replacement;
                } else {
                    cell.unknown = false;
                    cell.replacement = actualAt(actual, i + 1);
                }
            } else {
                cell.unknown = true;
            }
        }
    }

    fn newlineCarriageReturn(
        self: *Engine,
        t: *terminal.Terminal,
        now_ns: u64,
    ) Allocator.Error!void {
        try self.initCursor(t, now_ns);
        const cur = self.cursor();
        cur.x = 0;
        // On the last row the screen scrolls; what lands there (a new prompt,
        // a multi-line one) can't be predicted, so only the cursor moves.
        if (cur.y + 1 < t.rows) cur.y += 1;
    }

    fn initCursor(
        self: *Engine,
        t: *terminal.Terminal,
        now_ns: u64,
    ) Allocator.Error!void {
        if (self.cursors.items.len == 0) {
            const c = t.screens.active.cursor;
            try self.cursors.append(self.alloc, .{
                .x = c.x,
                .y = c.y,
                .epoch = self.prediction_epoch,
                .noted_ns = now_ns,
                .receipt = self.note_receipt,
            });
        } else if (self.cursor().epoch != self.prediction_epoch) {
            const last = self.cursor().*;
            try self.cursors.append(self.alloc, .{
                .x = last.x,
                .y = last.y,
                .epoch = self.prediction_epoch,
                .noted_ns = now_ns,
                .receipt = self.note_receipt,
            });
        }
    }

    fn cursor(self: *Engine) *CursorPrediction {
        return &self.cursors.items[self.cursors.items.len - 1];
    }

    fn getOrMakeRow(
        self: *Engine,
        y: terminal.size.CellCountInt,
        cols: terminal.size.CellCountInt,
    ) Allocator.Error!*Row {
        for (self.rows.items) |*row| if (row.y == y) return row;
        const cells = try self.alloc.alloc(CellPrediction, cols);
        errdefer self.alloc.free(cells);
        @memset(cells, .{});
        try self.rows.append(self.alloc, .{ .y = y, .cells = cells });
        return &self.rows.items[self.rows.items.len - 1];
    }

    fn becomeTentative(self: *Engine) void {
        self.prediction_epoch += 1;
    }

    fn reset(self: *Engine) void {
        self.clearRows();
        self.cursors.clearRetainingCapacity();
        self.becomeTentative();
    }

    fn clearRows(self: *Engine) void {
        for (self.rows.items) |row| self.alloc.free(row.cells);
        self.rows.clearRetainingCapacity();
    }

    /// Drop `epoch` and everything after it; the real cursor restarts.
    fn killEpoch(
        self: *Engine,
        epoch: u64,
        t: *terminal.Terminal,
        now_ns: u64,
    ) Allocator.Error!void {
        var i: usize = 0;
        while (i < self.cursors.items.len) {
            if (self.cursors.items[i].epoch >= epoch) {
                _ = self.cursors.orderedRemove(i);
            } else i += 1;
        }

        const c = t.screens.active.cursor;
        try self.cursors.append(self.alloc, .{
            .x = c.x,
            .y = c.y,
            .epoch = self.prediction_epoch,
            .noted_ns = now_ns,
            .receipt = false,
        });

        for (self.rows.items) |row| {
            for (row.cells) |*cell| {
                if (cell.active and cell.epoch >= epoch) cell.reset();
            }
        }

        self.becomeTentative();
    }

    fn active(self: *const Engine) bool {
        if (self.cursors.items.len > 0) return true;
        for (self.rows.items) |row| {
            for (row.cells) |cell| if (cell.active) return true;
        }
        return false;
    }

    fn checkGrid(self: *Engine, t: *const terminal.Terminal) void {
        const g: Grid = .{
            .rows = t.rows,
            .cols = t.cols,
            .screen = t.screens.active_key,
        };
        if (self.grid) |old| {
            if (old.rows == g.rows and old.cols == g.cols and old.screen == g.screen) return;
        }
        self.grid = g;
        self.ghost_len = 0;
        self.reset();
    }

    fn cull(self: *Engine, t: *terminal.Terminal, now_ns: u64) void {
        if (self.mode == .off) return;
        self.checkGrid(t);
        const was_active = self.active();

        self.updateTriggers();

        // One round-trip sample per pass: a burst confirmed together is one echo.
        // Defers run in reverse: publish receipts_wanted after the sample.
        defer self.receipts_wanted.store(self.wantsReceipts(), .monotonic);
        var echo_age: ?u64 = null;
        defer if (echo_age) |age| self.sampleRtt(age);
        self.checkGhosts(t, now_ns, &echo_age);

        var i: usize = 0;
        while (i < self.rows.items.len) {
            const row = self.rows.items[i];
            if (row.y >= t.rows) {
                self.alloc.free(row.cells);
                _ = self.rows.orderedRemove(i);
                continue;
            }

            const actual = rowCells(t, row.y);
            for (row.cells, 0..) |*cell, x| {
                const cur: ?u21 = if (actual) |a|
                    (if (x < a.len) a[x].codepoint() else null)
                else
                    null;

                switch (self.cellValidity(cell, cur, now_ns)) {
                    .inactive => {},
                    .incorrect => {
                        if (cur) |c| self.maybeGhost(cell, @intCast(x), row.y, c);
                        if (cell.epoch > self.confirmed_epoch) {
                            self.killEpoch(cell.epoch, t, now_ns) catch {
                                self.reset();
                                return;
                            };
                        } else {
                            self.reset();
                            return;
                        }
                    },
                    .correct => {
                        if (cell.epoch > self.confirmed_epoch) self.confirmed_epoch = cell.epoch;
                        const age = now_ns -| cell.noted_ns;
                        echo_age = @max(echo_age orelse 0, age);
                        if (age < glitch_threshold_ns and self.glitch_trigger > 0 and
                            now_ns -| glitch_repair_min_interval_ns >= self.last_quick_confirmation_ns)
                        {
                            self.glitch_trigger -= 1;
                            self.last_quick_confirmation_ns = now_ns;
                        }
                        cell.reset();
                    },
                    .correct_no_credit => cell.reset(),
                    .pending => {
                        const age = now_ns -| cell.noted_ns;
                        if (age >= glitch_flag_threshold_ns) {
                            self.glitch_trigger = glitch_repair_count * 2;
                        } else if (age >= glitch_threshold_ns and
                            self.glitch_trigger < glitch_repair_count)
                        {
                            self.glitch_trigger = glitch_repair_count;
                        }
                    },
                }
            }
            i += 1;
        }

        if (self.cursors.items.len > 0 and
            self.cursorValidity(self.cursor().*, t, now_ns) == .incorrect)
        {
            self.reset();
            return;
        }

        i = 0;
        while (i < self.cursors.items.len) {
            if (self.cursorValidity(self.cursors.items[i], t, now_ns) != .pending) {
                _ = self.cursors.orderedRemove(i);
            } else i += 1;
        }

        // Drop rows with nothing left to judge.
        i = 0;
        while (i < self.rows.items.len) {
            const row = self.rows.items[i];
            const any = for (row.cells) |cell| {
                if (cell.active) break true;
            } else false;
            if (any) {
                i += 1;
                continue;
            }
            self.alloc.free(row.cells);
            _ = self.rows.orderedRemove(i);
        }

        if (was_active and !self.active()) {
            const real = t.screens.active.cursor;
            self.idle_cursor = .{ .x = real.x, .y = real.y };
        }
    }

    fn cellValidity(
        self: *const Engine,
        cell: *const CellPrediction,
        actual: ?u21,
        now_ns: u64,
    ) Validity {
        if (!cell.active) return .inactive;
        const cur = actual orelse return .incorrect;

        if (!self.lateAcked(cell.noted_ns, cell.receipt, now_ns)) {
            // Early credit: the predicted text appeared where it wasn't.
            if (!cell.unknown and !isBlank(cell.replacement) and
                sameText(cur, cell.replacement) and
                !cell.origContains(cell.replacement)) return .correct;
            return .pending;
        }

        if (cell.unknown or isBlank(cell.replacement)) return .correct_no_credit;
        if (sameText(cur, cell.replacement)) {
            return if (cell.origContains(cell.replacement)) .correct_no_credit else .correct;
        }
        return .incorrect;
    }

    fn cursorValidity(
        self: *const Engine,
        c: CursorPrediction,
        t: *const terminal.Terminal,
        now_ns: u64,
    ) Validity {
        if (c.x >= t.cols or c.y >= t.rows) return .incorrect;
        if (!self.lateAcked(c.noted_ns, c.receipt, now_ns)) return .pending;
        const real = t.screens.active.cursor;
        return if (real.x == c.x and real.y == c.y) .correct else .incorrect;
    }

    /// Whether the server has had input noted at `noted_ns` long enough
    /// that its screen reflects it.
    fn lateAcked(self: *const Engine, noted_ns: u64, receipt: bool, now_ns: u64) bool {
        const at = self.lateAckTime(noted_ns, receipt) orelse return false;
        return now_ns >= at;
    }

    fn lateAckTime(self: *const Engine, noted_ns: u64, receipt: bool) ?u64 {
        return switch (self.mode) {
            .off => null,
            .acked => if (self.covered(noted_ns))
                self.ack_received_ns + echo_slack_ns
            else if (!receipt)
                noted_ns + self.deadlineNs()
            else
                null,
            .deadline => noted_ns + self.deadlineNs(),
        };
    }

    fn covered(self: *const Engine, noted_ns: u64) bool {
        return self.ack_received_ns > 0 and noted_ns <= self.ack_sent_before_ns;
    }

    /// Whether input is judged by timing: deadline mode, or its write went
    /// out without a receipt request and no later receipt covered it.
    fn timed(self: *const Engine, noted_ns: u64, receipt: bool) bool {
        return switch (self.mode) {
            .off => false,
            .deadline => true,
            .acked => !receipt and !self.covered(noted_ns),
        };
    }

    /// Acked mode asks for server receipts only while they matter: until the
    /// echo round trip is known, and while predictions may be drawn. A fast
    /// link is judged by timing instead, sparing a keepalive per keystroke.
    pub fn wantsReceipts(self: *const Engine) bool {
        return self.mode == .acked and
            (!(self.rtt_sampled or self.rtt_seeded) or self.srtt_trigger or self.glitch_trigger > 0);
    }

    /// A timed text prediction expired with its cell untouched: remember it
    /// in case the echo was only late.
    fn maybeGhost(
        self: *Engine,
        cell: *const CellPrediction,
        x: terminal.size.CellCountInt,
        y: terminal.size.CellCountInt,
        cur: u21,
    ) void {
        if (cell.unknown or isBlank(cell.replacement)) return;
        if (!self.timed(cell.noted_ns, cell.receipt) or !cell.origContains(cur)) return;
        if (self.ghost_len == max_ghosts) {
            std.mem.copyForwards(Ghost, self.ghosts[0 .. max_ghosts - 1], self.ghosts[1..max_ghosts]);
            self.ghost_len -= 1;
        }
        self.ghosts[self.ghost_len] = .{ .x = x, .y = y, .cp = cell.replacement, .noted_ns = cell.noted_ns };
        self.ghost_len += 1;
    }

    /// Sample late echoes of expired predictions; forget stale ones.
    fn checkGhosts(self: *Engine, t: *terminal.Terminal, now_ns: u64, echo_age: *?u64) void {
        var kept: u8 = 0;
        for (self.ghosts[0..self.ghost_len]) |g| {
            if (now_ns -| g.noted_ns > deadline_max_ns or g.y >= t.rows) continue;
            if (rowCells(t, g.y)) |a| if (g.x < a.len and sameText(a[g.x].codepoint(), g.cp)) {
                echo_age.* = @max(echo_age.* orelse 0, now_ns -| g.noted_ns);
                continue;
            };
            self.ghosts[kept] = g;
            kept += 1;
        }
        self.ghost_len = kept;
    }

    fn deadlineNs(self: *const Engine) u64 {
        const est = std.math.clamp(
            self.srtt_ns + 2 * self.rttvar_ns,
            deadline_min_ns,
            deadline_max_ns,
        );
        return est + echo_slack_ns;
    }

    /// Display triggers from the round-trip estimate, with hysteresis.
    fn updateTriggers(self: *Engine) void {
        if (self.rtt_sampled or self.rtt_seeded) {
            if (self.srtt_ns > show_high_ns) {
                self.srtt_trigger = true;
            } else if (self.srtt_trigger and self.srtt_ns <= show_low_ns and !self.active()) {
                self.srtt_trigger = false;
            }

            if (self.srtt_ns > flag_high_ns) {
                self.flagging = true;
            } else if (self.srtt_ns <= flag_low_ns) {
                self.flagging = false;
            }
        }
        if (self.glitch_trigger > glitch_repair_count) self.flagging = true;
    }

    fn sampleRtt(self: *Engine, sample_ns: u64) void {
        if (!self.rtt_sampled) {
            self.srtt_ns = sample_ns;
            self.rttvar_ns = sample_ns / 2;
            self.rtt_sampled = true;
            self.rtt_seeded = false;
            return;
        }
        self.srttUpdate(sample_ns);
    }

    fn srttUpdate(self: *Engine, sample_ns: u64) void {
        const diff = if (self.srtt_ns > sample_ns) self.srtt_ns - sample_ns else sample_ns - self.srtt_ns;
        self.rttvar_ns = (3 * self.rttvar_ns + diff) / 4;
        self.srtt_ns = (7 * self.srtt_ns + sample_ns) / 8;
    }

    fn snapshot(
        self: *Engine,
        alloc: Allocator,
        t: *terminal.Terminal,
    ) Allocator.Error!?Overlay {
        if (!self.srtt_trigger and self.glitch_trigger == 0) return null;
        if (!t.screens.active.viewportIsBottom()) return null;

        var pos: ?Overlay.Pos = null;
        for (self.cursors.items) |c| {
            if (c.epoch > self.confirmed_epoch) continue;
            if (c.x >= t.cols or c.y >= t.rows) continue;
            pos = .{ .x = c.x, .y = c.y };
        }

        var cells: std.ArrayList(Overlay.Cell) = .empty;
        errdefer cells.deinit(alloc);
        for (self.rows.items) |row| {
            if (row.y >= t.rows) continue;
            const actual = rowCells(t, row.y) orelse continue;
            for (row.cells, 0..) |cell, x| {
                if (!cell.active or cell.unknown) continue;
                if (cell.epoch > self.confirmed_epoch) continue;
                if (x >= actual.len) continue;
                if (sameText(actual[x].codepoint(), cell.replacement)) continue;
                try cells.append(alloc, .{
                    .x = @intCast(x),
                    .y = row.y,
                    .cp = cell.replacement,
                });
            }
        }

        if (pos) |p| {
            const real = t.screens.active.cursor;
            if (p.x == real.x and p.y == real.y) pos = null;
        }
        if (cells.items.len == 0 and pos == null) return null;

        return .{
            .cells = try cells.toOwnedSlice(alloc),
            .cursor = pos,
            .underline = self.flagging,
        };
    }

    /// The earliest time a frame could change what is judged or shown.
    fn nextDeadline(self: *const Engine, now_ns: u64) ?u64 {
        var best: ?u64 = null;
        for (self.rows.items) |row| {
            for (row.cells) |cell| {
                if (cell.active) self.considerNoted(&best, cell.noted_ns, cell.receipt, now_ns);
            }
        }
        for (self.cursors.items) |c| self.considerNoted(&best, c.noted_ns, c.receipt, now_ns);
        return best;
    }

    fn considerNoted(self: *const Engine, best: *?u64, noted_ns: u64, receipt: bool, now_ns: u64) void {
        if (self.lateAckTime(noted_ns, receipt)) |at| considerAt(best, at, now_ns);

        if (self.glitch_trigger < glitch_repair_count) {
            considerAt(best, noted_ns + glitch_threshold_ns, now_ns);
        } else if (self.glitch_trigger < glitch_repair_count * 2) {
            considerAt(best, noted_ns + glitch_flag_threshold_ns, now_ns);
        }
    }
};

fn considerAt(best: *?u64, at: u64, now_ns: u64) void {
    if (at <= now_ns) return;
    if (best.* == null or at < best.*.?) best.* = at;
}

fn isBlank(cp: u21) bool {
    return cp == 0 or cp == ' ';
}

fn sameText(a: u21, b: u21) bool {
    if (isBlank(a) and isBlank(b)) return true;
    return a == b;
}

/// The last column at or after `from` holding text, real or predicted.
fn occupiedEnd(row: *const Row, actual: ?[]const page.Cell, from: usize) ?usize {
    var x = row.cells.len;
    while (x > from) {
        x -= 1;
        const cell = row.cells[x];
        if (cell.active) {
            if (cell.unknown or !isBlank(cell.replacement)) return x;
        } else if (!isBlank(actualAt(actual, x))) return x;
    }
    return null;
}

fn addRow(
    alloc: Allocator,
    list: *std.ArrayList(terminal.size.CellCountInt),
    y: terminal.size.CellCountInt,
) Allocator.Error!void {
    if (std.mem.indexOfScalar(terminal.size.CellCountInt, list.items, y) == null) {
        try list.append(alloc, y);
    }
}

fn rowCells(t: *const terminal.Terminal, y: terminal.size.CellCountInt) ?[]const page.Cell {
    const p = t.screens.active.pages.pin(.{ .active = .{ .y = y } }) orelse return null;
    return p.cells(.all);
}

fn actualAt(actual: ?[]const page.Cell, x: usize) u21 {
    const a = actual orelse return 0;
    if (x >= a.len) return 0;
    return a[x].codepoint();
}

fn hashOverlay(o: *const Overlay) u64 {
    var h: std.hash.Wyhash = .init(0x7072_6564);
    for (o.cells) |c| {
        h.update(std.mem.asBytes(&c.x));
        h.update(std.mem.asBytes(&c.y));
        h.update(std.mem.asBytes(&c.cp));
    }
    if (o.cursor) |p| {
        h.update(std.mem.asBytes(&p.x));
        h.update(std.mem.asBytes(&p.y));
    }
    h.update(&[_]u8{@intFromBool(o.underline)});
    // 0 means "nothing drawn".
    return h.final() | 1;
}

// Tests

const testing = std.testing;

const TestStream = @typeInfo(@TypeOf(terminal.Terminal.vtStream)).@"fn".return_type.?;

const TestRig = struct {
    t: terminal.Terminal,
    s: TestStream,
    e: Engine,
    arena: std.heap.ArenaAllocator,

    fn init(self: *TestRig, mode: Mode) !void {
        self.t = try .init(testing.io, testing.allocator, .{ .cols = 10, .rows = 3 });
        self.s = self.t.vtStream();
        self.e = .init(testing.allocator);
        self.e.setMode(mode);
        self.arena = .init(testing.allocator);
    }

    fn deinit(self: *TestRig) void {
        self.arena.deinit();
        self.e.deinit();
        self.s.deinit();
        self.t.deinit(testing.allocator);
    }

    /// Run a frame and return its overlay text on row y (blanks as '.').
    fn row(self: *TestRig, y: u16, now: u64, buf: []u8) ![]const u8 {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const f = self.e.frame(arena.allocator(), &self.t, now);
        @memset(buf, ' ');
        var len: usize = 0;
        if (f.overlay) |o| for (o.cells) |c| {
            if (c.y != y) continue;
            buf[c.x] = if (c.cp == 0 or c.cp == ' ') '.' else @intCast(c.cp);
            len = @max(len, c.x + 1);
        };
        return buf[0..len];
    }

    /// Note input the way the app does: decide the receipt first.
    fn note(self: *TestRig, bytes: []const u8, now: u64) bool {
        const receipt = self.e.receipts_wanted.load(.monotonic);
        return self.e.noteInput(bytes, &self.t, now, receipt);
    }

    fn frame(self: *TestRig, now: u64) Frame {
        return self.e.frame(self.arena.allocator(), &self.t, now);
    }

    fn slowLink(self: *TestRig) void {
        self.e.sampleRtt(300 * ms);
    }
};

test "predict hidden until an epoch is confirmed" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;

    r.s.nextSlice("$ ");
    _ = r.note("a", 0);
    // Tentative: nothing drawn yet.
    try testing.expectEqualStrings("", try r.row(0, 1 * ms, &buf));

    // The echo confirms the epoch.
    r.s.nextSlice("a");
    _ = try r.row(0, 10 * ms, &buf);
    try testing.expect(r.e.confirmed_epoch > 0);

    // Later keystrokes in the same epoch draw immediately.
    _ = r.note("bc", 20 * ms);
    try testing.expectEqualStrings("   bc", try r.row(0, 21 * ms, &buf));

    // Their echo clears the overlay.
    r.s.nextSlice("bc");
    try testing.expectEqualStrings("", try r.row(0, 30 * ms, &buf));
}

test "predict echo-off input never draws" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;

    r.s.nextSlice("pw: ");
    _ = r.note("hunter2", 0);
    var now: u64 = 0;
    while (now < 3000 * ms) : (now += 50 * ms) {
        try testing.expectEqualStrings("", try r.row(0, now, &buf));
    }
    try testing.expectEqual(@as(u64, 0), r.e.confirmed_epoch);
}

test "predict wrong echo kills the epoch after the deadline" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;

    _ = r.note("a", 0);
    r.s.nextSlice("a");
    _ = try r.row(0, 5 * ms, &buf);
    _ = r.note("b", 10 * ms);
    try testing.expectEqualStrings(" b", try r.row(0, 11 * ms, &buf));

    // The application draws something else: still pending before the deadline.
    r.s.nextSlice("x");
    try testing.expectEqualStrings(" b", try r.row(0, 20 * ms, &buf));

    // After the deadline the mismatch counts.
    try testing.expectEqualStrings("", try r.row(0, 3000 * ms, &buf));
    _ = r.note("c", 3001 * ms);
    try testing.expectEqualStrings("", try r.row(0, 3002 * ms, &buf));
}

test "predict acked mode judges only after receipt plus slack" {
    var r: TestRig = undefined;
    try r.init(.acked);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;

    _ = r.note("a", 0);
    r.s.nextSlice("a");
    _ = try r.row(0, 5 * ms, &buf);
    _ = r.note("b", 10 * ms);
    r.s.nextSlice("x");

    // No receipt yet: stays pending however long it takes.
    try testing.expectEqualStrings(" b", try r.row(0, 10_000 * ms, &buf));

    // Receipt arrives; the mismatch counts only after the slack.
    _ = r.e.ack(10 * ms, 0, 10_001 * ms);
    try testing.expectEqualStrings(" b", try r.row(0, 10_002 * ms, &buf));
    try testing.expectEqualStrings("", try r.row(0, 10_100 * ms, &buf));
}

test "predict backspace and arrows" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;

    r.s.nextSlice("abc");
    _ = r.note("d", 0);
    r.s.nextSlice("d");
    _ = try r.row(0, 5 * ms, &buf);

    // Left (application mode) then insert: "abcd" -> "abcXd".
    _ = r.note("\x1bODX", 10 * ms);
    try testing.expectEqualStrings("   Xd", try r.row(0, 11 * ms, &buf));

    // Backspace deletes it again; cells match the screen, nothing to draw.
    _ = r.note("\x7f", 20 * ms);
    try testing.expectEqualStrings("", try r.row(0, 21 * ms, &buf));
    const f = r.frame(22 * ms);
    try testing.expect(f.overlay != null);
    try testing.expectEqual(@as(u16, 3), f.overlay.?.cursor.?.x);
}

test "predict escapes, wide text, and enter start a new epoch" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();

    _ = r.note("a", 0);
    r.s.nextSlice("a");
    var buf: [10]u8 = undefined;
    _ = try r.row(0, 5 * ms, &buf);

    const before = r.e.prediction_epoch;
    _ = r.note("\x1b[97;5u", 10 * ms);
    try testing.expect(r.e.prediction_epoch > before);

    const before_wide = r.e.prediction_epoch;
    _ = r.note("\u{4E00}", 20 * ms);
    try testing.expect(r.e.prediction_epoch > before_wide);

    const before_cr = r.e.prediction_epoch;
    _ = r.note("\r", 30 * ms);
    try testing.expect(r.e.prediction_epoch > before_cr);
    try testing.expectEqual(@as(u16, 1), r.e.cursor().y);
    try testing.expectEqual(@as(u16, 0), r.e.cursor().x);
}

test "predict resets on resize and screen switch" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();

    _ = r.note("a", 0);
    try testing.expect(r.e.active());

    r.s.nextSlice("\x1b[?1049h");
    var buf: [10]u8 = undefined;
    _ = try r.row(0, 1 * ms, &buf);
    try testing.expect(!r.e.active());
}

test "predict adaptive display" {
    var r: TestRig = undefined;
    // Acked mode with no receipt: a stall can't be judged wrong.
    try r.init(.acked);
    defer r.deinit();
    var buf: [10]u8 = undefined;

    // Fast echoes: never drawn.
    _ = r.note("a", 0);
    r.s.nextSlice("a");
    _ = try r.row(0, 5 * ms, &buf);
    // A key whose write carried a receipt request (as before the round trip
    // is known): with no receipt, a stall can't be judged wrong.
    _ = r.e.noteInput("b", &r.t, 10 * ms, true);
    try testing.expectEqualStrings("", try r.row(0, 11 * ms, &buf));
    try testing.expect(!r.e.srtt_trigger);

    // A stalled echo shows predictions anyway.
    try testing.expectEqualStrings(" b", try r.row(0, 300 * ms, &buf));
    try testing.expect(r.e.glitch_trigger > 0);
}

test "predict underline on very slow links" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();

    _ = r.note("a", 0);
    r.s.nextSlice("a");
    const f0 = r.frame(400 * ms);
    try testing.expect(f0.overlay == null);
    _ = r.note("b", 410 * ms);
    const f = r.frame(411 * ms);
    try testing.expect(f.overlay.?.underline);
    try testing.expectEqualSlices(u16, &.{0}, f.refresh_rows);

    // The echo retires it; the row it drew on is refreshed once.
    r.s.nextSlice("b");
    const f1 = r.frame(420 * ms);
    try testing.expect(f1.overlay == null);
    try testing.expectEqualSlices(u16, &.{0}, f1.refresh_rows);
    try testing.expectEqual(@as(usize, 0), r.frame(421 * ms).refresh_rows.len);
}

test "predict next deadline" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();

    _ = r.note("a", 1000 * ms);
    const f = r.frame(1001 * ms);
    try testing.expect(f.overlay == null);
    // The glitch threshold comes before the receipt deadline.
    try testing.expectEqual(@as(?u64, 1250 * ms), f.next_deadline_ns);
}

test "predict overlay apply patches row copies" {
    const alloc = testing.allocator;
    var t: terminal.Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 3 });
    defer t.deinit(alloc);
    var s = t.vtStream();
    defer s.deinit();
    s.nextSlice("ab");

    var state: terminal.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);

    const o: Overlay = .{
        .cells = &.{.{ .x = 2, .y = 0, .cp = 'c' }},
        .cursor = .{ .x = 3, .y = 0 },
        .underline = true,
    };
    o.apply(&state);

    const cells = state.row_data.items(.cells)[0].slice();
    try testing.expectEqual(@as(u21, 'c'), cells.items(.raw)[2].codepoint());
    try testing.expect(cells.items(.style)[2].flags.underline == .single);
    try testing.expectEqual(@as(u16, 3), state.cursor.viewport.?.x);
}

test "predict enter on the last row predicts no row contents" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();

    r.s.nextSlice("\x1b[3;1H> ls");
    _ = r.note("\r", 0);
    try testing.expectEqual(@as(usize, 0), r.e.rows.items.len);
    try testing.expectEqual(@as(u16, 2), r.e.cursor().y);
}

test "predict input after the cursor moved away starts a new epoch" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;

    _ = r.note("a", 0);
    r.s.nextSlice("a");
    // Echoed, then everything resolves and the engine goes idle.
    _ = try r.row(0, 5 * ms, &buf);
    _ = try r.row(0, 2000 * ms, &buf);
    try testing.expect(!r.e.active());

    // Typing where it left off stays trusted.
    _ = r.note("b", 2001 * ms);
    try testing.expectEqualStrings(" b", try r.row(0, 2002 * ms, &buf));
    r.s.nextSlice("b");
    _ = try r.row(0, 2010 * ms, &buf);
    _ = try r.row(0, 4000 * ms, &buf);

    // A click moved the cursor to another field: hidden until echoed.
    r.s.nextSlice("\x1b[2;5H");
    _ = r.note("x", 4001 * ms);
    try testing.expectEqualStrings("", try r.row(1, 4002 * ms, &buf));
}

test "predict appending does not touch the blank rest of the row" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();

    _ = r.note("a", 0);
    var n: usize = 0;
    for (r.e.rows.items[0].cells) |c| {
        if (c.active) n += 1;
    }
    try testing.expectEqual(@as(usize, 1), n);
}

test "predict overlay styles do not survive a row refresh" {
    const alloc = testing.allocator;
    var t: terminal.Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 3 });
    defer t.deinit(alloc);
    var s = t.vtStream();
    defer s.deinit();
    s.nextSlice("\x1b[31m>\x1b[0m ");

    var state: terminal.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);

    const o: Overlay = .{
        .cells = &.{.{ .x = 0, .y = 0, .cp = 0 }},
        .cursor = null,
        .underline = true,
    };
    o.apply(&state);

    // Same style runs, different text: the row is rebuilt from page memory.
    s.nextSlice("x");
    try state.update(alloc, &t);
    const cells = state.row_data.items(.cells)[0].slice();
    try testing.expectEqual(@as(u21, '>'), cells.items(.raw)[0].codepoint());
    try testing.expect(cells.items(.style)[0].flags.underline == .none);
}

test "predict field switch with input still unechoed starts a new epoch" {
    var r: TestRig = undefined;
    try r.init(.acked);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;

    // Echoed and confirmed, but no receipt yet: the cursor prediction pends.
    _ = r.note("a", 0);
    r.s.nextSlice("a");
    _ = try r.row(0, 5 * ms, &buf);
    try testing.expect(r.e.active());

    // The application moves to another field before the next key.
    r.s.nextSlice("\x1b[2;5H");
    _ = r.note("x", 10 * ms);
    try testing.expectEqualStrings("", try r.row(1, 11 * ms, &buf));
    try testing.expectEqualStrings("", try r.row(0, 11 * ms, &buf));
}

test "predict password input clears and suppresses predictions" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();

    _ = r.note("a", 0);
    try testing.expect(r.e.active());
    r.t.flags.password_input = true;
    _ = r.note("b", 1 * ms);
    try testing.expect(!r.e.active());
}

test "predict first pending input asks for a frame" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();

    // Fast link, nothing drawable, but the deadline must get armed.
    try testing.expect(r.note("a", 0));
    try testing.expect(!r.note("b", 1 * ms));
}

test "predict acked mode wants receipts only while they matter" {
    var r: TestRig = undefined;
    try r.init(.acked);
    defer r.deinit();
    var buf: [10]u8 = undefined;

    try testing.expect(r.e.receipts_wanted.load(.monotonic));
    _ = r.note("a", 1 * ms);
    r.s.nextSlice("a");
    _ = try r.row(0, 5 * ms, &buf);
    // A fast echo: timing judges the rest, no keepalive per key.
    try testing.expect(!r.e.receipts_wanted.load(.monotonic));
    // The receipt requested for "a" still arrives and settles it.
    _ = r.e.ack(1 * ms, 0, 6 * ms);
    _ = try r.row(0, 1000 * ms, &buf);
    try testing.expect(!r.e.active());

    // Later keys go out without one and are settled by timing.
    _ = r.note("b", 1000 * ms);
    r.s.nextSlice("b");
    _ = try r.row(0, 3000 * ms, &buf);
    try testing.expect(!r.e.active());
}

test "predict password prompt hides an existing overlay" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;

    _ = r.note("a", 0);
    r.s.nextSlice("a");
    _ = try r.row(0, 5 * ms, &buf);
    _ = r.note("b", 10 * ms);
    try testing.expectEqualStrings(" b", try r.row(0, 11 * ms, &buf));

    r.t.flags.password_input = true;
    try testing.expectEqualStrings("", try r.row(0, 12 * ms, &buf));
    try testing.expect(!r.e.active());
}

test "predict silent late prediction expires on time without output" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    var buf: [10]u8 = undefined;

    _ = r.note("a", 0);
    r.s.nextSlice("a");
    _ = try r.row(0, 5 * ms, &buf);
    _ = try r.row(0, 1000 * ms, &buf);

    // Never echoed; only wake when the engine asks to.
    const start: u64 = 1000 * ms;
    _ = r.note("b", start);
    var now: u64 = start + 1;
    while (r.e.active()) {
        const f = r.frame(now);
        now = f.next_deadline_ns orelse break;
        try testing.expect(now <= start + deadline_max_ns + echo_slack_ns);
    }
    _ = r.frame(now);
    try testing.expect(!r.e.active());
}

test "predict receipt round trip stops receipts before any echo" {
    var r: TestRig = undefined;
    try r.init(.acked);
    defer r.deinit();
    var buf: [10]u8 = undefined;

    // Cursor keys only: nothing echoes text.
    _ = r.note("\x1b[C", 0);
    try testing.expect(r.e.receipts_wanted.load(.monotonic));
    _ = r.e.ack(0, 5 * ms, 6 * ms);
    try testing.expect(!r.e.receipts_wanted.load(.monotonic));

    // The first echo replaces the seed.
    r.s.nextSlice("\x1b[C");
    _ = r.note("a", 10 * ms);
    r.s.nextSlice("a");
    _ = try r.row(0, 310 * ms, &buf);
    try testing.expect(r.e.rtt_sampled and !r.e.rtt_seeded);
    try testing.expect(r.e.srtt_ns >= 300 * ms);
}

test "predict receipt round trips keep refining the estimate before any echo" {
    var r: TestRig = undefined;
    try r.init(.acked);
    defer r.deinit();

    // A slow first receipt, then fast ones: receipts stop.
    _ = r.e.ack(0, 100 * ms, 1 * ms);
    try testing.expect(r.e.receipts_wanted.load(.monotonic));
    var now: u64 = 2 * ms;
    for (0..30) |_| {
        _ = r.e.ack(0, 5 * ms, now);
        now += ms;
    }
    try testing.expect(!r.e.receipts_wanted.load(.monotonic));
}

test "predict a late echo after expiry still teaches the deadline" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    var buf: [10]u8 = undefined;

    // Fast echoes settle the deadline near its floor.
    _ = r.note("a", 0);
    r.s.nextSlice("a");
    _ = try r.row(0, 5 * ms, &buf);
    _ = try r.row(0, 1000 * ms, &buf);
    const before = r.e.srtt_ns;

    // The link slows: "b" expires unseen, then its echo arrives.
    _ = r.note("b", 1000 * ms);
    _ = try r.row(0, 1200 * ms, &buf);
    try testing.expect(!r.e.active());
    r.s.nextSlice("b");
    _ = try r.row(0, 1400 * ms, &buf);
    try testing.expect(r.e.srtt_ns > before);
    try testing.expectEqual(@as(u8, 0), r.e.ghost_len);
}

test "predict rejected keys on a fast link are never drawn" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    var buf: [10]u8 = undefined;

    r.s.nextSlice("> ");
    _ = r.note("a", 0);
    r.s.nextSlice("a");
    _ = try r.row(0, 5 * ms, &buf);
    _ = try r.row(0, 1000 * ms, &buf);

    // Backspace past the input: the shell does nothing.
    _ = r.note("\x7f\x7f\x7f", 1000 * ms);
    var now: u64 = 1000 * ms;
    while (now < 3000 * ms) : (now += 20 * ms) {
        try testing.expectEqualStrings("", try r.row(0, now, &buf));
        try testing.expect(r.frame(now).overlay == null);
    }
    try testing.expectEqual(@as(u32, 0), r.e.glitch_trigger);
}

test "predict a key sent without a receipt stays timed" {
    var r: TestRig = undefined;
    try r.init(.acked);
    defer r.deinit();
    var buf: [10]u8 = undefined;

    _ = r.note("a", 1 * ms);
    r.s.nextSlice("a");
    _ = try r.row(0, 5 * ms, &buf);
    _ = r.e.ack(1 * ms, 0, 6 * ms);
    _ = try r.row(0, 1000 * ms, &buf);
    try testing.expect(!r.e.receipts_wanted.load(.monotonic));

    // Sent without a receipt; then receipts become wanted for other reasons.
    _ = r.note("b", 1000 * ms);
    r.e.glitch_trigger = glitch_repair_count;
    r.s.nextSlice("x");
    // No receipt will cover "b": its own deadline still settles it.
    _ = try r.row(0, 1000 * ms + deadline_max_ns, &buf);
    try testing.expect(!r.e.active());
}

test "predict backspace never deletes a marked prompt" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();

    r.s.nextSlice("\x1b]133;A\x07> \x1b]133;B\x07");
    _ = r.note("\x7f", 0);
    try testing.expectEqual(@as(usize, 0), r.e.rows.items.len);
    try testing.expectEqual(@as(u16, 2), r.e.cursor().x);
}
