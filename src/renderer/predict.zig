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
//! Deletes and left moves stop at the input floor: the leftmost column known
//! to hold the user's own input. What's left of it may be the prompt, so a
//! delete or move there is predicted hidden, and the floor moves left only
//! where the server shows input or the cursor.
//!
//! Only a key's own cell confirms an epoch (the typed character, or what a
//! delete pulled into its place), and only while the screen contradicts no
//! older prediction: echo comes in typing order, so anything else matching
//! is a coincidence.
//!
//! A mismatch only counts once the server has had the input. In `.acked`
//! mode the app reports server receipt through `ack`; in `.deadline` mode
//! receipt is assumed after the smoothed echo round trip plus slack.
//!
//! Receipt alone doesn't say the echo is here: on a lossy link it can trail
//! the receipt by seconds. In `.acked` mode the app also reports, through
//! `echoArrived`, when the output that followed the input has arrived; until then
//! a cell nothing was written to is not a mismatch, whatever else on screen
//! changes.
//!
//! No echo is not a mismatch either while the screen is exactly as it was
//! when it last agreed with the predictions: nothing has arrived, so nothing
//! was refused. Taking the text back then, only for a late echo to bring it
//! again, shows as a jump, and what is typed next starts from the wrong
//! cursor. Such a prediction waits out `stall_hold_ns`; any change on screen
//! ends the wait.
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

/// Show predictions above this round trip unless the app sets another
/// (`Engine.setShowThreshold`); hide again at or below two thirds of it.
pub const default_show_ns = 60 * ms;
/// Underline predictions above this round trip; stop at or below the low mark.
const flag_high_ns = 160 * ms;
const flag_low_ns = 100 * ms;

/// A prediction pending this long shows predictions regardless of round trip.
const glitch_threshold_ns = 250 * ms;
/// A prediction pending this long also underlines them.
const glitch_flag_threshold_ns = 5000 * ms;
/// With the screen unchanged since it last agreed with the predictions, one
/// is kept this long for a stalled echo before the missing echo counts
/// against it. Well past `deadline_max_ns`, or a slow link gets no hold, and
/// long enough to outlast a few lost packets at a round trip of a second.
const stall_hold_ns = 10_000 * ms;
/// Word of a key's receipt, or after that of its echo, never came: give up on
/// it this long after the key, or the receipt. Far past an ordinary stall, so
/// it only ends the wait for word that got lost.
const word_hold_ns = 60_000 * ms;
/// Quick confirmations needed to clear the glitch trigger.
const glitch_repair_count = 10;
/// Minimum spacing between confirmations that count toward repair.
const glitch_repair_min_interval_ns = 150 * ms;

/// Style id for underlined predicted cells whose neighbor is unstyled. The
/// renderer only reads `style` for non-default ids; no page lookup uses it.
const overlay_style_id = std.math.maxInt(@FieldType(page.Cell, "style_id"));

const max_orig = 8;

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
    /// The key acted on this cell: the typed character, or what a delete
    /// pulled into its place. Text a key merely pushed along lands the same
    /// wherever on the row the key acted, so it confirms nothing.
    confirms: bool = false,
    /// Predicted while input the model doesn't account for was on its way,
    /// so from a cursor that echo may move. Confirms nothing and is judged
    /// only once the server has had it; until then nothing newer confirms.
    adrift: bool = false,
    /// Which key predicted this (`Engine.keys`): typing order, also among
    /// keys noted in one call.
    order: u64 = 0,
    /// The predicted cursor column that key started from, on this row:
    /// where the real cursor rests once everything typed before it echoed.
    from: terminal.size.CellCountInt = 0,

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
        self.confirms = false;
        self.adrift = false;
    }

    fn pushOrig(self: *CellPrediction, cp: u21) void {
        if (self.origContains(cp)) return;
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
    /// The real cursor has caught up to this prediction; never draw it again
    /// if later output or unmodeled input moves the real cursor away.
    reached: bool = false,
    /// A later unmodeled input was sent after this cursor was predicted.
    superseded: bool = false,
    /// Where this was before the last key moved it.
    prev: ?Overlay.Pos = null,
    /// The direction of that move along the row, or 0.
    dir: i8 = 0,
    /// The keys moving this changed direction (a delete after text, left
    /// then right), so the real cursor comes by here before their echoes
    /// are all in. Being here is then no sign of the echo: it counts as
    /// reached only once the real cursor has been at `prev` (`departed`),
    /// or the last key's own text shows.
    turned: bool = false,
    departed: bool = false,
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
    /// Unmodeled same-line cursor movement (Ctrl-A/B/E/F, Alt-B/F, Home/End, word-arrows).
    line_nav,
    /// Anything else: escapes, parameterized CSI, invalid UTF-8.
    other,
};

