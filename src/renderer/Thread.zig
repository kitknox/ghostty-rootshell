//! Represents the renderer thread logic. The renderer thread is able to
//! be woken up to render.
pub const Thread = @This();

const std = @import("std");
const builtin = @import("builtin");
const global = @import("../global.zig");
const xev = global.xev;
const crash = @import("../crash/main.zig");
const internal_os = @import("../os/main.zig");
const rendererpkg = @import("../renderer.zig");
const apprt = @import("../apprt.zig");
const configpkg = @import("../config.zig");
const terminalpkg = @import("../terminal/main.zig");
const BlockingQueue = @import("../datastruct/main.zig").BlockingQueue;

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.renderer_thread);

const CURSOR_BLINK_INTERVAL = 600;
const CURSOR_ANIM_INTERVAL = 33; // ~30fps for animated cursor blink modes
const CURSOR_ANIM_MIN_ALPHA = 0.2;

/// Whether calls to `drawFrame` must be done from the app thread.
///
/// The type used for sending messages to the IO thread. For now this is
/// hardcoded with a capacity. We can make this a comptime parameter in
/// the future if we want it configurable.
pub const Mailbox = BlockingQueue(rendererpkg.Message, 64);

/// Allocator used for some state
alloc: std.mem.Allocator,

/// The main event loop for the application. The user data of this loop
/// is always the allocator used to create the loop. This is a convenience
/// so that users of the loop always have an allocator.
loop: xev.Loop,

/// This can be used to wake up the renderer and force a render safely from
/// any thread.
wakeup: xev.Async,
wakeup_c: xev.Completion = .{},

/// This can be used to stop the renderer on the next loop iteration.
stop: xev.Async,
stop_c: xev.Completion = .{},

/// ROOTSHELL-COALESCE: terminal output wakes the renderer here instead of
/// `wakeup`. Each wake used to rebuild and draw a frame at once; these are
/// folded into one frame update per display link tick, or per short timer
/// window while the link is parked. See `outputWakeupCallback`.
output_wakeup: xev.Async,
output_wakeup_c: xev.Completion = .{},
output_h: xev.Timer,
output_c: xev.Completion = .{},
output_c_cancel: xev.Completion = .{},

/// The timer used for animations (custom shaders, Kitty graphics).
/// Normal rendering is driven by wakeup messages instead.
render_h: xev.Timer,
render_c: xev.Completion = .{},
render_c_cancel: xev.Completion = .{},

/// The kind of work the currently scheduled animation wake needs,
/// stored when the timer is armed.
animation_wake: rendererpkg.Renderer.AnimationWake.Kind = .draw,

/// This async is used to force a draw immediately. This does not
/// coalesce like the wakeup does.
draw_now: xev.Async,
draw_now_c: xev.Completion = .{},

/// The timer used for cursor blinking
cursor_h: xev.Timer,
cursor_c: xev.Completion = .{},
cursor_c_cancel: xev.Completion = .{},

/// Incremental scrollback compression scheduling.
compression: Compression = undefined,

/// The surface we're rendering to.
surface: *apprt.Surface,

/// The underlying renderer implementation.
renderer: *rendererpkg.Renderer,

/// Pointer to the shared state that is used to generate the final render.
state: *rendererpkg.State,

/// The mailbox that can be used to send this thread messages. Note
/// this is a blocking queue so if it is full you will get errors (or block).
mailbox: *Mailbox,

/// Configuration we need derived from the main config.
config: DerivedConfig,

flags: packed struct {
    /// This is true when a blinking cursor should be visible and false
    /// when it should not be visible. This is toggled on a timer by the
    /// thread automatically.
    cursor_blink_visible: bool = false,

    /// This is true when the inspector is active.
    has_inspector: bool = false,

    /// This is true when the view is visible. This is used to determine
    /// if we should be rendering or not.
    visible: bool = true,

    /// This is true when the view is focused. This defaults to true
    /// and it is up to the apprt to set the correct value.
    focused: bool = true,

    /// ROOTSHELL-COALESCE: output arrived that no frame update has
    /// picked up yet. `output_h` is armed while this is set.
    output_pending: bool = false,
} = .{},

/// Current cursor blink alpha for animated blink modes (breathing, etc.).
/// Range [0.0, 1.0]. Only meaningful when cursor_blink_mode != .normal.
cursor_blink_alpha: f64 = 1.0,

pub const DerivedConfig = struct {
    cursor_blink_mode: configpkg.CursorBlinkMode,

    scrollback_compression: bool,

    pub fn init(config: *const configpkg.Config) DerivedConfig {
        return .{
            .cursor_blink_mode = config.@"cursor-blink-mode",

            .scrollback_compression = config.@"scrollback-compression",
        };
    }
};

