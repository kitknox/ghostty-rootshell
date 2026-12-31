//! ROOTSHELL (id=embedded-snapshot-restore): put a terminal decoded from a
//! binary snapshot into a live surface, then its history as it arrives.
//!
//! An embedder that is sent a terminal in upstream's snapshot format (a
//! multiplexer server) shows it this way: no bytes are replayed through the
//! parser, so the surface holds exactly what the sender had, images
//! included, as soon as the renderable part is in.
//!
//! Kept out of `Surface.zig` so the fork's footprint there stays small. It
//! reaches into the surface and its termio the way a method would.
const std = @import("std");
const global = @import("global.zig");
const apprt = @import("apprt.zig");
const terminal = @import("terminal/main.zig");
const termio = @import("termio.zig");
const Surface = @import("Surface.zig");

const Feeder = terminal.SnapshotFeeder;

const log = std.log.scoped(.surface_snapshot);

pub const ApplyResult = enum(c_int) {
    /// The surface shows the snapshot's terminal.
    applied = 0,

    /// Nothing changed: the surface's grid is not the snapshot's. History
    /// pages only fit a terminal of the snapshot's width, so the embedder
    /// resizes the surface first. Forced, the snapshot is resized to the
    /// surface instead and history of another width is left out.
    grid = 1,

    /// Nothing changed, and this surface never can take it.
    refused = 2,
};

/// Whether the surface's own terminal is the one it draws, with no tmux
/// control client parsing into it. Caller holds the renderer and tmux
/// mutexes.
fn eligibleLocked(self: *Surface) bool {
    if (self.io.backend == .tmux) return false;
    if (self.renderer_state.terminal != &self.io.terminal) return false;
    if (comptime termio.StreamHandler.tmux_enabled) {
        if (self.io.terminal_stream.handler.tmuxControlHooked()) return false;
    }
    return true;
}

fn lock(self: *Surface) void {
    // Lock order: renderer_state.mutex -> tmux_mutex.
    self.renderer_state.mutex.lockUncancelable(global.io());
    if (comptime termio.StreamHandler.tmux_enabled) {
        self.io.tmux_mutex.lockUncancelable(global.io());
    }
}

fn unlock(self: *Surface) void {
    if (comptime termio.StreamHandler.tmux_enabled) {
        self.io.tmux_mutex.unlock(global.io());
    }
    self.renderer_state.mutex.unlock(global.io());
}