/// Tokenizes the bytes the user sends. Only what the engine can model gets
/// its own token; state persists across calls like the remote parser's.
const InputParser = struct {
    state: enum { ground, esc, csi, ss3 } = .ground,
    csi_buf: [12]u8 = undefined,
    csi_len: u4 = 0,
    csi_overflow: bool = false,
    utf8: [4]u8 = undefined,
    utf8_len: u3 = 0,
    utf8_need: u3 = 0,

    fn next(self: *InputParser, c: u8) ?Token {
        switch (self.state) {
            .ground => {},
            .esc => switch (c) {
                '[' => {
                    self.state = .csi;
                    self.csi_len = 0;
                    self.csi_overflow = false;
                    return null;
                },
                'O' => {
                    self.state = .ss3;
                    return null;
                },
                'b', 'f' => {
                    self.state = .ground;
                    return .line_nav;
                },
                else => {
                    self.state = .ground;
                    return .other;
                },
            },
            .csi => switch (c) {
                0x40...0x7e => {
                    self.state = .ground;
                    if (self.csi_overflow) return .other;
                    const params = self.csi_buf[0..self.csi_len];
                    if (params.len == 0) return .{ .csi = c };
                    return csiParamToken(params, c);
                },
                0x20...0x3f => {
                    if (self.csi_len < self.csi_buf.len) {
                        self.csi_buf[self.csi_len] = c;
                        self.csi_len += 1;
                    } else {
                        self.csi_overflow = true;
                    }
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
    /// The output that followed input noted at or before `echoed_before_ns`
    /// has arrived, as reported at `echoed_at_ns` (`echoArrived`).
    echoed_before_ns: u64 = 0,
    echoed_at_ns: u64 = 0,

    /// Show predictions above this round trip; hide again at or below the
    /// low mark.
    show_high_ns: u64 = default_show_ns,
    show_low_ns: u64 = showLow(default_show_ns),

    srtt_trigger: bool = false,
    flagging: bool = false,
    /// Whether flagged predictions are drawn underlined (`setUnderline`).
    underline_enabled: bool = true,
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

    /// Leftmost column known to hold the user's own input; what's left of it
    /// may be the prompt. Null until the next input anchors it.
    floor: ?Overlay.Pos = null,
    /// Rightmost column the cursor has reached on this row, bounding what
    /// insert and delete may shift: text past it (placeholder prompts,
    /// autosuggestions, right borders) was not typed through and does not shift.
    high_water: ?Overlay.Pos = null,
    /// Whether an unmodeled same-line navigation key is moving the cursor on
    /// the current row, preserving `high_water` when it lands.
    line_nav: bool = false,
    /// True when that navigation key is the only unmodeled input in flight, so
    /// observing its cursor move proves it has already echoed.
    line_nav_single: bool = false,

    /// The screen when it last agreed with the predictions: at the first key
    /// after idle, or when a key's echo showed up. While it still looks like
    /// this, nothing more has been echoed or refused.
    settled: ?Settled = null,
    /// Input resumed in the middle of a synchronized update, whose half-drawn
    /// screen is no baseline: `settled` is taken at the next finished frame.
    unsettled: bool = false,
    /// Keys handled so far, numbering each cell's `order`.
    keys: u64 = 0,
    /// Set by `cull` for its pass: predictions are shown, one is past
    /// its time, and the screen is still as `settled` saw it.
    quiet: bool = false,

    /// The latest input the model doesn't account for: something the engine
    /// couldn't model, or input whose predictions were thrown away. Until
    /// the server has had it, its echo is still to come: what's typed
    /// meanwhile is predicted from a cursor that echo may move, and may
    /// match it by chance, so it never confirms anything.
    unmodeled: ?Sent = null,
    /// When input the engine couldn't model was last noted, echoed or not.
    last_unmodeled_ns: u64 = 0,
    /// The latest input noted.
    sent: ?Sent = null,

    const Sent = struct { noted_ns: u64, receipt: bool };

    const Settled = struct {
        text: u64,
        cursor: Overlay.Pos,

        fn of(t: *const terminal.Terminal) Settled {
            const c = t.screens.active.cursor;
            return .{ .text = screenHash(t), .cursor = .{ .x = c.x, .y = c.y } };
        }
    };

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
        const judging = self.mode != .off and mode != .off;
        self.mode = mode;
        self.receipts_wanted.store(self.wantsReceipts(), .monotonic);
        self.ack_sent_before_ns = 0;
        self.ack_received_ns = 0;
        self.echoed_before_ns = 0;
        self.echoed_at_ns = 0;
        // Only how input is judged changed, as when a link turns slow while
        // the user types. What is pending carries on: without a receipt it
        // is timed, until one covers it.
        if (judging) return;
        self.parser = .{};
        self.glitch_trigger = 0;
        self.ghost_len = 0;
        self.reset();
        self.unmodeled = null;
        self.sent = null;
    }

    /// Show predictions once the echo round trip is above `show_ns`. A
    /// stalled echo still shows them whatever the round trip.
    pub fn setShowThreshold(self: *Engine, show_ns: u64) void {
        if (self.show_high_ns == show_ns) return;
        self.show_high_ns = show_ns;
        self.show_low_ns = showLow(show_ns);
        self.updateTriggers();
        self.receipts_wanted.store(self.wantsReceipts(), .monotonic);
    }

    /// Whether to underline predictions on very slow links and long stalls.
    /// Off, they draw like the text they predict.
    pub fn setUnderline(self: *Engine, enabled: bool) void {
        self.underline_enabled = enabled;
    }

    fn showLow(show_ns: u64) u64 {
        return show_ns / 3 * 2;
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

    /// The output that followed everything noted at or before `sent_before_ns`
    /// has arrived. Returns whether anything is waiting to be judged. Goes
    /// with `ack`: a cell still untouched waits for this.
    pub fn echoArrived(self: *Engine, sent_before_ns: u64, now_ns: u64) bool {
        if (self.mode != .acked) return false;
        if (sent_before_ns > self.echoed_before_ns) {
            self.echoed_before_ns = sent_before_ns;
            self.echoed_at_ns = now_ns;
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
        const syncing = t.modes.get(.synchronized_output);
        if (syncing) {
            self.checkGrid(t);
        } else {
            self.cull(t, now_ns);
        }
        self.note_receipt = self.mode == .acked and receipt;

        // A known password prompt never shows typed text.
        if (t.flags.password_input) {
            self.reset();
            return false;
        }

        if (syncing and !self.active() and self.idle_cursor == null) {
            self.sent = .{ .noted_ns = now_ns, .receipt = self.note_receipt };
            self.becomeUnmodeled(now_ns, false);
            return false;
        }

        const real_cur = t.screens.active.cursor;
        const real: Overlay.Pos = if (syncing)
            (self.idle_cursor orelse .{ .x = real_cur.x, .y = real_cur.y })
        else
            .{ .x = real_cur.x, .y = real_cur.y };
        const was_idle = !self.active();
        if (was_idle) {
            // Input away from where the engine went idle (a click into
            // another field) earns no trust from earlier confirmations.
            const moved = if (self.idle_cursor) |p| p.x != real.x or p.y != real.y else true;
            const keep_hw = self.line_nav;
            const single_nav = self.line_nav_single;
            if (moved) {
                self.line_nav = false;
                self.line_nav_single = false;
                const same_row = if (self.high_water) |hw| hw.y == real.y else false;
                if (keep_hw and single_nav and same_row) {
                    self.unmodeled = null;
                }
                self.becomeTentative();
                self.floor = null;
                if (!keep_hw or !same_row) {
                    self.high_water = null;
                }
            }
            // The server left the cursor short of the floor: it starts over.
            if (self.floor) |f| {
                if (f.y == real.y and real.x < f.x) self.floor = null;
            }
            // Input that predicts nothing leaves the engine idle: the next
            // one is compared against now.
            self.idle_cursor = .{ .x = real.x, .y = real.y };
            self.span = .{ .y = real.y, .lo = real.x, .hi = real.x };
            self.observeCursor(.{ .x = real.x, .y = real.y });
            self.settled = if (syncing) null else .of(t);
            self.unsettled = syncing;
        } else if (!syncing) {
            if (self.span) |sp| {
                // The cursor went somewhere typing can't explain, e.g. the
                // application switched fields with input still unechoed.
                if (real.y != sp.y or real.x < sp.lo or real.x > sp.hi) {
                    self.reset();
                    self.span = .{ .y = real.y, .lo = real.x, .hi = real.x };
                    self.observeCursor(.{ .x = real.x, .y = real.y });
                }
            }
        }

        self.sent = .{ .noted_ns = now_ns, .receipt = self.note_receipt };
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

    /// Input the engine can't see (too long to copy, a paste), stamped and
    /// flagged like `noteInput`'s.
    pub fn noteUnmodeled(self: *Engine, now_ns: u64, receipt: bool) void {
        if (self.mode == .off) return;
        self.note_receipt = self.mode == .acked and receipt;
        self.sent = .{ .noted_ns = now_ns, .receipt = self.note_receipt };
        self.becomeUnmodeled(now_ns, false);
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
        self.keys += 1;
        const before = self.predictedPos(t);
        const fresh = self.cursors.items.len == 0 or self.cursor().reached;
        defer self.noteMove(before, fresh);

        // Anchor the floor where input resumes.
        if (self.floor == null) self.floor = self.predictedPos(t);

        // A delete or left move at the floor may hit the prompt: it and what
        // follows stay hidden until an echo proves them. The floor stays put.
        const leftward = switch (tok) {
            .backspace => true,
            .csi => |final| final == 'D',
            else => false,
        };
        if (leftward and self.reachedFloor(t)) self.becomeTentative();

        switch (tok) {
            .print => |cp| {
                if (unicode.codepointWidth(cp) != 1) {
                    try self.initCursor(t, now_ns);
                    self.becomeUnmodeled(now_ns, false);
                    return;
                }
                try self.predictPrint(cp, t, now_ns);
            },
            .backspace => {
                try self.predictBackspace(t, now_ns);
            },
            .execute => |c| {
                const is_nav = c == 0x01 or c == 0x02 or c == 0x05 or c == 0x06;
                self.becomeUnmodeled(now_ns, is_nav);
                // The line ends; the next one starts where input resumes.
                if (c == '\r' or c == '\n' or c == 0x03) {
                    self.floor = null;
                    self.high_water = null;
                }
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
                        cur.reached = false;
                        cur.superseded = false;
                    }
                },
                'D' => {
                    try self.initCursor(t, now_ns);
                    const cur = self.cursor();
                    if (cur.x > 0) {
                        cur.x -= 1;
                        cur.noted_ns = now_ns;
                        cur.receipt = self.note_receipt;
                        cur.reached = false;
                        cur.superseded = false;
                    }
                },
                'H', 'F' => self.becomeUnmodeled(now_ns, true),
                else => self.becomeUnmodeled(now_ns, false),
            },
            .line_nav => self.becomeUnmodeled(now_ns, true),
            .other => self.becomeUnmodeled(now_ns, false),
        }
    }

    /// Record how the key just handled moved the predicted cursor. `fresh`:
    /// it started from a cursor the real one had reached.
    fn noteMove(self: *Engine, before: Overlay.Pos, fresh: bool) void {
        if (self.cursors.items.len == 0) return;
        const c = self.cursor();
        if (c.x == before.x and c.y == before.y) return;
        if (fresh or c.y != before.y) {
            c.dir = 0;
            c.turned = false;
        }
        if (c.y == before.y) {
            const dir: i8 = if (c.x > before.x) 1 else -1;
            if (c.dir == -dir) c.turned = true;
            c.dir = dir;
        }
        c.prev = before;
        c.departed = false;
    }

    /// Insert at the predicted cursor, shifting the rest of the row right.
    fn predictPrint(
        self: *Engine,
        cp: u21,
        t: *terminal.Terminal,
        now_ns: u64,
    ) Allocator.Error!void {
        const cols = t.cols;
        const pos = self.predictedPos(t);
        const cur_x = pos.x;
        const cur_y = pos.y;
        if (cur_x >= cols or cur_y >= t.rows) {
            self.becomeTentative();
            return;
        }
        const row = try self.getOrMakeRow(cur_y, cols);
        const actual = rowCells(t, cur_y);

        // Right to left so each cell reads its left neighbor's old state.
        // Blank past the row's content stays blank, and unvisited text past
        // high_water (placeholder prompts, autosuggestions, right borders)
        // is left alone rather than shifted right.
        const limit: usize = if (self.high_water) |hw|
            (if (hw.y == cur_y) hw.x else cur_x)
        else
            cur_x;
        const cur_cp: u21 = if (row.cells[cur_x].active and !row.cells[cur_x].unknown)
            row.cells[cur_x].replacement
        else
            actualAt(actual, cur_x);

        // The last column wraps differently per application, and non-blank
        // text past high_water that differs from the typed key may either
        // erase (placeholder/autosuggestion) or shift (unvisited suffix) until
        // echoed. Matching ghost text (e.g. autosuggestions) keeps the epoch.
        if (cur_x + 1 >= cols) {
            self.becomeTentative();
        } else if (!t.modes.get(.synchronized_output) and
            cur_x >= limit and !isBlank(cur_cp) and !sameText(cp, cur_cp) and
            self.prediction_epoch <= self.confirmed_epoch)
        {
            self.becomeTentative();
        }
        try self.initCursor(t, now_ns);
        const epoch = self.prediction_epoch;
        const adrift = self.unmodeledPending(now_ns);

        var i: usize = if (occupiedEnd(row, actual, cur_x, limit)) |end| @min(cols - 1, end + 1) else cur_x;
        if (i > cur_x) {
            if (self.high_water) |*hw| {
                if (hw.y == cur_y and hw.x < cols) hw.x += 1;
            }
        }
        while (i > cur_x) : (i -= 1) {
            const prev = row.cells[i - 1];
            const cell = &row.cells[i];
            cell.resetWithOrig();
            cell.active = true;
            cell.adrift = adrift;
            cell.order = self.keys;
            cell.from = cur_x;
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
        cell.confirms = true;
        cell.adrift = adrift;
        cell.order = self.keys;
        cell.from = cur_x;
        cell.pushOrig(actualAt(actual, cur_x));

        const cur = self.cursor();
        cur.noted_ns = now_ns;
        cur.receipt = self.note_receipt;
        cur.reached = false;
        cur.superseded = false;
        if (cur.x + 1 < cols) {
            cur.x += 1;
            self.observeCursor(.{ .x = cur.x, .y = cur.y });
        } else {
            self.becomeTentative();
            try self.newlineCarriageReturn(t, now_ns);
            // The row below is all input, wherever the line began.
            self.floor = null;
            self.high_water = null;
        }
    }

    /// Delete left of the predicted cursor, shifting the rest of the row left.
    fn predictBackspace(
        self: *Engine,
        t: *terminal.Terminal,
        now_ns: u64,
    ) Allocator.Error!void {
        const cols = t.cols;
        const pos = self.predictedPos(t);
        if (pos.x == 0) return;
        const actual = rowCells(t, pos.y);
        // The shell marked this cell as prompt (OSC 133;B separates input from
        // prompt): backspace won't delete it, so don't predict that it does.
        // Shells that only emit 133;A tag typed text as .prompt too; the input
        // floor guards their prompt instead.
        if (t.screens.active.cursor.semantic_content == .input) {
            if (actual) |a| if (pos.x - 1 < a.len and a[pos.x - 1].semantic_content == .prompt) {
                self.becomeTentative();
                try self.initCursor(t, now_ns);
                return;
            };
        }
        try self.initCursor(t, now_ns);
        const cur = self.cursor();
        cur.x -= 1;
        cur.noted_ns = now_ns;
        cur.receipt = self.note_receipt;
        cur.reached = false;
        cur.superseded = false;
        const start = cur.x;
        const row = try self.getOrMakeRow(cur.y, cols);

        const limit: usize = if (self.high_water) |hw|
            (if (hw.y == cur.y) @max(hw.x, start + 1) else start + 1)
        else
            start + 1;
        if (self.high_water) |*hw| {
            if (hw.y == cur.y and hw.x > start) hw.x -= 1;
        }

        // Left to right so each cell reads its right neighbor's old state.
        // Blank past the visited input stays blank: shift only what's there.
        const end = occupiedEnd(row, actual, start, limit) orelse return;
        const adrift = self.unmodeledPending(now_ns);
        var i: usize = start;
        while (i <= end) : (i += 1) {
            const cell = &row.cells[i];
            cell.resetWithOrig();
            cell.active = true;
            cell.epoch = self.prediction_epoch;
            cell.noted_ns = now_ns;
            cell.receipt = self.note_receipt;
            cell.confirms = i == start;
            cell.adrift = adrift;
            cell.order = self.keys;
            cell.from = start + 1;
            cell.pushOrig(actualAt(actual, i));
            if (i + 1 >= cols) {
                cell.unknown = true;
            } else if (i + 1 < limit) {
                const next = row.cells[i + 1];
                if (next.active) {
                    cell.unknown = next.unknown;
                    if (!next.unknown) cell.replacement = next.replacement;
                } else {
                    cell.unknown = false;
                    cell.replacement = actualAt(actual, i + 1);
                }
            } else {
                cell.unknown = false;
                cell.replacement = 0;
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
        cur.noted_ns = now_ns;
        cur.receipt = self.note_receipt;
        cur.reached = false;
        cur.superseded = false;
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
            const c = self.restingCursor(t);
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

    fn restingCursor(self: *const Engine, t: *const terminal.Terminal) Overlay.Pos {
        if (t.modes.get(.synchronized_output)) {
            if (self.idle_cursor) |idle| return idle;
        }
        const c = t.screens.active.cursor;
        return .{ .x = c.x, .y = c.y };
    }

    /// Where the next keystroke lands: the predicted cursor, else the real one.
    fn predictedPos(self: *const Engine, t: *const terminal.Terminal) Overlay.Pos {
        if (self.cursors.items.len > 0) {
            const c = self.cursors.items[self.cursors.items.len - 1];
            return .{ .x = c.x, .y = c.y };
        }
        return self.restingCursor(t);
    }

    /// Whether a delete or move left from here leaves the user's own input.
    fn reachedFloor(self: *const Engine, t: *const terminal.Terminal) bool {
        const f = self.floor orelse return true;
        const p = self.predictedPos(t);
        return p.y != f.y or p.x <= f.x;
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

    fn observeCursor(self: *Engine, pos: Overlay.Pos) void {
        if (self.high_water) |*hw| {
            if (hw.y == pos.y) {
                hw.x = @max(hw.x, pos.x);
                return;
            }
        }
        self.high_water = pos;
    }

    fn becomeTentative(self: *Engine) void {
        self.prediction_epoch += 1;
    }

    /// Input the engine can't model was sent: a new epoch, and its echo is
    /// yet to come.
    fn becomeUnmodeled(self: *Engine, now_ns: u64, keep_high_water: bool) void {
        const had_unmodeled = self.unmodeledPending(now_ns);
        self.becomeTentative();
        for (self.cursors.items) |*c| c.superseded = true;
        if (keep_high_water) {
            self.line_nav = true;
            self.line_nav_single = !had_unmodeled;
        } else {
            self.line_nav = false;
            self.line_nav_single = false;
            self.high_water = null;
        }
        self.unmodeled = .{ .noted_ns = now_ns, .receipt = self.note_receipt };
        self.last_unmodeled_ns = now_ns;
    }

    /// Whether input the engine couldn't model is still on its way.
    fn unmodeledPending(self: *Engine, now_ns: u64) bool {
        const u = self.unmodeled orelse return false;
        if (!self.lateAcked(u.noted_ns, u.receipt, now_ns)) return true;
        self.unmodeled = null;
        return false;
    }

    fn reset(self: *Engine) void {
        self.clearRows();
        self.cursors.clearRetainingCapacity();
        self.settled = null;
        self.unsettled = false;
        self.floor = null;
        self.high_water = null;
        self.line_nav = false;
        self.line_nav_single = false;
        if (self.sent) |s| self.unmodeled = s;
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

        var any_cells = false;
        for (self.rows.items) |row| {
            for (row.cells) |*cell| {
                if (cell.active and cell.epoch >= epoch) cell.reset();
                if (cell.active) any_cells = true;
            }
        }

        if (any_cells) {
            const c = t.screens.active.cursor;
            try self.cursors.append(self.alloc, .{
                .x = c.x,
                .y = c.y,
                .epoch = self.prediction_epoch,
                .noted_ns = now_ns,
                .receipt = false,
            });
        } else {
            self.cursors.clearRetainingCapacity();
        }

        self.floor = null;
        self.high_water = null;
        self.line_nav = false;
        self.line_nav_single = false;
        if (self.sent) |s| self.unmodeled = s;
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

        if (self.unsettled) {
            self.unsettled = false;
            // Only a frame that left the cursor where this input started.
            const real = t.screens.active.cursor;
            if (self.idle_cursor) |p| {
                if (real.x == p.x and real.y == p.y) self.settled = .of(t);
            }
        }
        if (was_active) self.resettle(t);
        self.quiet = self.stalled(t, now_ns);

        // One round-trip sample per pass: a burst confirmed together is one echo.
        var echo_age: ?u64 = null;
        defer {
            if (echo_age) |age| self.sampleRtt(age);
            self.updateTriggers();
            self.receipts_wanted.store(self.wantsReceipts(), .monotonic);
        }
        self.checkGhosts(t, now_ns, &echo_age);

        // Echo comes in typing order: while the screen contradicts an older
        // prediction, a newer one matching is a coincidence. Older is an
        // earlier epoch or, since typing fills a row left to right, a cell
        // further left on the row. An older prediction still adrift holds
        // newer ones back the same way: they start from its cursor.
        const older = self.olderPending(t);
        // Whether typed text past its time is held for a stalled echo.
        var late = false;
        // Whether the last key's own text showed up.
        var tail = false;

        var i: usize = 0;
        while (i < self.rows.items.len) {
            const row = self.rows.items[i];
            if (row.y >= t.rows) {
                self.alloc.free(row.cells);
                _ = self.rows.orderedRemove(i);
                continue;
            }

            const actual = rowCells(t, row.y);
            var awaited = false;
            for (row.cells, 0..) |*cell, x| {
                const cur: ?u21 = if (actual) |a|
                    (if (x < a.len) a[x].codepoint() else null)
                else
                    null;

                var validity = self.cellValidity(cell, cur, t, now_ns);
                if (validity == .correct) {
                    const newer = if (older.awaited_epoch) |e| cell.epoch > e else false;
                    const behind = if (older.adrift_ns) |ns| cell.noted_ns > ns else false;
                    if (!cell.confirms or cell.adrift or awaited or newer or behind) {
                        validity = .correct_no_credit;
                    }
                }
                if (cell.active and !cell.unknown) {
                    if (cur) |c| awaited = awaited or !sameText(c, cell.replacement);
                }

                switch (validity) {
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
                        if (cell.order == self.keys) tail = true;
                        if (cell.epoch > self.confirmed_epoch) self.confirmed_epoch = cell.epoch;
                        // The server showed input here: the floor reaches it.
                        if (self.floor) |*f| {
                            if (f.y == row.y and x < f.x) f.x = @intCast(x);
                        }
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
                        if (self.lateAcked(cell.noted_ns, cell.receipt, now_ns)) late = true;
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

        // Unmodeled input (e.g. Ctrl-W, Option-Delete) that already moved the
        // real cursor outside the modeled span supersedes any pending predictions.
        if (was_active and self.unmodeled != null) {
            if (self.span) |sp| {
                const real = t.screens.active.cursor;
                if (real.y != sp.y or real.x < sp.lo or real.x > sp.hi) {
                    self.reset();
                    self.idle_cursor = .{ .x = real.x, .y = real.y };
                    return;
                }
            }
        }

        const real_cur = t.screens.active.cursor;
        i = 0;
        while (i < self.cursors.items.len) {
            const c = &self.cursors.items[i];
            if (c.prev) |p| {
                if (real_cur.x == p.x and real_cur.y == p.y) c.departed = true;
            }
            if (real_cur.x == c.x and real_cur.y == c.y and
                (!c.turned or c.departed or tail) and
                !self.hasPendingCellsUpTo(t, c.epoch))
            {
                c.reached = true;
            }
            const has_newer = i + 1 < self.cursors.items.len or c.superseded;
            if (has_newer and self.cursorOvertaken(i, t)) {
                _ = self.cursors.orderedRemove(i);
            } else i += 1;
        }

        if (self.cursors.items.len > 0 and
            self.cursorValidity(self.cursor().*, t, now_ns, late) == .incorrect)
        {
            self.reset();
            return;
        }

        i = 0;
        while (i < self.cursors.items.len) {
            if (self.cursorValidity(self.cursors.items[i], t, now_ns, late) != .pending) {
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
            self.settled = null;
        }
    }

    const Older = struct {
        /// The earliest epoch holding a cell the screen doesn't show yet.
        awaited_epoch: ?u64 = null,
        /// When the earliest cell still adrift was noted.
        adrift_ns: ?u64 = null,
    };

    /// What newer predictions must wait for before they can confirm.
    fn olderPending(self: *const Engine, t: *const terminal.Terminal) Older {
        var older: Older = .{};
        for (self.rows.items) |row| {
            if (row.y >= t.rows) continue;
            const actual = rowCells(t, row.y) orelse continue;
            for (row.cells, 0..) |cell, x| {
                if (!cell.active) continue;
                if (cell.adrift) {
                    if (older.adrift_ns == null or cell.noted_ns < older.adrift_ns.?) {
                        older.adrift_ns = cell.noted_ns;
                    }
                }
                if (cell.unknown or x >= actual.len) continue;
                if (sameText(actual[x].codepoint(), cell.replacement)) continue;
                if (older.awaited_epoch == null or cell.epoch < older.awaited_epoch.?) {
                    older.awaited_epoch = cell.epoch;
                }
            }
        }
        return older;
    }

    fn hasPendingCellsUpTo(
        self: *const Engine,
        t: *const terminal.Terminal,
        epoch: u64,
    ) bool {
        for (self.rows.items) |row| {
            if (row.y >= t.rows) continue;
            const actual = rowCells(t, row.y);
            for (row.cells, 0..) |cell, x| {
                if (!cell.active or cell.unknown or cell.epoch > epoch) continue;
                if (!sameText(actualAt(actual, x), cell.replacement)) return true;
            }
        }
        return false;
    }

    fn cursorOvertaken(
        self: *const Engine,
        idx: usize,
        t: *const terminal.Terminal,
    ) bool {
        const c = self.cursors.items[idx];
        if (c.reached) return true;
        if (self.hasPendingCellsUpTo(t, c.epoch)) return false;
        const real = t.screens.active.cursor;
        if (real.y > c.y) return true;
        if (real.y < c.y) return false;
        for (self.cursors.items[idx + 1 ..]) |later| {
            if (real.x == later.x and real.y == later.y) return true;
        }
        if (idx + 1 < self.cursors.items.len) {
            const last = self.cursors.items[self.cursors.items.len - 1];
            if (last.y == c.y) {
                const crossed_left = if (self.idle_cursor) |idle|
                    idle.y == c.y and idle.x >= c.x and real.x < c.x
                else
                    false;
                const crossed_right = if (self.idle_cursor) |idle|
                    idle.y == c.y and idle.x <= c.x and real.x > c.x
                else
                    false;
                if (last.x < c.x and (real.x <= last.x or crossed_left)) return true;
                if (last.x > c.x and (real.x >= last.x or crossed_right)) return true;
            }
        }
        return false;
    }

    fn cellValidity(
        self: *const Engine,
        cell: *const CellPrediction,
        actual: ?u21,
        t: *const terminal.Terminal,
        now_ns: u64,
    ) Validity {
        if (!cell.active) return .inactive;
        const cur = actual orelse return .incorrect;

        if (!self.lateAcked(cell.noted_ns, cell.receipt, now_ns)) {
            // Early credit: the predicted text appeared where it wasn't. A
            // cell adrift waits: what appeared may not be its own echo. A
            // newly blanked cell retires early without confirming an epoch.
            if (!cell.adrift and !cell.unknown and
                sameText(cur, cell.replacement) and
                !cell.origContains(cell.replacement))
            {
                return if (isBlank(cell.replacement)) .correct_no_credit else .correct;
            }
            return .pending;
        }

        if (cell.unknown) return .correct_no_credit;
        const held = self.echoPending(cell, now_ns);
        if (sameText(cur, cell.replacement)) {
            if (!cell.origContains(cell.replacement)) {
                return if (isBlank(cell.replacement)) .correct_no_credit else .correct;
            }
            // The cell read the same before the key (a space, text already
            // there), so only the cursor shows its echo. Until the cursor
            // gets there it waits, and keeps the cursor with it.
            return if (held and self.cursorAhead(t, cell.epoch)) .pending else .correct_no_credit;
        }
        // Nothing was written here, so the echo may only be late.
        if (held and !cell.orig_overflow and cell.origContains(cur)) return .pending;
        return .incorrect;
    }

    /// Whether the echo of a cell the server has had may still be on its way.
    fn echoPending(self: *const Engine, cell: *const CellPrediction, now_ns: u64) bool {
        if (self.covered(cell.noted_ns)) {
            if (cell.noted_ns <= self.echoed_before_ns) {
                return now_ns < self.echoed_at_ns + echo_slack_ns;
            }
            // Input after this key that may scroll or clear the line (Enter)
            // leaves the cell blank with its echo long gone, so a screen that
            // changed is taken at its word.
            return now_ns < self.ack_received_ns + word_hold_ns and
                (self.quiet or cell.noted_ns > self.last_unmodeled_ns);
        }
        return self.quiet and now_ns < cell.noted_ns + stall_hold_ns;
    }

    /// Whether the cursor typing left in `epoch` is still ahead of the real one.
    fn cursorAhead(self: *const Engine, t: *const terminal.Terminal, epoch: u64) bool {
        const real = t.screens.active.cursor;
        for (self.cursors.items) |c| {
            if (c.epoch == epoch) return real.x != c.x or real.y != c.y;
        }
        return false;
    }

    /// A key's echo showing up means the screen is current again. It shows
    /// in its own cell reading as predicted where it didn't before (the
    /// blank a delete leaves counts), or, for a key that changes no text (a
    /// space over a blank, text already there, an arrow), in the cursor
    /// alone. Echo comes in typing order, so only matches before the first
    /// key visibly missing count, and the real cursor has to agree with
    /// them: it rests where the earliest key not yet echoed starts from.
    /// That is the first one visibly missing, or a key before it that
    /// changes no text, typed after everything that has shown up.
    fn resettle(self: *Engine, t: *const terminal.Terminal) void {
        const real = t.screens.active.cursor;

        // The first key visibly missing, and where it starts from.
        var missing: u64 = std.math.maxInt(u64);
        var start: ?Overlay.Pos = null;
        for (self.rows.items) |row| {
            if (row.y >= t.rows) continue;
            const actual = rowCells(t, row.y) orelse continue;
            for (row.cells, 0..) |cell, x| {
                if (!cell.active or cell.unknown or x >= actual.len) continue;
                if (sameText(actual[x].codepoint(), cell.replacement)) continue;
                if (cell.order < missing) {
                    missing = cell.order;
                    start = .{ .x = cell.from, .y = row.y };
                }
            }
        }

        // Before it: the latest key whose echo shows, and the latest key
        // changing no text that starts at the real cursor. Keys are
        // numbered from 1.
        var echoed: u64 = 0;
        var silent: u64 = 0;
        for (self.rows.items) |row| {
            if (row.y >= t.rows) continue;
            const actual = rowCells(t, row.y) orelse continue;
            for (row.cells, 0..) |cell, x| {
                if (!cell.active or cell.unknown or x >= actual.len) continue;
                if (cell.order >= missing) continue;
                if (!sameText(actual[x].codepoint(), cell.replacement)) continue;
                if (cell.origContains(cell.replacement)) {
                    if (cell.from == real.x and row.y == real.y) silent = @max(silent, cell.order);
                } else if (cell.confirms and !cell.adrift) {
                    echoed = @max(echoed, cell.order);
                }
            }
        }

        const rests = rests: {
            if (silent > echoed) break :rests true;
            if (start) |p| break :rests real.x == p.x and real.y == p.y;
            // Nothing visibly missing: all the way.
            if (self.cursors.items.len == 0) break :rests false;
            const c = self.cursor();
            break :rests real.x == c.x and real.y == c.y;
        };
        if (!rests) return;

        if (echoed > 0) {
            self.settled = .of(t);
            return;
        }
        const s = &(self.settled orelse return);
        if (real.x == s.cursor.x and real.y == s.cursor.y) return;
        if (screenHash(t) == s.text) s.cursor = .{ .x = real.x, .y = real.y };
    }

    /// Whether predictions are on screen, one is past its time, and nothing
    /// has changed since the screen last agreed with them.
    fn stalled(self: *const Engine, t: *const terminal.Terminal, now_ns: u64) bool {
        if (!self.srtt_trigger and self.glitch_trigger == 0) return false;
        const settled = self.settled orelse return false;
        const real = t.screens.active.cursor;
        if (real.x != settled.cursor.x or real.y != settled.cursor.y) return false;
        const overdue = overdue: {
            for (self.rows.items) |row| {
                for (row.cells) |cell| {
                    if (cell.active and self.lateAcked(cell.noted_ns, cell.receipt, now_ns)) break :overdue true;
                }
            }
            break :overdue false;
        };
        return overdue and screenHash(t) == settled.text;
    }

    /// `late`: typed text is held for a stalled echo. Echo comes in typing
    /// order, so the cursor can't have arrived and isn't wrong yet.
    fn cursorValidity(
        self: *const Engine,
        c: CursorPrediction,
        t: *const terminal.Terminal,
        now_ns: u64,
        late: bool,
    ) Validity {
        if (c.x >= t.cols or c.y >= t.rows) return .incorrect;
        if (!self.lateAcked(c.noted_ns, c.receipt, now_ns)) return .pending;
        const real = t.screens.active.cursor;
        if (real.x == c.x and real.y == c.y) return .correct;
        return if (late) .pending else .incorrect;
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
                noted_ns + word_hold_ns,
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
        const margin = @max(2 * self.rttvar_ns, self.srtt_ns);
        const est = std.math.clamp(
            self.srtt_ns + margin,
            deadline_min_ns,
            deadline_max_ns,
        );
        return est + echo_slack_ns;
    }

    /// Display triggers from the round-trip estimate, with hysteresis.
    fn updateTriggers(self: *Engine) void {
        if (self.rtt_sampled or self.rtt_seeded) {
            if (self.srtt_ns > self.show_high_ns) {
                self.srtt_trigger = true;
            } else if (self.srtt_trigger and self.srtt_ns <= self.show_low_ns and !self.active()) {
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
            if (c.reached) continue;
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
            .underline = self.flagging and self.underline_enabled,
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
        // A held prediction is judged again when its hold runs out.
        considerAt(best, noted_ns + stall_hold_ns, now_ns);
        if (noted_ns <= self.echoed_before_ns) {
            considerAt(best, self.echoed_at_ns + echo_slack_ns, now_ns);
        } else if (self.covered(noted_ns)) {
            considerAt(best, self.ack_received_ns + word_hold_ns, now_ns);
        }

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

/// Recognizes parameterized CSI sequences for Kitty keys and same-line navigation.
fn csiParamToken(params: []const u8, final: u8) Token {
    switch (final) {
        'u' => {
            if (std.mem.eql(u8, params, "127") or
                std.mem.eql(u8, params, "127;1:1") or
                std.mem.eql(u8, params, "127;1:2")) return .backspace;
            if (std.mem.eql(u8, params, "13") or
                std.mem.eql(u8, params, "13;1:1") or
                std.mem.eql(u8, params, "13;1:2")) return .{ .execute = '\r' };
            if (isKittyNavKey(params, "97;5") or
                isKittyNavKey(params, "98;5") or
                isKittyNavKey(params, "101;5") or
                isKittyNavKey(params, "102;5") or
                isKittyNavKey(params, "98;3") or
                isKittyNavKey(params, "102;3")) return .line_nav;
        },
        'C', 'D' => {
            if (std.mem.eql(u8, params, "1;1") or
                std.mem.eql(u8, params, "1;1:1") or
                std.mem.eql(u8, params, "1;1:2")) return .{ .csi = final };
            return .line_nav;
        },
        'H', 'F' => return .line_nav,
        '~' => {
            if (std.mem.eql(u8, params, "1") or std.mem.startsWith(u8, params, "1;") or
                std.mem.eql(u8, params, "4") or std.mem.startsWith(u8, params, "4;") or
                std.mem.eql(u8, params, "7") or std.mem.startsWith(u8, params, "7;") or
                std.mem.eql(u8, params, "8") or std.mem.startsWith(u8, params, "8;")) return .line_nav;
        },
        else => {},
    }
    return .other;
}

fn isKittyNavKey(params: []const u8, prefix: []const u8) bool {
    if (std.mem.eql(u8, params, prefix)) return true;
    if (!std.mem.startsWith(u8, params, prefix)) return false;
    const rest = params[prefix.len..];
    return std.mem.eql(u8, rest, ":1") or std.mem.eql(u8, rest, ":2");
}

/// The last column in `from..limit` holding text, real or predicted.
fn occupiedEnd(row: *const Row, actual: ?[]const page.Cell, from: usize, limit: usize) ?usize {
    var x = @min(row.cells.len, limit);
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

/// The active screen's text, to tell whether anything arrived. Colors are
/// left out, and a space reads as an empty cell: an animation that only
/// recolors text, or a space echoed over a blank, moves nothing a
/// prediction depends on.
fn screenHash(t: *const terminal.Terminal) u64 {
    var h: u64 = 0xcbf29ce484222325;
    var y: terminal.size.CellCountInt = 0;
    while (y < t.rows) : (y += 1) {
        const cells = rowCells(t, y) orelse continue;
        for (cells) |c| {
            const cp = c.codepoint();
            h = (h ^ (if (isBlank(cp)) 0 else cp)) *% 0x100000001b3;
        }
    }
    return h;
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

    /// Type `text` after `screen`, let it echo, and leave the rig idle at
    /// `settled_ns` with the epoch confirmed.
    fn typeAfter(self: *TestRig, screen: []const u8, text: []const u8) void {
        self.s.nextSlice(screen);
        _ = self.note(text, 0);
        self.s.nextSlice(text);
        _ = self.frame(5 * ms);
        _ = self.frame(settled_ns);
    }

    const settled_ns = 2000 * ms;

    /// Whether anything drawn over `span_ns` from `from_ns` lies left of `x`.
    fn drawsLeftOf(self: *TestRig, x: u16, from_ns: u64, span_ns: u64) bool {
        var now = from_ns;
        while (now < from_ns + span_ns) : (now += 50 * ms) {
            const o = self.frame(now).overlay orelse continue;
            for (o.cells) |c| if (c.x < x) return true;
            if (o.cursor) |p| if (p.x < x) return true;
        }
        return false;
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

test "predict the round trip that shows predictions can be changed" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    var buf: [10]u8 = undefined;

    // An 80 ms echo is slow by the default mark: typing shows.
    r.e.sampleRtt(80 * ms);
    _ = r.note("a", 0);
    r.s.nextSlice("a");
    _ = try r.row(0, 80 * ms, &buf);
    try testing.expect(r.e.srtt_trigger);
    _ = r.note("b", 100 * ms);
    try testing.expectEqualStrings(" b", try r.row(0, 101 * ms, &buf));
    r.s.nextSlice("b");
    _ = try r.row(0, 180 * ms, &buf);

    // Raised while "b" is still being settled: nothing changes mid-word.
    r.e.setShowThreshold(150 * ms);
    try testing.expect(r.e.srtt_trigger);
    // Once idle, the same link counts as fast: nothing is drawn.
    _ = try r.row(0, 1000 * ms, &buf);
    _ = try r.row(0, 1050 * ms, &buf);
    try testing.expect(!r.e.srtt_trigger);
    _ = r.note("c", 1100 * ms);
    try testing.expectEqualStrings("", try r.row(0, 1101 * ms, &buf));
    r.s.nextSlice("c");
    _ = try r.row(0, 1180 * ms, &buf);
    _ = try r.row(0, 2000 * ms, &buf);

    // Lowered below the round trip, typing shows again, and keeps showing
    // until the round trip falls to two thirds of the mark.
    r.e.setShowThreshold(30 * ms);
    try testing.expect(r.e.srtt_trigger);
    _ = r.note("d", 2100 * ms);
    try testing.expectEqualStrings("   d", try r.row(0, 2101 * ms, &buf));
    r.s.nextSlice("d");
    _ = try r.row(0, 2180 * ms, &buf);
    _ = try r.row(0, 3000 * ms, &buf);
    r.e.srtt_ns = 25 * ms;
    r.e.updateTriggers();
    try testing.expect(r.e.srtt_trigger);
    r.e.srtt_ns = 20 * ms;
    r.e.updateTriggers();
    try testing.expect(!r.e.srtt_trigger);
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

test "predict underline can be turned off" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    r.e.setUnderline(false);

    _ = r.note("a", 0);
    r.s.nextSlice("a");
    _ = r.frame(400 * ms);
    _ = r.note("b", 410 * ms);
    const f0 = r.frame(411 * ms);
    try testing.expect(r.e.flagging);
    try testing.expect(!f0.overlay.?.underline);

    // Turning it back on redraws the pending prediction underlined.
    r.e.setUnderline(true);
    const f1 = r.frame(412 * ms);
    try testing.expect(f1.overlay.?.underline);
    try testing.expectEqualSlices(u16, &.{0}, f1.refresh_rows);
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

test "predict a delete into text the engine did not type is never drawn" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;
    r.typeAfter("$ git", "x");
    try testing.expect(!r.e.active());
    const t1 = TestRig.settled_ns + ms;

    // The first delete is the typed text; the others may be the prompt.
    _ = r.note("\x7f\x7f\x7f", t1);
    try testing.expectEqualStrings("     .", try r.row(0, t1 + ms, &buf));
    try testing.expectEqual(@as(u16, 5), r.e.floor.?.x);
    try testing.expect(!r.drawsLeftOf(5, t1 + ms, 3000 * ms));
}

test "predict hidden deletes are proven by the next echo" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;
    r.typeAfter("$ git", "x");
    const t1 = TestRig.settled_ns + ms;

    // The server deletes all three: the hidden ones kept the model in step.
    _ = r.note("\x7f\x7f\x7f", t1);
    r.s.nextSlice("\x08\x08\x08\x1b[K");
    _ = r.note("y", t1 + 9 * ms);
    try testing.expectEqualStrings("", try r.row(0, t1 + 10 * ms, &buf));

    // The echo shows input left of the floor, which follows it.
    r.s.nextSlice("y");
    _ = try r.row(0, t1 + 19 * ms, &buf);
    try testing.expectEqual(@as(u16, 3), r.e.floor.?.x);
    _ = r.note("z", t1 + 29 * ms);
    try testing.expectEqualStrings("    z", try r.row(0, t1 + 30 * ms, &buf));
}

test "predict deletes into text already on the line stay in step" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;

    // The line came up holding text; one character was typed after it.
    r.typeAfter("default", "x");
    const t1 = TestRig.settled_ns + ms;

    // Two deletes and a key before any echo. The second delete is past the
    // typed text, so it and the key stay hidden.
    _ = r.note("\x7f\x7fy", t1);
    try testing.expectEqualStrings("       .", try r.row(0, t1 + ms, &buf));

    // The server deleted both, and the key landed where it was predicted.
    r.s.nextSlice("\x08\x1b[K\x08\x1b[Ky");
    _ = try r.row(0, t1 + 10 * ms, &buf);
    try testing.expectEqual(@as(u16, 6), r.e.floor.?.x);
    _ = r.note("z", t1 + 20 * ms);
    try testing.expectEqualStrings("       z", try r.row(0, t1 + 21 * ms, &buf));
}

test "predict typing resumes with the echo after a delete the server refused" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;
    r.typeAfter("$ ", "ab");
    const t1 = TestRig.settled_ns + ms;

    // Two deletes reach the start of the input; the rest stay hidden.
    _ = r.note("\x7f\x7f\x7f\x7f", t1);
    try testing.expectEqualStrings("  ..", try r.row(0, t1 + ms, &buf));
    try testing.expectEqual(@as(u16, 2), r.frame(t1 + ms).overlay.?.cursor.?.x);

    // The server deletes the typed text and ignores the rest.
    r.s.nextSlice("\x08\x1b[K\x08\x1b[K");
    try testing.expect(!r.drawsLeftOf(2, t1 + ms, 1000 * ms));
    try testing.expect(!r.e.active());

    // No echo says where the line starts, so the next key shows with its
    // own. The one after draws at once.
    const t2 = t1 + 1100 * ms;
    _ = r.note("x", t2);
    try testing.expectEqualStrings("", try r.row(0, t2 + ms, &buf));
    r.s.nextSlice("x");
    _ = try r.row(0, t2 + 5 * ms, &buf);
    _ = r.note("y", t2 + 10 * ms);
    try testing.expectEqualStrings("   y", try r.row(0, t2 + 11 * ms, &buf));
}

test "predict a key typed before the server answers stays hidden" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    r.typeAfter("$ ", "ab");
    const t1 = TestRig.settled_ns + ms;

    // Too many deletes, then a key before any echo: where it lands isn't
    // known yet, so it shows when the server echoes it.
    _ = r.note("\x7f\x7f\x7f\x7fx", t1);
    r.s.nextSlice("\x08\x1b[K\x08\x1b[Kx");
    try testing.expect(!r.drawsLeftOf(2, t1 + ms, 3000 * ms));
    try testing.expect(r.e.floor == null);
}

test "predict a left move into text the engine did not type is never drawn" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    r.typeAfter("$ git", "x");
    try testing.expect(!r.e.active());
    const t1 = TestRig.settled_ns + ms;

    // The first move crosses the typed text; the others may be the prompt.
    _ = r.note("\x1b[D\x1b[D\x1b[D", t1);
    try testing.expectEqual(@as(u16, 3), r.e.cursor().x);
    try testing.expectEqual(@as(u16, 5), r.e.floor.?.x);
    try testing.expectEqual(@as(u16, 5), r.frame(t1 + ms).overlay.?.cursor.?.x);
    try testing.expect(!r.drawsLeftOf(5, t1 + ms, 3000 * ms));
}

test "predict hidden left moves are proven by the next echo" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;
    r.typeAfter("$ git", "x");
    const t1 = TestRig.settled_ns + ms;

    // The shell moves all three: the hidden ones kept the model in step.
    _ = r.note("\x1b[D\x1b[D\x1b[D", t1);
    r.s.nextSlice("\x08\x08\x08");
    _ = r.note("y", t1 + 9 * ms);
    try testing.expectEqualStrings("", try r.row(0, t1 + 10 * ms, &buf));

    r.s.nextSlice("yitx\x08\x08\x08");
    _ = try r.row(0, t1 + 19 * ms, &buf);
    try testing.expectEqual(@as(u16, 3), r.e.floor.?.x);
    _ = r.note("z", t1 + 29 * ms);
    try testing.expectEqualStrings("    zitx", try r.row(0, t1 + 30 * ms, &buf));
}

test "predict the floor follows a cursor the server moved left of it" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    r.typeAfter("$ git", "x");
    const t1 = TestRig.settled_ns + ms;

    _ = r.note("\x1b[D\x1b[D\x1b[D", t1);
    r.s.nextSlice("\x08\x08\x08");
    _ = r.frame(t1 + 1000 * ms);
    try testing.expect(!r.e.active());

    _ = r.note("y", t1 + 1001 * ms);
    try testing.expectEqual(@as(u16, 3), r.e.floor.?.x);
}

test "predict text typed after a left move too many is not drawn" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;
    r.typeAfter("$ ", "a");
    try testing.expect(!r.e.active());
    const t1 = TestRig.settled_ns + ms;

    // The second move would enter the prompt; keys follow before any echo.
    _ = r.note("\x1b[D\x1b[Dxx", t1);
    try testing.expectEqualStrings("", try r.row(0, t1 + ms, &buf));

    // The shell stopped where the line starts and inserted there. Its first
    // "x" sits where the second was predicted, and the text it pushed right
    // matches too. Neither proves the prediction.
    r.s.nextSlice("\x08xxa\x08");
    try testing.expectEqualStrings("", try r.row(0, t1 + 10 * ms, &buf));
    try testing.expectEqualStrings("", try r.row(0, t1 + 300 * ms, &buf));
    try testing.expect(!r.drawsLeftOf(2, t1 + 300 * ms, 3000 * ms));
}

test "predict a delete after an unproven move proves nothing" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;
    r.typeAfter("$ ", "ab");
    const t1 = TestRig.settled_ns + ms;

    // One move too many, one back, then a delete, all before any echo.
    _ = r.note("\x1b[D\x1b[D\x1b[D\x1b[C\x7f", t1);

    // The shell stopped at the line's start, so it deleted "a", not the
    // prompt's space. "b" lands where it was predicted either way.
    r.s.nextSlice("\x08\x08\x1b[C\x08b\x1b[K\x08");
    try testing.expectEqualStrings("", try r.row(0, t1 + 10 * ms, &buf));
    try testing.expect(!r.drawsLeftOf(2, t1 + 10 * ms, 3000 * ms));
}

test "predict an unproven move does not lower the floor" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    r.typeAfter("$ ", "ab");
    const t1 = TestRig.settled_ns + ms;

    // One move too many, then back to the end: the cursor ends where the
    // shell's does, so nothing contradicts the hidden move.
    _ = r.note("\x1b[D\x1b[D\x1b[D\x1b[C\x1b[C\x1b[C", t1);
    r.s.nextSlice("\x08\x08\x1b[C\x1b[C");
    _ = r.frame(t1 + 1000 * ms);
    try testing.expect(!r.e.active());
    try testing.expectEqual(@as(u16, 2), r.e.floor.?.x);

    // Typing confirms the epoch again; a delete past the text stays hidden.
    const t2 = t1 + 1001 * ms;
    _ = r.note("c", t2);
    r.s.nextSlice("c");
    _ = r.frame(t2 + 5 * ms);
    _ = r.frame(t2 + 1000 * ms);
    _ = r.note("\x7f\x7f\x7f\x7f", t2 + 1001 * ms);
    try testing.expect(!r.drawsLeftOf(2, t2 + 1002 * ms, 3000 * ms));
}

test "predict a paste's echo confirms nothing typed after it" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;
    r.typeAfter("$ ", "a");
    const t1 = TestRig.settled_ns + ms;

    // A paste, then keys before it echoes: predicted where the paste lands.
    r.e.noteUnmodeled(t1, false);
    _ = r.note("az", t1 + ms);
    try testing.expectEqualStrings("", try r.row(0, t1 + 2 * ms, &buf));

    // The pasted text starts with the letter typed after it.
    r.s.nextSlice("abc");
    try testing.expectEqualStrings("", try r.row(0, t1 + 10 * ms, &buf));
    r.s.nextSlice("az");
    try testing.expect(!r.drawsLeftOf(10, t1 + 10 * ms, 3000 * ms));
}

test "predict a recalled command's echo confirms nothing typed after it" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    r.s.nextSlice("$ ");

    // Up, then a key before the recalled command shows.
    _ = r.note("\x1b[A", 0);
    _ = r.note("l", ms);

    // The command starts with that letter; the key will land after it.
    r.s.nextSlice("ls -l");
    try testing.expect(r.frame(10 * ms).overlay == null);
    try testing.expectEqual(@as(u64, 0), r.e.confirmed_epoch);
    r.s.nextSlice("l");
    try testing.expect(!r.drawsLeftOf(10, 10 * ms, 3000 * ms));
}

test "predict input typed before an unmodeled key is still confirmed" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    r.s.nextSlice("$ ");

    // Text, then Tab right behind it: the text's echo is its own.
    _ = r.note("ab", 0);
    _ = r.note("\t", ms);
    r.s.nextSlice("ab");
    _ = r.frame(5 * ms);
    try testing.expect(r.e.confirmed_epoch > 0);
}

test "predict a marked prompt stops a delete the floor allows" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;
    r.typeAfter("\x1b]133;A\x07> \x1b]133;B\x07", "a");
    const t1 = TestRig.settled_ns + ms;

    r.e.floor.?.x = 0;
    _ = r.note("\x7f\x7f", t1);
    try testing.expectEqual(@as(u16, 2), r.e.cursor().x);
    try testing.expectEqualStrings("  .", try r.row(0, t1 + ms, &buf));
}

test "predict the floor does not outlive the model" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    r.s.nextSlice("$ ");

    // A key that is never echoed.
    _ = r.note("a", 0);
    try testing.expect(r.e.floor != null);
    _ = r.frame(stall_hold_ns);
    try testing.expect(r.e.floor == null);

    // A screen switch.
    _ = r.note("b", stall_hold_ns + ms);
    try testing.expect(r.e.floor != null);
    r.s.nextSlice("\x1b[?1049h");
    _ = r.frame(stall_hold_ns + 2 * ms);
    try testing.expect(r.e.floor == null);
}

test "predict a prompt drawn after typing ahead is not deleted" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;

    // The command runs; the tty echoes what is typed meanwhile.
    r.s.nextSlice("$ make");
    _ = r.note("\r", 0);
    r.s.nextSlice("\r\n");
    _ = r.frame(3000 * ms);
    _ = r.note("ls", 3001 * ms);
    r.s.nextSlice("ls");
    _ = try r.row(1, 3005 * ms, &buf);
    _ = try r.row(1, 6000 * ms, &buf);
    try testing.expect(!r.e.active());

    // The prompt arrives and the shell redraws the typed text after it.
    r.s.nextSlice("\r$ ls");
    _ = r.note("x", 6001 * ms);
    r.s.nextSlice("x");
    _ = try r.row(1, 6005 * ms, &buf);

    _ = r.note("\x7f\x7f\x7f\x7f\x7f", 6010 * ms);
    try testing.expectEqualStrings("    .", try r.row(1, 6011 * ms, &buf));
    try testing.expect(!r.drawsLeftOf(4, 6011 * ms, 3000 * ms));
}

test "predict wrap restarts the floor on the continuation row" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;

    // Typing fills the row; the shell moves to the next one.
    r.s.nextSlice("$ ");
    _ = r.note("abcdefgh", 0);
    try testing.expect(r.e.floor == null);
    r.s.nextSlice("abcdefgh \r");
    _ = try r.row(0, 5 * ms, &buf);

    _ = r.note("ij", 10 * ms);
    try testing.expectEqual(@as(u16, 1), r.e.floor.?.y);
    try testing.expectEqual(@as(u16, 0), r.e.floor.?.x);
    r.s.nextSlice("ij");
    _ = try r.row(1, 15 * ms, &buf);
    _ = try r.row(1, 2000 * ms, &buf);
    try testing.expect(!r.e.active());

    // Everything on the continuation row is input; column 0 is the limit.
    const epoch = r.e.prediction_epoch;
    _ = r.note("\x7f\x7f\x7f", 2001 * ms);
    try testing.expectEqualStrings("..", try r.row(1, 2002 * ms, &buf));
    try testing.expectEqualStrings("", try r.row(0, 2002 * ms, &buf));
    try testing.expectEqual(epoch + 1, r.e.prediction_epoch);
}

test "predict a match on a wrapped row confirms nothing older" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;
    r.typeAfter("prompt$ ", "a");
    const t1 = TestRig.settled_ns + ms;

    // The second move would enter the prompt; the keys that follow wrap.
    _ = r.note("\x1b[D\x1b[Dxxxx", t1);

    // The shell stopped where the line starts, so its text wraps a column
    // later. An "x" on the next row sits where one was predicted.
    r.s.nextSlice("\x08xxxxa\x08");
    try testing.expectEqualStrings("", try r.row(0, t1 + 10 * ms, &buf));
    try testing.expectEqualStrings("", try r.row(1, t1 + 10 * ms, &buf));
    try testing.expect(!r.drawsLeftOf(8, t1 + 10 * ms, 3000 * ms));
}

test "predict a space typed after a left move too many confirms nothing" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;
    r.typeAfter("$ ", "a");
    const t1 = TestRig.settled_ns + ms;

    _ = r.note("\x1b[D\x1b[D ", t1);

    // The shell stopped where the line starts and put the space after the
    // prompt's own. The row reads the same either way; the cursor doesn't,
    // so the text the space pushed right proves nothing.
    r.s.nextSlice("\x08 a\x08");
    _ = try r.row(0, t1 + 10 * ms, &buf);
    _ = r.note("x", t1 + 20 * ms);
    try testing.expectEqualStrings("", try r.row(0, t1 + 21 * ms, &buf));
    try testing.expectEqualStrings("", try r.row(0, t1 + 300 * ms, &buf));
}