/// Initialize the thread. This does not START the thread. This only sets
/// up all the internal state necessary prior to starting the thread. It
/// is up to the caller to start the thread with the threadMain entrypoint.
pub fn init(
    alloc: Allocator,
    config: *const configpkg.Config,
    surface: *apprt.Surface,
    renderer_impl: *rendererpkg.Renderer,
    state: *rendererpkg.State,
    initially_visible: bool,
) !Thread {
    // Create our event loop.
    var loop = try xev.Loop.init(.{});
    errdefer loop.deinit();

    // This async handle is used to "wake up" the renderer and force a render.
    var wakeup_h = try xev.Async.init();
    errdefer wakeup_h.deinit();

    // This async handle is used to stop the loop and force the thread to end.
    var stop_h = try xev.Async.init();
    errdefer stop_h.deinit();

    // ROOTSHELL-COALESCE: terminal output wakes and their timer.
    var output_wakeup_h = try xev.Async.init();
    errdefer output_wakeup_h.deinit();
    var output_timer = try xev.Timer.init();
    errdefer output_timer.deinit();

    // The primary timer for rendering.
    var render_h = try xev.Timer.init();
    errdefer render_h.deinit();

    // Draw now async, see comments.
    var draw_now = try xev.Async.init();
    errdefer draw_now.deinit();

    // Setup a timer for blinking the cursor
    var cursor_timer = try xev.Timer.init();
    errdefer cursor_timer.deinit();

    // The mailbox for messaging this thread
    var mailbox = try Mailbox.create(alloc);
    errdefer mailbox.destroy(alloc);

    var result: Thread = .{
        .alloc = alloc,
        .config = .init(config),
        .loop = loop,
        .wakeup = wakeup_h,
        .output_wakeup = output_wakeup_h,
        .output_h = output_timer,
        .stop = stop_h,
        .render_h = render_h,
        .draw_now = draw_now,
        .cursor_h = cursor_timer,
        .surface = surface,
        .renderer = renderer_impl,
        .state = state,
        .mailbox = mailbox,
        .flags = .{ .visible = initially_visible },
    };

    // Only enable compression if we have it enabled... save some
    // minor resources.
    if (comptime terminalpkg.compression_enabled) {
        result.compression = try .init();
    }

    return result;
}

/// Clean up the thread. This is only safe to call once the thread
/// completes executing; the caller must join prior to this.
pub fn deinit(self: *Thread) void {
    self.stop.deinit();
    self.wakeup.deinit();
    self.output_wakeup.deinit();
    self.output_h.deinit();
    self.render_h.deinit();
    self.draw_now.deinit();
    self.cursor_h.deinit();
    if (comptime terminalpkg.compression_enabled)
        self.compression.deinit();
    self.loop.deinit();

    // Nothing can possibly access the mailbox anymore, destroy it.
    self.mailbox.destroy(self.alloc);
}

/// The main entrypoint for the thread.
pub fn threadMain(self: *Thread) void {
    // Call child function so we can use errors...
    self.threadMain_() catch |err| {
        // In the future, we should expose this on the thread struct.
        log.warn("error in renderer err={}", .{err});
    };
}

fn threadMain_(self: *Thread) !void {
    defer log.debug("renderer thread exited", .{});

    // Right now, on Darwin, `std.Thread.setName` can only name the current
    // thread, and we have no way to get the current thread from within it,
    // so instead we use this code to name the thread instead.
    if (builtin.target.os.tag.isDarwin()) {
        internal_os.macos.pthread_setname_np(&"renderer".*);
    }

    // Setup our crash metadata
    crash.sentry.thread_state = .{
        .type = .renderer,
        .surface = self.renderer.surface_mailbox.surface,
    };
    defer crash.sentry.thread_state = null;

    // Setup our thread QoS
    self.setQosClass();

    // Run our loop start/end callbacks if the renderer cares.
    const has_loop = @hasDecl(rendererpkg.Renderer, "loopEnter");
    if (has_loop) try self.renderer.loopEnter(self);
    defer if (has_loop) self.renderer.loopExit();

    // Run our thread start/end callbacks. This is important because some
    // renderers have to do per-thread setup. For example, OpenGL has to set
    // some thread-local state since that is how it works.
    try self.renderer.threadEnter(self.surface);
    defer self.renderer.threadExit();

    // Start the async handlers
    self.wakeup.wait(&self.loop, &self.wakeup_c, Thread, self, wakeupCallback);
    self.output_wakeup.wait(&self.loop, &self.output_wakeup_c, Thread, self, outputWakeupCallback);
    self.stop.wait(&self.loop, &self.stop_c, Thread, self, stopCallback);
    self.draw_now.wait(&self.loop, &self.draw_now_c, Thread, self, drawNowCallback);

    // Send an initial wakeup message so that we render right away.
    try self.wakeup.notify();

    // Start blinking the cursor.
    self.cursor_h.run(
        &self.loop,
        &self.cursor_c,
        cursorBlinkInterval(),
        Thread,
        self,
        cursorTimerCallback,
    );

    // Arm the animation timer in case the renderer already needs
    // animation wakes (e.g. custom shaders loaded at startup).
    self.armAnimationTimer();

    // Run
    log.debug("starting renderer thread", .{});
    defer log.debug("starting renderer thread shutdown", .{});
    _ = try self.loop.run(.until_done);
}