/// Replace the surface's terminal with the one `feeder` decoded at READY
/// and bring its parser to where the snapshot's was.
///
/// What is local stays local: colors, cursor defaults, scrollback and image
/// limits, focus and visibility. Call from the thread that makes the
/// surface's other calls.
pub fn apply(self: *Surface, feeder: *Feeder, force: bool) ApplyResult {
    if (feeder.phase != .ready) return .refused;
    if (self.io.backend == .tmux) return .refused;

    // The search thread holds pins into the terminal about to be freed.
    // Stopping it joins the thread, which takes the renderer mutex.
    if (self.search) |*s| {
        s.deinit();
        self.search = null;
        _ = self.rt_app.performAction(.{ .surface = self }, .end_search, {}) catch |err| {
            log.warn("error ending search for a snapshot err={}", .{err});
        };
    }

    // An empty title or directory is published too: it takes the place of
    // the old terminal's, the way the live handlers reset one.
    var title: [256]u8 = @splat(0);
    var pwd: apprt.surface.Message.WriteReq = .{ .stable = "" };
    var mouse_shape: terminal.MouseShape = .default;
    var termio_messaged = false;
    {
        lock(self);
        defer unlock(self);
        if (!eligibleLocked(self)) return .refused;

        const io = &self.io;
        const incoming = &feeder.result().?.terminal.?;
        if (!force and (incoming.cols != io.terminal.cols or incoming.rows != io.terminal.rows)) {
            return .grid;
        }

        var next = feeder.takeTerminal();
        const old = &io.terminal;

        next.flags.visible = old.flags.visible;
        next.flags.focused = old.flags.focused;

        // Cell pixels come from the old terminal, which this mutex guards;
        // `io.size` is written without it.
        const cell_width: u32 = if (old.cols > 0) old.width_px / old.cols else 0;
        const cell_height: u32 = if (old.rows > 0) old.height_px / old.rows else 0;
        if (next.cols != old.cols or next.rows != old.rows) {
            // Forced onto a surface of another grid. The surface, its
            // renderer and the embedder all hold that grid and nothing will
            // resize again, so the snapshot is what gives way. If it can't,
            // the surface keeps the terminal it has.
            next.resize(io.alloc, .{
                .cols = old.cols,
                .rows = old.rows,
                .cell_size_px = .{ .width = cell_width, .height = cell_height },
            }) catch |err| {
                log.warn("error resizing a snapshot to its surface err={}", .{err});
                next.deinit(io.alloc);
                feeder.discard();
                return .refused;
            };
        }
        next.width_px = next.cols * cell_width;
        next.height_px = next.rows * cell_height;

        // Nothing fails from here on. The gesture tracks a pin in the
        // terminal being replaced.
        self.mouse.selection_gesture.reset(old);

        // A snapshot cut inside a synchronized update would hold drawing
        // back with no timer running to let it go.
        next.modes.set(.synchronized_output, false);

        // Defaults only: what the program chose for itself is kept.
        next.setDefaultCursorStyle(io.config.cursor_style);
        next.setDefaultCursorBlink(io.config.cursor_blink);

        // The sender's limits must not decide this device's memory.
        if (old.screens.get(.primary)) |primary| {
            const limits = primary.pages.limits;
            const unlimited = std.math.maxInt(usize);
            next.setScrollbackMaxBytes(if (primary.no_scrollback)
                0
            else if (limits.bytes.explicit == unlimited)
                null
            else
                limits.bytes.explicit);
            next.setScrollbackMaxLines(if (limits.lines.explicit == unlimited)
                null
            else
                limits.lines.explicit);
        }

        next.colors.palette.changeDefault(io.alloc, io.config.palette) catch |err| {
            log.warn("error setting the palette of a snapshot err={}", .{err});
            next.colors.palette.resetDefault(io.alloc);
        };
        next.colors.background.default = io.config.background.toTerminalRGB();
        next.colors.foreground.default = io.config.foreground.toTerminalRGB();
        next.colors.cursor.default = cursor: {
            const color = io.config.cursor_color orelse break :cursor null;
            break :cursor color.toTerminalRGB() orelse break :cursor null;
        };
        // The limit the snapshot was decoded within, when its restore was
        // made for this surface.
        next.setKittyGraphicsSizeLimit(io.alloc, io.config.image_storage_limit);
        next.setKittyGraphicsLoadingLimits(io.imageLoadingLimits()); // ROOTSHELL (id=image-file-media)

        // Everything the renderer keeps from the old terminal is stale.
        next.flags.dirty.palette = true;
        next.flags.dirty.clear = true;
        next.flags.dirty.preedit = true;
        next.screens.active.dirty.selection = true;

        var freed = io.terminal;
        io.terminal = next;
        freed.deinit(io.alloc);

        // Parser and handler back to ground, as a full reset leaves them.
        const stream = &io.terminal_stream;
        const osc_alloc = stream.parser.osc_parser.alloc;
        const osc_unknown_max = stream.parser.osc_parser.unknown_max_bytes;
        stream.parser.deinit();
        stream.parser = .init();
        stream.parser.osc_parser.alloc = osc_alloc;
        stream.parser.osc_parser.unknown_max_bytes = osc_unknown_max;
        stream.utf8decoder = .{};
        const h = &stream.handler;
        h.apc.deinit();
        h.apc = .{};
        h.dcs.deinit();
        h.dcs = .{};
        h.kitty_clipboard_grants.deinit(io.alloc);
        h.kitty_clipboard_grants = .{};

        // Then to where the sender's parser was. These bytes are an
        // unfinished sequence, so they draw nothing and answer nothing.
        const continuation = feeder.continuation();
        if (continuation.len > 0) {
            // The flags the read thread sets for an unhooked parse: a send
            // never lets go of the renderer mutex while the tmux one is held.
            if (comptime termio.StreamHandler.tmux_enabled) {
                h.tmux_unlocked_io = true;
                h.tmux_renderer_held = true;
                h.tmux_mutex = &io.tmux_mutex;
            }
            defer if (comptime termio.StreamHandler.tmux_enabled) {
                h.tmux_unlocked_io = false;
                h.tmux_renderer_held = false;
                h.tmux_mutex = null;
            };
            stream.nextSlice(continuation);
            if (comptime termio.StreamHandler.tmux_enabled) {
                termio_messaged = h.tmux_termio_messaged.swap(false, .monotonic);
            } else if (h.termio_messaged) {
                h.termio_messaged = false;
                termio_messaged = true;
            }
        }
        feeder.releaseResult();

        const restored_title: []const u8 = io.terminal.getTitle() orelse "";
        const restored_pwd: []const u8 = io.terminal.getPwd() orelse "";
        h.seen_title = restored_title.len > 0;
        // No title falls back to the directory, as `windowTitle` does.
        const shown = if (restored_title.len > 0) restored_title else restored_pwd;
        if (shown.len < title.len) @memcpy(title[0..shown.len], shown);
        // An empty directory is reported as well, as OSC 7 with no path is:
        // it takes the place of the old terminal's.
        if (restored_pwd.len > 0) {
            pwd = apprt.surface.Message.WriteReq.init(io.alloc, restored_pwd) catch pwd;
        }
        mouse_shape = io.terminal.mouse_shape;
    }

    if (termio_messaged) self.io.mailbox.notify();

    // Never wait here: the app thread that drains this mailbox may itself
    // be waiting for the caller's thread. What doesn't fit is only a title.
    const mailbox = self.io.surface_mailbox;
    if (mailbox.push(.{ .pwd_change = pwd }, .{ .instant = {} }) == 0) pwd.deinit();
    _ = mailbox.push(.{ .set_title = title }, .{ .instant = {} });
    _ = mailbox.push(.{ .set_mouse_shape = mouse_shape }, .{ .instant = {} });
    // A progress bar from before belongs to the old terminal.
    _ = mailbox.push(.{ .progress_report = .{ .state = .remove } }, .{ .instant = {} });

    mailbox.contentChanged();
    self.queueRender() catch {};
    return .applied;
}

/// Put what `feeder` has of the history into the surface `apply` installed
/// its terminal in. Each page and each image is its own short hold of the
/// renderer mutex, so drawing and input carry on between them.
///
/// If the surface can no longer take it, the rest of the snapshot is only
/// skipped over.
pub fn history(self: *Surface, feeder: *Feeder) Feeder.Error!void {
    var changed = false;
    while (try feeder.stepReady()) {
        const progress = progress: {
            lock(self);
            defer unlock(self);
            if (feeder.phase == .history and !eligibleLocked(self)) feeder.discard();
            break :progress try feeder.step(&self.io.terminal);
        } orelse break;
        switch (progress) {
            .page => |page| changed = changed or page.rows > 0,
            .image => |image| changed = changed or image.bytes > 0,
        }
    }
    if (changed) {
        self.io.surface_mailbox.contentChanged();
        self.queueRender() catch {};
    }
}