test "predict a delete beside an equal character confirms nothing" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;
    r.typeAfter("$ ", " a");
    const t1 = TestRig.settled_ns + ms;

    // One move too many, one back, then a delete, all before any echo.
    _ = r.note("\x1b[D\x1b[D\x1b[D\x1b[C\x7f", t1);

    // The shell deleted the typed space, not the prompt's. The row reads
    // the same either way; the cursor doesn't.
    r.s.nextSlice("\x08\x08\x1b[C\x08a\x1b[K\x08");
    _ = try r.row(0, t1 + 10 * ms, &buf);
    _ = r.note("x", t1 + 20 * ms);
    try testing.expectEqualStrings("", try r.row(0, t1 + 21 * ms, &buf));
    try testing.expect(!r.drawsLeftOf(2, t1 + 21 * ms, 3000 * ms));
}

test "predict a second unmodeled input keeps earlier keys unconfirmable" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;
    r.typeAfter("$ ", "a");
    const t1 = TestRig.settled_ns + ms;

    // A paste, two keys, then Tab, all before any echo.
    r.e.noteUnmodeled(t1, false);
    _ = r.note("az", t1 + ms);
    _ = r.note("\t", t1 + 2 * ms);

    r.s.nextSlice("abc");
    try testing.expectEqualStrings("", try r.row(0, t1 + 10 * ms, &buf));
    try testing.expect(!r.drawsLeftOf(10, t1 + 10 * ms, 3000 * ms));
}