fn setQosClass(self: *const Thread) void {
    // Thread QoS classes are only relevant on macOS.
    if (comptime !builtin.target.os.tag.isDarwin()) return;

    const class: internal_os.macos.QosClass = class: {
        // If we aren't visible (our view is fully occluded) then we
        // always drop our rendering priority down because it's just
        // mostly wasted work.
        //
        // The renderer itself should be doing this as well (for example
        // Metal will stop our DisplayLink) but this also helps with
        // general forced updates and CPU usage i.e. a rebuild cells call.
        if (!self.flags.visible) break :class .utility;

        // If we're not focused, but we're visible, then we set a higher
        // than default priority because framerates still matter but it isn't
        // as important as when we're focused.
        if (!self.flags.focused) break :class .user_initiated;

        // We are focused and visible, we are the definition of user interactive.
        break :class .user_interactive;
    };

    if (internal_os.macos.setQosClass(class)) {
        log.debug("thread QoS class set class={}", .{class});
    } else |err| {
        log.warn("error setting QoS class err={}", .{err});
    }
}

/// Drain the mailbox.
fn drainMailbox(self: *Thread) !void {
    // There's probably a more elegant way to do this...
    //
    // This is effectively an @autoreleasepool{} block, which we need in
    // order to ensure that autoreleased objects are properly released.
    const pool = if (builtin.target.os.tag.isDarwin())
        @import("objc").AutoreleasePool.init()
    else
        void;
    defer if (builtin.target.os.tag.isDarwin()) pool.deinit();

    while (self.mailbox.pop(global.io())) |message| {
        log.debug("mailbox message={}", .{message});
        switch (message) {
            .crash => @panic("crash request, crashing intentionally"),

            // Synchronous ack for "renderer is paused, iOS may suspend".
            // Signaled after any preceding messages (notably visible=false)
            // have been processed on this thread. Documented in
            // `renderer/message.zig`. Always release our refcount on the
            // handle, even if signaling somehow becomes a no-op, so the
            // apprt-side timeout path can't leak the handle.
            .drain_to_idle => |handle| {
                handle.event.set(global.io());
                handle.release(self.alloc);
            },

            .visible => |v| {
                // State bookkeeping only on an ACTUAL transition.
                if (self.flags.visible != v) {
                    self.flags.visible = v;

                    // Visibility affects our QoS class
                    self.setQosClass();
                }

                // Reconcile the display link from the authoritative flags. On iOS
                // setVisible(true) starts the link for any visible surface
                // regardless of focus; on macOS it preserves the visible&&focused
                // gate. Idempotent (start/stop no-op when already in that state).
                //
                // Must precede the forced present below: Renderer.drawFrame
                // no-ops while the renderer's own visible flag is false.
                self.renderer.setVisible(v);

                // On ANY occlusion(true) — transition OR redundant — rebuild
                // cells and FORCE a present. The app re-asserts occlusion(true)
                // (a reliable, non-droppable core push) to recover a surface it
                // believes is on-screen. A redundant assert that only reconciled
                // the link but never drew would leave a stranded-visible surface
                // (a dropped occlusion(false) left flags.visible stuck true) BLANK
                // forever: every other redraw path funnels through renderCallback,
                // which hard-stops while !visible, and the recovery message no-ops
                // at the flag check.
                if (v) {
                    // Apply any HDR brightness transition that was deferred while
                    // we were occluded, BEFORE the draw below so the rebuild it
                    // schedules is consumed by this same frame.
                    self.renderer.reconcileBrightness();

                    // renderCallback does updateFrame + drawFrame(false) and also
                    // reschedules any Kitty graphics animation wakeup that lapsed
                    // while we were invisible. flags.visible is already true here,
                    // so its !visible early-out doesn't fire.
                    _ = renderCallback(self, undefined, undefined, {});
                }

                // Note that we're explicitly today not stopping any
                // cursor timers, draw timers, etc. These things have very
                // little resource cost and properly maintaining their active
                // state across different transitions is going to be bug-prone,
                // so its easier to just let them keep firing and have them
                // check the visible state themselves to control their behavior.
            },

            .focus => |v| focus: {
                // If our state didn't change we do nothing.
                if (self.flags.focused == v) break :focus;

                // Set our state
                self.flags.focused = v;

                // Focus affects our QoS class
                self.setQosClass();

                // Set it on the renderer
                try self.renderer.setFocus(v);

                // Focus gates new shader animation; a finite cursor tail
                // may still need its final frames after losing focus.
                self.armAnimationTimer();

                if (!v) {
                    // If we're not focused, then we stop the cursor blink
                    if (self.cursor_c.state() == .active and
                        self.cursor_c_cancel.state() == .dead)
                    {
                        self.cursor_h.cancel(
                            &self.loop,
                            &self.cursor_c,
                            &self.cursor_c_cancel,
                            void,
                            null,
                            cursorCancelCallback,
                        );
                    }
                } else {
                    // If we're focused, we immediately show the cursor again
                    // and then restart the timer.
                    if (self.cursor_c.state() != .active) {
                        self.flags.cursor_blink_visible = true;
                        self.cursor_blink_alpha = 1.0;
                        const interval: u64 = switch (self.config.cursor_blink_mode) {
                            .normal => cursorBlinkInterval(),
                            else => CURSOR_ANIM_INTERVAL,
                        };
                        self.cursor_h.run(
                            &self.loop,
                            &self.cursor_c,
                            interval,
                            Thread,
                            self,
                            cursorTimerCallback,
                        );
                    }
                }
            },

            .reset_cursor_blink => {
                self.flags.cursor_blink_visible = true;
                self.cursor_blink_alpha = 1.0;
                if (self.cursor_c.state() == .active) {
                    const interval: u64 = switch (self.config.cursor_blink_mode) {
                        .normal => cursorBlinkInterval(),
                        else => CURSOR_ANIM_INTERVAL,
                    };
                    self.cursor_h.reset(
                        &self.loop,
                        &self.cursor_c,
                        &self.cursor_c_cancel,
                        interval,
                        Thread,
                        self,
                        cursorTimerCallback,
                    );
                }
            },

            .font_grid => |grid| {
                self.renderer.setFontGrid(grid.grid);
                grid.set.deref(grid.old_key);
            },

            .presentation_health => |v| self.renderer.setPresentationHealth(v),

            .resize => |v| self.renderer.setScreenSize(v),

            .change_config => |config| {
                defer config.alloc.destroy(config.thread);
                defer config.alloc.destroy(config.impl);
                try self.changeConfig(config.thread);
                try self.renderer.changeConfig(config.impl);

                // The config affects what animation wakes the
                // renderer needs (custom shaders, animation mode).
                self.armAnimationTimer();
            },

            .search_viewport_matches => |v| {
                // Note we don't free the new value because we expect our
                // allocators to match.
                if (self.renderer.search_matches) |*m| m.arena.deinit();
                self.renderer.search_matches = v;
                self.renderer.search_matches_dirty = true;
            },

            .search_selected_match => |v| {
                // Note we don't free the new value because we expect our
                // allocators to match.
                if (self.renderer.search_selected_match) |*m| m.arena.deinit();
                self.renderer.search_selected_match = v;
                self.renderer.search_matches_dirty = true;
            },

            .inspector => |v| {
                self.flags.has_inspector = v;
            },

            .macos_display_id => |v| {
                if (@hasDecl(rendererpkg.Renderer, "setMacOSDisplayID")) {
                    try self.renderer.setMacOSDisplayID(v, &self.draw_now);
                }
            },

            // Pass the current visibility: the renderer only performs the EDR
            // target transition while visible, and defers it otherwise (occluded
            // surfaces can't rebuild — their render thread is parked).
            .set_brightness => |v| self.renderer.setBrightness(v, self.flags.visible),

            .set_frame_rate => |v| self.renderer.setFrameRateRange(v),

            // ROOTSHELL-REDACT: adopt the new redaction set (we don't
            // free the new value because we expect our allocators to
            // match) and force a full re-copy of the viewport from page
            // memory. The re-copy is what un-masks on disable: masked
            // rows are otherwise never refreshed while clean. Same
            // mechanism as Surface.modsChanged.
            .set_redact => |v| {
                if (self.renderer.redact) |*old| old.deinit();
                self.renderer.redact = v;
                {
                    self.state.mutex.lockUncancelable(global.io());
                    defer self.state.mutex.unlock(global.io());
                    self.state.terminal.flags.dirty.clear = true;
                }
            },
        }
    }
}

