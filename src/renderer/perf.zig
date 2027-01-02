//! ROOTSHELL-PERF: renderer counters and debug switches, read by the render
//! bench in rootshell (scripts/render-bench). Counters only ever go up.
const std = @import("std");

const Counter = std.atomic.Value(u64);

/// Per-renderer counters. Written from the render thread, the app thread
/// (sync draws) and the GPU completion queue; read from any thread.
pub const Counters = struct {
    /// Frame updates that rebuilt the GPU cells.
    updates: Counter = .init(0),
    /// Draw requests that reached the renderer while visible.
    draws: Counter = .init(0),
    /// Frames committed to the GPU, and of those the ones drawn as
    /// dirty-row strips instead of the whole target.
    frames: Counter = .init(0),
    frames_partial: Counter = .init(0),
    /// Draw requests dropped because no pixel would have changed.
    frames_skipped: Counter = .init(0),
    /// Committed standalone cursor passes, excluding verification draws.
    cursor_fetch_passes: Counter = .init(0),
    cursor_texture_passes: Counter = .init(0),
    /// Grid rows and target pixels covered by the committed frames.
    rows_drawn: Counter = .init(0),
    pixels_drawn: Counter = .init(0),
    /// GPU execution time of completed frames.
    gpu_ns: Counter = .init(0),
    /// Output wakes folded into a later frame update.
    wakes_coalesced: Counter = .init(0),
    /// Frames checked against a full redraw, and how many differed.
    verify_frames: Counter = .init(0),
    verify_mismatches: Counter = .init(0),
    /// The latest mismatch: its first differing pixel and how many pixel
    /// rows differ.
    verify_bad_x: Counter = .init(0),
    verify_bad_y: Counter = .init(0),
    verify_bad_rows: Counter = .init(0),

    pub inline fn add(counter: *Counter, n: u64) void {
        _ = counter.fetchAdd(n, .monotonic);
    }

    pub fn snapshot(self: *const Counters) Snapshot {
        return .{
            .updates = self.updates.load(.monotonic),
            .draws = self.draws.load(.monotonic),
            .frames = self.frames.load(.monotonic),
            .frames_partial = self.frames_partial.load(.monotonic),
            .frames_skipped = self.frames_skipped.load(.monotonic),
            .rows_drawn = self.rows_drawn.load(.monotonic),
            .pixels_drawn = self.pixels_drawn.load(.monotonic),
            .gpu_ns = self.gpu_ns.load(.monotonic),
            .wakes_coalesced = self.wakes_coalesced.load(.monotonic),
            .verify_frames = self.verify_frames.load(.monotonic),
            .verify_mismatches = self.verify_mismatches.load(.monotonic),
            .verify_bad_x = self.verify_bad_x.load(.monotonic),
            .verify_bad_y = self.verify_bad_y.load(.monotonic),
            .verify_bad_rows = self.verify_bad_rows.load(.monotonic),
        };
    }
};

/// C ABI: `ghostty_render_stats_s`.
pub const Snapshot = extern struct {
    updates: u64 = 0,
    draws: u64 = 0,
    frames: u64 = 0,
    frames_partial: u64 = 0,
    frames_skipped: u64 = 0,
    rows_drawn: u64 = 0,
    pixels_drawn: u64 = 0,
    gpu_ns: u64 = 0,
    link_ticks: u64 = 0,
    link_starts: u64 = 0,
    wakes_coalesced: u64 = 0,
    verify_frames: u64 = 0,
    verify_mismatches: u64 = 0,
    verify_bad_x: u64 = 0,
    verify_bad_y: u64 = 0,
    verify_bad_rows: u64 = 0,
};

/// Process-wide switches (`ghostty_render_debug_set_flags`). All off by
/// default; each bit turns one optimization off or a check on, so the bench
/// can compare them inside one build.
pub const Flags = packed struct(u32) {
    /// Redraw on every frame update, even when nothing changed.
    no_damage_skip: bool = false,
    /// Always redraw the whole target.
    no_partial: bool = false,
    /// Start the display link on any two frames within the burst window.
    legacy_link: bool = false,
    /// Draw on every output wake.
    no_coalesce: bool = false,
    /// Compare every frame against a full redraw of the same state.
    verify: bool = false,
    /// Skip the per-row comparison entirely; every update is full damage.
    no_tracking: bool = false,
    _padding: u26 = 0,
};

var flags_raw: std.atomic.Value(u32) = .init(0);

pub fn setFlags(raw: u32) void {
    flags_raw.store(raw, .monotonic);
}

pub inline fn flags() Flags {
    return @bitCast(flags_raw.load(.monotonic));
}