test "predict keys sent behind a paste stay unconfirmable after its deadline" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;
    r.typeAfter("$ ", "a");
    const t1 = TestRig.settled_ns + ms;

    r.e.noteUnmodeled(t1, false);
    _ = r.note("az", t1 + 200 * ms);

    // The paste echoes after its own deadline but before the keys'.
    r.s.nextSlice("abc");
    try testing.expectEqualStrings("", try r.row(0, t1 + 750 * ms, &buf));
    try testing.expect(!r.drawsLeftOf(10, t1 + 750 * ms, 3000 * ms));
}

test "predict keys in flight when a prediction is dropped confirm nothing after it" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;
    r.typeAfter("$ ", "a");
    const t1 = TestRig.settled_ns + ms;

    // One move too many, then the same letter twice, well apart.
    _ = r.note("\x1b[D\x1b[D", t1);
    _ = r.note("l", t1 + 10 * ms);
    _ = r.note("l", t1 + 600 * ms);

    // The first echoes where the line starts: its prediction is dropped
    // while the second is still on its way.
    r.s.nextSlice("\x08la\x08");
    _ = r.frame(t1 + 760 * ms);
    const confirmed = r.e.confirmed_epoch;

    // A third is predicted at the cursor the second's echo is about to move,
    // which is where that echo lands.
    _ = r.note("l", t1 + 770 * ms);
    r.s.nextSlice("la\x08");
    _ = r.frame(t1 + 780 * ms);
    try testing.expectEqual(confirmed, r.e.confirmed_epoch);
    _ = r.note("x", t1 + 790 * ms);
    try testing.expectEqualStrings("", try r.row(0, t1 + 791 * ms, &buf));
}