fn changeConfig(self: *Thread, config: *const DerivedConfig) !void {
    // A newly enabled scheduler must reconsider existing history even when no
    // terminal activity occurred while compression was disabled.
    if (comptime terminalpkg.compression_enabled) {
        if (!self.config.scrollback_compression and
            config.scrollback_compression)
        {
            self.compression.activity = null;
        }
    }

    self.config = config.*;
}

/// Trigger a draw. This will not update frame data or anything, it will
/// just trigger a draw/paint.
fn drawFrame(self: *Thread, now: bool) void {
    // If we're invisible, we do not draw.
    if (!self.flags.visible) return;

    // If the renderer is managing a vsync on its own, we normally only draw
    // when forced via `now` (the display link drives presents). BUT if the link
    // claims to be running yet has stopped delivering ticks (the iOS
    // CADisplayLink "wedge"), deferring to it would freeze the surface forever —
    // every wakeup defers to a link that never fires drawNowCallback. Detect
    // the stale link, stop trusting it for this frame (fall through and draw
    // directly), and request a forced re-kick to restore vsync. On macOS and a
    // healthy iOS link, vsyncTicking() == hasVsync(), so this defers as before.
    //
    // ROOTSHELL-COALESCE: a link that has been asked to stop is not trusted
    // either. Its last tick may already have fired, and the frame deferred
    // to it would wait for an unrelated wake. The kick is refused for it.
    if (!now and self.renderer.hasVsync()) {
        if (self.renderer.vsyncPacing()) return;
        self.renderer.requestVsyncKick();
    }

    self.renderer.drawFrame(false) catch |err|
        log.warn("error drawing err={}", .{err});
}

