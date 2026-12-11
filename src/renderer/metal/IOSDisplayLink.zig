//! CADisplayLink wrapper for iOS/visionOS vsync-synchronized rendering.
//!
//! This provides a similar interface to the macOS CVDisplayLink wrapper,
//! allowing the renderer to receive callbacks at display refresh rate.
//!
//! Key differences from CVDisplayLink:
//! - CADisplayLink runs on a run loop (we use the main run loop)
//! - Callbacks fire on the run loop's thread (main thread)
//! - Uses Objective-C target/action pattern internally
//!
//! We create a dynamic Objective-C class to act as the CADisplayLink target,
//! which then invokes a C function callback.

const std = @import("std");
const global = @import("../../global.zig");
const builtin = @import("builtin");
const objc = @import("objc");
const macos = @import("macos");

const log = std.log.scoped(.ios_display_link);

/// NSRunLoopCommonModes constant from Foundation
pub extern "c" const NSRunLoopCommonModes: *anyopaque;

/// Mirror of Core Animation's `CAFrameRateRange` (three C `float`s). Passed by
/// value to `-[CADisplayLink setPreferredFrameRateRange:]`.
const CAFrameRateRange = extern struct {
    minimum: f32,
    maximum: f32,
    preferred: f32,
};

/// Singleton subclass for the CADisplayLink target.
var TargetClass: ?objc.Class = null;

/// Minimum spacing between forced re-kicks, so a wedged-link self-heal can't
/// spam run-loop re-registration on every frame the link is stale.
const kick_min_interval_ms: i64 = 250;

/// Default preferred frame-rate range. Opting into ProMotion explicitly is
/// required: without a range an iPhone caps the link at 60Hz even with
/// `CADisableMinimumFrameDurationOnPhone` set. The system clamps the range
/// to the panel's real maximum, so 120 is safe on 60Hz iPhones and 90Hz
/// visionOS alike. minimum=60 lets Core Animation settle to a steady 60
/// when content is static. These are the reset values for
/// ghostty_surface_set_frame_rate_range(_, 0, 0, 0).
const default_rate_min: u16 = 60;
const default_rate_max: u16 = 120;
const default_rate_preferred: u16 = 120;

/// Pack a frame-rate range into one u64 (min<<32 | max<<16 | preferred) so
/// it can live in a single atomic: a main-thread reader can then never
/// observe a torn mixture of two updates (e.g. preferred > max, which Core
/// Animation rejects as an invalid CAFrameRateRange).
fn packRange(min: u16, max: u16, preferred: u16) u64 {
    return (@as(u64, min) << 32) | (@as(u64, max) << 16) | @as(u64, preferred);
}