test "predict keys behind unconfirmable ones wait until those are judged" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;
    r.typeAfter("$ ", "x");
    const t1 = TestRig.settled_ns + ms;

    // A paste, then the same text typed before it echoes.
    r.e.noteUnmodeled(t1, false);
    _ = r.note("ab", t1 + 400 * ms);
    r.s.nextSlice("ab");
    try testing.expectEqualStrings("", try r.row(0, t1 + 510 * ms, &buf));

    // The paste's deadline has passed; the typed text is still in flight.
    // More keys follow, predicted after where it was predicted.
    _ = r.note("az", t1 + 700 * ms);

    // The typed text echoes after the paste, so its "a" sits where the
    // later one was predicted.
    r.s.nextSlice("ab");
    try testing.expectEqualStrings("", try r.row(0, t1 + 910 * ms, &buf));
    try testing.expect(!r.drawsLeftOf(10, t1 + 910 * ms, 3000 * ms));
}

test "predict backspace deletes input when shell sends OSC 133;A without 133;B" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    var buf: [10]u8 = undefined;

    // Prompt marked with 133;A only: typed input inherits .prompt too.
    r.s.nextSlice("\x1b]133;A\x07$ ");
    _ = r.note("a", 0);
    r.s.nextSlice("a");
    _ = try r.row(0, 20 * ms, &buf);
    try testing.expect(r.e.srtt_trigger);

    // Backspace predicts both the erase and the cursor move immediately,
    // without leaving a stale cursor at column 3 once the echo lands.
    _ = r.note("\x7f", 40 * ms);
    try testing.expectEqualStrings("  .", try r.row(0, 41 * ms, &buf));
    try testing.expectEqual(@as(u16, 2), r.frame(41 * ms).overlay.?.cursor.?.x);

    r.s.nextSlice("\x08\x1b[K");
    try testing.expect(r.frame(60 * ms).overlay == null);

    // A second backspace stops at the floor.
    _ = r.note("\x7f", 80 * ms);
    try testing.expect(!r.drawsLeftOf(2, 81 * ms, 500 * ms));
}

test "predict overtaken cursor does not pin cursor right of echoed deletes" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    var buf: [10]u8 = undefined;
    r.typeAfter("$ git", "x");
    const t1 = TestRig.settled_ns + ms;

    // First delete crosses typed "x"; the next two are tentative past the floor.
    _ = r.note("\x7f\x7f\x7f", t1);
    try testing.expectEqual(@as(u16, 5), r.frame(t1 + ms).overlay.?.cursor.?.x);

    // Once the server echoes all three deletes, the confirmed cursor at 5
    // retires immediately instead of pinning the cursor until the deadline.
    r.s.nextSlice("\x08\x08\x08\x1b[K");
    try testing.expect(r.frame(t1 + 20 * ms).overlay == null);
    try testing.expectEqualStrings("", try r.row(0, t1 + 20 * ms, &buf));
}