fn wakeupCallback(
    self_: ?*Thread,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Async.WaitError!void,
) xev.CallbackAction {
    _ = r catch |err| {
        log.err("error in wakeup err={}", .{err});
        return .rearm;
    };

    const t = self_.?;

    // When we wake up, we check the mailbox. Mailbox producers should
    // wake up our thread after publishing.
    t.drainMailbox() catch |err|
        log.err("error draining mailbox err={}", .{err});

    // Render immediately
    _ = renderCallback(t, undefined, undefined, {});

    // PageList mutations maintain their own compression dirty state. Checking
    // it here covers output, resize, and viewport scrolling uniformly.
    t.compression.wake(t);

    // The below is not used anymore but if we ever want to introduce
    // a configuration to introduce a delay to coalesce renders, we can
    // use this.
    //
    // // If the timer is already active then we don't have to do anything.
    // if (t.render_c.state() == .active) return .rearm;
    //
    // // Timer is not active, let's start it
    // t.render_h.run(
    //     &t.loop,
    //     &t.render_c,
    //     10,
    //     Thread,
    //     t,
    //     renderCallback,
    // );

    return .rearm;
}

/// ROOTSHELL-COALESCE: how long output waits for more output before it is
/// drawn while the display link is parked. A TUI repaint that arrives as a
/// few writes then becomes one frame instead of several partial ones.
const output_coalesce_ms: u64 = 6;

/// ROOTSHELL-COALESCE: with the display link ticking, its next tick picks
/// the output up. This timer only covers a link that stops before it does.
const output_link_fallback_ms: u64 = 40;

/// ROOTSHELL-COALESCE: the same for the next scroll step, which is at most
/// one 60 Hz frame away unless scrolling just stopped.
const output_scroll_fallback_ms: u64 = 18;

/// ROOTSHELL-COALESCE: terminal output arrived. Output often comes as many
/// small reads, and a frame update per read mostly builds frames nobody
/// sees. So only note that output is pending and let one of these pick it
/// up: the next display link tick, the coalesce timer, or right now when
/// the user is typing and the echo should not wait.
fn outputWakeupCallback(
    self_: ?*Thread,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Async.WaitError!void,
) xev.CallbackAction {
    _ = r catch |err| {
        log.err("error in output wakeup err={}", .{err});
        return .rearm;
    };

    const t = self_.?;

    // The IO thread also wakes us to drain messages it is blocked on.
    t.drainMailbox() catch |err|
        log.err("error draining mailbox err={}", .{err});

    if (rendererpkg.perf.flags().no_coalesce) {
        _ = renderCallback(t, undefined, undefined, {});
        t.compression.wake(t);
        return .rearm;
    }

    if (t.flags.output_pending) {
        rendererpkg.perf.Counters.add(&t.renderer.perf.wakes_coalesced, 1);
        return .rearm;
    }

    const link_ticking = t.renderer.vsyncPacing();
    if (!link_ticking and t.renderer.inputActive()) {
        _ = renderCallback(t, undefined, undefined, {});
        t.compression.wake(t);
        return .rearm;
    }

    t.flags.output_pending = true;
    t.output_h.reset(
        &t.loop,
        &t.output_c,
        &t.output_c_cancel,
        // ROOTSHELL: while scroll steps keep coming, the next one draws the
        // output too. Frames of its own would only delay those.
        if (link_ticking)
            output_link_fallback_ms
        else if (t.renderer.scrollStepping())
            output_scroll_fallback_ms
        else
            output_coalesce_ms,
        Thread,
        t,
        outputTimerCallback,
    );

    return .rearm;
}

fn outputTimerCallback(
    self_: ?*Thread,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Timer.RunError!void,
) xev.CallbackAction {
    _ = r catch |err| switch (err) {
        error.Canceled => return .disarm,
        else => unreachable,
    };
    const t: *Thread = self_ orelse return .disarm;

    // A display link tick already picked the output up.
    if (!t.flags.output_pending) return .disarm;
    t.flags.output_pending = false;

    // A display link that let this timer expire is not delivering ticks,
    // so this frame is drawn without waiting for it.
    t.render(true);
    t.compression.wake(t);
    return .disarm;
}