pub const IOSDisplayLink = struct {
    /// The CADisplayLink instance (null until start() is called)
    link: ?objc.Object,

    /// The target object that receives the callback
    target: objc.Object,

    /// Whether the display link is currently running. Atomic: written on the
    /// main run loop (start/stop/kick/invalidate OnMain), read on the render
    /// thread (isRunning via hasVsync, isTicking) and the app thread (the vsync
    /// diagnostics ABI).
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// The CALLER's intended running state, committed synchronously at the
    /// (render-thread) start()/stop() call site — distinct from `running`, which
    /// reflects the ACTUAL state only after the async main-thread handler runs.
    /// A forced re-kick consults this so a stale self-heal kick that lands after
    /// a later stop() can't resurrect an intentionally hidden/unfocused link.
    desired_running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// Monotonic epoch captured at init; all tick/kick timestamps are ms
    /// relative to it (see nowMs). Immutable after init, so reads are race-free.
    epoch: std.Io.Timestamp,

    /// Monotonic ms (since `epoch`) of the most recent CADisplayLink tick (and
    /// of the last start(), as a grace period). Written on the main run loop
    /// (tick / start / kick), read on the render thread (isTicking /
    /// lastTickAgeMs). Atomic so the cross-thread read is well-defined; a
    /// monotonic source keeps a clock adjustment from skewing staleness. 0 =
    /// never ticked.
    last_tick_ms: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),

    /// Monotonic ms (since `epoch`) of the last forced re-kick, for rate-limiting
    /// requestKick.
    last_kick_ms: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),

    /// ROOTSHELL-PERF: ticks delivered and times resumed, for the render bench.
    tick_count: std.atomic.Value(u64) = .init(0),
    start_count: std.atomic.Value(u64) = .init(0),

    /// Runtime-adjustable preferred frame-rate range (the power/battery
    /// lever), packed via packRange. One atomic, not three: written from the
    /// render thread via setFrameRateRange, read on the main run loop when
    /// (re)applying the range to the link — a single load can't tear across
    /// an in-progress update.
    rate_packed: std.atomic.Value(u64) = std.atomic.Value(u64).init(
        packRange(default_rate_min, default_rate_max, default_rate_preferred),
    ),

    pub const Error = error{
        ObjCFailed,
        InvalidOperation,
    };

    pub const Callback = *const fn (*IOSDisplayLink, ?*anyopaque) void;

    /// Create a new IOSDisplayLink.
    ///
    /// Unlike CVDisplayLink which can be created without a callback,
    /// CADisplayLink requires a target and selector at creation time.
    /// We defer actual creation until start() is called.
    pub fn init() Error!*IOSDisplayLink {
        const alloc = std.heap.c_allocator;
        const self = alloc.create(IOSDisplayLink) catch return error.ObjCFailed;
        errdefer alloc.destroy(self);

        // Create our target object that will receive CADisplayLink callbacks
        const target_class = try getTargetClass();
        const target = target_class.msgSend(
            objc.Object,
            objc.sel("alloc"),
            .{},
        ).msgSend(
            objc.Object,
            objc.sel("init"),
            .{},
        );
        errdefer target.release();

        // Store a pointer to ourselves in the target so the callback can find us
        const self_ptr: ?*anyopaque = @ptrCast(self);
        target.setInstanceVariable("display_link_ptr", objc.Object.fromId(self_ptr));

        self.* = .{
            .link = null,
            .target = target,
            // running / desired_running / last_tick_ms / last_kick_ms use their
            // atomic defaults.
            .epoch = .now(global.io(), .awake),
        };

        return self;
    }

    /// Monotonic milliseconds since `epoch` (`.awake` = CLOCK_UPTIME_RAW on
    /// Darwin, pauses during device sleep). A monotonic source (not wall
    /// clock) keeps a clock adjustment from making a healthy link look stale
    /// or a wedged one look healthy. `Io.Timestamp.now` cannot fail in 0.16;
    /// the old fallback to the last tick stamp is gone.
    fn nowMs(self: *const IOSDisplayLink) i64 {
        const now: std.Io.Timestamp = .now(global.io(), .awake);
        return @intCast(@divFloor(
            self.epoch.durationTo(now).nanoseconds,
            std.time.ns_per_ms,
        ));
    }

    pub fn release(self: *IOSDisplayLink) void {
        // Must be sync, not async stop(). An async stop() dispatches a block
        // that captures `self` by pointer and runs on the main queue later;
        // if we destroy `self` here before the queue drains, the block
        // dereferences freed memory and crashes in `objc_msgSend("invalidate")`
        // on a stale CADisplayLink. invalidateSync flushes any previously
        // queued start/stop blocks (FIFO) before returning, so by the time we
        // reach the release/destroy below, nothing references `self` anymore.
        self.invalidateSync();

        if (self.link) |link| {
            link.release();
        }
        self.target.release();

        const alloc = std.heap.c_allocator;
        alloc.destroy(self);
    }

    /// Set the callback function and userdata.
    pub fn setOutputCallback(
        self: *IOSDisplayLink,
        comptime Userdata: type,
        comptime callbackFn: *const fn (*IOSDisplayLink, ?*Userdata) void,
        userinfo: ?*Userdata,
    ) Error!void {
        // Create a wrapper function that casts the context
        const wrapper = struct {
            fn call(link: *IOSDisplayLink, ctx: ?*anyopaque) void {
                callbackFn(link, @ptrCast(@alignCast(ctx)));
            }
        };

        // Store the callback and userdata in instance variables
        const fn_ptr: ?*anyopaque = @ptrCast(@constCast(&wrapper.call));
        self.target.setInstanceVariable("callback_fn", objc.Object.fromId(fn_ptr));

        const ctx_ptr: ?*anyopaque = @ptrCast(userinfo);
        self.target.setInstanceVariable("callback_ctx", objc.Object.fromId(ctx_ptr));
    }

    /// Start the display link.
    ///
    /// Safe to call from any thread: `addToRunLoop:forMode:` and the
    /// CADisplayLink creation are routed onto the main thread because
    /// CADisplayLink and NSRunLoop are not thread-safe. Calling them from
    /// the renderer thread (as we used to) leaves the display link in an
    /// inconsistent state across iOS background/foreground transitions —
    /// suspect cause of the "one frame per touch" wedge users hit on
    /// scene resume.
    ///
    /// Off-main calls dispatch async (not sync). dispatch_sync would
    /// deadlock with apprt code that's waiting on the renderer thread —
    /// e.g. the iOS background path's drainRendererToIdle blocks on a
    /// renderer-signaled event while the renderer is processing the
    /// visibility change that triggered our start/stop call. async lets
    /// the renderer thread continue, the main thread will run the
    /// addToRunLoop/invalidate block as soon as it's free.
    pub fn start(self: *IOSDisplayLink) Error!void {
        // Commit intent synchronously (callers are render-thread serialized) so
        // a concurrently-queued kick/stop reconciles against the latest wish.
        self.desired_running.store(true, .monotonic);
        const NSThread = objc.getClass("NSThread") orelse return error.ObjCFailed;
        if (NSThread.msgSend(bool, "isMainThread", .{})) {
            return self.startOnMain();
        }

        var block = StartStopBlock.init(.{ .self = self }, &startCallback);
        macos.dispatch.dispatch_async(
            @ptrCast(macos.dispatch.queue.getMain()),
            @ptrCast(&block),
        );
    }

    /// Stop the display link.
    /// Note: After calling invalidate() on a CADisplayLink, it cannot be reused.
    /// A new display link will be created on the next start() call.
    ///
    /// Safe to call from any thread (see `start()` for rationale, including
    /// why we use dispatch_async rather than dispatch_sync).
    pub fn stop(self: *IOSDisplayLink) Error!void {
        // Commit intent synchronously so a later kick (queued before this stop
        // executes on main) sees desired_running=false and refuses to resurrect.
        self.desired_running.store(false, .monotonic);
        const NSThread = objc.getClass("NSThread") orelse return error.ObjCFailed;
        if (NSThread.msgSend(bool, "isMainThread", .{})) {
            self.stopOnMain();
            return;
        }

        var block = StartStopBlock.init(.{ .self = self }, &stopCallback);
        macos.dispatch.dispatch_async(
            @ptrCast(macos.dispatch.queue.getMain()),
            @ptrCast(&block),
        );
    }

    /// Synchronously invalidate the display link and clear the callback
    /// userdata pointer. After this returns, no more `tick:` callbacks can
    /// fire and any in-flight tick that has already resolved the target
    /// object will early-return at the callback null-check.
    ///
    /// This is the safe teardown path: call it from `Surface.deinit` after
    /// the renderer thread has joined but BEFORE `Thread.deinit` destroys
    /// the wakeup mach port. The async stop() path used by setVisible/
    /// setFocus/loopExit cannot guarantee this ordering: ticks can fire
    /// between port destruction and the queued invalidate, dereferencing
    /// a recycled (potentially guarded) port name.
    ///
    /// Unlike stop(), this uses dispatch_sync. That's safe at deinit time
    /// because the renderer thread has already joined and there's no
    /// `drainRendererToIdle` blocker on the main thread (see stop() for
    /// the deadlock case this would otherwise create). Caller must not be
    /// holding any lock the main thread might be waiting on.
    pub fn invalidateSync(self: *IOSDisplayLink) void {
        const NSThread = objc.getClass("NSThread") orelse {
            log.warn("NSThread class not found; skipping invalidateSync", .{});
            return;
        };
        if (NSThread.msgSend(bool, "isMainThread", .{})) {
            self.invalidateOnMain();
            return;
        }

        var block = StartStopBlock.init(.{ .self = self }, &invalidateCallback);
        macos.dispatch.dispatch_sync(
            @ptrCast(macos.dispatch.queue.getMain()),
            @ptrCast(&block),
        );
    }

    /// Main-thread implementation of `invalidateSync()`. Caller must
    /// guarantee they're on the main thread.
    fn invalidateOnMain(self: *IOSDisplayLink) void {
        // Clear callback ivars first so any in-flight tick that has
        // already resolved the target id but not yet read these will
        // null-check and early-return at the `if (callback_fn) |cb|`
        // gate in the tick method.
        const null_obj = objc.Object.fromId(@as(?*anyopaque, null));
        self.target.setInstanceVariable("callback_fn", null_obj);
        self.target.setInstanceVariable("callback_ctx", null_obj);

        // Actually invalidate + release the link (true teardown). Unlike
        // stop(), which now only pauses the link, this fully detaches it from
        // the run loop so no more ticks can ever fire. CADisplayLink.invalidate
        // is synchronous.
        if (self.link) |link| {
            link.msgSend(void, objc.sel("invalidate"), .{});
            link.release();
            self.link = null;
        }
        self.desired_running.store(false, .monotonic);
        self.running.store(false, .monotonic);
    }

    /// Main-thread implementation of `start()`. Caller must guarantee
    /// they're on the main thread.
    fn startOnMain(self: *IOSDisplayLink) Error!void {
        if (self.running.load(.monotonic)) return;

        // Re-check intent on main: a stop() committed after this start was
        // queued must win, else a stale queued start resurrects a link that
        // should now be stopped. start()/stop() are "safe from any thread", so
        // an off-main start() can be overtaken by an on-main stop() whose
        // stopOnMain no-ops (running still false) before this handler runs.
        if (!self.desired_running.load(.monotonic)) return;

        // Create the CADisplayLink AND add it to the run loop exactly once,
        // then keep it alive for the link's lifetime. We pause/unpause on
        // stop/start rather than invalidate/recreate. The occlusion+focus
        // machinery can toggle visibility/focus a dozen-plus times in a single
        // tab switch; rapid invalidate+recreate of a main-run-loop CADisplayLink
        // wedges it (it reports running but never delivers ticks → a frozen tab
        // that the render thread defers to forever via hasVsync). Pausing is the
        // documented, cheap, race-free way to gate a CADisplayLink.
        const link = self.link orelse link: {
            const CADisplayLink = objc.getClass("CADisplayLink") orelse return error.ObjCFailed;
            const new_link = CADisplayLink.msgSend(
                objc.Object,
                objc.sel("displayLinkWithTarget:selector:"),
                .{ self.target.value, objc.sel("tick:") },
            );

            if (new_link.value == null) return error.ObjCFailed;

            // Retain the link since displayLinkWithTarget returns autoreleased
            const retained = new_link.retain();

            // Apply the current frame-rate range (defaults opt into ProMotion;
            // see default_rate_* for why an explicit range is required).
            retained.msgSend(void, objc.sel("setPreferredFrameRateRange:"), .{self.currentRange()});

            // Add to the main run loop once. The link stays attached and we
            // gate it via `paused` from here on.
            const NSRunLoop = objc.getClass("NSRunLoop") orelse return error.ObjCFailed;
            const mainLoop = NSRunLoop.msgSend(objc.Object, objc.sel("mainRunLoop"), .{});
            retained.msgSend(
                void,
                objc.sel("addToRunLoop:forMode:"),
                .{ mainLoop.value, NSRunLoopCommonModes },
            );

            self.link = retained;
            break :link retained;
        };

        // Resume ticking.
        link.msgSend(void, objc.sel("setPaused:"), .{false});

        self.running.store(true, .monotonic);
        _ = self.start_count.fetchAdd(1, .monotonic);
        // Grace stamp: treat a freshly started link as "ticking" until real
        // ticks begin, so the stale-vsync self-heal doesn't fire on startup.
        self.last_tick_ms.store(self.nowMs(), .monotonic);
        log.debug("CADisplayLink started (unpaused)", .{});
    }

    /// Main-thread implementation of `stop()`. Caller must guarantee
    /// they're on the main thread.
    fn stopOnMain(self: *IOSDisplayLink) void {
        if (!self.running.load(.monotonic)) return;

        // Symmetric to startOnMain: if a start() committed after this stop was
        // queued, honor it — don't pause a link that should now be running (a
        // stale queued stop pausing a desired-running link would re-introduce
        // the freeze). With all three OnMain handlers gated on desired_running,
        // the final running state always converges to the latest intent
        // regardless of main-queue execution order. (invalidateOnMain is the
        // teardown path and intentionally ignores intent.)
        if (self.desired_running.load(.monotonic)) return;

        // Pause rather than invalidate so the link can be resumed cheaply and
        // can't be wedged by rapid start/stop. True teardown happens only in
        // invalidateOnMain (deinit).
        if (self.link) |link| {
            link.msgSend(void, objc.sel("setPaused:"), .{true});
        }

        self.running.store(false, .monotonic);
        log.debug("CADisplayLink stopped (paused)", .{});
    }

    const StartStopBlock = objc.Block(struct {
        self: *IOSDisplayLink,
    }, .{}, void);

    fn startCallback(block: *const StartStopBlock.Context) callconv(.c) void {
        block.self.startOnMain() catch |err| {
            log.warn("CADisplayLink startOnMain failed err={}", .{err});
        };
    }

    fn stopCallback(block: *const StartStopBlock.Context) callconv(.c) void {
        block.self.stopOnMain();
    }

    fn kickCallback(block: *const StartStopBlock.Context) callconv(.c) void {
        block.self.kickOnMain();
    }

    fn rateCallback(block: *const StartStopBlock.Context) callconv(.c) void {
        block.self.applyRateOnMain();
    }

    fn invalidateCallback(block: *const StartStopBlock.Context) callconv(.c) void {
        block.self.invalidateOnMain();
    }

    /// Check if the display link is running. Safe to call from any thread.
    pub fn isRunning(self: *const IOSDisplayLink) bool {
        return self.running.load(.monotonic);
    }

    /// The caller's intended running state — the value committed
    /// synchronously by the latest start()/stop() call. Unlike isRunning(),
    /// this does not lag behind while the async main-thread handler is
    /// queued, so it's the right signal for "should I start this link?"
    /// decisions on the render thread. Safe to call from any thread.
    pub fn desiredRunning(self: *const IOSDisplayLink) bool {
        return self.desired_running.load(.monotonic);
    }

    /// The stored frame-rate range as the Core Animation struct.
    fn currentRange(self: *const IOSDisplayLink) CAFrameRateRange {
        const bits = self.rate_packed.load(.monotonic);
        return .{
            .minimum = @floatFromInt(@as(u16, @truncate(bits >> 32))),
            .maximum = @floatFromInt(@as(u16, @truncate(bits >> 16))),
            .preferred = @floatFromInt(@as(u16, @truncate(bits))),
        };
    }

    /// Set the preferred frame-rate range. Caller must pass normalized
    /// values (1 <= min <= preferred <= max). Applied to a live link via a
    /// main-queue dispatch (CADisplayLink properties are not thread-safe);
    /// a not-yet-created or paused link picks the values up on its next
    /// startOnMain. Safe to call from any thread.
    pub fn setFrameRateRange(
        self: *IOSDisplayLink,
        min: u16,
        max: u16,
        preferred: u16,
    ) void {
        self.rate_packed.store(packRange(min, max, preferred), .monotonic);

        const NSThread = objc.getClass("NSThread") orelse return;
        if (NSThread.msgSend(bool, "isMainThread", .{})) {
            self.applyRateOnMain();
            return;
        }

        var block = StartStopBlock.init(.{ .self = self }, &rateCallback);
        macos.dispatch.dispatch_async(
            @ptrCast(macos.dispatch.queue.getMain()),
            @ptrCast(&block),
        );
    }

    /// Main-thread application of the stored frame-rate range to the live
    /// link, if one exists.
    fn applyRateOnMain(self: *IOSDisplayLink) void {
        const link = self.link orelse return;
        link.msgSend(void, objc.sel("setPreferredFrameRateRange:"), .{self.currentRange()});
    }

    /// Monotonic ms since the last CADisplayLink tick, or -1 if it has never
    /// ticked / was never started. Safe to call from any thread.
    pub fn lastTickAgeMs(self: *const IOSDisplayLink) i64 {
        const last = self.last_tick_ms.load(.monotonic);
        if (last == 0) return -1;
        return self.nowMs() - last;
    }

    /// True if the link is running AND has ticked within `threshold_ms`. A link
    /// that reports running but has stopped delivering ticks (the CADisplayLink
    /// "wedge") returns false, so the render thread can stop trusting it. Safe
    /// to call from any thread.
    pub fn isTicking(self: *const IOSDisplayLink, threshold_ms: i64) bool {
        if (!self.running.load(.monotonic)) return false;
        const last = self.last_tick_ms.load(.monotonic);
        if (last == 0) return false;
        return (self.nowMs() - last) <= threshold_ms;
    }

    /// Force a wedged link to resume ticking. Unlike start(), this works even
    /// when `running` is already true — startOnMain early-returns in that case
    /// and so cannot recover a wedge. Rate-limited, and safe to call from the
    /// render thread on every stale frame. No-op if the link is intended to be
    /// stopped (a later stop()/setVisible(false)/setFocus(false) won) so a stale
    /// kick can't resurrect a hidden/unfocused surface.
    pub fn requestKick(self: *IOSDisplayLink) void {
        if (!self.desired_running.load(.monotonic)) return;
        const now = self.nowMs();
        const last = self.last_kick_ms.load(.monotonic);
        if (last != 0 and now - last < kick_min_interval_ms) return;
        self.last_kick_ms.store(now, .monotonic);
        self.kick() catch |err| {
            log.warn("CADisplayLink kick dispatch failed err={}", .{err});
        };
    }

    /// Dispatch a forced re-kick onto the main thread (see `start()` for the
    /// off-main dispatch rationale).
    fn kick(self: *IOSDisplayLink) Error!void {
        const NSThread = objc.getClass("NSThread") orelse return error.ObjCFailed;
        if (NSThread.msgSend(bool, "isMainThread", .{})) {
            self.kickOnMain();
            return;
        }

        var block = StartStopBlock.init(.{ .self = self }, &kickCallback);
        macos.dispatch.dispatch_async(
            @ptrCast(macos.dispatch.queue.getMain()),
            @ptrCast(&block),
        );
    }

    /// Main-thread implementation of `kick()`. Re-registers the (already
    /// created) link with the run loop and unpauses it. We reuse the SAME link
    /// object — it is rapid invalidate+RECREATE that wedges a CADisplayLink, not
    /// a remove+re-add of an existing one. Only ever fires on detected
    /// staleness, never on routine start/stop, so it can't itself wedge.
    fn kickOnMain(self: *IOSDisplayLink) void {
        const link = self.link orelse return;

        // Re-check intent at execution time: a stop()/setVisible(false)/
        // setFocus(false) may have been queued AFTER this kick was requested but
        // run BEFORE it. Honoring the latest intent prevents resurrecting an
        // intentionally hidden/unfocused (or torn-down) link.
        if (!self.desired_running.load(.monotonic)) return;

        const NSRunLoop = objc.getClass("NSRunLoop") orelse return;
        const mainLoop = NSRunLoop.msgSend(objc.Object, objc.sel("mainRunLoop"), .{});
        link.msgSend(
            void,
            objc.sel("removeFromRunLoop:forMode:"),
            .{ mainLoop.value, NSRunLoopCommonModes },
        );
        link.msgSend(
            void,
            objc.sel("addToRunLoop:forMode:"),
            .{ mainLoop.value, NSRunLoopCommonModes },
        );
        link.msgSend(void, objc.sel("setPaused:"), .{false});

        self.running.store(true, .monotonic);
        self.last_tick_ms.store(self.nowMs(), .monotonic);
        log.warn("CADisplayLink re-kicked (wedge recovery: re-registered with run loop)", .{});
    }

    /// Get the target class, creating it if necessary.
    fn getTargetClass() Error!objc.Class {
        if (TargetClass) |c| return c;

        const NSObject = objc.getClass("NSObject") orelse return error.ObjCFailed;

        var subclass = objc.allocateClassPair(
            NSObject,
            "GhosttyDisplayLinkTarget",
        ) orelse return error.ObjCFailed;
        errdefer objc.disposeClassPair(subclass);

        // Add instance variables for callback and context
        if (!subclass.addIvar("display_link_ptr")) return error.ObjCFailed;
        if (!subclass.addIvar("callback_fn")) return error.ObjCFailed;
        if (!subclass.addIvar("callback_ctx")) return error.ObjCFailed;

        // Add the tick: method that CADisplayLink will call
        subclass.replaceMethod("tick:", struct {
            fn tick(target_id: objc.c.id, sel: objc.c.SEL, sender: objc.c.id) callconv(.c) void {
                _ = sel;
                _ = sender;

                const target = objc.Object.fromId(target_id);

                // Get the IOSDisplayLink pointer
                const link_ptr: ?*IOSDisplayLink = @ptrCast(@alignCast(
                    target.getInstanceVariable("display_link_ptr").value,
                ));

                // Get the callback function and context
                const callback_fn: ?*const fn (*IOSDisplayLink, ?*anyopaque) void = @ptrCast(
                    target.getInstanceVariable("callback_fn").value,
                );
                const callback_ctx: ?*anyopaque = @ptrCast(
                    target.getInstanceVariable("callback_ctx").value,
                );

                if (link_ptr) |link| {
                    // Record liveness for the wedge self-heal: the render thread
                    // treats a link that reports `running` but hasn't ticked
                    // recently as dead and stops deferring presents to it.
                    link.last_tick_ms.store(link.nowMs(), .monotonic);
                    _ = link.tick_count.fetchAdd(1, .monotonic);
                    if (callback_fn) |cb| {
                        cb(link, callback_ctx);
                    }
                }
            }
        }.tick);

        objc.registerClassPair(subclass);
        TargetClass = subclass;

        return subclass;
    }
};