test "predict unmodeled word-erase retires an already-reached cursor" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    var buf: [10]u8 = undefined;

    r.s.nextSlice("$ ");
    _ = r.note("ab", 0);
    r.s.nextSlice("ab");
    _ = try r.row(0, 20 * ms, &buf);

    // Ctrl-W erases the word while the confirmed cursor is still within its
    // deadline window; the overlay cursor must not snap back to column 4.
    _ = r.note("\x17", 30 * ms);
    r.s.nextSlice("\x08\x08\x1b[K");
    try testing.expect(r.frame(50 * ms).overlay == null);
}

test "predict placeholder text and right borders are not shifted" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    var buf: [10]u8 = undefined;

    // Placeholder prompt text after the cursor, plus a right border at col 9.
    r.s.nextSlice("> Ask... |\x1b[1;3H");
    _ = r.note("T", 0);
    _ = r.note("h", 10 * ms);

    // The server erases the placeholder on the first key, keeping the border.
    r.s.nextSlice("T      |\x1b[1;4H");
    try testing.expectEqualStrings("   h", try r.row(0, 20 * ms, &buf));

    r.s.nextSlice("h");
    try testing.expectEqualStrings("", try r.row(0, 30 * ms, &buf));
    try testing.expect(r.frame(30 * ms).overlay == null);

    // Deleting "h" does not pull the right border at column 9 left.
    _ = r.note("\x7f", 40 * ms);
    try testing.expectEqualStrings("   .", try r.row(0, 41 * ms, &buf));
    r.s.nextSlice("\x08 \x08");

    // Deleting "T" makes the app redraw placeholder text at column 2:
    // the non-blank cell contradicts the blank prediction once settled,
    // and typing again still never shifts the placeholder.
    _ = r.note("\x7f", 60 * ms);
    r.s.nextSlice("\x08Ask... |\x1b[1;3H");
    _ = try r.row(0, 300 * ms, &buf);
    _ = r.note("X", 310 * ms);
    try testing.expectEqualStrings("", try r.row(0, 311 * ms, &buf));
    r.s.nextSlice("X      |\x1b[1;4H");
    try testing.expectEqualStrings("", try r.row(0, 330 * ms, &buf));
}

test "predict kitty keyboard backspace and arrows are modeled" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    var buf: [10]u8 = undefined;
    r.typeAfter("$ ", "ab");
    const t1 = TestRig.settled_ns + ms;

    // Kitty report-events left arrow and report-all backspace + repeat.
    _ = r.note("\x1b[1;1:1D\x1b[127u", t1);
    try testing.expectEqualStrings("  b.", try r.row(0, t1 + ms, &buf));
    try testing.expectEqual(@as(u16, 2), r.frame(t1 + ms).overlay.?.cursor.?.x);

    _ = r.note("\x1b[1;1:2C\x1b[127;1:2u", t1 + 5 * ms);
    try testing.expectEqualStrings("  ..", try r.row(0, t1 + 6 * ms, &buf));
    try testing.expectEqual(@as(u16, 2), r.frame(t1 + 6 * ms).overlay.?.cursor.?.x);
}

test "predict enter keeps its predicted next-row cursor across frames before echo" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;

    r.s.nextSlice("$ ls");
    _ = r.note("\r", 0);
    // Frame before \r\n echoes: real cursor is still on row 0, predicted cursor
    // must remain on row 1 so type-ahead lands on row 1 rather than row 0.
    _ = r.frame(ms);
    try testing.expectEqual(@as(usize, 1), r.e.cursors.items.len);
    try testing.expectEqual(@as(u16, 1), r.e.cursor().y);
    try testing.expectEqual(@as(u16, 0), r.e.cursor().x);

    _ = r.note("x", 5 * ms);
    try testing.expectEqual(@as(u16, 1), r.e.cursor().y);
    try testing.expectEqual(@as(u16, 1), r.e.cursor().x);
    try testing.expectEqualStrings("", try r.row(0, 6 * ms, &buf));
}

test "predict mid-line insert after Ctrl-A shifts suffix instead of hiding it" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    var buf: [10]u8 = undefined;

    r.s.nextSlice("$ ");
    _ = r.note("abcd", 0);
    r.s.nextSlice("abcd");
    _ = try r.row(0, 20 * ms, &buf);
    _ = try r.row(0, 200 * ms, &buf);

    // Move to beginning of input with Ctrl-A and insert X.
    _ = r.note("\x01", 210 * ms);
    r.s.nextSlice("\x1b[1;3H");
    _ = r.note("X", 230 * ms);
    r.s.nextSlice("Xabcd\x1b[1;4H");
    _ = try r.row(0, 250 * ms, &buf);

    // Typing Y now shifts abcd right ("  XYabcd") rather than overwriting a ("   Y").
    _ = r.note("Y", 260 * ms);
    try testing.expectEqualStrings("   Yabcd", try r.row(0, 261 * ms, &buf));
    try testing.expectEqual(@as(u16, 4), r.frame(261 * ms).overlay.?.cursor.?.x);
}

test "predict mid-line insert into unvisited text stays tentative" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    var buf: [10]u8 = undefined;

    // Pre-existing line with cursor already placed at the start of "abcd".
    r.s.nextSlice("$ abcd\x1b[1;3H");
    _ = r.note("X", 0);
    r.s.nextSlice("Xabcd\x1b[1;4H");
    _ = try r.row(0, 20 * ms, &buf);

    // The suffix "abcd" was never visited, so typing Y stays hidden instead
    // of briefly displaying "XYbcd".
    _ = r.note("Y", 30 * ms);
    try testing.expectEqualStrings("", try r.row(0, 31 * ms, &buf));
}

test "predict keypress mid synchronized output does not reset active overlay" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    var buf: [10]u8 = undefined;

    r.s.nextSlice("$ ");
    _ = r.note("a", 0);
    r.s.nextSlice("a");
    _ = try r.row(0, 20 * ms, &buf);

    // "bc" is in flight while the TUI starts a synchronized redraw and parks
    // the cursor on row 2 (e.g. redrawing a status bar).
    _ = r.note("bc", 30 * ms);
    try testing.expectEqualStrings("   bc", try r.row(0, 31 * ms, &buf));

    r.s.nextSlice("\x1b[?2026h\x1b[3;1Hstatus");
    // Pressing "d" mid-sync must continue from the predicted cursor at (5, 0)
    // instead of resetting against the transient status-bar cursor at (6, 2).
    _ = r.note("d", 35 * ms);

    // The TUI finishes its synchronized frame, echoing "b" and restoring the cursor.
    r.s.nextSlice("\x1b[1;4Hb\x1b[?2026l");
    try testing.expectEqualStrings("    cd", try r.row(0, 50 * ms, &buf));
    try testing.expectEqual(@as(u16, 6), r.frame(50 * ms).overlay.?.cursor.?.x);
}

test "predict keypress from idle mid synchronized output anchors at idle cursor" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    var buf: [10]u8 = undefined;

    r.s.nextSlice("$ ");
    _ = r.note("a", 0);
    r.s.nextSlice("a");
    _ = try r.row(0, 20 * ms, &buf);
    _ = try r.row(0, 300 * ms, &buf);
    try testing.expect(!r.e.active());

    // App begins a synchronized spinner update on row 2; user types "b" mid-frame.
    r.s.nextSlice("\x1b[?2026h\x1b[3;1Hspin");
    _ = r.note("b", 310 * ms);
    r.s.nextSlice("\x1b[1;4H\x1b[?2026l");

    try testing.expectEqualStrings("   b", try r.row(0, 315 * ms, &buf));
    try testing.expectEqual(@as(u16, 4), r.frame(315 * ms).overlay.?.cursor.?.x);
}

test "predict steady link tolerates single-packet retransmit jitter without backward jump" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    var buf: [10]u8 = undefined;

    r.s.nextSlice("$ ");
    _ = r.note("a", 0);
    r.s.nextSlice("a");
    _ = try r.row(0, 80 * ms, &buf);
    // Settle rttvar near zero on a steady 80 ms link.
    for (0..16) |_| r.e.sampleRtt(80 * ms);
    try testing.expect(r.e.rttvar_ns < 2 * ms);

    const t: u64 = 500 * ms;
    _ = try r.row(0, t - ms, &buf);

    // Type "xy"; a single UDP retransmit delays the echo to ~2x RTT (170 ms).
    // The overlay must stay up rather than resetting at 135 ms and jumping back.
    _ = r.note("xy", t);
    try testing.expectEqualStrings("   xy", try r.row(0, t + 150 * ms, &buf));
    try testing.expectEqual(@as(u16, 5), r.frame(t + 150 * ms).overlay.?.cursor.?.x);

    r.s.nextSlice("xy");
    try testing.expectEqualStrings("", try r.row(0, t + 170 * ms, &buf));
    try testing.expect(r.frame(t + 170 * ms).overlay == null);
}

test "predict typing through matching autosuggestions keeps cursor advancing" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    var buf: [10]u8 = undefined;

    // Type "g"; shell echoes "g" plus ghost suggestion "it" and restores cursor to col 3.
    r.s.nextSlice("$ ");
    _ = r.note("g", 0);
    r.s.nextSlice("git\x1b[2D");
    _ = try r.row(0, 20 * ms, &buf);

    // Typing "it" matches the ghost text at cols 3..4; cursor prediction must
    // stay in the confirmed epoch and advance immediately to col 5.
    _ = r.note("it", 30 * ms);
    try testing.expectEqual(@as(u16, 5), r.frame(31 * ms).overlay.?.cursor.?.x);
}

test "predict repeated backspace and retype on same cell retires promptly on echo" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    var buf: [10]u8 = undefined;

    r.s.nextSlice("$ ");
    _ = r.note("a", 0);
    r.s.nextSlice("a");
    _ = try r.row(0, 20 * ms, &buf);

    // Edit column 3 multiple times before echo: b, Backspace, c, Backspace, d.
    _ = r.note("b\x7fc\x7fd", 30 * ms);
    try testing.expectEqualStrings("   d", try r.row(0, 31 * ms, &buf));
    try testing.expect(!r.e.rows.items[0].cells[3].orig_overflow);

    r.s.nextSlice("b\x08 \x08c\x08 \x08d");
    try testing.expectEqualStrings("", try r.row(0, 50 * ms, &buf));
    try testing.expect(r.frame(50 * ms).overlay == null);
}

test "predict a stalled echo keeps drawn predictions in place" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    var buf: [10]u8 = undefined;
    r.typeAfter("$ ", "ab");
    try testing.expect(r.e.deadlineNs() < 200 * ms);

    // The echo stalls for 600 ms on a fast link while "cde" is typed.
    const t0: u64 = TestRig.settled_ns + ms;
    for ("cde", 0..) |ch, i| _ = r.note(&.{ch}, t0 + i * 60 * ms);
    var now = t0 + 130 * ms;
    while (now < t0 + 600 * ms) : (now += 20 * ms) {
        try testing.expectEqualStrings("    cde", try r.row(0, now, &buf));
        try testing.expectEqual(@as(u16, 7), r.frame(now).overlay.?.cursor.?.x);
    }

    // It arrives: nothing was taken back, and the next key draws at once.
    r.s.nextSlice("cde");
    try testing.expectEqualStrings("", try r.row(0, t0 + 600 * ms, &buf));
    _ = r.note("f", t0 + 610 * ms);
    try testing.expectEqualStrings("       f", try r.row(0, t0 + 611 * ms, &buf));
}

test "predict a stalled echo keeps a typed command in place past Enter" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    var buf: [10]u8 = undefined;
    r.typeAfter("$ ", "ab");

    const t0: u64 = TestRig.settled_ns + ms;
    _ = r.note("c", t0);
    _ = r.note("\r", t0 + 60 * ms);
    var now = t0 + 100 * ms;
    while (now < t0 + 600 * ms) : (now += 20 * ms) {
        try testing.expectEqualStrings("    c", try r.row(0, now, &buf));
        try testing.expectEqual(@as(u16, 5), r.frame(now).overlay.?.cursor.?.x);
    }

    r.s.nextSlice("c\r\n$ ");
    try testing.expect(r.frame(t0 + 600 * ms).overlay == null);
    try testing.expect(!r.e.active());
}

test "predict a drawn prediction never echoed is taken back when the hold runs out" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    r.typeAfter("$ ", "ab");

    // Only wake when the engine asks to.
    const t0: u64 = TestRig.settled_ns + ms;
    _ = r.note("c", t0);
    var now = t0 + ms;
    var last = now;
    while (r.e.active()) {
        const f = r.frame(now);
        if (now < t0 + stall_hold_ns) try testing.expect(f.overlay != null);
        last = now;
        now = f.next_deadline_ns orelse break;
    }
    try testing.expectEqual(t0 + stall_hold_ns, last);
    try testing.expect(r.frame(last).overlay == null);
}