fn drawNowCallback(
    self_: ?*Thread,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Async.WaitError!void,
) xev.CallbackAction {
    _ = r catch |err| {
        log.err("error in draw now err={}", .{err});
        return .rearm;
    };

    const t = self_.?;

    // ROOTSHELL-COALESCE: build the frame for the output that arrived
    // since the last tick, once, right before it is drawn.
    if (t.flags.output_pending) {
        t.flags.output_pending = false;
        t.state.output_wake_pending.store(false, .release);
        t.updateFrame();
        t.compression.wake(t);
    }

    // Draw immediately
    t.drawFrame(true);

    // A display-link draw can discover a cursor position change while it is
    // rendering shader uniforms. Re-evaluate afterward so a link that parked
    // on this same tick still gets the short timer bridge needed to restart.
    t.armAnimationTimerAfterDisplayTick();

    return .rearm;
}

fn renderCallback(
    self_: ?*Thread,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Timer.RunError!void,
) xev.CallbackAction {
    _ = r catch |err| switch (err) {
        // Sent when a scheduled animation wakeup is superseded by a
        // newer one (Timer.reset cancels the pending run). Nothing to
        // do; the replacement timer carries on.
        error.Canceled => return .disarm,
        else => unreachable,
    };
    const t: *Thread = self_ orelse {
        // This shouldn't happen so we log it.
        log.warn("render callback fired without data set", .{});
        return .disarm;
    };

    t.render(false);
    return .disarm;
}

/// Update the frame data and draw it. With `now`, draw even if a display
/// link is pacing draws.
fn render(t: *Thread, now: bool) void {
    // ROOTSHELL-COALESCE: output from here on needs a new wake. Cleared
    // before the terminal is read, so nothing written meanwhile is lost.
    t.state.output_wake_pending.store(false, .release);

    // If the display is now unrealized, release GPU resources now
    // we're on the render thread, and do not try to update and draw
    // this frame.
    if (!t.renderer.display_realized) {
        t.renderer.draw_mutex.lockUncancelable(global.io());
        defer t.renderer.draw_mutex.unlock(global.io());

        t.renderer.releaseGpuResources();
        return;
    }

    // If we're not visible there's no point spending CPU rebuilding cells —
    // we'll catch up when the .visible mailbox message flips us back on.
    // Kitty graphics animations pause with us and resume on visibility.
    if (!t.flags.visible) return;

    // ROOTSHELL-COALESCE: this update covers any pending output too.
    t.flags.output_pending = false;

    // Update our frame data
    t.updateFrame();

    // Draw
    t.drawFrame(now);

    // Schedule the next animation wake, if the renderer needs one.
    t.armAnimationTimer();
}

/// Rebuild the renderer's frame data from the terminal.
fn updateFrame(self: *Thread) void {
    if (!self.renderer.display_realized or !self.flags.visible) return;
    self.renderer.updateFrame(
        self.state,
        self.flags.cursor_blink_visible,
        self.cursor_blink_alpha,
    ) catch |err|
        log.warn("error rendering err={}", .{err});
}

/// Schedule the animation timer for the renderer's next animation
/// wake, if it needs one.
///
/// This is called after every frame update or animation draw and
/// whenever the wake inputs change (focus, config, visibility
/// regain). Resetting a pending timer is always safe: every call
/// recomputes the wake, so the deadline only ever moves toward the
/// actual next wake.
fn armAnimationTimer(self: *Thread) void {
    const wake = self.renderer.animationWake() orelse return;
    self.scheduleAnimationWake(wake);
}

/// Reconcile the shared animation timer after a display-link frame. A healthy
/// link calls this at frame cadence, so preserve an already-armed watchdog
/// instead of canceling and recreating it 60–120 times per second. Any earlier
/// draw or Kitty update wake still replaces it normally.
fn armAnimationTimerAfterDisplayTick(self: *Thread) void {
    const wake = self.renderer.animationWake() orelse return;
    if (wake.kind == .watchdog and
        self.animation_wake == .watchdog and
        self.render_c.state() == .active)
    {
        return;
    }

    self.scheduleAnimationWake(wake);
}

fn scheduleAnimationWake(
    self: *Thread,
    wake: rendererpkg.Renderer.AnimationWake,
) void {
    self.animation_wake = wake.kind;
    self.render_h.reset(
        &self.loop,
        &self.render_c,
        &self.render_c_cancel,
        wake.delay_ms,
        Thread,
        self,
        animationTimerCallback,
    );
}

fn animationTimerCallback(
    self_: ?*Thread,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Timer.RunError!void,
) xev.CallbackAction {
    _ = r catch |err| switch (err) {
        // Sent when a scheduled animation wake is superseded by a
        // newer one (Timer.reset cancels the pending run). Nothing to
        // do; the replacement timer carries on.
        error.Canceled => return .disarm,
        else => unreachable,
    };
    const t: *Thread = self_ orelse {
        // This shouldn't happen so we log it.
        log.warn("animation callback fired without data set", .{});
        return .disarm;
    };

    // Animations pause entirely while we're invisible; the .visible
    // mailbox message re-arms us when we can be seen again.
    if (!t.flags.visible) return .disarm;

    switch (t.animation_wake) {
        // Frame data must be updated (a Kitty animation frame is
        // due). renderCallback updates, draws, and re-arms us.
        .update => return renderCallback(
            t,
            undefined,
            undefined,
            {},
        ),

        // A redraw alone suffices for a shader frame. A watchdog takes the
        // same path, but drawFrame returns without rendering while vsync is
        // healthy and falls through to wedge recovery only when it is stale.
        .draw, .watchdog => {
            t.drawFrame(false);
            t.armAnimationTimer();
            return .disarm;
        },
    }
}

fn cursorTimerCallback(
    self_: ?*Thread,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Timer.RunError!void,
) xev.CallbackAction {
    _ = r catch |err| switch (err) {
        // This is sent when our timer is canceled. That's fine.
        error.Canceled => return .disarm,

        else => {
            log.warn("error in cursor timer callback err={}", .{err});
            unreachable;
        },
    };

    const t: *Thread = self_ orelse {
        // This shouldn't happen so we log it.
        log.warn("render callback fired without data set", .{});
        return .disarm;
    };

    switch (t.config.cursor_blink_mode) {
        .normal => {
            // Classic blink: toggle visible/invisible
            t.flags.cursor_blink_visible = !t.flags.cursor_blink_visible;
        },
        else => {
            // Animated modes: keep cursor visible, modulate alpha
            t.flags.cursor_blink_visible = true;
            t.cursor_blink_alpha = computeBlinkAlpha(t.config.cursor_blink_mode);
        },
    }

    t.wakeup.notify() catch {};

    const interval: u64 = switch (t.config.cursor_blink_mode) {
        .normal => cursorBlinkInterval(),
        else => CURSOR_ANIM_INTERVAL,
    };

    t.cursor_h.run(
        &t.loop,
        &t.cursor_c,
        interval,
        Thread,
        t,
        cursorTimerCallback,
    );
    return .disarm;
}

fn cursorCancelCallback(
    _: ?*void,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Timer.CancelError!void,
) xev.CallbackAction {
    // This makes it easier to work across platforms where different platforms
    // support different sets of errors, so we just unify it.
    const CancelError = xev.Timer.CancelError || error{
        Canceled,
        NotFound,
        Unexpected,
    };

    _ = r catch |err| switch (@as(CancelError, @errorCast(err))) {
        error.Canceled => {}, // success
        error.NotFound => {}, // completed before it could cancel
        else => {
            log.warn("error in cursor cancel callback err={}", .{err});
            unreachable;
        },
    };

    return .disarm;
}

// fn prepFrameCallback(h: *libuv.Prepare) void {
//     _ = h;
//
//     tracy.frameMark();
// }

fn stopCallback(
    self_: ?*Thread,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Async.WaitError!void,
) xev.CallbackAction {
    _ = r catch unreachable;
    self_.?.loop.stop();
    return .disarm;
}

/// Returns the interval for the blinking cursor in milliseconds.
fn cursorBlinkInterval() u64 {
    if (std.valgrind.runningOnValgrind() > 0) {
        // If we're running under Valgrind, the cursor blink adds enough
        // churn that it makes some stalls annoying unless you're on a
        // super powerful computer, so we delay it.
        //
        // This is a hack, we should change some of our cursor timer
        // logic to be more efficient:
        // https://github.com/ghostty-org/ghostty/issues/8003
        return CURSOR_BLINK_INTERVAL * 5;
    }

    return CURSOR_BLINK_INTERVAL;
}