test "predict a link with a one second round trip rides out a lost packet" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    var buf: [10]u8 = undefined;
    r.typeAfter("$ ", "a");
    r.e.srtt_ns = 1000 * ms;
    r.e.rttvar_ns = 300 * ms;

    // Typing goes on for five seconds with nothing coming back.
    const t0: u64 = TestRig.settled_ns + ms;
    _ = r.note("b", t0);
    var now = t0 + 100 * ms;
    while (now < t0 + 3000 * ms) : (now += 100 * ms) {
        try testing.expectEqualStrings("   b", try r.row(0, now, &buf));
    }
    _ = r.note("c", now);
    while (now < t0 + 5000 * ms) : (now += 100 * ms) {
        try testing.expectEqualStrings("   bc", try r.row(0, now, &buf));
    }

    // The first echo gets through; the rest stays put.
    r.s.nextSlice("b");
    try testing.expectEqualStrings("    c", try r.row(0, now, &buf));
    _ = r.note("d", now + ms);
    try testing.expectEqualStrings("    cd", try r.row(0, now + 2 * ms, &buf));
}

test "predict typing hidden through a stall shows with its first echo" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;

    r.s.nextSlice("$ ");
    _ = r.note("a", 0);
    _ = r.note("b", 200 * ms);
    try testing.expectEqualStrings("", try r.row(0, 4000 * ms, &buf));
    _ = r.note("c", 4001 * ms);
    r.s.nextSlice("a");
    try testing.expectEqualStrings("   bc", try r.row(0, 4100 * ms, &buf));
}

test "predict acked mode waits for the echo stream, not the receipt" {
    var r: TestRig = undefined;
    try r.init(.acked);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;
    r.typeAfter("$ ", "a");

    // The receipt is here and its echo isn't, while the rest of the screen
    // keeps changing.
    const t0: u64 = TestRig.settled_ns + ms;
    _ = r.note("b", t0);
    _ = r.e.ack(t0, 300 * ms, t0 + 300 * ms);
    r.s.nextSlice("\x1b7\x1b[3;1Hspin\x1b8");
    try testing.expectEqualStrings("   b", try r.row(0, t0 + 400 * ms, &buf));
    try testing.expectEqualStrings("   b", try r.row(0, t0 + 20_000 * ms, &buf));

    // What followed the key arrived without it: refused.
    const t1 = t0 + 20_001 * ms;
    try testing.expect(r.e.echoArrived(t0, t1));
    try testing.expectEqual(t1 + echo_slack_ns, r.frame(t1).next_deadline_ns.?);
    try testing.expectEqualStrings("   b", try r.row(0, t1 + 49 * ms, &buf));
    try testing.expectEqualStrings("", try r.row(0, t1 + 50 * ms, &buf));
    try testing.expect(!r.e.active());
}

test "predict keeps typed text when a link turns slow or fast again" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;
    r.typeAfter("$ ", "a");

    const t0: u64 = TestRig.settled_ns + ms;
    _ = r.note("b", t0);
    try testing.expectEqualStrings("   b", try r.row(0, t0 + ms, &buf));

    // Receipts take over; the first covers what was typed before them.
    r.e.setMode(.acked);
    _ = r.note("c", t0 + 100 * ms);
    try testing.expectEqualStrings("   bc", try r.row(0, t0 + 200 * ms, &buf));
    r.s.nextSlice("\x1b7\x1b[3;1Hspin\x1b8");
    _ = r.e.ack(t0 + 100 * ms, 0, t0 + 300 * ms);
    try testing.expectEqualStrings("   bc", try r.row(0, t0 + 8000 * ms, &buf));

    // Timing takes over again: nothing has changed since, so it still holds.
    r.s.nextSlice("bc");
    try testing.expectEqualStrings("", try r.row(0, t0 + 8001 * ms, &buf));
    _ = r.note("d", t0 + 8002 * ms);
    r.e.setMode(.deadline);
    try testing.expectEqualStrings("     d", try r.row(0, t0 + 8003 * ms, &buf));
    _ = r.note("e", t0 + 8100 * ms);
    try testing.expectEqualStrings("     de", try r.row(0, t0 + 8101 * ms, &buf));

    // Off still drops everything.
    r.e.setMode(.off);
    try testing.expect(!r.e.active());
}

test "predict acked mode gives up on a receipt that never comes" {
    var r: TestRig = undefined;
    try r.init(.acked);
    defer r.deinit();
    r.slowLink();
    r.typeAfter("$ ", "a");

    const t0: u64 = TestRig.settled_ns + ms;
    _ = r.note("b", t0);
    var now = t0;
    while (r.e.active()) {
        const f = r.frame(now);
        if (now < t0 + word_hold_ns) try testing.expect(f.overlay != null);
        now = f.next_deadline_ns orelse break;
    }
    try testing.expect(!r.e.active());
    try testing.expectEqual(t0 + word_hold_ns, now);
}

test "predict acked mode gives up on an echo it never hears about" {
    var r: TestRig = undefined;
    try r.init(.acked);
    defer r.deinit();
    r.slowLink();
    r.typeAfter("$ ", "a");

    const t0: u64 = TestRig.settled_ns + ms;
    _ = r.note("b", t0);
    const t1 = t0 + 300 * ms;
    _ = r.e.ack(t0, 300 * ms, t1);

    // Only wake when the engine asks to: nothing else is coming.
    var now = t1;
    while (r.e.active()) {
        const f = r.frame(now);
        if (now < t1 + word_hold_ns) try testing.expect(f.overlay != null);
        now = f.next_deadline_ns orelse break;
    }
    try testing.expect(!r.e.active());
    try testing.expectEqual(t1 + word_hold_ns, now);
}

test "predict acked mode takes a receipt's word for text written over" {
    var r: TestRig = undefined;
    try r.init(.acked);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;
    r.typeAfter("$ ", "a");

    const t0: u64 = TestRig.settled_ns + ms;
    _ = r.note("b", t0);
    r.s.nextSlice("x");
    _ = r.e.ack(t0, 300 * ms, t0 + 300 * ms);
    try testing.expectEqualStrings("   b", try r.row(0, t0 + 349 * ms, &buf));
    try testing.expectEqualStrings("", try r.row(0, t0 + 350 * ms, &buf));
}

test "predict acked mode drops a line that scrolled away on its receipt" {
    var r: TestRig = undefined;
    try r.init(.acked);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;
    r.typeAfter("\r\n\n$ ", "a");

    // The echo, the output and the next prompt land together: the row the
    // text was on now holds a prompt with blanks after it.
    const t0: u64 = TestRig.settled_ns + ms;
    _ = r.note("b", t0);
    _ = r.note("\r", t0 + ms);
    r.s.nextSlice("b\r\nout\r\n$ ");
    _ = r.e.ack(t0 + ms, 300 * ms, t0 + 300 * ms);
    try testing.expectEqualStrings("", try r.row(2, t0 + 351 * ms, &buf));
}

test "predict echo-off input held through a stall never draws" {
    for ([_]Mode{ .deadline, .acked }) |mode| {
        var r: TestRig = undefined;
        try r.init(mode);
        defer r.deinit();
        r.slowLink();
        r.e.setShowThreshold(ms);
        var buf: [10]u8 = undefined;

        // On the last row the answer scrolls up into the prompt's row and
        // happens to put the first letter where the password began.
        r.s.nextSlice("\r\n\npw: ");
        _ = r.note("hunt", 0);
        _ = r.note("\r", 10 * ms);
        // The receipt leaves the server ahead of the program's answer.
        _ = r.e.ack(10 * ms, 300 * ms, 1000 * ms);
        try testing.expectEqualStrings("", try r.row(2, 6000 * ms, &buf));
        r.s.nextSlice("\r\nyes hi");
        var now: u64 = 6010 * ms;
        while (now < 8000 * ms) : (now += 50 * ms) {
            try testing.expectEqualStrings("", try r.row(2, now, &buf));
        }
    }
}

test "predict text written over a drawn prediction counts at the deadline" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    var buf: [10]u8 = undefined;
    r.typeAfter("$ ", "ab");

    const t0: u64 = TestRig.settled_ns + ms;
    _ = r.note("c", t0);
    r.s.nextSlice("x");
    try testing.expectEqualStrings("    c", try r.row(0, t0 + 20 * ms, &buf));
    try testing.expectEqualStrings("", try r.row(0, t0 + 200 * ms, &buf));
    try testing.expect(!r.e.active());
}

test "predict a command that scrolled away is not held on the new prompt" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    r.typeAfter("\x1b[3;1H$ ", "ab");

    // On the last row, "c" and Enter go out before either echoes. Their
    // echo, the output and the next prompt then arrive together: the row
    // "c" was predicted on is the new prompt, blank where "c" would be.
    const t0: u64 = TestRig.settled_ns + ms;
    _ = r.note("c", t0);
    _ = r.note("\r", t0 + 30 * ms);
    r.s.nextSlice("c\r\nout\r\n$ ");
    _ = r.frame(t0 + 40 * ms);
    try testing.expect(r.frame(t0 + 200 * ms).overlay == null);
    try testing.expect(!r.e.active());
}

test "predict a stalled echo keeps the cursor past a typed space" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    r.typeAfter("$ ", "ab");

    // A space reads the same before and after: only the cursor shows it.
    const t0: u64 = TestRig.settled_ns + ms;
    _ = r.note(" ", t0);
    var now = t0 + 20 * ms;
    while (now < t0 + 600 * ms) : (now += 20 * ms) {
        try testing.expectEqual(@as(u16, 5), r.frame(now).overlay.?.cursor.?.x);
    }
    r.s.nextSlice(" ");
    try testing.expect(r.frame(t0 + 600 * ms).overlay == null);
    try testing.expect(!r.e.active());
}

test "predict an echoed space is not held" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    r.typeAfter("$ ", "ab");

    const t0: u64 = TestRig.settled_ns + ms;
    _ = r.note("c ", t0);
    r.s.nextSlice("c ");
    _ = r.frame(t0 + 5 * ms);
    _ = r.frame(t0 + 200 * ms);
    try testing.expect(!r.e.active());
    try testing.expectEqual(@as(u32, 0), r.e.glitch_trigger);

    // Alone and from idle, too.
    const t1 = t0 + 1000 * ms;
    _ = r.note(" ", t1);
    r.s.nextSlice(" ");
    _ = r.frame(t1 + 5 * ms);
    _ = r.frame(t1 + 200 * ms);
    try testing.expect(!r.e.active());
    try testing.expectEqual(@as(u32, 0), r.e.glitch_trigger);
}

test "predict a stalled echo that arrives in pieces keeps the rest in place" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    var buf: [10]u8 = undefined;
    r.typeAfter("$ ", "ab");

    // "c" comes late and alone; "de" are still held behind it.
    const t0: u64 = TestRig.settled_ns + ms;
    for ("cde", 0..) |ch, i| _ = r.note(&.{ch}, t0 + i * 60 * ms);
    try testing.expectEqualStrings("    cde", try r.row(0, t0 + 400 * ms, &buf));
    r.s.nextSlice("c");
    try testing.expectEqualStrings("     de", try r.row(0, t0 + 401 * ms, &buf));
    try testing.expectEqualStrings("     de", try r.row(0, t0 + 500 * ms, &buf));
    r.s.nextSlice("de");
    try testing.expectEqualStrings("", try r.row(0, t0 + 501 * ms, &buf));
}

test "predict a stalled space keeps the cursor after the key before it echoes" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    var buf: [10]u8 = undefined;
    r.typeAfter("$ ", "ab");

    // "c" and a space go out; only "c" comes back.
    const t0: u64 = TestRig.settled_ns + ms;
    _ = r.note("c", t0);
    _ = r.note(" ", t0 + 30 * ms);
    try testing.expectEqualStrings("    c", try r.row(0, t0 + 290 * ms, &buf));
    r.s.nextSlice("c");
    var now = t0 + 300 * ms;
    while (now < t0 + 600 * ms) : (now += 20 * ms) {
        try testing.expectEqual(@as(u16, 6), r.frame(now).overlay.?.cursor.?.x);
    }
    r.s.nextSlice(" ");
    try testing.expect(r.frame(t0 + 600 * ms).overlay == null);
    try testing.expect(!r.e.active());
}

test "predict a stalled delete stays deleted after the one before it echoes" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    var buf: [10]u8 = undefined;
    r.typeAfter("$ ", "abc");

    // Two deletes go out; the server's first erase comes back alone.
    const t0: u64 = TestRig.settled_ns + ms;
    _ = r.note("\x7f", t0);
    _ = r.note("\x7f", t0 + 30 * ms);
    try testing.expectEqualStrings("   ..", try r.row(0, t0 + 290 * ms, &buf));
    r.s.nextSlice("\x08 \x08");
    var now = t0 + 300 * ms;
    while (now < t0 + 600 * ms) : (now += 20 * ms) {
        try testing.expectEqualStrings("   .", try r.row(0, now, &buf));
        try testing.expectEqual(@as(u16, 3), r.frame(now).overlay.?.cursor.?.x);
    }
    r.s.nextSlice("\x08 \x08");
    try testing.expect(r.frame(t0 + 600 * ms).overlay == null);
    try testing.expect(!r.e.active());
}

test "predict a later key matching by chance over a redraw holds nothing" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    r.typeAfter("$ ", "ab");

    // "x" and "y" go out. A redraw leaves x's cell blank, happens to put a
    // "y" where y was predicted, and parks the cursor on another row.
    const t0: u64 = TestRig.settled_ns + ms;
    _ = r.note("x", t0);
    _ = r.note("y", t0 + 30 * ms);
    r.s.nextSlice("\x1b[1;6Hy\x1b[2;1H");
    _ = r.frame(t0 + 40 * ms);
    try testing.expect(r.frame(t0 + 250 * ms).overlay == null);
    try testing.expect(!r.e.active());
}