/// Compute the cursor blink alpha for animated blink modes.
/// Uses monotonic time to produce smooth, drift-free animation.
fn computeBlinkAlpha(mode: configpkg.CursorBlinkMode) f64 {
    const now_ns = std.Io.Timestamp.now(global.io(), .awake).toNanoseconds();
    const elapsed_s: f64 = @as(f64, @floatFromInt(now_ns)) / @as(f64, std.time.ns_per_s);

    return switch (mode) {
        .normal => 1.0,

        .breathing => breathing: {
            // Sinusoidal fade: 2s period, [0.2, 1.0]
            const phase = (elapsed_s / 2.0) * 2.0 * std.math.pi;
            break :breathing CURSOR_ANIM_MIN_ALPHA + (1.0 - CURSOR_ANIM_MIN_ALPHA) * (@sin(phase) + 1.0) / 2.0;
        },

        .heartbeat => heartbeat: {
            // Double-pulse rhythm over 2s cycle
            const t = @mod(elapsed_s, 2.0) / 2.0; // 0..1
            const range = 1.0 - CURSOR_ANIM_MIN_ALPHA;
            if (t < 0.10) {
                // First beat
                break :heartbeat CURSOR_ANIM_MIN_ALPHA + range * @sin(std.math.pi * t / 0.10);
            } else if (t < 0.15) {
                // Gap between beats
                break :heartbeat CURSOR_ANIM_MIN_ALPHA;
            } else if (t < 0.25) {
                // Second beat (slightly weaker)
                break :heartbeat CURSOR_ANIM_MIN_ALPHA + range * 0.75 * @sin(std.math.pi * (t - 0.15) / 0.10);
            } else {
                // Rest
                break :heartbeat CURSOR_ANIM_MIN_ALPHA;
            }
        },

        .neon_flicker => neon: {
            // Deterministic pseudo-random flicker using time-based hash
            const slot: u64 = @intFromFloat(@floor(elapsed_s * 20.0));
            const hash = slot *% 2654435761; // Knuth multiplicative hash
            const scrambled = (hash >> 16) ^ hash;
            if (scrambled % 20 < 2) {
                // ~10% chance: rapid dim
                const frac = @as(f64, @floatFromInt(scrambled % 10)) / 10.0;
                break :neon 0.3 + 0.4 * frac;
            } else {
                break :neon 1.0;
            }
        },

        .pulse, .rootshell => pulse: {
            // Sharp attack, exponential decay: 1.5s period
            const t = @mod(elapsed_s, 1.5) / 1.5;
            break :pulse CURSOR_ANIM_MIN_ALPHA + (1.0 - CURSOR_ANIM_MIN_ALPHA) * @exp(-5.0 * t);
        },

        .candle => candle: {
            // Layered incommensurate sines for organic flickering
            const raw = 0.5 +
                0.20 * @sin(elapsed_s * 3.7) +
                0.15 * @sin(elapsed_s * 7.3) +
                0.10 * @sin(elapsed_s * 13.1) +
                0.05 * @sin(elapsed_s * 23.7);
            break :candle @max(CURSOR_ANIM_MIN_ALPHA, @min(1.0, raw));
        },
    };
}

/// Schedules incremental terminal compression after renderer activity stops.
///
/// This owns all renderer-specific compression state. The terminal decides
/// when compression-relevant activity changes and performs the actual work;
/// the renderer only provides idle scheduling and avoids waiting for the
/// terminal lock.
const Compression = struct {
    const idle_interval = 250;
    const step_interval = 1;

    timer: xev.Timer,
    completion: xev.Completion = .{},
    reset_completion: xev.Completion = .{},
    activity: ?u64 = null,

    fn init() !Compression {
        return .{ .timer = try xev.Timer.init() };
    }

    fn deinit(self: *Compression) void {
        self.timer.deinit();
    }

    /// Start or postpone compression after a renderer wake.
    fn wake(self: *Compression, thread: *Thread) void {
        // If we have no compression then don't do anything.
        if (comptime !terminalpkg.compression_enabled) return;
        if (!thread.config.scrollback_compression) return;

        // PageList activity, rather than a generic renderer wake, restarts the
        // idle interval. In particular, the inspector wakes the renderer every
        // frame without changing terminal contents and must not starve this
        // timer indefinitely.
        if (thread.state.mutex.tryLock()) {
            defer thread.state.mutex.unlock(global.io());
            const activity = thread.state.terminal.compressionActivity();
            if (self.activity == activity) return;
            self.activity = activity;
        } else if (self.completion.state() == .active) {
            // Contention doesn't prove that compression-relevant activity
            // changed. Keep an existing deadline so frequent inspector frames
            // cannot postpone compression forever. The timer rechecks both the
            // activity token and lock availability before doing any work.
            return;
        }

        // Contention may mean parsing is active. Scheduling is a harmless
        // false positive when no compression work is actually pending, but is
        // necessary when no timer is already active.
        self.schedule(thread, idle_interval);
    }

    /// Start the one-shot timer, or move its deadline if it is already active.
    fn schedule(self: *Compression, thread: *Thread, delay_ms: u64) void {
        self.timer.reset(
            &thread.loop,
            &self.completion,
            &self.reset_completion,
            delay_ms,
            Thread,
            thread,
            timerCallback,
        );
    }

    fn timerCallback(
        thread_: ?*Thread,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        _ = result catch |err| switch (err) {
            error.Canceled => return .disarm,
            else => {
                log.warn("error in compression timer err={}", .{err});
                return .disarm;
            },
        };

        const thread = thread_ orelse return .disarm;
        const self = &thread.compression;

        if (self.step(thread)) |delay| self.schedule(thread, delay);
        return .disarm;
    }

    /// Try one bounded step without waiting for the terminal lock. The return
    /// value is the delay before another attempt, or null when work is done.
    fn step(self: *Compression, thread: *Thread) ?u64 {
        if (!thread.config.scrollback_compression) return null;

        const state = thread.state;
        if (!state.mutex.tryLock()) return idle_interval;
        defer state.mutex.unlock(global.io());

        const activity = state.terminal.compressionActivity();
        if (self.activity != activity) {
            self.activity = activity;
            return idle_interval;
        }

        return switch (state.terminal.compress(.incremental)) {
            .pending => step_interval,
            .unsupported,
            .complete,
            => null,
        };
    }
};