test "predict keys noted together keep their typing order over a redraw" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    var buf: [10]u8 = undefined;
    r.typeAfter("$ ", "ab");

    // "xy" in one call; only a chance "y" shows, with the cursor elsewhere.
    const t0: u64 = TestRig.settled_ns + ms;
    _ = r.note("xy", t0);
    r.s.nextSlice("\x1b[1;6Hy\x1b[2;1H");
    _ = r.frame(t0 + 40 * ms);
    try testing.expect(r.frame(t0 + 250 * ms).overlay == null);
    try testing.expect(!r.e.active());

    // The first of two showing alone is its echo: the second stays.
    r.s.nextSlice("\x1b[2J\x1b[H$ ");
    const t1 = t0 + 3000 * ms;
    _ = r.note("p", t1);
    r.s.nextSlice("p");
    _ = r.frame(t1 + 5 * ms);
    const t2 = t1 + 1000 * ms;
    _ = r.note("xy", t2);
    r.s.nextSlice("x");
    try testing.expectEqualStrings("    y", try r.row(0, t2 + 300 * ms, &buf));
}

test "predict the echo that confirms an epoch also holds what follows it" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    var buf: [10]u8 = undefined;
    r.typeAfter("$ ", "ab");

    // A new line is a new epoch: "abc" stays hidden until "a" echoes.
    const t0: u64 = TestRig.settled_ns + ms;
    _ = r.note("\r", t0);
    r.s.nextSlice("\r\n$ ");
    _ = r.frame(t0 + 5 * ms);
    const t1 = t0 + 1000 * ms;
    _ = r.frame(t1 - ms);
    for ("abc", 0..) |ch, i| _ = r.note(&.{ch}, t1 + i * 30 * ms);
    try testing.expectEqualStrings("", try r.row(1, t1 + 90 * ms, &buf));
    r.s.nextSlice("a");

    // Then the echo stalls.
    var now = t1 + 100 * ms;
    while (now < t1 + 600 * ms) : (now += 20 * ms) {
        try testing.expectEqualStrings("   bc", try r.row(1, now, &buf));
    }
    r.s.nextSlice("bc");
    try testing.expectEqualStrings("", try r.row(1, t1 + 600 * ms, &buf));
}

test "predict a stalled key stays after the space before it echoes" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    var buf: [10]u8 = undefined;
    r.typeAfter("$ ", "ab");

    // A space and "x" go out; only the space comes back, moving the cursor.
    const t0: u64 = TestRig.settled_ns + ms;
    _ = r.note(" ", t0);
    _ = r.note("x", t0 + 30 * ms);
    r.s.nextSlice(" ");
    var now = t0 + 100 * ms;
    while (now < t0 + 600 * ms) : (now += 20 * ms) {
        try testing.expectEqualStrings("     x", try r.row(0, now, &buf));
        try testing.expectEqual(@as(u16, 6), r.frame(now).overlay.?.cursor.?.x);
    }
    r.s.nextSlice("x");
    try testing.expect(r.frame(t0 + 600 * ms).overlay == null);
    try testing.expect(!r.e.active());
}

test "predict a cursor typing cannot explain holds nothing" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    r.typeAfter("$ ", "ab");

    // "x" echoes, but the cursor goes to another row with "y" outstanding.
    const t0: u64 = TestRig.settled_ns + ms;
    _ = r.note("x", t0);
    _ = r.note("y", t0 + 30 * ms);
    r.s.nextSlice("x\x1b[2;1H");
    _ = r.frame(t0 + 40 * ms);
    try testing.expect(r.frame(t0 + 250 * ms).overlay == null);
    try testing.expect(!r.e.active());
    try testing.expect(r.e.settled == null);

    // The cursor moves a column with neither letter echoed.
    r.s.nextSlice("\x1b[2J\x1b[H$ ");
    const t1 = t0 + 3000 * ms;
    _ = r.note("p", t1);
    r.s.nextSlice("p");
    _ = r.frame(t1 + 5 * ms);
    const t2 = t1 + 1000 * ms;
    _ = r.note("x", t2);
    _ = r.note("y", t2 + 30 * ms);
    r.s.nextSlice("\x1b[C");
    _ = r.frame(t2 + 40 * ms);
    try testing.expect(r.frame(t2 + 250 * ms).overlay == null);
    try testing.expect(!r.e.active());
}

test "predict an erase that landed is not counted as an echo again" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    var buf: [10]u8 = undefined;
    r.typeAfter("$ ", "abc");

    // Two deletes; the first erase lands after its time and is held as the
    // baseline for the second.
    const t0: u64 = TestRig.settled_ns + ms;
    _ = r.note("\x7f", t0);
    _ = r.note("\x7f", t0 + 30 * ms);
    _ = r.frame(t0 + 290 * ms);
    r.s.nextSlice("\x08 \x08");
    try testing.expectEqualStrings("   .", try r.row(0, t0 + 300 * ms, &buf));
    try testing.expect(!r.e.rows.items[0].cells[4].active);

    // A later redraw is not the second erase.
    r.s.nextSlice("\x1b[3;1Hstat\x1b[1;5H");
    try testing.expectEqualStrings("", try r.row(0, t0 + 320 * ms, &buf));
    try testing.expect(!r.e.active());
}

test "predict a stalled word stays after the word before it echoes" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    var buf: [10]u8 = undefined;
    r.typeAfter("$ ", "ab");

    // "c d" goes out; only "c" comes back, leaving the cursor before the
    // space, not at "d".
    const t0: u64 = TestRig.settled_ns + ms;
    for ("c d", 0..) |ch, i| _ = r.note(&.{ch}, t0 + i * 30 * ms);
    r.s.nextSlice("c");
    var now = t0 + 100 * ms;
    while (now < t0 + 600 * ms) : (now += 20 * ms) {
        try testing.expectEqualStrings("      d", try r.row(0, now, &buf));
        try testing.expectEqual(@as(u16, 7), r.frame(now).overlay.?.cursor.?.x);
    }
    r.s.nextSlice(" d");
    try testing.expect(r.frame(t0 + 600 * ms).overlay == null);
    try testing.expect(!r.e.active());
}

test "predict a trailing space does not hold the cursor on a line left behind" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    r.typeAfter("$ ", "ab");

    // "x" and a space go out; the application echoes "x" and moves on.
    const t0: u64 = TestRig.settled_ns + ms;
    _ = r.note("x", t0);
    _ = r.note(" ", t0 + 30 * ms);
    r.s.nextSlice("x\r\n");
    _ = r.frame(t0 + 40 * ms);
    try testing.expect(r.frame(t0 + 250 * ms).overlay == null);
    try testing.expect(!r.e.active());
}

test "predict a silent key explains the cursor only after what has echoed" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    r.typeAfter("$ ", "ab");

    // " xy" goes out. A redraw puts an "x" where x was predicted but leaves
    // the cursor before the space: the two can't both be echoes.
    const t0: u64 = TestRig.settled_ns + ms;
    for (" xy", 0..) |ch, i| _ = r.note(&.{ch}, t0 + i * 30 * ms);
    r.s.nextSlice("\x1b[1;6Hx\x1b[1;5H");
    _ = r.frame(t0 + 70 * ms);
    try testing.expect(r.frame(t0 + 300 * ms).overlay == null);
    try testing.expect(!r.e.active());
}

test "predict typing mid synchronized output is held against the finished frame" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    var buf: [10]u8 = undefined;

    r.s.nextSlice("$ ");
    _ = r.note("a", 0);
    r.s.nextSlice("a");
    _ = try r.row(0, 20 * ms, &buf);
    _ = try r.row(0, 300 * ms, &buf);
    try testing.expect(!r.e.active());

    // The application clears the row inside a synchronized update, "b" is
    // typed, and the row is back before the frame is published.
    r.s.nextSlice("\x1b[?2026h\x1b[1;1H\x1b[2K");
    const t0: u64 = 310 * ms;
    _ = r.note("b", t0);
    r.s.nextSlice("$ a\x1b[?2026l");

    // The echo stalls: the screen shown never changed.
    var now = t0 + 5 * ms;
    while (now < t0 + 600 * ms) : (now += 20 * ms) {
        try testing.expectEqualStrings("   b", try r.row(0, now, &buf));
    }
    r.s.nextSlice("b");
    try testing.expectEqualStrings("", try r.row(0, t0 + 600 * ms, &buf));
}

test "predict a space and a delete are not replayed by their echoes" {
    var r: TestRig = undefined;
    try r.init(.acked);
    defer r.deinit();
    r.slowLink();
    r.typeAfter("$ ", "ab");

    // Typed back to back: the cursor ends where the real one already is.
    const t0: u64 = TestRig.settled_ns + ms;
    _ = r.note(" ", t0);
    _ = r.note("\x7f", t0 + 80 * ms);
    try testing.expect(r.frame(t0 + 90 * ms).overlay == null);

    // The space echoes: the real cursor steps right, the one shown stays.
    _ = r.e.ack(t0, 0, t0 + 170 * ms);
    r.s.nextSlice(" ");
    try testing.expectEqual(@as(u16, 4), r.frame(t0 + 175 * ms).overlay.?.cursor.?.x);

    // The delete echoes: the real cursor is back.
    _ = r.e.ack(t0 + 80 * ms, 0, t0 + 250 * ms);
    r.s.nextSlice("\x08 \x08");
    try testing.expect(r.frame(t0 + 255 * ms).overlay == null);
    _ = r.frame(t0 + 400 * ms);
    try testing.expect(!r.e.active());
}

test "predict keys that cancel out are not replayed by their echoes" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;
    r.typeAfter("$ ", "ab");

    // A letter and a delete: its echo stays covered, the cursor stays put.
    const t0: u64 = TestRig.settled_ns + ms;
    _ = r.note("x", t0);
    _ = r.note("\x7f", t0 + 80 * ms);
    try testing.expect(r.frame(t0 + 90 * ms).overlay == null);
    r.s.nextSlice("x");
    try testing.expectEqualStrings("    .", try r.row(0, t0 + 300 * ms, &buf));
    try testing.expectEqual(@as(u16, 4), r.frame(t0 + 300 * ms).overlay.?.cursor.?.x);
    r.s.nextSlice("\x08 \x08");
    try testing.expect(r.frame(t0 + 380 * ms).overlay == null);
    _ = r.frame(t0 + 2000 * ms);
    try testing.expect(!r.e.active());

    // Left then right.
    const t1 = t0 + 3000 * ms;
    _ = r.note("\x1b[D", t1);
    _ = r.note("\x1b[C", t1 + 80 * ms);
    try testing.expect(r.frame(t1 + 90 * ms).overlay == null);
    r.s.nextSlice("\x08");
    try testing.expectEqual(@as(u16, 4), r.frame(t1 + 300 * ms).overlay.?.cursor.?.x);
    r.s.nextSlice("\x1b[C");
    try testing.expect(r.frame(t1 + 380 * ms).overlay == null);
}

test "predict a correction typed after a word is not replayed by its echoes" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    var buf: [10]u8 = undefined;
    r.typeAfter("$ ", "ab");

    // "cd" and a delete go out before anything echoes. The echo of "c"
    // puts the real cursor where the delete will leave it.
    const t0: u64 = TestRig.settled_ns + ms;
    _ = r.note("c", t0);
    _ = r.note("d", t0 + 40 * ms);
    _ = r.note("\x7f", t0 + 80 * ms);
    try testing.expectEqualStrings("    c", try r.row(0, t0 + 90 * ms, &buf));
    r.s.nextSlice("c");
    try testing.expectEqualStrings("", try r.row(0, t0 + 300 * ms, &buf));

    // "d" echoes: it stays covered and the cursor stays put.
    r.s.nextSlice("d");
    try testing.expectEqualStrings("     .", try r.row(0, t0 + 340 * ms, &buf));
    try testing.expectEqual(@as(u16, 5), r.frame(t0 + 340 * ms).overlay.?.cursor.?.x);
    r.s.nextSlice("\x08 \x08");
    try testing.expect(r.frame(t0 + 380 * ms).overlay == null);
}

test "predict a replaced character that echoed releases the cursor" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.slowLink();
    r.typeAfter("$ ", "abc");

    // Delete, then "d": the cursor ends where the real one already is.
    const t0: u64 = TestRig.settled_ns + ms;
    _ = r.note("\x7f", t0);
    _ = r.note("d", t0 + 40 * ms);
    _ = r.frame(t0 + 50 * ms);

    // Both echoes arrive together: "d" showing proves the edit is in.
    r.s.nextSlice("\x08 \x08d");
    try testing.expect(r.frame(t0 + 300 * ms).overlay == null);

    // Output that moves the cursor before the deadline is not overridden.
    r.s.nextSlice("\x1b[2;1H");
    try testing.expect(r.frame(t0 + 320 * ms).overlay == null);
}

test "predict a synchronized repaint that moves the cursor away is no baseline" {
    var r: TestRig = undefined;
    try r.init(.deadline);
    defer r.deinit();
    r.e.setShowThreshold(ms);
    var buf: [10]u8 = undefined;

    r.s.nextSlice("$ ");
    _ = r.note("a", 0);
    r.s.nextSlice("a");
    _ = try r.row(0, 20 * ms, &buf);
    _ = try r.row(0, 300 * ms, &buf);
    try testing.expect(!r.e.active());

    // "b" is typed inside a synchronized update that ends with the cursor
    // on another row.
    r.s.nextSlice("\x1b[?2026h");
    const t0: u64 = 310 * ms;
    _ = r.note("b", t0);
    r.s.nextSlice("\x1b[2;1H\x1b[?2026l");
    _ = r.frame(t0 + 5 * ms);
    try testing.expect(r.frame(t0 + 250 * ms).overlay == null);
    try testing.expect(!r.e.active());
}
