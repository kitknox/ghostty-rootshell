// ROOTSHELL-TMUX: fork-owned tmux control-mode viewer. This entire src/terminal/tmux_cc/
// directory is fork-owned and was relocated off the upstream-shared src/terminal/tmux/
// path so upstream's experimental tmux parser can never 3-way-merge against it. On
// rebase, take OUR version wholesale; if upstream edits src/terminal/tmux/*, keep them
// deleted. See docs/tmux-control-mode-fork.md.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const testing = std.testing;
const assert = @import("../../quirks.zig").inlineAssert;
const size = @import("../size.zig");
const CircBuf = @import("../../datastruct/main.zig").CircBuf;
const Screen = @import("../Screen.zig");
const ScreenSet = @import("../ScreenSet.zig");
const Terminal = @import("../Terminal.zig");
const color = @import("../color.zig");
const clipboard = @import("../clipboard.zig"); // ROOTSHELL-TMUX (id=viewer-clipboard): protocol-neutral clipboard write effect
const mouse = @import("../mouse.zig");
const osc = @import("../osc.zig"); // ROOTSHELL-TMUX (id=viewer-pane-osc): OSC 9;4 progress report type
const device_attributes = @import("../device_attributes.zig"); // ROOTSHELL-TMUX (id=streamterm-tmux-passthrough): DA reply for wrapped queries
const size_report = @import("../size_report.zig"); // ROOTSHELL-TMUX (id=streamterm-tmux-passthrough): pixel-size reply for wrapped queries
const build_options = @import("terminal_options");
const TerminalStream = @import("../stream_terminal.zig").Stream;
const TerminalStreamHandler = @import("../stream_terminal.zig").Handler;
const Layout = @import("layout.zig").Layout;
const control = @import("control.zig");
const output = @import("output.zig");

const log = std.log.scoped(.terminal_tmux_viewer);

// NOTE: There is some fragility here that can possibly break if tmux
// changes their implementation. In particular, the order of notifications
// and assurances about what is sent when are based on reading the tmux
// source code as of Dec, 2025. These aren't documented as fixed.
//
// I've tried not to depend on anything that seems like it'd change
// in the future. For example, it seems reasonable that command output
// always comes before session attachment. But, I am noting this here
// in case something breaks in the future we can consider it. We should
// be able to easily unit test all variations seen in the real world.

/// The initial capacity of the command queue. We dynamically resize
/// as necessary so the initial value isn't that important, but if we
/// want to feel good about it we should make it large enough to support
/// our most realistic use cases without resizing.
const COMMAND_QUEUE_INITIAL = 8;

/// Initial capacity of the sent-command FIFO (see `sent_fifo`). Holds one
/// entry per command written-but-unacked; in steady state only a handful are
/// outstanding (tmux acks each with exactly one %begin/%end block, consumed in
/// order), so a small ring suffices and grows on demand. ROOTSHELL-TMUX
/// (id=viewer-sent-fifo)
const SENT_FIFO_INITIAL = 8;

/// Diagnostic-only depth at which we log once that the sent-command FIFO is
/// unusually deep. This is NOT a cap: dropping/clearing markers would desync the
/// block matcher (the exact bug this FIFO prevents), and a large paste legitimately
/// enqueues one marker per `send-keys` chunk (`Tmux.queueWrite` splits at 1 KiB,
/// so a multi-hundred-KiB paste can outstrip tmux's ack rate transiently). Markers
/// are 1 byte each, so the FIFO simply grows and drains as acks arrive — cheap and
/// self-bounding. The warning just surfaces "many send-keys outstanding / slow
/// acks" for diagnosis. ROOTSHELL-TMUX (id=viewer-sent-fifo)
const SENT_FIFO_WARN = 4096;

/// Maximum windows materialized from one session's topology, and maximum
/// total panes across all of them. Every pane allocates a Terminal with a
/// 10 MiB scrollback ceiling here plus a Metal-backed TerminalView on the
/// app's main actor, so an unbounded server-controlled topology (a hostile
/// server opening thousands of windows, or wide layout strings bounded only
/// by the 64 MiB control buffer) is a one-shot remote OOM / watchdog-kill on
/// attach. Windows beyond the cap are DROPPED with a log — the session stays
/// usable (degraded) instead of killing the app. Real sessions sit far below
/// both caps (the per-layout node cap is separate, see
/// Layout.max_parse_nodes). The Swift reconcile enforces the same caps as a
/// backstop. ROOTSHELL-TMUX (id=viewer-topology-caps)
pub const MAX_WINDOWS = 128;
pub const MAX_TOTAL_PANES = 512;

/// Seconds a pane may fall behind the control client before tmux pauses it.
/// Sent as `-f pause-after=<N>` in the initial `refresh-client`. tmux parses
/// this as SECONDS (server-client.c: `pause-after=%u` then `*= 1000`), NOT
/// bytes. Enabling pause mode means tmux PAUSES a lagging pane (emitting
/// `%pause`, which we auto-continue) instead of KILLING the control client once
/// it exceeds CONTROL_MAXIMUM_AGE (300s). The real backpressure is structural
/// (the synchronous read loop + bounded pane scrollback), so this is a generous
/// kill-avoidance margin comfortably under 300s, NOT a tight flow-control knob —
/// a small value would just churn pause/continue since we have no paused-pane UX
/// to leave a pane paused. ROOTSHELL-TMUX (id=pause-after-seconds)
const PAUSE_AFTER_SECONDS = 200;

/// Control client flags set with the first `refresh-client`. `new-layouts`
/// asks tmux 3.8+ for JSON layouts, the only form that reports floating
/// panes; older servers skip a flag they don't know. ROOTSHELL-TMUX
/// (id=tmux-floating-panes)
const CLIENT_FLAGS = std.fmt.comptimePrint("pause-after={d},new-layouts", .{PAUSE_AFTER_SECONDS});

// ROOTSHELL-TMUX (id=viewer-pane-bounded-lock): renderer-lock budgets for
// pane writes driven from the control channel. The channel must never block
// indefinitely on a pane renderer; on timeout the work spills/re-queues.
/// Live `%output` writes: short — output spills losslessly to `pending_vt`.
const PANE_LOCK_OUTPUT_BUDGET_NS: u64 = 20 * std.time.ns_per_ms;
/// Capture-reply application (history/visible/state): longer — a timeout
/// costs a re-fetch round trip to tmux.
const PANE_LOCK_CAPTURE_BUDGET_NS: u64 = 250 * std.time.ns_per_ms;
/// Cosmetic/re-driven work (theme refresh, layout resize): short — a timeout
/// just defers to the next opportunity.
const PANE_LOCK_QUICK_BUDGET_NS: u64 = 10 * std.time.ns_per_ms;
/// Cap on per-pane spilled live output. On overflow the spill is discarded
/// and the pane's visible content is re-fetched from tmux instead.
const PANE_PENDING_VT_MAX: usize = 1024 * 1024;
/// Action-arena capacity kept across notifications; anything larger is
/// released. ROOTSHELL-TMUX (id=viewer-output-batch)
const action_arena_retain_bytes: usize = 4096;
/// tryLock spins before `lockRendererBounded` falls back to 1ms sleeps.
/// ROOTSHELL-TMUX (id=viewer-pane-bounded-lock)
const lock_spin_attempts: usize = 128;
/// Max capture-reply re-queues after lock timeouts per pane (resets on a
/// successful application) so a permanently-stuck renderer can't loop.
const PANE_CAPTURE_RETRY_MAX: u8 = 3;

/// Maximum scrollback lines replayed per pane at attach (`capture-pane
/// -S -<N>`; tmux clamps to available history, so shorter panes are
/// unaffected). Previously `-S -` (unbounded), which made the attach replay
/// proportional to the pane's entire history: a pane with hundreds of
/// thousands of CJK-heavy lines produced a multi-megabyte reply in ONE
/// command block, a burst large enough to stall the iOS app's UDP transport
/// bidirectionally (observed: command pipeline wedged on pane_history with
/// zero further inbound bytes). The viewer pane's own scrollback is finite
/// anyway, so replaying more than this is pure transfer cost.
/// ROOTSHELL-TMUX (id=pane-history-max-lines)
const PANE_HISTORY_MAX_LINES = 10_000;

/// A viewer is a tmux control mode client that attempts to create
/// a remote view of a tmux session, including providing the ability to send
/// new input to the session.
///
/// This is the primary use case for tmux control mode, but technically
/// tmux control mode clients can do anything a normal tmux client can do,
/// so the `control.zig` and other files in this folder are more general
/// purpose.
///
/// This struct helps move through a state machine of connecting to a tmux
/// session, negotiating capabilities, listing window state, etc.
///
/// ## Threading Model
///
/// The Viewer is **single-threaded**: all methods are called exclusively
/// from the parent surface's I/O thread (the termio thread that owns the
/// control mode connection). There are no internal mutexes or atomics.
///
/// Cross-thread coordination occurs at one point: each `Pane` holds an
/// optional `renderer_mutex` that, when non-null, points to the child
/// surface's `renderer_state.mutex`. The viewer acquires this mutex in
/// all terminal-write paths (`receivedOutput`, `receivedPaneHistory`,
/// `receivedPaneState`) to coordinate with the
/// child's renderer thread, which reads from the same `Terminal` under
/// this mutex.
///
/// The `renderer_mutex` lifecycle is managed externally by `Tmux.zig`:
/// - Set during `threadEnter` (child surface's I/O thread has started,
///   renderer is about to begin reading the terminal).
/// - Cleared during `threadExit` (child is shutting down, renderer will
///   no longer read).
///
/// When `renderer_mutex` is null (before a child surface attaches or
/// after it detaches), no locking is needed because no other thread
/// is reading the terminal.
///
/// ## Viewer Lifecycle
///
/// The viewer progresses through several states from initial connection
/// to steady-state operation. Here is the full flow:
///
/// ```
///                              ┌─────────────────────────────────────────────┐
///                              │           TMUX CONTROL MODE START           │
///                              │         (DCS 1000p received by host)        │
///                              └─────────────────┬───────────────────────────┘
///                                                │
///                                                ▼
///                              ┌─────────────────────────────────────────────┐
///                              │              startup                        │
///                              │                                             │
///                              │  Wait for both:                             │
///                              │  1. Initial %begin/%end block (response to  │
///                              │     the attach command)                     │
///                              │  2. %session-changed notification (gives    │
///                              │     us the session ID)                      │
///                              │  Either can arrive first.                   │
///                              └─────────────────┬───────────────────────────┘
///                                                │ both received
///                                                ▼
///                              ┌─────────────────────────────────────────────┐
///                              │           command_queue                     │
///                              │                                             │
///                              │  Main operating state. Process commands     │
///                              │  sequentially and handle notifications.     │
///                              └─────────────────────────────────────────────┘
///                                                │
///                    ┌───────────────────────────┼───────────────────────────┐
///                    │                           │                           │
///                    ▼                           ▼                           ▼
///     ┌──────────────────────────┐ ┌──────────────────────────┐ ┌────────────────────────┐
///     │     tmux_version         │ │     list_windows         │ │   %output / %layout-   │
///     │                          │ │                          │ │   change / etc.        │
///     │  Query tmux version for  │ │  Get all windows in the  │ │                        │
///     │  compatibility checks.   │ │  current session.        │ │  Handle live updates   │
///     └──────────────────────────┘ └────────────┬─────────────┘ │  from tmux server.     │
///                                               │               └────────────────────────┘
///                                               ▼
///                              ┌─────────────────────────────────────────────┐
///                              │          syncLayouts                        │
///                              │                                             │
///                              │  For each window, parse layout and sync     │
///                              │  panes. New panes trigger capture commands. │
///                              └─────────────────┬───────────────────────────┘
///                                                │
///                    ┌───────────────────────────┴───────────────────────────┐
///                    │                  For each new pane:                   │
///                    ▼                                                       ▼
///     ┌──────────────────────────┐                            ┌──────────────────────────┐
///     │     pane_history         │                            │     pane_visible         │
///     │     (primary screen)     │                            │     (primary screen)     │
///     │                          │                            │                          │
///     │  Capture scrollback      │                            │  Capture visible area    │
///     │  history into terminal.  │                            │  into terminal.          │
///     └──────────────────────────┘                            └──────────────────────────┘
///                    │                                                       │
///                    ▼                                                       ▼
///     ┌──────────────────────────┐                            ┌──────────────────────────┐
///     │     pane_history         │                            │     pane_visible         │
///     │     (alternate screen)   │                            │     (alternate screen)   │
///     └──────────────────────────┘                            └──────────────────────────┘
///                    │                                                       │
///                    └───────────────────────────┬───────────────────────────┘
///                                                ▼
///                              ┌─────────────────────────────────────────────┐
///                              │          pane_state                         │
///                              │                                             │
///                              │  Query cursor position, cursor style,       │
///                              │  and alternate screen mode for all panes.   │
///                              └─────────────────────────────────────────────┘
///                                                │
///                                                ▼
///                              ┌─────────────────────────────────────────────┐
///                              │        READY FOR OPERATION                  │
///                              │                                             │
///                              │  Panes are populated with content. The      │
///                              │  viewer handles %output for live updates,   │
///                              │  %layout-change for pane changes, and       │
///                              │  %session-changed for session switches.     │
///                              └─────────────────────────────────────────────┘
/// ```
///
/// ## Error Handling
///
/// At any point, if an unrecoverable error occurs or tmux sends `%exit`,
/// the viewer transitions to the `defunct` state and emits an `.exit` action.
///
/// ## Session Changes
///
/// When `%session-changed` is received during `command_queue` state, the
/// viewer resets itself completely: clears all windows/panes, emits an
/// empty windows action, and restarts the `list_windows` flow for the new
/// session.
///

// ROOTSHELL-TMUX (id=viewer-orphan-graveyard): process-global graveyard of panes
// orphaned by viewer teardown while still retained (a child renderer or an
// in-flight snapshot/payload still holds a raw pointer to them). The viewer is
// gone, so its IO-thread reap can no longer free them; instead the LAST holder
// to release (`Pane.detachRenderer` on the child IO thread, or
// `Pane.releaseSnapshotRef` on the app/main thread) reaps the pane here. An
// intrusive singly-linked list via `Pane.orphan_next`, serialized by
// `orphan_mutex` so the "still in the list?" check + unlink + free is atomic and
// exactly one releaser frees. The membership check compares pointer VALUES, so a
// stale pointer (already-reaped pane) is simply not found — never dereferenced.
var orphan_mutex: std.Io.Mutex = .init;
var orphan_head: ?*Viewer.Pane = null;

/// Transfer a still-retained pane to the graveyard at viewer teardown (IO
/// thread). It will be freed by `reapOrphan` once its last child / snapshot hold
/// is released. ROOTSHELL-TMUX (id=viewer-orphan-graveyard)
fn orphanPane(pane: *Viewer.Pane, alloc: Allocator) void {
    // Copied out because the unlock runs after `pane` may have been freed.
    const io = pane.io;
    orphan_mutex.lockUncancelable(io);
    defer orphan_mutex.unlock(io);
    // Re-check retention UNDER the lock. A hold may have been released between
    // the caller's `isRetained()` check and here (e.g. the child detached on its
    // own thread, whose `reapOrphan` found the pane not-yet-listed and no-op'd).
    // If nothing retains it now, free it directly — listing it would leak it,
    // since no future release would call `reapOrphan` for it.
    if (!pane.isRetained()) {
        pane.deinit(alloc);
        alloc.destroy(pane);
        return;
    }
    pane.orphan_alloc = alloc;
    pane.orphan_next = orphan_head;
    orphan_head = pane;
}

/// Reap `pane` if it is a graveyard orphan whose last hold has now been
/// released. Called after every child-detach / snapshot-ref release; a no-op
/// (cheap list-empty check) while the owning viewer is alive. The caller no
/// longer holds `pane`, so it may already be freed: `io` is passed in rather
/// than read from it. ROOTSHELL-TMUX (id=viewer-orphan-graveyard)
fn reapOrphan(io: std.Io, pane: *Viewer.Pane) void {
    orphan_mutex.lockUncancelable(io);
    defer orphan_mutex.unlock(io);

    // Locate `pane` in the list, comparing addresses only (never dereferences a
    // possibly-freed pointer). If it isn't present it was never orphaned, or
    // another releaser already reaped it — either way, nothing to do.
    var prev: ?*Viewer.Pane = null;
    var cur = orphan_head;
    while (cur) |node| {
        if (node == pane) break;
        prev = node;
        cur = node.orphan_next;
    } else return;

    // Found and still alive (list membership guarantees it isn't freed). Leave it
    // if another hold remains; the holder that releases last will reap it.
    if (pane.isRetained()) return;

    if (prev) |p| {
        p.orphan_next = pane.orphan_next;
    } else {
        orphan_head = pane.orphan_next;
    }
    const alloc = pane.orphan_alloc.?;
    pane.deinit(alloc);
    alloc.destroy(pane);
}

pub const Viewer = struct {
    /// I/O implementation used for the pane renderer mutexes and for any
    /// terminal we create. ROOTSHELL-TMUX (id=viewer-io)
    io: std.Io,

    /// Allocator used for all internal state.
    alloc: Allocator,

    /// Current state of the state machine.
    state: State,

    /// During startup, tracks whether we've received the initial
    /// %begin/%end block. Once both this and startup_got_session are
    /// set, we transition to command_queue. Only meaningful in .startup state.
    startup_got_block: bool,

    /// During startup, tracks whether we've received %session-changed.
    /// Only meaningful in .startup state.
    startup_got_session: bool,

    /// The current session ID we're attached to.
    session_id: usize,

    /// The current session name. Stored on the windows arena and
    /// valid until the next list-windows refresh. Empty if not yet
    /// known (session name is set from `%session-changed` on attach
    /// and updated via `%session-renamed`).
    session_name: []const u8,

    /// The tmux server version string (e.g., "3.5a"). We capture this
    /// on startup because it will allow us to change behavior between
    /// versions as necessary.
    tmux_version: []const u8,

    /// Identifies the server process: pane ids mean nothing across a restart.
    /// ROOTSHELL-TMUX (id=viewer-new-client)
    server_id: []const u8 = "",

    /// Current control client size (columns and rows). Sent to tmux
    /// via `refresh-client -C` on startup so tmux knows our display
    /// dimensions. Updated externally via `setClientSize` when the
    /// parent terminal resizes.
    client_cols: size.CellCountInt,
    client_rows: size.CellCountInt,

    /// Themed colors applied to each pane terminal so default-background cells
    /// match the app theme (the viewer-owner/gateway terminal's colors) instead
    /// of the built-in dark default. Defaults to `.default` (unset) so tests and
    /// the plain `init` are unchanged; the stream handler sets this to the
    /// gateway terminal's colors right after creating the viewer, and
    /// `sessionChanged` carries it forward to the replacement viewer.
    colors: Terminal.Colors = .default,

    /// Background reported to tmux in place of `colors.background`'s default.
    /// ROOTSHELL (id=config-osc-color-report-background)
    report_background: ?color.RGB = null,

    /// Configured cursor style/blink, set by the stream handler from the
    /// gateway's config (mirrors `colors` above) so tmux -CC panes honor
    /// `cursor-style`/`cursor-style-blink`. Blink is `?bool`: null means the
    /// user did not configure it, so tmux's reported blink is honored rather
    /// than forced (matches a normal surface, which only overrides DEC mode 12
    /// when blink is explicitly set). Defaults match the bare `init` so tests
    /// are unchanged. ROOTSHELL-TMUX (id=viewer-cursor-style-default)
    default_cursor_style: Screen.CursorStyle = .block,
    default_cursor_blink: ?bool = null,

    /// Whether a command has been sent to tmux and we're awaiting its
    /// `%begin`/`%end` response block. This disambiguates "queue is
    /// empty because nothing was queued" from "queue has entries but
    /// the first one was already sent." Without this, externally-queued
    /// commands (e.g. from `setClientSize`) that land in an empty queue
    /// would be mistaken for an already-sent in-flight command.
    command_in_flight: bool,

    // ROOTSHELL-TMUX (id=attach-output-snapshot): one synchronous command group,
    // five replies. Staged until the matching terminal state arrives.
    capture_transaction: ?CaptureTransaction = null,

    /// The list of commands we've sent that we want to send and wait
    /// for a response for. We only send one command at a time just
    /// to avoid any possible confusion around ordering.
    command_queue: CommandQueue,

    /// Provenance for each entry in `command_queue`, kept in exact FIFO
    /// lockstep. Incremental recovery must yield to ordinary tracked work and
    /// rewind a partial pane capture across that interruption, but commands
    /// generated by recovery itself must not rewind scheduler progress.
    /// ROOTSHELL-TMUX (id=viewer-recovery-command-ownership)
    command_owners: CommandOwnerQueue,

    /// Ordered record of EVERY command written to the `tmux -CC` pty awaiting a
    /// `%begin/%end` block, tagged tracked vs untracked, in pty-write order. The
    /// viewer matches blocks to queued commands by blind FIFO; but `send-keys`
    /// (typed input / paste / focus reports) is written directly, bypassing the
    /// command_queue, so its ack is invisible to that matcher and — if it lands
    /// while a tracked command is in flight (e.g. a tab switch fires
    /// select-window/select-pane/refresh-client concurrently with a focus-report
    /// send-keys) — gets mis-attributed, desyncing the response stream. This FIFO
    /// lets `classifyBlock` consume an untracked ack in order and swallow it
    /// before it reaches `next`, keeping the command/response FIFO aligned.
    /// Markers are appended at the single drain/write point (`Thread.zig`), NOT
    /// at the viewer enqueue site, because the SPSC mailbox can reorder the write
    /// behind a send-keys queued ahead of it. ROOTSHELL-TMUX (id=viewer-sent-fifo)
    sent_fifo: SentFifo,

    /// The windows in the current session.
    windows: std.ArrayList(Window),

    /// Arena that owns all window and layout data. Layout trees (allocated
    /// by `Layout.parseWithChecksum`) and the window structs' layout
    /// pointers all live here. Reset-and-rebuild on every topology change
    /// (`receivedListWindows`, `layoutChanged`, `sessionChanged`).
    windows_arena: ArenaAllocator.State,

    /// The panes in the current session, mapped by pane ID.
    panes: PanesMap,

    /// Panes pruned by tmux (e.g. the pane process exited) while a child
    /// surface's renderer was still attached (`renderer_mutex != null`). We
    /// must NOT free such a pane's terminal yet: the child surface renders
    /// from it on its own renderer thread, and freeing it out from under that
    /// thread is a use-after-free. We retire the pane here and free it in
    /// `reapRetiredPanes` once the child detaches (its `threadExit` clears
    /// `renderer_mutex`).
    retired_panes: std.ArrayList(*Pane) = .empty,

    /// Resolved display title per window id, fed by the `@*` title format
    /// subscription (see `title_subscription_name`): the active pane's title
    /// (`#T`) while the window name is automatic, the manually chosen window
    /// name (`#W`) once any client has renamed the window
    /// (id=viewer-title-subscription-rename). Values are owned on
    /// `self.alloc` — NOT the windows arena — so they survive list-windows
    /// rebuilds (tmux only re-sends a subscription value when it changes, so
    /// we must retain the last one) and stay bounded to one string per window
    /// even when a pane rewrites its title rapidly. Empty/missing means
    /// "nothing resolved yet; fall back to the window name".
    /// Freed on replace and on deinit.
    pane_titles: PaneTitlesMap = .empty,

    /// Each window's minimized floating panes as the layout subscription
    /// last reported them (`%2 %5 `), owned on `self.alloc` like
    /// `pane_titles` and for the same reason: tmux re-sends only a change.
    /// ROOTSHELL-TMUX (id=tmux-floating-panes)
    minimized_panes: PaneTitlesMap = .empty,

    /// Last title emitted as a `.title` action per window id, owned on
    /// `self.alloc`. One OSC title frame reaches us twice (the pane-output
    /// fingerprint and the `#T` subscription), so `emitWindowTitle` drops a
    /// repeat before it becomes a mailbox message and an app-thread reconcile.
    /// Cleared whenever the app side may need a re-send (full list-windows
    /// rebuild, forced title re-push). ROOTSHELL-TMUX (id=viewer-title-dedupe)
    last_emitted_titles: PaneTitlesMap = .empty,

    /// Whether the pane-title subscription command has been queued yet. We
    /// queue it once, after the first list-windows' capture sequence, so it
    /// trails (rather than interrupts) the startup command flow. The tmux
    /// subscription is client-scoped and persists across session changes; a
    /// replacement viewer (new session) starts false and re-queues it, which
    /// tmux deduplicates by name.
    title_subscription_queued: bool = false,

    /// A full surface reset (`ghostty_surface_tmux_reset`) was requested while a
    /// resync was already in flight, so `forceReset` could not run (it requires
    /// `.command_queue`). The in-flight resync's marker handler (`nextResync`)
    /// honors this by upgrading its rebuild into a full recapture
    /// (`flagAllPanesForReset`), so a lossy discard landing during the resync
    /// probe window is never dropped. Set by `requestReset`; cleared by the honor
    /// point or a real `forceReset`. ROOTSHELL-TMUX (id=viewer-force-reset)
    reset_pending: bool = false,

    /// Preferred window carried by a prioritized discard reset. This survives
    /// the resync probe and is resolved against authoritative topology before
    /// capture work begins. A later select-window updates it so an unrecovered
    /// tab can jump ahead at the next command boundary.
    /// ROOTSHELL-TMUX (id=viewer-active-first-recovery)
    reset_preferred_window: ?usize = null,

    /// A live reset already has valid tmux-version, pause-mode and pane-color
    /// state. Reuse those after the clean-stream marker. Client size is reused
    /// only when the currently stored size was acknowledged by tmux; otherwise
    /// it is re-sent before authoritative topology. Fresh startup/resume retains
    /// the full handshake.
    /// ROOTSHELL-TMUX (id=viewer-active-first-recovery)
    reuse_resync_metadata: bool = false,

    /// The transport dropped, so the client we were talking to is gone. Until a
    /// new one announces itself nothing may be written, probes included: a login
    /// shell could be reading. ROOTSHELL-TMUX (id=viewer-new-client)
    awaiting_client: bool = false,

    /// Pane input and app commands are dropped from the moment a client is lost
    /// until the next one reported its windows. The server may have restarted
    /// and reused our ids for other processes, and input sent before the probe
    /// is answered would leave a sent-FIFO entry for its reply to consume.
    /// ROOTSHELL-TMUX (id=viewer-new-client)
    input_suspended: bool = false,

    /// Times the new client's windows were asked for again.
    /// ROOTSHELL-TMUX (id=viewer-new-client)
    topology_retries: u8 = 0,

    /// Kept panes need their colors reported again: a restarted server has no
    /// report for them, and leaves OSC 10/11 queries unanswered.
    /// ROOTSHELL-TMUX (id=viewer-new-client)
    recolor_kept_panes: bool = false,

    /// The user asked to detach. A resync drops the queued command, so the
    /// marker sends it again, to whichever client is there by then.
    /// ROOTSHELL-TMUX (id=viewer-new-client)
    detach_requested: bool = false,

    /// `%session-changed` arrived during the resync; the marker reports it.
    /// ROOTSHELL-TMUX (id=viewer-new-client)
    resync_session_changed: bool = false,

    /// Last client size whose tracked command tmux acknowledged. Comparing this
    /// with client_cols/client_rows lets a live reset preserve its short path
    /// while still re-sending a resize that resetCommandPipeline dropped or that
    /// arrived during `.resync` (where setClientSize only stores dimensions).
    /// ROOTSHELL-TMUX (id=viewer-active-first-recovery)
    last_applied_client_size: ?struct {
        cols: size.CellCountInt,
        rows: size.CellCountInt,
    } = null,

    /// Incremental, interruptible discard-recovery work. Only one capture/state
    /// step from this scheduler is queued at a time; short recovery-owned setup
    /// batches (such as paired color reports) retain explicit provenance.
    /// Ordinary tracked work already in the queue runs before the next capture.
    /// ROOTSHELL-TMUX (id=viewer-active-first-recovery)
    recovery_jobs: std.ArrayList(RecoveryJob) = .empty,
    recovery_queued: ?RecoveryQueued = null,
    recovery_priority_window: ?usize = null,
    recovery_started: ?std.Io.Timestamp = null,
    recovery_first_window_ready: bool = false,
    /// Include panes created by a cold prioritized resume in the incremental
    /// recovery scheduler instead of the eager all-pane startup batch.
    recovery_new_panes_incrementally: bool = false,

    /// The arena used for the prior action allocated state. This contains
    /// the contents for the actions as well as the actions slice itself.
    action_arena: ArenaAllocator.State,

    /// A single action pre-allocated that we use for single-action
    /// returns (common). This ensures that we can never get allocation
    /// errors on single-action returns, especially those such as `.exit`.
    action_single: [1]Action,

    /// Most recent error this viewer hit, surfaced to the iOS debug snapshot
    /// (`ghostty_surface_tmux_debug_snapshot`) so a defunct viewer can explain
    /// itself. Diagnostic only — sticky (last specific write wins); never reset.
    /// ROOTSHELL-TMUX (id=control-error-code)
    last_error: control.ErrorCode = .none,

    /// ROOTSHELL-TMUX (id=viewer-resync-probe-count): number of resync probes
    /// written but not yet matched to a `%begin/%end` response. The resume path
    /// retries the probe on a cadence (all sends happen during `.resync`); the
    /// first response completes resync, the rest arrive in steady state and must
    /// be dropped WITHOUT consuming a sent-FIFO marker (a raw probe records
    /// none). The stream handler uses this count to gate that drop so it only
    /// looks for stray probe responses while some are actually outstanding —
    /// rather than substring-scanning EVERY steady-state block for the sentinel,
    /// which would drop a real tracked block whose content happens to contain it.
    outstanding_resync_probes: usize = 0,

    /// ROOTSHELL-TMUX (id=tmux-debug-read-progress): optional pointers into
    /// the gateway's debug mirror so pane-lock waits and timeouts are visible
    /// in the iOS debug snapshot. Wired by the stream handler at viewer
    /// creation; null in tests / when the mirror is absent.
    debug_progress: ?DebugProgress = null,

    /// True while the gateway is feeding one pty read chunk, so `next()` leaves
    /// staged `%output` for the chunk-end flush instead of applying it per
    /// notification. False in tests, which drive `next()` directly.
    /// ROOTSHELL-TMUX (id=viewer-output-batch)
    batching: bool = false,

    pub const DebugProgress = struct {
        site: *std.atomic.Value(u8),
        pane: *std.atomic.Value(u32),
        pane_lock_timeouts: *std.atomic.Value(u64),

        /// Values mirror stream_handler.TmuxReadSite.
        pub const site_parsing: u8 = 2;
        pub const site_pane_lock: u8 = 3;
    };

    pub const CommandQueue = CircBuf(Command, undefined);
    const CommandOwner = enum { ordinary, recovery };
    const CommandOwnerQueue = CircBuf(CommandOwner, undefined);

    /// Sentinel printed by the resync probe (`display-message -p`) on a
    /// control-mode RESUME (app relaunch reattaching a live `tmux -CC` over
    /// tssh). The reattached stream may carry buffered output and in-flight
    /// `%begin/%end` blocks from before the relaunch; in `.resync` the viewer
    /// drops everything until it sees this marker echoed back in a command
    /// block, which proves the stream is clean from that point. A stale block
    /// can NEVER contain it (we emit it for the first time on resume), so it is
    /// an unambiguous "stream is clean from here" signal. ROOTSHELL-TMUX
    /// (id=viewer-resync-marker)
    pub const resync_marker = "__ROOTSHELL_TMUX_RESYNC__";

    /// The probe command sent on resume, split around a per-probe random
    /// nonce: the full command is `resync_probe_prefix ++ <nonce> ++
    /// resync_probe_suffix` (built by the stream handler at each write).
    /// `#{session_id}` is evaluated by tmux at runtime (the literal string
    /// carries no per-session value), so the probe's output gives us the
    /// attached session id alongside the marker. We need that id for the
    /// session-scoped `list-panes -s -t $<id>` pane_state command (otherwise
    /// learned only from a `%session-changed`, which does not arrive on a
    /// resume). The nonce rides inside the quoted string AFTER the session id
    /// so `parseResyncSessionId` (which stops at the first non-digit) is
    /// unaffected; its only consumer is the probe-echo detach matcher, which
    /// needs a token that public text can never contain. Plain ASCII (no raw
    /// ESC) so the gateway report stripper leaves it intact. Typed as
    /// `[]const u8` (NOT the inferred `*const [N:0]u8`) so slices concatenate
    /// cleanly for `termio.Message.writeReq`. ROOTSHELL-TMUX
    /// (id=viewer-resync-probe)
    pub const resync_probe_prefix: []const u8 = "display-message -p '" ++ resync_marker ++ " #{session_id} ";
    pub const resync_probe_suffix: []const u8 = "'\n";

    // The probe-echo detach matcher (id=probe-echo-detach) recognizes this
    // probe's shell ECHO as its static needle_prefix followed immediately by
    // the nonce and closing quote; a probe edit that breaks that shape would
    // silently disable dead-shell detach detection. ROOTSHELL-TMUX
    // (id=control-probe-echo)
    comptime {
        const ProbeEchoMatcher = @import("probe_echo.zig").ProbeEchoMatcher;
        assert(std.mem.endsWith(u8, resync_probe_prefix, ProbeEchoMatcher.needle_prefix));
        assert(resync_probe_suffix[0] == '\'');
    }

    /// Whether a written-but-unacked command was tracked (issued by the viewer
    /// through the command_queue) or untracked (a `send-keys` written directly).
    /// ROOTSHELL-TMUX (id=viewer-sent-fifo)
    pub const SentKind = union(enum) { tracked, untracked, snapshot: u3 };
    pub const SentFifo = CircBuf(SentKind, undefined);

    /// Result of classifying an incoming `%begin/%end` block against the
    /// sent-FIFO. `.empty` means we have no record for it (e.g. the startup
    /// attach block, which we never wrote) — caller should fall through to the
    /// normal startup/command handling. ROOTSHELL-TMUX (id=viewer-sent-fifo)
    pub const BlockClass = enum { tracked, untracked, empty };

    pub const PanesMap = std.AutoArrayHashMapUnmanaged(usize, *Pane);
    // ROOTSHELL-TMUX (id=viewer-pane-titles-map): active-pane title (#T) per
    // window id, fed by the `@*:#{pane_title}` subscription. Named so the
    // topology snapshot can resolve the same title precedence (see
    // resolveWindowTitle / Surface_tmux planTmuxReconcile).
    pub const PaneTitlesMap = std.AutoHashMapUnmanaged(usize, []u8);

    const RecoveryJob = struct {
        window_id: usize,
        pane_id: usize,
        /// Number of completed capture steps: primary history/visible, then
        /// alternate history/visible. Four means ready for window pane_state.
        completed: u3 = 0,
        /// Cold resume discovers every already-running server pane as locally
        /// new. Delay its color reports until this prioritized job is selected,
        /// so background panes do not add two round trips ahead of the active
        /// tab. A pane truly created during live recovery reports immediately
        /// at admission instead.
        colors_before_capture: bool = false,
    };

    const RecoveryQueued = struct {
        window_id: usize,
        pane_id: ?usize,
        /// 0...3 are the four capture steps; 4 is window-scoped pane_state.
        step: u3,
        /// A priority change or pane move invalidated this command. Its reply
        /// still has to drain from tmux's serial command stream, but must not be
        /// applied or advance the old job: the pane has to restart at history
        /// to avoid a scrollback gap across the interruption/topology boundary.
        preempted: bool = false,
    };

    pub const Action = union(enum) {
        /// Tmux has closed the control mode connection, we should end
        /// our viewer session in some way.
        exit,

        /// The command stream appears desynchronized but the control connection
        /// is still alive. The caller should force a live resync/rebuild.
        recover,

        /// Send a command to tmux, e.g. `list-windows`. The caller
        /// should not worry about parsing this or reading what command
        /// it is; just send it to tmux as-is. This will include the
        /// trailing newline so you can send it directly.
        command: []const u8,

        /// Windows changed. This may add, remove or change windows. The
        /// caller is responsible for diffing the new window list against
        /// the prior one. Remember that for a given Viewer, window IDs
        /// are guaranteed to be stable. Additionally, tmux (as of Dec 2025)
        /// never reuses window IDs within a server process lifetime.
        windows: []const Window,

        /// The active pane changed in tmux. The caller should update
        /// focus to the specified window and pane. This is emitted in
        /// response to `%window-pane-changed` notifications from tmux.
        ///
        /// Rationale for tmux→Ghostty focus sync: Mitchell's upstream
        /// viewer ignores `%window-pane-changed` because "we handle our
        /// own focus." However, in multi-client scenarios (SSH pair
        /// programming, automation scripts, `tmux select-pane` from
        /// another terminal), the active pane can change externally.
        /// Without this sync, Ghostty's visible focus would diverge
        /// from tmux's actual active pane. We keep bidirectional focus
        /// sync (Ghostty→tmux via `select-pane`, tmux→Ghostty via
        /// this action) to stay consistent in these real-world cases.
        focus: struct {
            window_id: usize,
            pane_id: usize,
        },

        /// A tmux window was renamed. The caller should update the
        /// tab title for the given window ID.
        title: struct {
            window_id: usize,
            /// Window name, stored on the viewer's windows arena.
            /// Valid until the next list-windows refresh.
            name: []const u8,
        },

        /// The tmux session was renamed. The caller should update the
        /// Ghostty window title.
        session_title: struct {
            /// Session name, stored on the viewer's windows arena.
            /// Valid until the next list-windows refresh.
            name: []const u8,
        },

        /// A pane's pause state changed. When `paused` is true, tmux
        /// has stopped sending `%output` for this pane (output is
        /// buffered server-side). The caller should send
        /// `refresh-client -A '%<pane_id>:continue'` to resume, e.g.
        /// when the user switches focus to the paused pane.
        pane_paused: struct {
            pane_id: usize,
            paused: bool,
        },

        /// A pane's mode changed in tmux. This is emitted in response
        /// to `%pane-mode-changed` notifications after querying the
        /// actual mode via `display-message`. The caller can use this
        /// to show visual indicators (e.g., copy mode overlay).
        pane_mode_changed: struct {
            pane_id: usize,
            mode: PaneMode,
        },

        /// A message from the tmux server (via `display-message` or
        /// server-level informational/error messages). The runtime can
        /// surface this in a status bar, toast, or log view.
        message: struct {
            text: []const u8,
        },

        /// Response to an app-issued query command (`queueUserQuery`).
        /// `body` is the raw `%begin/%end` block content (or the `%error`
        /// body when `is_err`), stored on the action arena — valid only
        /// until the next call to `next()`. An empty body with `is_err`
        /// means the query was dropped before tmux answered it (viewer
        /// reset/teardown); the app should fail the pending request.
        /// ROOTSHELL-TMUX (id=viewer-user-query)
        command_response: struct {
            /// App-provided correlation tag, echoed back verbatim.
            tag: u32,
            body: []const u8,
            is_err: bool,
        },

        /// The set of sessions on the tmux server changed (a session was
        /// created or destroyed), or another client attached, detached, or
        /// switched sessions — anything that can change what a session
        /// list UI displays (names, counts, attached flags). The app
        /// should refresh any visible session list. Debounce lives
        /// app-side. ROOTSHELL-TMUX (id=viewer-sessions-changed)
        sessions_changed,

        /// The identity of the session THIS client is attached to.
        /// Emitted when startup completes, on `%session-changed` (a
        /// switch), and on `%session-renamed`. The name is stored on the
        /// windows arena — valid until the next list-windows refresh, so
        /// the caller must copy it. ROOTSHELL-TMUX (id=viewer-session-info)
        session_info: struct {
            id: usize,
            name: []const u8,
        },

        /// A pane requested an OSC 52 clipboard SET. The caller should write
        /// `data` (still base64-encoded) to the system clipboard. `kind` is the
        /// selection ('c'/'s'/'p'). `data` is stored on the action arena — valid
        /// only until the next call to `next()`. ROOTSHELL-TMUX
        /// (id=viewer-clipboard)
        pane_clipboard_write: struct {
            kind: u8,
            data: []const u8,
        },

        pub fn format(self: Action, writer: *std.Io.Writer) !void {
            const T = Action;
            const info = @typeInfo(T).@"union";

            try writer.writeAll(@typeName(T));
            if (info.tag_type) |TagType| {
                try writer.writeAll("{ .");
                try writer.writeAll(@tagName(@as(TagType, self)));
                try writer.writeAll(" = ");

                inline for (info.field_names, info.field_types) |u_name, u_type| {
                    if (self == @field(TagType, u_name)) {
                        const value = @field(self, u_name);
                        switch (u_type) {
                            []const u8 => try writer.print("\"{s}\"", .{std.mem.trim(u8, value, " \t\r\n")}),
                            else => try writer.print("{any}", .{value}),
                        }
                    }
                }

                try writer.writeAll(" }");
            }
        }
    };

    pub const Input = union(enum) {
        /// Data from tmux was received that needs to be processed.
        tmux: control.Notification,
    };

    pub const Window = struct {
        id: usize,
        width: usize,
        height: usize,
        layout: Layout,
        /// Active pane for this tmux window. In list-windows context,
        /// `pane_id` is the active pane for the window.
        active_pane_id: usize = 0,
        /// tmux window index (display order; may be non-contiguous). The app
        /// sorts its tmux tabs by this so new-window -a / move-window /
        /// swap-window are reflected. ROOTSHELL-TMUX (id=tmux-window-order)
        index: usize = 0,
        /// True when the window is zoomed (one pane shown fullscreen). The
        /// zoomed pane is the window's active pane (`active_pane_id`). Set from
        /// `#{window_zoomed_flag}` (list-windows) and the `Z` flag of
        /// `%layout-change`. ROOTSHELL-TMUX (id=tmux-zoom)
        zoomed: bool = false,
        /// The pane shown fullscreen while zoomed, from the visible layout
        /// (JSON layouts only; the active pane may instead be a floating pane
        /// kept above the zoom). Null falls back to `active_pane_id`.
        /// ROOTSHELL-TMUX (id=tmux-floating-panes)
        zoomed_pane_id: ?usize = null,
        /// What the last applied layout looked like (layout, visible layout,
        /// zoom), so a layout subscription value already applied by
        /// `%layout-change` is skipped. ROOTSHELL-TMUX (id=tmux-floating-panes)
        layout_hash: u64 = 0,
        /// Window name from tmux (e.g., "bash", "vim"). Stored on the
        /// shared windows arena and valid until the next list-windows
        /// refresh. Empty slice if not yet known.
        name: []const u8 = "",
    };

    /// ROOTSHELL-TMUX (id=viewer-pane-osc): a per-pane OSC event captured from
    /// live `%output` and forwarded to the pane's OWN child surface (progress
    /// OSC 9;4, pwd OSC 7, desktop notification OSC 9/777). Terminal-layer type
    /// (no apprt dependency); `termio/Tmux.zig` turns it into the matching
    /// `apprt.surface.Message`. Strings are borrowed for the duration of the
    /// post call only (the message-builder copies them synchronously).
    pub const PaneOscEvent = union(enum) {
        progress: osc.Command.ProgressReport,
        pwd: []const u8,
        notification: struct { title: []const u8, body: []const u8 },
        /// OSC 7501; borrows the pane parser buffer. ROOTSHELL-TMUX
        /// (id=viewer-pane-program-status)
        program_status: osc.Command.ProgramStatus.Report,
        /// The pane title changed in a flush that drew nothing.
        /// ROOTSHELL (id=nonvisual-output)
        retitled,
    };

    pub const Pane = struct {
        /// I/O implementation used for this pane's renderer mutex.
        /// ROOTSHELL-TMUX (id=viewer-io)
        io: std.Io,

        terminal: Terminal,
        stream: TerminalStream,

        /// Cmd+K moved the primary grid's rows without moving them on the
        /// server. Keep its live (and saved) cursor with those rows until
        /// we replay the primary grid. Protected by the renderer mutex.
        primary_locally_cleared: bool = false,

        /// Cell pixel size reported by the child surface's renderer (its font
        /// cell metrics), forwarded through `Tmux.updateViewerPaneCell` on every
        /// child resize. Zero until a child has attached and reported. Used to
        /// derive the pane terminal's `width_px`/`height_px` (see
        /// `recomputePixelSize`) so auto-sized iTerm2 images (imgcat) and
        /// `CSI 14/16/18 t` cell-size replies work — the gateway never sizes the
        /// pane terminal in pixels, only in cells. ROOTSHELL-TMUX
        /// (id=tmux-pane-pixel-geometry)
        cell_width: u32 = 0,
        cell_height: u32 = 0,

        /// Mutex protecting concurrent access to `terminal`. This is set
        /// by the child surface's tmux backend during `threadEnter` to
        /// point at the child's `renderer_state.mutex`. Before it is set
        /// (null), no child renderer is reading, so no locking is needed.
        ///
        /// The viewer acquires this mutex in all terminal-write paths
        /// (`receivedOutput`, `receivedPaneHistory`, `receivedPaneState`) to
        /// coordinate with the child surface's
        /// renderer thread.
        renderer_mutex: ?*std.Io.Mutex = null,

        /// Opaque wake callback registered by the child surface's tmux
        /// backend in `Tmux.threadEnter` (cleared in `threadExit`). The viewer
        /// invokes it after writing to `terminal` so the child surface's
        /// renderer thread is woken to draw the new content. The child's own
        /// IO thread (the tmux backend) never processes this output, so
        /// without an explicit wake the pane would not repaint until some
        /// unrelated event. Kept opaque (a fn pointer + context) so the
        /// terminal layer stays decoupled from the IO/renderer/xev layer.
        wake_ctx: ?*anyopaque = null,
        wake_fn: ?*const fn (?*anyopaque) void = null,

        /// ROOTSHELL-TMUX (id=viewer-pane-osc): cross-thread post of a per-pane
        /// OSC event to THIS pane's own child surface mailbox. Published by the
        /// child in `attachRenderer` and cleared in `detachRenderer`, exactly
        /// like `wake_ctx`/`wake_fn` — the gateway loads them with acquire inside
        /// a `lockRenderer` window and the `renderer_users` drain keeps `ctx`
        /// (the child's io) valid for the call. Null when no child is attached.
        osc_post_ctx: ?*anyopaque = null,
        osc_post_fn: ?*const fn (?*anyopaque, PaneOscEvent) void = null,

        /// True from the moment this pane's terminal is created (io thread,
        /// `initLayout`) until a child surface attaches its renderer
        /// (`Tmux.threadEnter` clears it). While true, a child surface for this
        /// pane is "en route": the reconcile op has been (or will be) emitted but
        /// the child hasn't bound yet, so `renderer_mutex` is still null. The
        /// viewer must NOT free the pane in this window or the child later binds
        /// to freed memory (the `tmux -CC attach` / `%session-changed` crash).
        /// All free paths treat this like `renderer_mutex != null`.
        pending_attach: bool = false,

        /// Keep-alive holds, independent of renderer-attach state. Taken by (a)
        /// in-flight topology snapshots / reconcile payloads that carry a RAW
        /// pointer to this pane across to the app (and Swift) threads, and (b) the
        /// in-progress child detach (`detachRenderer` holds one across its whole
        /// flush/clear/drain so a concurrent release can't reap the pane mid-detach
        /// — id=viewer-detach-hold). Independent of attach state because an
        /// existing pane's child can detach (clearing `renderer_mutex`) WHILE a
        /// reconcile payload still references the pane, so attach state alone
        /// cannot guard the pointer. Acquired on the IO thread when a snapshot/payload captures
        /// the pointer; released on the app thread when that snapshot/payload is
        /// freed. While > 0 no free path may destroy the pane (see `isRetained`).
        /// Accessed from both threads — always via the atomic helpers below.
        /// ROOTSHELL-TMUX (id=viewer-snapshot-refcount)
        snapshot_refs: usize = 0,

        /// Count of gateway IO-thread accesses currently inside the
        /// `lockRenderer`/`unlockRenderer` window (load `renderer_mutex` -> lock ->
        /// write terminal -> unlock). The child's `detachRenderer` clears
        /// `renderer_mutex` then drains this to zero before returning, so a gateway
        /// that loaded the mutex pointer just before the clear cannot lock the
        /// (about-to-be-freed) child mutex, nor read the (about-to-be-reaped)
        /// terminal, after detach completes. Incremented only by the gateway IO
        /// thread (single writer, so 0 or 1), read by the child IO thread; seq_cst
        /// throughout to order it against the `renderer_mutex` store/load. See
        /// `lockRenderer`. ROOTSHELL-TMUX (id=viewer-renderer-users-drain)
        renderer_users: usize = 0,

        /// Orphan-graveyard linkage. ROOTSHELL-TMUX (id=viewer-orphan-graveyard):
        /// when the viewer is torn down (`%exit` / `.broken` / `%session-changed`)
        /// while this pane is still retained (a child renderer or an in-flight
        /// snapshot/payload references it), ownership transfers to the
        /// process-global graveyard list instead of leaking — the LAST holder to
        /// release (child `threadExit` or snapshot/payload deinit) reaps it. Only
        /// touched under `orphan_mutex`, so plain (non-atomic) fields are fine.
        orphan_next: ?*Pane = null,
        orphan_alloc: ?Allocator = null,

        // ROOTSHELL-TMUX (id=viewer-pane-atomics): the four fields above
        // (`renderer_mutex`, `wake_ctx`, `wake_fn`, `pending_attach`) form a
        // cross-thread handshake between the gateway (parent) IO thread that owns
        // this Viewer and the child surface's IO thread (`Tmux.threadEnter` /
        // `threadExit`). On weakly-ordered targets (ARM64 / Apple Silicon, the
        // shipping target) plain stores have no inter-thread ordering, so the
        // gateway could observe `pending_attach == false` before the matching
        // `renderer_mutex` write (free-guard frees a pane the child is binding) or
        // `wake_fn` set while `wake_ctx` is still null (wake deref of null). ALL
        // access goes through the methods below, which publish with release and
        // consume with acquire so a half-built handshake is never observed.
        //
        // The teardown LIFETIME window (the child surface freeing its
        // `renderer_state` mutex + wake target while a gateway still references
        // them) is closed by `detachRenderer`: it flushes the renderer, clears the
        // handshake, then DRAINS in-flight gateway accesses via the
        // `renderer_users` counter (id=viewer-renderer-users-drain) so no gateway
        // can lock the freed mutex or read the reaped terminal after detach
        // returns. Gateway terminal access must go through `lockRenderer` /
        // `unlockRenderer` for that drain to be correct.

        /// Whether this pane has been fully initialized with captured
        /// content and terminal state from tmux. Output notifications
        /// are suppressed until this is true to avoid displaying
        /// partial/stale data before the capture-pane sequence completes.
        initialized: bool = false,

        // Output suppressed during the legacy incremental capture means its
        // history/visible/state can describe different instants. Repair that
        // pane with one atomic server-side snapshot before releasing live output.
        capture_dirty: bool = false,
        snapshot_requested: bool = false,
        pending_snapshot: ?CaptureTransaction = null,

        // ROOTSHELL-TMUX (id=viewer-pane-bounded-lock): deferred work for a
        // pane whose renderer mutex was contended past its budget. The
        // control channel must NEVER block indefinitely on a pane renderer
        // (a stuck pane renderer would starve every other pane AND all
        // command replies — the attach-wedge bug), so contended writes spill
        // here and are applied at the next successful lock window
        // (`flushPaneDeferred`). All fields are touched only by the thread
        // holding `Termio.tmux_mutex`, so they stay plain (non-atomic).

        /// Unescaped `%output` bytes, contiguous in arrival order. `staged`
        /// says which step owns which run. ROOTSHELL-TMUX
        /// (id=viewer-output-batch)
        pending_vt: std.ArrayList(u8) = .empty,

        /// Pane work awaiting a renderer-lock window, in ARRIVAL ORDER. Output
        /// and resizes interleave, so a resize must not be collapsed to "the
        /// latest size": bytes written before it were produced for the old
        /// grid and reinterpret wrongly at the new width.
        /// ROOTSHELL-TMUX (id=viewer-output-batch)
        staged: std.ArrayList(StagedOp) = .empty,

        /// Staged work overflowed its cap or could not be recorded; the next
        /// successful lock window re-fetches the pane's visible content from
        /// tmux (the source of truth) instead of replaying a hole.
        pending_dropped: bool = false,

        /// The grid size tmux last reported for this pane, independent of what
        /// the terminal is currently at. Every path that discards `staged`
        /// (an overflow, a snapshot recovery) would otherwise lose an unapplied
        /// resize and strand the pane at its old width; recovery reconciles
        /// against this instead. ROOTSHELL-TMUX (id=viewer-output-batch)
        grid_size: PaneSize,

        /// The size in effect when `staged` became non-empty, i.e. the grid the
        /// journal's first bytes were produced for. A capture snapshot that
        /// lands in front of the journal must reflow to THIS, not to the final
        /// size, or the journal's early output replays at a width it never saw.
        /// Meaningless while `staged` is empty.
        /// ROOTSHELL-TMUX (id=viewer-output-batch)
        staged_base_size: PaneSize,

        /// Capture-reply retries consumed after renderer-lock timeouts
        /// (capture replies are re-queued rather than copied; bounded so a
        /// permanently-stuck pane renderer can't loop forever).
        capture_retries: u8 = 0,

        /// This pane's slice of the last session-scoped pane_state reply
        /// timed out on the renderer lock; the completion arm must not mark
        /// it initialized (the alt-screen swap is gated on !initialized) and
        /// re-queues a pane_state to revisit it.
        state_pending: bool = false,

        /// A history/visible capture for this pane timed out on the renderer
        /// lock and its retry suffix (capture(s) + trailing pane_state) is
        /// still queued. The completion arm must not mark the pane
        /// initialized off an EARLIER pane_state — live %output would
        /// interleave before the retry replay. Cleared when a capture for
        /// this pane succeeds or gives up.
        ///
        /// KNOWN IMPRECISION (accepted): an already-queued OLDER capture for
        /// this pane can succeed first and clear the flag before the retry
        /// suffix lands, letting an earlier pane_state initialize the pane.
        /// This is convergent, not corrupting: retried captures are FRESH
        /// (tmux re-captures at execution, including any interleaved live
        /// output) and receivedPaneHistory clears screen+scrollback before
        /// replaying, so the suffix re-establishes a consistent state. Cost
        /// is a brief redraw, vs. generation-tracking complexity.
        capture_pending: bool = false,

        /// A pause-after recapture is in flight for this pane: the `%pause`
        /// handler parked it uninitialized and queued the
        /// history/visible/state batch to recover the output tmux discarded
        /// on pause. Distinguishes a pause-recapture uninit from a STARTUP
        /// uninit (which never set this), so a re-pause mid-recapture can be
        /// scheduled (`recapture_again`) instead of dropped. Cleared when the
        /// pane is finally re-initialized. ROOTSHELL-TMUX
        /// (id=pause-after-recover)
        pause_recapture: bool = false,

        /// The pane paused AGAIN while a pause-recapture was still in flight,
        /// so tmux discarded a fresh gap that the in-flight batch may not
        /// cover. The pane_state completion arm re-runs the recapture
        /// (instead of initializing) when it would otherwise mark this pane
        /// initialized, then clears this. Self-healing: as long as pauses
        /// keep arriving, recaptures keep being scheduled; the final batch
        /// initializes the pane. ROOTSHELL-TMUX (id=pause-after-recover)
        recapture_again: bool = false,

        /// A full surface RESET (`forceReset`, `ghostty_surface_tmux_reset`) has
        /// flagged this pane for re-capture. Unlike the wedge `forceResync` —
        /// which preserves `self.panes` and so reuses every pane with NO
        /// recapture — the reset path force-recaptures every pane to recover from
        /// a lossy reconnect that dropped bytes mid-`%output`/control block. The
        /// post-resync `syncLayouts` reads-and-clears this: a reused pane carrying
        /// it is captured (history+visible+state, self-clearing via
        /// `eraseDisplay`) instead of skipped. Read/cleared for ALL panes in
        /// `syncLayouts`, so it never leaks into a later wedge resync.
        /// ROOTSHELL-TMUX (id=viewer-force-reset)
        reset_recapture: bool = false,

        /// This pane belongs to an incremental full-reset recovery job. Any
        /// unrelated session-wide pane_state must leave it uninitialized; only
        /// its own window-scoped state command may release live output.
        /// ROOTSHELL-TMUX (id=viewer-active-first-recovery)
        recovery_pending: bool = false,

        /// Whether this pane is currently paused by tmux. When true,
        /// tmux is buffering output server-side and not sending
        /// `%output` for this pane. Set by `%pause` notification,
        /// cleared by `%continue`.
        paused: bool = false,

        /// The current mode of this pane as reported by tmux. Updated
        /// via `display-message -p '#{pane_mode}'` queries triggered by
        /// `%pane-mode-changed` notifications.
        mode: PaneMode = .normal,

        /// Replies in request order. Only live streams install the router.
        /// Only filter replies to requests that tmux could have dispatched.
        responses: std.ArrayList(struct { data: []const u8, tmux_may_reply: bool }) = .empty,

        /// OSC 52 clipboard SET requests captured from this pane's live
        /// `%output`. ROOTSHELL-TMUX (id=viewer-clipboard): tmux relays the
        /// app's raw OSC 52 bytes (a control client has no tty for tmux to set
        /// the clipboard itself), so the pane stream's `clipboard_write` effect
        /// buffers each here. Drained after every `%output` feed and emitted as
        /// `pane_clipboard_write` actions routed to the app's clipboard. Each
        /// entry owns a copy of the still-base64-encoded payload.
        clipboard_writes: std.ArrayList(struct { kind: u8, data: []const u8 }) = .empty,

        /// Each layer of tmux passthrough has its own VT parser on this same
        /// terminal. Allocate on first use and keep unfinished sequences across
        /// envelopes. Bound nesting as well as the number of retained streams.
        /// ROOTSHELL-TMUX (id=streamterm-tmux-passthrough)
        passthrough: [8]?*TerminalStream = @splat(null),
        passthrough_depth: usize = 0,

        /// While the pane has left a DCS early, tmux is still consuming its
        /// payload. Its ESC escape state can straddle output records.
        tmux_dcs_esc: bool = false,
        tmux_dcs_deadline_ms: i64 = 0,
        /// Index of the original C1-terminated query's reply, only while
        /// still buffered. Later queries inside the same DCS are independent.
        tmux_dcs_reply: ?usize = null,

        /// ROOTSHELL-TMUX (id=alt-screen-fix): deferred `capture-pane` VISIBLE
        /// captures, stashed by `receivedPaneVisible` and applied to the correct
        /// FINAL terminal screen by `receivedPaneState` once `alternate_on` is
        /// known. `*_primary` is the no-`-a` capture (the active grid: the
        /// alt-screen app when the pane is in its alternate screen, else the
        /// normal screen); `*_alternate` is the `-a` capture (the saved grid: the
        /// normal screen's last visible row(s), empty when no alternate screen).
        /// Routing them here — instead of the old whole-`Screen` pointer swap —
        /// keeps the normal-screen scrollback (captured by the no-`-a`
        /// `pane_history` into `.primary`, which has the real scrollback budget)
        /// from being stranded on the 0-scrollback alternate screen. Each is an
        /// owned copy of the still-encoded visible bytes; freed after application
        /// in `receivedPaneState`, or in `Pane.deinit`.
        captured_visible_primary: ?[]const u8 = null,
        captured_visible_alternate: ?[]const u8 = null,

        /// Child IO thread (`Tmux.threadEnter`): publish the attach handshake.
        /// Stores the wake context/fn and renderer mutex with release ordering,
        /// then clears `pending_attach` LAST, so a gateway acquire-load that sees
        /// `!pending_attach` is guaranteed to also see `renderer_mutex`, and one
        /// that sees `wake_fn` is guaranteed to also see `wake_ctx`.
        /// ROOTSHELL-TMUX (id=viewer-pane-atomics)
        pub fn attachRenderer(
            self: *Pane,
            mutex: *std.Io.Mutex,
            wake_ctx: *anyopaque,
            wake_fn: *const fn (?*anyopaque) void,
            osc_post_ctx: *anyopaque,
            osc_post_fn: *const fn (?*anyopaque, PaneOscEvent) void,
        ) void {
            @atomicStore(?*anyopaque, &self.wake_ctx, wake_ctx, .release);
            @atomicStore(?*const fn (?*anyopaque) void, &self.wake_fn, wake_fn, .release);
            // Same publish ordering as wake (ctx before fn): a gateway that
            // acquire-loads a non-null fn is guaranteed to see ctx.
            // ROOTSHELL-TMUX (id=viewer-pane-osc)
            @atomicStore(?*anyopaque, &self.osc_post_ctx, osc_post_ctx, .release);
            @atomicStore(?*const fn (?*anyopaque, PaneOscEvent) void, &self.osc_post_fn, osc_post_fn, .release);
            @atomicStore(?*std.Io.Mutex, &self.renderer_mutex, mutex, .release);
            @atomicStore(bool, &self.pending_attach, false, .release);
        }

        /// Child IO thread (`Tmux.threadExit`): tear down the attach handshake so
        /// the gateway stops accessing this pane and the child can free its
        /// renderer_state (mutex + wake target) without a use-after-free.
        ///
        /// 1. FLUSH the renderer thread while `renderer_mutex` is STILL registered
        ///    (the pane stays retained, so a concurrent snapshot/payload release
        ///    cannot reap it mid-flush): lock/unlock the mutex the renderer reads
        ///    this pane's terminal under, draining any in-flight render read.
        /// 2. Clear the handshake — `wake_fn` first so a concurrent wake skips,
        ///    then the mutex so future gateway loads see null and won't lock.
        /// 3. DRAIN: spin until `renderer_users` hits 0, so a gateway that loaded
        ///    the mutex pointer just BEFORE step 2 and is mid `lockRenderer` cannot
        ///    lock the (about-to-be-freed) mutex nor read the (about-to-be-reaped)
        ///    terminal after we return. seq_cst orders the drain against the
        ///    `renderer_mutex` store and the gateway's increment+load. Bounded: the
        ///    gateway is a single thread, so at most one access is outstanding.
        ///
        /// Closes the renderer-mutex / terminal lifetime gap (findings: a gateway
        /// that already loaded the mutex but had not locked it). ROOTSHELL-TMUX
        /// (id=viewer-renderer-users-drain)
        pub fn detachRenderer(self: *Pane) void {
            // (0) Hold a keep-alive ref for the WHOLE detach. Once we null
            // `renderer_mutex` below, `isRetained` drops the child reason, and a
            // concurrent snapshot/payload `releaseSnapshotRef` (app thread) could
            // see the snapshot count hit 0 and reap this pane out from under us
            // while we are still flushing / draining `self`. This ref keeps
            // `isRetained` true throughout (detach is itself a retention reason),
            // and releasing it at the end performs the FINAL reap (last-releaser-
            // frees) once the detach/drain handoff is complete. ROOTSHELL-TMUX
            // (id=viewer-detach-hold). Entry is safe: `renderer_mutex` is still set
            // here (this child is attached), so the pane is retained right now.
            self.acquireSnapshotRef();

            const mutex = @atomicLoad(?*std.Io.Mutex, &self.renderer_mutex, .seq_cst);
            if (mutex) |m| {
                m.lockUncancelable(self.io);
                m.unlock(self.io);
            }
            @atomicStore(?*const fn (?*anyopaque) void, &self.wake_fn, null, .release);
            @atomicStore(?*anyopaque, &self.wake_ctx, null, .release);
            // Clear the OSC post handshake the same way (fn first), so a
            // concurrent gateway post skips. ROOTSHELL-TMUX (id=viewer-pane-osc)
            @atomicStore(?*const fn (?*anyopaque, PaneOscEvent) void, &self.osc_post_fn, null, .release);
            @atomicStore(?*anyopaque, &self.osc_post_ctx, null, .release);
            @atomicStore(?*std.Io.Mutex, &self.renderer_mutex, null, .seq_cst);
            while (@atomicLoad(usize, &self.renderer_users, .seq_cst) > 0) {
                std.atomic.spinLoopHint();
            }

            // Release the detach hold. If it was the pane's last hold (an orphan
            // whose viewer is gone, with no child and no other snapshot/payload
            // refs), this reaps `self`. `self` may be freed here; do not touch it
            // afterward.
            self.releaseSnapshotRef();
        }

        /// Gateway IO thread: enter the renderer-access window for a terminal
        /// write — register as a `renderer_users` user (seq_cst so `detachRenderer`
        /// observes it), load `renderer_mutex`, and lock it if a child is attached.
        /// Returns the locked mutex (or null). MUST be paired with
        /// `unlockRenderer`. ROOTSHELL-TMUX (id=viewer-renderer-users-drain)
        pub fn lockRenderer(self: *Pane) ?*std.Io.Mutex {
            _ = @atomicRmw(usize, &self.renderer_users, .Add, 1, .seq_cst);
            const m = @atomicLoad(?*std.Io.Mutex, &self.renderer_mutex, .seq_cst);
            if (m) |mu| mu.lockUncancelable(self.io);
            return m;
        }

        /// Gateway IO thread: leave the renderer-access window opened by
        /// `lockRenderer` — unlock the mutex (if any) then drop the
        /// `renderer_users` registration. ROOTSHELL-TMUX
        /// (id=viewer-renderer-users-drain)
        pub fn unlockRenderer(self: *Pane, m: ?*std.Io.Mutex) void {
            if (m) |mu| mu.unlock(self.io);
            _ = @atomicRmw(usize, &self.renderer_users, .Sub, 1, .seq_cst);
        }

        /// Recompute the pane terminal's pixel geometry from its current cell
        /// grid and the child surface's reported cell size. No-op until a child
        /// has reported a cell size. Without this the pane terminal has
        /// `width_px == height_px == 0`, which makes an auto-sized Kitty/iTerm2
        /// placement collapse to a 0x0 grid (`Placement.gridSize` divides by the
        /// per-cell pixel size) — so imgcat images render invisibly. Caller must
        /// hold the pane renderer lock (the gateway reads `width_px` while
        /// dispatching images under the same lock). ROOTSHELL-TMUX
        /// (id=tmux-pane-pixel-geometry)
        pub fn recomputePixelSize(self: *Pane) void {
            if (self.cell_width == 0 or self.cell_height == 0) return;
            self.terminal.width_px = @as(u32, @intCast(self.terminal.cols)) * self.cell_width;
            self.terminal.height_px = @as(u32, @intCast(self.terminal.rows)) * self.cell_height;
        }

        /// The pane's cell size for `Terminal.Resize.cell_size_px`, or null
        /// when we don't know it yet (the gateway sizes panes in cells only,
        /// so the app may not have pushed a cell size yet). Null leaves the
        /// terminal's pixel geometry untouched, matching `recomputePixelSize`.
        /// ROOTSHELL-TMUX (id=tmux-pane-pixel-geometry)
        pub fn cellSizePx(self: *const Pane) @FieldType(Terminal.Resize, "cell_size_px") {
            if (self.cell_width == 0 or self.cell_height == 0) return null;
            return .{ .width = self.cell_width, .height = self.cell_height };
        }

        /// Result of a bounded renderer-lock attempt. `.acquired` (with the
        /// possibly-null mutex) must be paired with `unlockRenderer`;
        /// `.timeout` has already dropped the `renderer_users` registration
        /// and must NOT be unlocked. ROOTSHELL-TMUX (id=viewer-pane-bounded-lock)
        pub const BoundedLock = union(enum) {
            acquired: ?*std.Io.Mutex,
            timeout,
        };

        /// Like `lockRenderer` but gives up after `budget_ns` instead of
        /// blocking indefinitely. The control channel calls this for every
        /// pane-terminal write so a stuck pane renderer (holding its mutex
        /// across a blocked frame) can never starve the channel; contended
        /// work spills to the pane's pending state instead. Preserves the
        /// `renderer_users` retain/drain protocol: the registration is held
        /// for the whole attempt (so `detachRenderer` cannot free the mutex
        /// under our tryLock) and dropped on timeout. ROOTSHELL-TMUX
        /// (id=viewer-pane-bounded-lock)
        pub fn lockRendererBounded(self: *Pane, budget_ns: u64) BoundedLock {
            _ = @atomicRmw(usize, &self.renderer_users, .Add, 1, .seq_cst);
            const m = @atomicLoad(?*std.Io.Mutex, &self.renderer_mutex, .seq_cst);
            const mu = m orelse return .{ .acquired = null };
            if (mu.tryLock()) return .{ .acquired = m };

            // Spin first: contention is usually a renderer microseconds from
            // releasing, which a 1ms sleep vastly overshoots. Budget 0 means
            // "pure tryLock", so it skips even this.
            if (budget_ns == 0) {
                _ = @atomicRmw(usize, &self.renderer_users, .Sub, 1, .seq_cst);
                return .timeout;
            }
            for (0..lock_spin_attempts) |_| {
                std.atomic.spinLoopHint();
                if (mu.tryLock()) return .{ .acquired = m };
            }

            const started: std.Io.Timestamp = .now(self.io, .awake);
            while (started.durationTo(.now(self.io, .awake)).nanoseconds < budget_ns) {
                std.Io.sleep(self.io, .fromNanoseconds(std.time.ns_per_ms), .awake) catch {};
                if (mu.tryLock()) return .{ .acquired = m };
            }
            _ = @atomicRmw(usize, &self.renderer_users, .Sub, 1, .seq_cst);
            return .timeout;
        }

        /// Gateway IO thread: whether a child renderer is attached OR en route,
        /// in which case this pane's terminal must NOT be freed. Loads
        /// `pending_attach` with acquire FIRST: if the child has cleared it, the
        /// paired release store guarantees the `renderer_mutex` it published is
        /// visible to the subsequent load. Reading `renderer_mutex` first could
        /// observe a stale null and free a pane the child is mid-bind on.
        pub fn isHeldByChild(self: *const Pane) bool {
            if (@atomicLoad(bool, &self.pending_attach, .acquire)) return true;
            return @atomicLoad(?*std.Io.Mutex, &self.renderer_mutex, .acquire) != null;
        }

        /// Gateway IO thread: invoke the child's wake callback if one is
        /// registered (after writing to this pane's terminal).
        pub fn wake(self: *const Pane) void {
            const f = @atomicLoad(?*const fn (?*anyopaque) void, &self.wake_fn, .acquire);
            if (f) |func| func(@atomicLoad(?*anyopaque, &self.wake_ctx, .acquire));
        }

        /// Gateway IO thread: forward a per-pane OSC event to the child surface's
        /// mailbox if a child is attached. MUST be called inside a
        /// `lockRenderer`/`unlockRenderer` window so the `renderer_users` drain
        /// keeps the child io (`ctx`) alive for the call (the effect that calls
        /// this fires during `receivedOutput`'s `nextSlice`, which holds it).
        /// ROOTSHELL-TMUX (id=viewer-pane-osc)
        pub fn postOscEvent(self: *const Pane, event: PaneOscEvent) void {
            const f = @atomicLoad(?*const fn (?*anyopaque, PaneOscEvent) void, &self.osc_post_fn, .acquire);
            if (f) |func| func(@atomicLoad(?*anyopaque, &self.osc_post_ctx, .acquire), event);
        }

        /// Gateway IO thread: clear the en-route flag (reset paths). The
        /// creation-time `pending_attach = true` initializer runs before the pane
        /// is published into `panes`, so it stays a plain store.
        pub fn clearPendingAttach(self: *Pane) void {
            @atomicStore(bool, &self.pending_attach, false, .release);
        }

        /// Take a hold for an in-flight snapshot/payload that captured a raw
        /// pointer to this pane (IO thread, at snapshot/payload build). Pairs
        /// with `releaseSnapshotRef`. ROOTSHELL-TMUX (id=viewer-snapshot-refcount)
        pub fn acquireSnapshotRef(self: *Pane) void {
            _ = @atomicRmw(usize, &self.snapshot_refs, .Add, 1, .acq_rel);
        }

        /// Drop a hold taken by `acquireSnapshotRef` (app thread, when the
        /// snapshot/payload is freed). After this returns the IO thread may
        /// destroy the pane if nothing else retains it, so the caller must not
        /// touch the pane again. ROOTSHELL-TMUX (id=viewer-snapshot-refcount)
        pub fn releaseSnapshotRef(self: *Pane) void {
            // Read while the hold still keeps `self` alive.
            const io = self.io;
            _ = @atomicRmw(usize, &self.snapshot_refs, .Sub, 1, .acq_rel);
            // May now be a fully-released orphan whose viewer is gone — reap it.
            // After this `self` may be freed; do not touch it again.
            reapOrphan(io, self);
        }

        /// Whether any in-flight snapshot/payload still holds this pane.
        pub fn hasSnapshotRefs(self: *const Pane) bool {
            return @atomicLoad(usize, &self.snapshot_refs, .acquire) > 0;
        }

        /// Whether this pane must NOT be freed: a child renderer is attached or
        /// en route, OR an in-flight snapshot/payload still references its raw
        /// pointer. Every viewer free path checks this. ROOTSHELL-TMUX
        /// (id=viewer-snapshot-refcount)
        pub fn isRetained(self: *const Pane) bool {
            return self.isHeldByChild() or self.hasSnapshotRefs();
        }

        fn deinitStreams(self: *Pane) void {
            self.tmux_dcs_esc = false;
            self.tmux_dcs_deadline_ms = 0;
            self.tmux_dcs_reply = null;
            assert(self.passthrough_depth == 0);
            for (&self.passthrough) |*slot| {
                const stream = slot.* orelse break;
                stream.deinit();
                self.terminal.gpa().destroy(stream);
                slot.* = null;
            }
            self.stream.deinit();
        }

        fn clearResponses(self: *Pane, alloc: Allocator) void {
            for (self.responses.items) |reply| alloc.free(reply.data);
            self.responses.clearRetainingCapacity();
            self.tmux_dcs_reply = null;
        }

        pub fn deinit(self: *Pane, alloc: Allocator) void {
            if (self.pending_snapshot) |*snapshot| snapshot.deinit(alloc);
            self.clearResponses(alloc);
            self.responses.deinit(alloc);
            for (self.clipboard_writes.items) |cw| alloc.free(cw.data);
            self.clipboard_writes.deinit(alloc);
            // ROOTSHELL-TMUX (id=alt-screen-fix): deferred visible captures.
            if (self.captured_visible_primary) |b| alloc.free(b);
            if (self.captured_visible_alternate) |b| alloc.free(b);
            self.pending_vt.deinit(alloc); // ROOTSHELL-TMUX (id=viewer-pane-bounded-lock)
            self.staged.deinit(alloc); // ROOTSHELL-TMUX (id=viewer-output-batch)
            self.deinitStreams();
            self.terminal.deinit(alloc);
        }
    };

    pub const PaneSize = struct {
        cols: size.CellCountInt,
        rows: size.CellCountInt,
    };

    /// One staged pane operation. `.output` names a run of `pending_vt` rather
    /// than owning bytes.
    ///
    /// Keep one entry per notification. The live streams carry partial VT
    /// sequences across records, and resizes stay in arrival order.
    /// ROOTSHELL-TMUX (id=viewer-output-batch, id=streamterm-tmux-passthrough)
    pub const StagedOp = union(enum) {
        output: usize,
        resize: PaneSize,
    };

    pub const PaneMode = enum {
        /// Normal terminal mode (no special mode active).
        normal,
        /// Copy mode — tmux's scrollback/selection mode.
        copy,
        /// View mode — read-only copy mode (e.g., from `capture-pane -e`).
        view,

        /// Parse a tmux `#{pane_mode}` string into this enum.
        /// Empty string = normal, "copy-mode" = copy, "view-mode" = view.
        /// Unknown mode names are logged and treated as normal.
        pub fn fromString(s: []const u8) PaneMode {
            if (s.len == 0) return .normal;
            if (std.mem.eql(u8, s, "copy-mode")) return .copy;
            if (std.mem.eql(u8, s, "view-mode")) return .view;
            log.info("unknown pane mode: {s}", .{s});
            return .normal;
        }
    };

    /// Initialize a new viewer.
    ///
    /// The given allocator is used for all internal state. You must
    /// call deinit when you're done with the viewer to free it.
    pub fn init(
        io: std.Io,
        alloc: Allocator,
        client_cols: size.CellCountInt,
        client_rows: size.CellCountInt,
    ) Allocator.Error!Viewer {
        // Create our initial command queue
        var command_queue: CommandQueue = try .init(alloc, COMMAND_QUEUE_INITIAL);
        errdefer command_queue.deinit(alloc);

        var command_owners: CommandOwnerQueue = try .init(alloc, COMMAND_QUEUE_INITIAL);
        errdefer command_owners.deinit(alloc);

        // Ordered record of sent (tracked/untracked) commands awaiting their
        // %begin/%end block. ROOTSHELL-TMUX (id=viewer-sent-fifo)
        var sent_fifo: SentFifo = try .init(alloc, SENT_FIFO_INITIAL);
        errdefer sent_fifo.deinit(alloc);

        return .{
            .io = io,
            .alloc = alloc,
            .state = .startup,
            .startup_got_block = false,
            .startup_got_session = false,
            // The default value here is meaningless. We don't get started
            // until we receive a session-changed notification which will
            // set this to a real value.
            .session_id = 0,
            .session_name = "",
            .tmux_version = "",
            .client_cols = client_cols,
            .client_rows = client_rows,
            .command_in_flight = false,
            .command_queue = command_queue,
            .command_owners = command_owners,
            .sent_fifo = sent_fifo,
            .windows = .empty,
            .windows_arena = .{},
            .panes = .empty,
            .action_arena = .{},
            .action_single = undefined,
        };
    }

    pub fn deinit(self: *Viewer) void {
        self.clearCaptureTransaction();
        {
            self.windows.deinit(self.alloc);
            self.windows_arena.promote(self.alloc).deinit();
        }
        {
            // Normal on a mid-activity detach, but on an unexplained teardown a
            // non-empty queue points at lost command responses — log the depth
            // so a desync is diagnosable from the shutdown trace.
            if (!self.command_queue.empty()) log.info(
                "viewer deinit with {} unanswered queued commands",
                .{self.command_queue.len()},
            );
            var it = self.command_queue.iterator(.forward);
            while (it.next()) |command| command.deinit(self.alloc);
            self.command_queue.deinit(self.alloc);
            self.command_owners.deinit(self.alloc);
        }
        // ROOTSHELL-TMUX (id=viewer-sent-fifo): markers are plain enums, no
        // per-entry free. A fresh viewer (sessionChanged) starts with an empty
        // FIFO; straggler blocks owed for pre-reset commands then classify as
        // `.empty` and fall through to the existing "unexpected block" handling
        // exactly as before this change (no carry-forward — carrying a tracked
        // marker into a new session could mis-match a new in-flight command).
        self.sent_fifo.deinit(self.alloc);
        self.recovery_jobs.deinit(self.alloc);
        {
            var it = self.panes.iterator();
            while (it.next()) |kv| {
                const pane = kv.value_ptr.*;
                // A child surface's renderer may still point at this pane's
                // terminal (renderer_mutex != null => still attached). The
                // viewer can be deinited while children are alive — tmux's
                // stream_handler frees the viewer synchronously on `%exit`, and
                // `sessionChanged` deinits the old viewer on `%session-changed`,
                // both BEFORE the child pane surfaces have been torn down. Freeing
                // a retained pane's terminal here would UAF that renderer thread
                // (crash in updateFrame/updateExtraRows) or an in-flight reconcile
                // payload. Hand it to the orphan graveyard instead of leaking:
                // the last holder to release reaps it (id=viewer-orphan-graveyard).
                // Detached, unreferenced panes free normally.
                if (pane.isRetained()) {
                    orphanPane(pane, self.alloc);
                    continue;
                }
                pane.deinit(self.alloc);
                self.alloc.destroy(pane);
            }
            self.panes.deinit(self.alloc);
        }
        {
            // Free retired panes whose child has already detached; orphan any
            // still attached / en route / snapshot-referenced (same as above).
            for (self.retired_panes.items) |pane| {
                if (pane.isRetained()) {
                    orphanPane(pane, self.alloc);
                    continue;
                }
                pane.deinit(self.alloc);
                self.alloc.destroy(pane);
            }
            self.retired_panes.deinit(self.alloc);
        }
        if (self.tmux_version.len > 0) {
            self.alloc.free(self.tmux_version);
        }
        self.alloc.free(self.server_id);
        {
            var it = self.pane_titles.iterator();
            while (it.next()) |kv| self.alloc.free(kv.value_ptr.*);
            self.pane_titles.deinit(self.alloc);
        }
        {
            var it = self.minimized_panes.iterator();
            while (it.next()) |kv| self.alloc.free(kv.value_ptr.*);
            self.minimized_panes.deinit(self.alloc);
        }
        self.clearEmittedTitles();
        self.last_emitted_titles.deinit(self.alloc);
        self.colors.palette.deinit(self.alloc); // ROOTSHELL-TMUX (id=viewer-pane-palette-owner)
        self.action_arena.promote(self.alloc).deinit();
    }

    /// Minimum client size we will ever store or send. A control client's size
    /// is a hard downward clamp on the tmux server (resize.c
    /// clients_calculate_size) in every window-size mode while the client is
    /// attached, so a single transient tiny size (an apprt mid-teardown layout
    /// pass funneled through the sole-pane resize-pane rewrite) shrinks the
    /// window to ~1x1 for EVERY attached client and sticks. No legitimate
    /// viewer surface is ever this small. Mirrors the apprt-side push floor.
    /// ROOTSHELL-TMUX (id=tmux-size-floor)
    pub const min_client_cols: size.CellCountInt = 10;
    pub const min_client_rows: size.CellCountInt = 3;

    /// Update the stored control client dimensions and queue a
    /// `refresh-client -C WxH` command if we're in the `command_queue`
    /// state. The command will be sent to tmux on the next notification
    /// cycle (pull-based). During startup/resync this only stores the
    /// dimensions: startup deliberately remains sizeless until the app's first
    /// layout pass, while a live reset re-sends a stored size that differs from
    /// the last command tmux acknowledged.
    ///
    /// Below-floor dimensions are dropped entirely (not stored either: a
    /// resync re-sends `client_cols/rows`, so a stored transient would
    /// resurface later).
    pub fn setClientSize(
        self: *Viewer,
        cols: size.CellCountInt,
        rows: size.CellCountInt,
    ) void {
        if (cols < min_client_cols or rows < min_client_rows) {
            log.warn("ignoring below-floor client size {}x{}", .{ cols, rows });
            return;
        }

        self.client_cols = cols;
        self.client_rows = rows;

        if (self.state == .command_queue) {
            // Coalesce with a queued-but-unsent client_size instead of piling
            // up one stale size per resize step (keyboard show/hide, window
            // drag). ROOTSHELL-TMUX (id=viewer-coalesce-client-size)
            if (self.coalescePendingClientSize(cols, rows)) return;
            self.queueCommands(&.{.{ .client_size = .{
                .cols = cols,
                .rows = rows,
            } }}) catch {
                log.warn("failed to queue client_size command", .{});
            };
        }
    }

    /// Replace the themed pane colors with a copy of `colors`. The viewer owns
    /// its palette, so a caller's palette is cloned rather than shared.
    /// ROOTSHELL-TMUX (id=viewer-pane-palette-owner)
    pub fn setColors(self: *Viewer, colors: Terminal.Colors) Allocator.Error!void {
        const palette = try clonePalette(self.alloc, &colors.palette);
        self.colors.palette.deinit(self.alloc);
        self.colors = colors;
        self.colors.palette = palette;
    }

    /// Matches the gateway's OSC 11 reply: override, report color, default.
    /// ROOTSHELL (id=config-osc-color-report-background)
    fn reportedBackground(self: *const Viewer) ?color.RGB {
        const bg = &self.colors.background;
        return bg.override orelse self.report_background orelse bg.default;
    }

    fn clonePalette(
        alloc: Allocator,
        src: *const color.DynamicPalette,
    ) Allocator.Error!color.DynamicPalette {
        var result: color.DynamicPalette = try .init(alloc, src.original.*);
        result.current = src.current;
        result.mask = src.mask;
        return result;
    }

    /// Update the themed colors after a config reload, applying them to BOTH
    /// future pane terminals (via `self.colors`, consumed by `initLayout`) and
    /// every EXISTING pane terminal so the live render reflects the new theme
    /// immediately, and re-report fg/bg to tmux so OSC 10/11 queries answer
    /// with the current theme. Covers the full `Terminal.Colors` set the theme
    /// can change: background, foreground, cursor, and the 256-color palette —
    /// mirroring how `Termio.changeConfig` applies config colors. Only the
    /// `default` slot (and the palette `original`/default entries) is changed,
    /// so a live OSC override still wins: `DynamicPalette.changeDefault`
    /// preserves OSC-4 overrides and `DynamicRGB.default` sits under any OSC
    /// 10/11/12 override. `cursor` is applied as-given (a full snapshot, so a
    /// null clears the themed cursor) because the caller always passes the
    /// complete current config; `fg`/`bg`/`palette` keep their present-guards
    /// only defensively (the caller always supplies them). The fg/bg report is
    /// queued only when we are in the `command_queue` state and have concrete
    /// colors; the terminal-color refresh above takes effect regardless.
    pub fn updateColors(
        self: *Viewer,
        fg: ?color.RGB,
        bg: ?color.RGB,
        cursor: ?color.RGB,
        palette: ?color.Palette,
    ) void {
        if (fg) |c| self.colors.foreground.default = c;
        if (bg) |c| self.colors.background.default = c;
        self.colors.cursor.default = cursor;
        if (palette) |p| self.colors.palette.changeDefault(self.alloc, p) catch |err| {
            log.warn("tmux viewer palette update failed err={}", .{err});
        };

        // Refresh the colors of panes that already exist so the live render
        // picks up the new theme immediately. New panes already inherit
        // `self.colors` via `initLayout`; existing panes were built once and
        // never refreshed, so without this they stay stale until a
        // detach/reattach rebuilds them. Mirrors how `Termio.changeConfig`
        // updates a normal surface's terminal colors. Runs regardless of viewer
        // state (NOT gated on `.command_queue` like the OSC report below).
        // ROOTSHELL-TMUX (id=viewer-update-existing-pane-colors)
        {
            var pit = self.panes.iterator();
            while (pit.next()) |kv| {
                const pane = kv.value_ptr.*;
                // Only this thread parses pane streams, so no renderer lock.
                // ROOTSHELL (id=config-osc-color-report-background)
                pane.stream.handler.report_background = self.report_background;
                // Hold the child's renderer mutex (if a child is attached)
                // while mutating the terminal the child's renderer thread
                // reads, the same discipline as the `initLayout` resize path.
                // Bounded: a contended pane just keeps its stale theme until
                // the next theme change or lock window — never worth blocking
                // the control channel. ROOTSHELL-TMUX (id=viewer-pane-bounded-lock)
                const m = self.lockPaneBounded(
                    pane,
                    kv.key_ptr.*,
                    PANE_LOCK_QUICK_BUDGET_NS,
                ) orelse continue;
                defer pane.unlockRenderer(m);
                if (fg) |c| pane.terminal.colors.foreground.default = c;
                if (bg) |c| pane.terminal.colors.background.default = c;
                pane.terminal.colors.cursor.default = cursor;
                if (palette) |p| pane.terminal.colors.palette.changeDefault(
                    pane.terminal.gpa(),
                    p,
                ) catch |err| {
                    log.warn("tmux pane palette update failed err={}", .{err});
                };
                // Mark colors dirty so the next frame does a full rebuild and
                // default/palette cells re-resolve, matching the `dirty.palette`
                // set in `Termio.changeConfig`.
                pane.terminal.flags.dirty.palette = true;
                // Wake the child's renderer so an idle pane (no pending output)
                // repaints. No-ops when no child is attached.
                wakePane(pane);
            }
        }

        // Kept panes are reported once the new client listed its windows.
        // ROOTSHELL-TMUX (id=viewer-new-client)
        if (self.state != .command_queue or self.input_suspended) return;
        if (!self.supportsPaneColorReport()) return;
        const rfg = self.colors.foreground.get() orelse return;
        const rbg = self.reportedBackground() orelse return;
        var it = self.panes.iterator();
        while (it.next()) |kv| {
            // Two separate reports per pane: tmux parses one OSC per report.
            self.queueCommands(&.{
                .{ .pane_color_report = .{ .pane_id = kv.key_ptr.*, .code = 10, .color = rfg } },
                .{ .pane_color_report = .{ .pane_id = kv.key_ptr.*, .code = 11, .color = rbg } },
            }) catch {
                log.warn("failed to queue pane_color_report on theme change", .{});
            };
        }
    }

    /// Apply a live `cursor-style`/`cursor-style-blink` config change to the
    /// viewer default and to existing panes (new panes inherit via `initLayout`).
    /// Only panes still showing the default cursor follow the change — a pane
    /// that set its own shape via DECSCUSR keeps it, matching how a normal
    /// surface's `changeConfig` reapplies only when `default_cursor` is set.
    /// ROOTSHELL-TMUX (id=viewer-cursor-style-default)
    pub fn updateCursorDefaults(
        self: *Viewer,
        style: Screen.CursorStyle,
        blink: ?bool,
    ) void {
        self.default_cursor_style = style;
        self.default_cursor_blink = blink;

        var it = self.panes.iterator();
        while (it.next()) |kv| {
            const pane = kv.value_ptr.*;
            // Bounded renderer-mutex hold, same discipline as updateColors.
            const m = self.lockPaneBounded(
                pane,
                kv.key_ptr.*,
                PANE_LOCK_QUICK_BUDGET_NS,
            ) orelse continue;
            defer pane.unlockRenderer(m);
            pane.terminal.cursor.default_style = style;
            // `orelse true` mirrors how a normal surface resolves DECSCUSR 0.
            pane.terminal.cursor.default_blink = blink orelse true;
            if (pane.terminal.cursor.is_default) {
                pane.terminal.screens.active.cursor.cursor_style = style;
                // Only force blink when explicitly configured; an unset blink
                // leaves the pane's current value (don't flip steady->blinking).
                if (blink) |b| pane.terminal.modes.set(.cursor_blinking, b);
                // Cursor is an overlay redrawn each frame, so a wake is enough —
                // no cell rebuild needed.
                wakePane(pane);
            }
        }
    }

    /// Format the head command for sending IF it is queued-but-unsent, and
    /// mark it in flight. Returns the formatted command (owned by `arena_alloc`,
    /// including its trailing newline) or null when there is nothing to send.
    ///
    /// This exists because the viewer's command pump is pull-based: the next
    /// queued command is only formatted and emitted inside `next()` when an
    /// inbound tmux notification arrives. Commands queued OUT of that flow —
    /// `setClientSize` (a `refresh-client -C` resize), `queueUserCommand` (a
    /// relayed pane `resize-pane`/`select-pane`), `updateColors` — would
    /// otherwise sit unsent until the next notification, which never comes on an
    /// idle session (e.g. a shell prompt with no output). The stream handler
    /// calls this right after such an enqueue to flush the resize immediately.
    ///
    /// The response FIFO stays intact: we only return the head when nothing is
    /// in flight (`command_in_flight == false`), so at most one command is sent
    /// ahead of its %begin/%end and every later command still waits in order
    /// (the `nextCommand` pump sends them as each predecessor completes). During
    /// startup we return null — the stored size is sent by `tryFinishStartup`.
    pub fn takePendingCommand(
        self: *Viewer,
        arena_alloc: Allocator,
    ) Allocator.Error!?[]const u8 {
        if (self.state != .command_queue) return null;
        if (self.command_in_flight) return null;
        const first = self.command_queue.first() orelse return null;

        var builder: std.Io.Writer.Allocating = .init(arena_alloc);
        first.formatCommand(&builder.writer) catch return error.OutOfMemory;
        self.command_in_flight = true;
        return builder.writer.buffered();
    }

    /// Roll back the `command_in_flight` flag set by `takePendingCommand` (or by
    /// a viewer-emitted `.command` action) when the stream handler fails to
    /// actually hand the command to the pty (e.g. OOM duping it). Without this
    /// the pump wedges: the flag stays set, no `%begin/%end` response ever
    /// arrives to clear it, and no further queued command is sent. Nothing was
    /// written and no sent-FIFO marker was recorded, so clearing the flag is
    /// consistent. ROOTSHELL-TMUX (id=viewer-rollback-in-flight)
    pub fn rollbackInFlightCommand(self: *Viewer) void {
        self.command_in_flight = false;
    }

    /// Record that a tracked command was written to the tmux pty (called at the
    /// drain/write point after the bytes are written). ROOTSHELL-TMUX
    /// (id=viewer-sent-fifo)
    pub fn trackedReplyCount(self: *const Viewer) u3 {
        return if (self.command_queue.first()) |cmd| (if (cmd.* == .pane_snapshot) 5 else 1) else 1;
    }

    pub fn recordTrackedSend(self: *Viewer) void {
        const count = self.trackedReplyCount();
        self.recordSent(if (count > 1) .{ .snapshot = count } else .tracked, 1);
    }

    /// Record that untracked `send-keys` command lines were written to the tmux
    /// pty (called at the drain/write point after the bytes are written). A
    /// batched send-keys write carries several `\n`-terminated command lines in
    /// one message, and tmux acks EACH line with one `%begin/%end` block — so
    /// the caller passes the line count. ROOTSHELL-TMUX (id=viewer-sent-fifo)
    pub fn recordUntrackedSends(self: *Viewer, n: usize) void {
        self.recordSent(.untracked, n);
    }

    fn recordSent(self: *Viewer, kind: SentKind, n: usize) void {
        if (n == 0) return;
        // Always grow + append — never drop/clear a marker. Dropping one would
        // misalign the block matcher and let a later untracked ack fall through to
        // `next`, reintroducing the desync this FIFO exists to prevent. Outstanding
        // (written-but-unacked) commands self-bound to the control-channel pipeline
        // depth (tmux acks each with one block, consumed in order); markers are 1
        // byte each so even a large in-flight paste is cheap. Only genuine
        // allocator exhaustion can drop a marker, and there's nothing better to do
        // then.
        self.sent_fifo.ensureUnusedCapacity(self.alloc, n) catch {
            self.last_error = .sent_fifo_oom; // ROOTSHELL-TMUX (id=control-error-code)
            log.warn("tmux sent-FIFO out of memory; dropping markers (may desync)", .{});
            return;
        };
        const old_len = self.sent_fifo.len();
        for (0..n) |_| self.sent_fifo.appendAssumeCapacity(kind);
        // Diagnostic only (not a cap): surface an unusually deep FIFO once, e.g. a
        // huge paste in flight or tmux acking very slowly. It drains as acks arrive.
        // Crossing check, not equality — a bulk append can jump the threshold.
        const new_len = self.sent_fifo.len();
        if (old_len < SENT_FIFO_WARN and new_len >= SENT_FIFO_WARN) {
            log.warn("tmux sent-FIFO deep ({} outstanding); large paste or slow acks", .{new_len});
        }
    }

    /// Classify (and consume) the FIFO entry for an incoming `%begin/%end` block.
    /// Returns `.untracked` for a `send-keys` ack (caller MUST swallow it without
    /// feeding `next`), `.tracked` for a viewer-issued command (caller feeds
    /// `next` as usual), or `.empty` when we have no record (startup attach block
    /// / post-reset straggler — caller falls through to existing handling).
    /// ROOTSHELL-TMUX (id=viewer-sent-fifo)
    pub fn classifyBlock(self: *Viewer) BlockClass {
        return self.classifyBlockResult(false);
    }

    pub fn classifyBlockResult(self: *Viewer, is_err: bool) BlockClass {
        const first = self.sent_fifo.first() orelse return .empty;
        const kind = first.*;
        if (kind == .snapshot and !is_err and kind.snapshot > 1) {
            first.snapshot -= 1;
        } else {
            // tmux aborts the remaining commands in a semicolon group on error.
            self.sent_fifo.deleteOldest(1);
        }
        return switch (kind) {
            .tracked, .snapshot => .tracked,
            .untracked => .untracked,
        };
    }

    /// Record that a resync probe was written to the tmux pty. ROOTSHELL-TMUX
    /// (id=viewer-resync-probe-count). See `outstanding_resync_probes`.
    pub fn recordResyncProbeSent(self: *Viewer) void {
        self.outstanding_resync_probes += 1;
    }

    /// Whether the viewer still expects one or more resync probe responses.
    pub fn hasOutstandingResyncProbes(self: *const Viewer) bool {
        return self.outstanding_resync_probes > 0;
    }

    /// Account for one resync probe response (the marker block that completes
    /// resync, or a stray retry consumed in steady state). Saturating.
    pub fn consumeResyncProbe(self: *Viewer) void {
        self.outstanding_resync_probes -|= 1;
    }

    /// Stop expecting resync probe responses. Called when the first NON-probe
    /// block arrives in steady state: any probes that were lost (e.g. sent
    /// before the transport attached) will never be answered, so we must not
    /// keep looking for the sentinel in later blocks.
    pub fn clearOutstandingResyncProbes(self: *Viewer) void {
        self.outstanding_resync_probes = 0;
    }

    /// Send in an input event (such as a tmux protocol notification,
    /// keyboard input for a pane, etc.) and process it. The returned
    /// list is a set of actions to take as a result of the input prior
    /// to the next input. This list may be empty.
    ///
    /// Lifetime: the returned slice and any pointers within the actions
    /// are valid only until the next call to `next()`.
    pub fn next(self: *Viewer, input: Input) []const Action {
        // Developer note: this function must never return an error. If
        // an error occurs we must go into a defunct state or some other
        // state to gracefully handle it.

        // Retry pane work deferred by lock timeouts on every inbound event
        // (cheap when nothing is deferred; budget 0 = pure tryLock). Skipped
        // while batching — sweeping here would apply once per notification,
        // which is exactly what the batch removes.
        // ROOTSHELL-TMUX (id=viewer-pane-bounded-lock, id=viewer-output-batch)
        if (!self.batching) self.flushAllDeferredPanes(null, 0);

        return switch (input) {
            .tmux => self.nextTmux(input.tmux),
        };
    }

    /// Apply staged `%output` when nobody is batching for us, so a caller that
    /// drives `next()` one notification at a time (the tests) still sees the
    /// effect in that call. The gateway always batches.
    /// ROOTSHELL-TMUX (id=viewer-output-batch)
    fn applyStagedIfUnbatched(self: *Viewer, actions: *std.ArrayList(Action)) void {
        if (self.batching) return;
        self.flushAllDeferredPanes(actions, 0);
    }

    /// Enter/leave the gateway's per-read-chunk batch window. See `batching`.
    /// ROOTSHELL-TMUX (id=viewer-output-batch)
    pub fn beginBatch(self: *Viewer) void {
        self.batching = true;
    }

    pub fn endBatch(self: *Viewer) void {
        self.batching = false;
    }

    /// Queue a list-windows so tmux re-derives (and the viewer re-emits) the
    /// full window topology. Used to recover a topology snapshot dropped
    /// under app-mailbox backpressure. ROOTSHELL-TMUX
    /// (id=termio-msg-flush-deferred)
    pub fn queueTopologyRefresh(self: *Viewer) !void {
        try self.queueCommands(&.{.list_windows});
    }

    /// Retry deferred pane work (spilled output, deferred resize, dropped-
    /// spill re-fetch) for every pane that has any, with a short bounded
    /// lock. Spilled output is invisible until applied, and applying it
    /// requires a lock window that may never come on its own if the pane
    /// goes quiet — so this runs on every viewer event and on the app's
    /// heartbeat nudge. O(1) when nothing is deferred. ROOTSHELL-TMUX
    /// (id=viewer-pane-bounded-lock)
    pub fn flushAllDeferredPanes(self: *Viewer, actions: ?*std.ArrayList(Action), budget_ns: u64) void {
        // `budget_ns` is the deadline for the WHOLE sweep: per pane, N contended
        // panes would stall the channel N times as long.
        // ROOTSHELL-TMUX (id=viewer-output-batch)
        const started: ?std.Io.Timestamp = if (budget_ns > 0)
            .now(self.io, .awake)
        else
            null;

        var it = self.panes.iterator();
        while (it.next()) |kv| {
            const pane = kv.value_ptr.*;
            // Side-effect buffers count too: a pane whose pending_vt was drained
            // by a null-sink flush still owes its replies/clipboard, and
            // would otherwise strand until its next %output.
            // ROOTSHELL-TMUX (id=viewer-clipboard)
            const has_deferred = pane.staged.items.len > 0 or
                pane.pending_dropped or
                pane.clipboard_writes.items.len > 0 or
                pane.responses.items.len > 0 or
                pane.pending_snapshot != null;
            if (!has_deferred) continue;
            const remaining: u64 = if (started) |t| rem: {
                const spent = t.durationTo(.now(self.io, .awake)).nanoseconds;
                if (spent < 0) break :rem budget_ns;
                const used: u64 = @intCast(spent);
                break :rem if (used >= budget_ns) 0 else budget_ns - used;
            } else 0;
            const m = self.lockPaneBounded(
                pane,
                kv.key_ptr.*,
                remaining,
            ) orelse continue;
            defer pane.unlockRenderer(m);
            // ROOTSHELL (id=nonvisual-output): output that only set the
            // title, pwd or progress drew nothing, so it skips the wake.
            // `wakePane` clears the flag, so visual output applied by a path
            // that did not wake still gets its frame here. A new title sends
            // the content edge alone: the app refreshes pane titles from it.
            const output_only = paneFlushIsOutputOnly(pane);
            const title_before = titleFingerprint(pane.terminal.getTitle());
            self.flushPaneDeferred(actions, pane, kv.key_ptr.*);
            self.panePostApply(actions, pane, kv.key_ptr.*);
            if (!output_only or pane.stream.handler.visual_output) {
                wakePane(pane);
            } else if (titleFingerprint(pane.terminal.getTitle()) != title_before) {
                pane.postOscEvent(.retitled);
            }
        }
    }

    /// True when this flush can only feed staged output through the pane
    /// stream: no snapshot, no re-fetch, no resize, and the grid already has
    /// the size tmux reported. ROOTSHELL (id=nonvisual-output)
    fn paneFlushIsOutputOnly(pane: *const Pane) bool {
        if (pane.pending_snapshot != null or pane.pending_dropped) return false;
        if (pane.terminal.cols != pane.grid_size.cols or
            pane.terminal.rows != pane.grid_size.rows) return false;
        for (pane.staged.items) |op| {
            if (op != .output) return false;
        }
        return true;
    }

    fn nextTmux(
        self: *Viewer,
        n: control.Notification,
    ) []const Action {
        return switch (self.state) {
            .defunct => defunct: {
                log.info("received notification in defunct state, ignoring", .{});
                break :defunct &.{};
            },

            .startup => self.nextStartup(n),
            .resync => self.nextResync(n),
            .command_queue => self.nextCommand(n),
        };
    }

    /// Put a freshly-initialized viewer into the `.resync` state. Used by the
    /// stream handler's `tmuxResume` path: after the app relaunches and tssh
    /// reattaches the live `tmux -CC` pty, we synthesize control-mode entry on a
    /// brand-new surface (so the VT parser passthrough + viewer are set up
    /// exactly as on a real `ESC P 1000 p`), but there is no fresh startup
    /// handshake. `.resync` drains the reattached stream until the resume probe
    /// marker proves it is clean, then rebuilds the full topology. ROOTSHELL-TMUX
    /// (id=viewer-enter-resync)
    pub fn enterResync(self: *Viewer) void {
        self.enterResyncPrioritized(null);
    }

    /// Cold-resume entry carrying the restored locally selected window. A fresh
    /// viewer has no panes to flag for reset, so syncLayouts must place newly
    /// discovered panes directly into the incremental active-first scheduler.
    /// ROOTSHELL-TMUX (id=viewer-active-first-cold-resume)
    pub fn enterResyncPrioritized(self: *Viewer, preferred_window: ?usize) void {
        assert(self.state == .startup);
        self.reset_preferred_window = preferred_window;
        self.recovery_new_panes_incrementally = preferred_window != null;
        self.state = .resync;
    }

    /// Re-enter `.resync` from a LIVE `.command_queue` viewer whose control
    /// channel desynced — a block-framing mismatch (the observed hang) or
    /// mid-stream data loss (the tsshd buffer overflowing while backgrounded
    /// drops a byte chunk, so command replies are lost and the block stream
    /// shifts). Resets ONLY the command pipeline; it deliberately PRESERVES
    /// `panes`/`windows` (and their child surfaces / per-pane VT decoders) so the
    /// post-marker `list-windows` rebuild reuses INITIALIZED panes with no
    /// recapture and no flicker — `initLayout`/`syncLayouts` reuse a pane by id.
    /// UNINITIALIZED panes are the exception: they were mid-capture (a reset
    /// recapture, a new pane's initial capture, or a retry/pause recapture) and
    /// the pipeline reset just dropped their queued captures, so their recapture
    /// intent must be restored — otherwise the rebuild's syncLayouts skips them
    /// (their `reset_recapture` was already consumed at queue time) and they are
    /// stranded uninitialized forever with live `%output` suppressed. The caller
    /// (stream handler) realigns the parser (`beginTmuxResync`) and sends the
    /// resync probe, exactly like the resume path. No-op unless we are in
    /// `.command_queue` (a fresh startup/resume drives its own resync).
    /// ROOTSHELL-TMUX (id=viewer-force-resync)
    pub fn forceResync(self: *Viewer) void {
        if (self.state != .command_queue) return;
        self.resetCommandPipeline();
        // Restore recapture intent for panes whose captures were just dropped.
        // Initialized panes keep the wedge path's reuse-without-recapture
        // semantics. ROOTSHELL-TMUX (id=viewer-force-resync-reflag)
        var it = self.panes.iterator();
        while (it.next()) |kv| {
            const pane = kv.value_ptr.*;
            if (!pane.initialized) self.flagPaneForReset(pane);
        }
        self.state = .resync;
    }

    /// Shared pipeline reset for `forceResync` (wedge) and `forceReset`
    /// (lossy-discard). Drops the in-flight + queued commands, realigns the block
    /// matcher (`sent_fifo`), clears the resync-probe counter, drops buffered
    /// per-pane query replies / clipboard SETs, and recycles
    /// the action arena. Deliberately does NOT touch `panes`/`windows` or flip
    /// `.state` — the callers own those (so the two recovery modes can't diverge
    /// on the pipeline-reset half). ROOTSHELL-TMUX (id=viewer-reset-command-pipeline)
    fn resetCommandPipeline(self: *Viewer) void {
        self.clearCaptureTransaction();
        // Drop the stranded in-flight command and every queued command: the
        // rebuild re-establishes topology + focus, and keeping them would just
        // desync against the post-resync block stream.
        self.command_in_flight = false;
        {
            var it = self.command_queue.iterator(.forward);
            while (it.next()) |command| command.deinit(self.alloc);
            self.command_queue.clear();
            self.command_owners.clear();
        }
        // Markers are plain enums (no per-entry free). Clearing realigns the
        // block matcher against the fresh probe + rebuild stream.
        self.sent_fifo.clear();
        // The probe the stream handler is about to send re-arms this to 1.
        self.outstanding_resync_probes = 0;
        self.clearRecoveryJobs();

        // Drop buffered per-pane query replies. Panes are preserved across the
        // resync, so replies buffered before the desync would otherwise flush
        // after recovery (`flushPaneResponses`) — stale bytes delivered to a
        // pane app that stopped waiting for them. ROOTSHELL-TMUX
        // (id=viewer-force-resync-drop-responses)
        {
            var panes_it = self.panes.iterator();
            while (panes_it.next()) |kv| {
                const pane = kv.value_ptr.*;
                pane.clearResponses(self.alloc);
                // Same rationale for buffered OSC 52 clipboard SETs (id=viewer-clipboard).
                for (pane.clipboard_writes.items) |cw| self.alloc.free(cw.data);
                pane.clipboard_writes.clearRetainingCapacity();
                // ...and for stashed VISIBLE captures: `forceResync` reuses panes
                // WITHOUT recapture, so a `pane_visible` reply stashed before the
                // desync would otherwise survive and be replayed by a later
                // unrelated session-wide pane_state. ROOTSHELL-TMUX (id=alt-screen-fix)
                self.freeStashedVisibles(pane);
                self.clearPaneSnapshot(pane);
            }
        }

        // Recycle the action arena so a stale action slice can't alias freed
        // memory after the state flip.
        {
            var arena = self.action_arena.promote(self.alloc);
            _ = arena.reset(.free_all);
            self.action_arena = arena.state;
        }
    }

    /// Live RESET for a lossy reconnect (`ghostty_surface_tmux_reset`): everything
    /// `forceResync` does PLUS force every pane to be re-captured from tmux, so
    /// each pane grid is rebuilt to a complete consistent state. A tsshd output
    /// discard drops bytes mid-`%output`/control block, so the parser desyncs AND
    /// pane content is gapped; `forceResync` alone realigns the parser but REUSES
    /// pane grids (no recapture) and would leave the gap. By flagging every pane
    /// `reset_recapture`, the post-marker `list-windows -> syncLayouts` rebuild
    /// recaptures each (history+visible+state, self-clearing via `eraseDisplay`)
    /// — identical to a fresh `tmux -CC attach` plus full content — while keeping
    /// the window/tab topology (no flicker). No-op unless in `.command_queue`.
    /// ROOTSHELL-TMUX (id=viewer-force-reset)
    pub fn forceReset(self: *Viewer) void {
        self.forceResetPrioritized(null);
    }

    /// Active-first form of forceReset. The preference is advisory: if the
    /// window disappeared before list-windows lands, tmux's server-active
    /// window (then the lowest window index) is recovered first.
    /// ROOTSHELL-TMUX (id=viewer-active-first-recovery)
    pub fn forceResetPrioritized(self: *Viewer, preferred_window: ?usize) void {
        if (self.state != .command_queue) return;
        self.resetCommandPipeline();
        self.reset_preferred_window = preferred_window;
        self.recovery_new_panes_incrementally = true;
        self.reuse_resync_metadata = true;
        self.flagAllPanesForReset();
        self.reset_pending = false;
        self.state = .resync;
    }

    /// The tmux client on the other end is gone (`awaiting`) or a new one has
    /// taken over the stream. Like `forceReset`, but from any live state, and
    /// nothing the old client negotiated is reused: flags, size and
    /// subscriptions belong to a client. The caller realigns the parser, and
    /// sends the probe once there is a client to answer it.
    /// ROOTSHELL-TMUX (id=viewer-new-client)
    pub fn restartForNewClient(self: *Viewer, awaiting: bool) void {
        if (self.state == .defunct) return;
        self.resetCommandPipeline();
        self.recovery_new_panes_incrementally = true;
        self.reuse_resync_metadata = false;
        self.last_applied_client_size = null;
        self.flagAllPanesForReset();
        self.reset_pending = false;
        self.awaiting_client = awaiting;
        self.input_suspended = true;
        self.topology_retries = 0;
        self.recolor_kept_panes = true;
        self.resync_session_changed = false;
        self.state = .resync;
    }

    /// Record that a full reset is wanted even though we cannot start one right
    /// now (the viewer is mid-resync — e.g. a cheaper wedge `forceResync` is
    /// already in flight). The in-flight resync's marker handler (`nextResync`)
    /// honors this and upgrades that rebuild into a full recapture, so a lossy
    /// discard that lands during the resync probe window is never dropped (the
    /// `forceReset` no-op-while-resyncing case). Cleared by the honor point or by
    /// a real `forceReset`. ROOTSHELL-TMUX (id=viewer-force-reset)
    pub fn requestReset(self: *Viewer) void {
        self.requestResetPrioritized(null);
    }

    /// Record a prioritized reset while another resync is already in flight.
    /// ROOTSHELL-TMUX (id=viewer-active-first-recovery)
    pub fn requestResetPrioritized(self: *Viewer, preferred_window: ?usize) void {
        self.reset_pending = true;
        self.reset_preferred_window = preferred_window;
        self.recovery_new_panes_incrementally = true;
        // A live viewer already negotiated this metadata. Cold resume has no
        // panes/version to reuse and retains the complete handshake.
        if (self.panes.count() > 0 and self.tmux_version.len > 0) {
            self.reuse_resync_metadata = true;
        }
    }

    /// Flag ONE pane for full recapture AND reset its live VT parser. Called for
    /// every pane by `flagAllPanesForReset` (full reset) and for still-capturing
    /// panes by `forceResync` (whose pipeline reset just dropped their queued
    /// captures). `initialized=false` suppresses live `%output` between the
    /// resync marker and capture completion; the transient capture flags are
    /// normalized (the in-flight capture suffix, if any, was dropped with the
    /// command queue); the pane_state completion arm re-initializes the pane once
    /// its captures land.
    ///
    /// The capture REPLAY uses a throwaway `vtStream`, but live `%output` resumes
    /// through the long-lived `pane.stream`, whose parser a discard can strand
    /// mid-escape/DCS/UTF-8 (the dropped bytes were the rest of the sequence) —
    /// the first post-recovery `%output` would then be misparsed. Reset that
    /// parser + UTF-8 decoder to ground and drop any spilled pre-discard bytes.
    /// ROOTSHELL-TMUX (id=viewer-force-reset)
    fn flagPaneForReset(self: *Viewer, pane: *Pane) void {
        self.clearPaneSnapshot(pane);
        pane.initialized = false;
        pane.reset_recapture = true;
        pane.capture_pending = false;
        pane.state_pending = false;
        pane.recapture_again = false;
        pane.pause_recapture = false;
        pane.recovery_pending = false;
        pane.capture_retries = 0;
        // A dropped `%pause`/`%continue` can't be trusted; the recapture
        // fetches current content. (Moot over tssh — discard mode keeps the
        // link drained so tmux never pause-afters — but safe.)
        pane.paused = false;
        // Fully RE-CREATE the live stream so a discard that truncated an
        // OSC/DCS/APC/UTF-8 sequence can't leak buffered parser/handler state
        // into the first post-recovery `%output`. A field poke (`parser =
        // .init()`) is WRONG: it drops the OSC allocator (vtStream uses
        // `initAlloc` for large OSC), skips `Parser.deinit()` (leaks an active
        // OSC capture buffer), and leaves the handler's persistent
        // apc_handler / dcs_pending_esc / dcs_ground_request / tmux_passthrough
        // state live. `deinit` frees all of that; `vtStream` re-creates with
        // the terminal's allocator; effects are re-installed. pane.terminal
        // (the grid the recapture rebuilds) and the child binding are
        // preserved. Safe here: live `%output` is suppressed (initialized=false)
        // until the recapture completes, so nothing feeds this stream meanwhile.
        pane.deinitStreams();
        pane.stream = pane.terminal.vtStream();
        installPaneStreamEffects(pane, self.default_cursor_style, self.default_cursor_blink, self.report_background);
        // A stranded synchronized-output (DECSET 2026) bit is NOT cleared here:
        // this bookkeeping path holds no pane renderer lock and issues no wake,
        // so a `terminal.modes` write would race the child renderer and repaint
        // nothing anyway. The recapture this reset triggers always ends in a
        // pane_state, and receivedPaneState clears the bit under the pane lock +
        // wakePane. ROOTSHELL-TMUX (id=viewer-sync-output-attach-clear)
        // Drop spilled pre-discard `%output`; the recapture replaces content.
        // Also clear `pending_dropped`: the recapture already re-fetches every
        // screen + state, so leaving it set would make the first recapture
        // handler queue ANOTHER visible/state refresh behind ours (stale work
        // that can race with live output after the pane re-initializes).
        pane.staged.clearRetainingCapacity();
        pane.pending_vt.clearRetainingCapacity();
        pane.pending_dropped = false;
        // Drop any stashed VISIBLE captures: the recapture re-stashes fresh
        // before its trailing pane_state re-applies, so an old buffer left here
        // could be replayed stale in the window before the recapture lands.
        // ROOTSHELL-TMUX (id=alt-screen-fix)
        self.freeStashedVisibles(pane);
    }

    /// Flag every pane for full recapture. Shared by `forceReset` (immediate)
    /// and the `reset_pending` honor in `nextResync` (deferred). Also re-arms
    /// the title subscription so tmux re-pushes titles that changed during the
    /// outage (they're cached and only re-sent on change).
    /// ROOTSHELL-TMUX (id=viewer-force-reset)
    fn flagAllPanesForReset(self: *Viewer) void {
        var panes_it = self.panes.iterator();
        while (panes_it.next()) |kv| self.flagPaneForReset(kv.value_ptr.*);
        // Force a title re-push (see id=viewer-force-reset-titles): titles come
        // from the `@*:#{pane_title}` subscription, cached in `pane_titles`
        // because tmux re-sends a subscribed value only when it CHANGES. A title
        // that changed DURING the discard was dropped, so the cache is stale.
        // Clearing this re-issues `.subscribe_titles` in `receivedListWindows`,
        // making tmux re-push every current title. The cache is KEPT so unchanged
        // tabs render immediately (no blank flash) until the re-push lands.
        self.title_subscription_queued = false;
        // The re-push must reach the app even when the value is unchanged.
        self.clearEmittedTitles();
    }

    fn clearRecoveryJobs(self: *Viewer) void {
        self.recovery_jobs.clearRetainingCapacity();
        self.recovery_queued = null;
        self.recovery_priority_window = null;
        self.recovery_started = null;
        self.recovery_first_window_ready = false;
        self.recovery_new_panes_incrementally = false;
        var panes_it = self.panes.iterator();
        while (panes_it.next()) |kv| kv.value_ptr.*.recovery_pending = false;
    }

    /// Whether the viewer is still awaiting its resync probe marker. The app
    /// re-sends the probe on a cadence while this is true (the first probe can
    /// be lost if sent before the transport finished attaching, and an idle tmux
    /// session only ever answers our probe). Also used to drop a stray duplicate
    /// probe response once we have left resync. ROOTSHELL-TMUX (id=viewer-is-resyncing)
    pub fn isResyncing(self: *const Viewer) bool {
        return self.state == .resync;
    }

    /// Whether the viewer is in the steady-state command-queue phase (startup and
    /// resync are complete). The live-recovery path (`forceResync`) only fires
    /// here; a fresh startup/resume drives its own resync. ROOTSHELL-TMUX
    /// (id=viewer-force-resync)
    pub fn isCommandQueue(self: *const Viewer) bool {
        return self.state == .command_queue;
    }

    /// Handle a notification while resyncing a resumed control-mode stream.
    /// Drops all pre-reattach noise (stale command blocks, buffered %output,
    /// topology notifications) until our resume probe's marker is seen, then
    /// rebuilds the topology exactly like `tryFinishStartup` (client size,
    /// version, list-windows). The post-marker list-windows -> syncLayouts path
    /// recaptures every pane and its scrollback, so the resumed session is
    /// rebuilt identically to a fresh `tmux -CC attach`. ROOTSHELL-TMUX
    /// (id=viewer-next-resync)
    fn nextResync(
        self: *Viewer,
        n: control.Notification,
    ) []const Action {
        assert(self.state == .resync);

        switch (n) {
            .enter => unreachable,
            .exit, .broken => return self.defunct(),

            // Left over from the client that is gone, a late probe reply
            // included. ROOTSHELL-TMUX (id=viewer-new-client)
            else => if (self.awaiting_client) return &.{},
        }

        switch (n) {
            .enter, .exit, .broken => unreachable,

            // A new client may be attached to another session than the last.
            // ROOTSHELL-TMUX (id=viewer-new-client)
            .session_changed => |info| {
                self.session_id = info.id;
                var win_arena = self.windows_arena.promote(self.alloc);
                defer self.windows_arena = win_arena.state;
                self.session_name = win_arena.allocator().dupe(u8, info.name) catch "";
                self.resync_session_changed = true;
                return &.{};
            },

            // Command-output blocks: the only one we care about is the resume
            // probe's, identified by `resync_marker` in its content. Anything
            // else is a block buffered before the reattach — drop it. We must
            // NOT feed it to `receivedCommandOutput`, which would mis-match it
            // against a rebuild command we have not sent yet (the FIFO
            // slot-shift / blank-pane bug class).
            .block_end, .block_err => |block| {
                // Drop every block until the resume probe's marker proves the
                // stream is clean (stale blocks from before the reattach can't
                // contain it).
                const content = block.content;
                const idx = std.mem.indexOf(u8, content, resync_marker) orelse return &.{};

                // This marker block is one probe's response; account for it so
                // the stream handler drops only the REMAINING in-flight probe
                // responses (retries) in steady state. ROOTSHELL-TMUX
                // (id=viewer-resync-probe-count)
                self.consumeResyncProbe();

                // Recover the attached session id from `<marker> $<id>` so the
                // rebuild's session-scoped pane_state covers EVERY window's
                // panes (not just the active window's). Keep the prior id if the
                // probe output is malformed.
                if (parseResyncSessionId(content[idx + resync_marker.len ..])) |sid| {
                    self.session_id = sid;
                }
                log.info("tmux control mode resync complete (session={}), rebuilding topology", .{self.session_id});

                // A full reset was requested while THIS resync was already in
                // flight (a lossy discard landed during the probe window, so
                // `forceReset` could not start its own resync). Upgrade this
                // rebuild into a full recapture: flag every pane so the post-marker
                // list-windows -> syncLayouts recaptures it (and reset each pane's
                // live parser). Without this, a cheaper wedge `forceResync` in
                // flight would rebuild WITHOUT recapture and the dropped output
                // would stay lost. ROOTSHELL-TMUX (id=viewer-force-reset)
                if (self.reset_pending) {
                    self.flagAllPanesForReset();
                    self.reset_pending = false;
                }

                // Stream is clean from here. A LIVE reset can reuse the already
                // negotiated pause mode, tmux version, and pane color reports.
                // Re-send client size only if a resize arrived after the last
                // acknowledged one (including a queued size the reset dropped or
                // a setClientSize call during this resync). A cold resume retains
                // the complete startup handshake.
                // ROOTSHELL-TMUX (id=viewer-active-first-recovery)
                var arena = self.action_arena.promote(self.alloc);
                defer self.action_arena = arena.state;
                _ = arena.reset(.free_all);
                const reuse_metadata = self.reuse_resync_metadata;
                self.reuse_resync_metadata = false;
                if (self.detach_requested) {
                    const cmd = self.alloc.dupe(u8, "detach-client\n") catch return self.defunct();
                    return self.enterCommandQueue(arena.allocator(), &.{.{ .user = cmd }}) catch {
                        self.alloc.free(cmd);
                        return self.defunct();
                    };
                }
                // A new client stays sizeless like at startup, or windows would
                // be captured at the global size before the app sends their own.
                // ROOTSHELL-TMUX (id=viewer-new-client)
                const rebuild = self.enterCommandQueue(arena.allocator(), if (self.input_suspended)
                    &.{ .enable_pause, .tmux_version, .list_windows }
                else if (reuse_metadata)
                    if (self.last_applied_client_size) |last|
                        if (last.cols == self.client_cols and last.rows == self.client_rows)
                            &.{.list_windows}
                        else
                            &.{ .{ .client_size = .{
                                .cols = self.client_cols,
                                .rows = self.client_rows,
                                .enable_pause = true,
                            } }, .list_windows }
                    else
                        &.{ .{ .client_size = .{
                            .cols = self.client_cols,
                            .rows = self.client_rows,
                            .enable_pause = true,
                        } }, .list_windows }
                else
                    &.{ .{ .client_size = .{
                        .cols = self.client_cols,
                        .rows = self.client_rows,
                        .enable_pause = true,
                    } }, .tmux_version, .list_windows }) catch {
                    self.last_error = .resync_rebuild_failed; // ROOTSHELL-TMUX (id=control-error-code)
                    log.warn("resync: failed to queue rebuild, becoming defunct", .{});
                    return self.defunct();
                };
                if (!self.resync_session_changed) return rebuild;
                self.resync_session_changed = false;
                // Best effort, like the startup report: the rebuild must go out.
                const actions = arena.allocator().alloc(Action, rebuild.len + 1) catch return rebuild;
                actions[0] = .{ .session_info = .{ .id = self.session_id, .name = self.session_name } };
                @memcpy(actions[1..], rebuild);
                return actions;
            },

            // Any other notification (live %output, %window-*, %session-changed,
            // etc.) seen before the probe marker is pre-reattach noise. Drop it;
            // the post-marker list-windows rebuild is the source of truth.
            else => return &.{},
        }
    }

    /// Parse the `$<id>` session id tmux appends after the resync marker in the
    /// probe's output (`<marker> $<id>`). Returns null if absent/malformed.
    /// ROOTSHELL-TMUX (id=viewer-resync-session-id)
    fn parseResyncSessionId(rest: []const u8) ?usize {
        const trimmed = std.mem.trim(u8, rest, " \t\r\n");
        if (trimmed.len < 2 or trimmed[0] != '$') return null;
        var end: usize = 1;
        while (end < trimmed.len and trimmed[end] >= '0' and trimmed[end] <= '9') : (end += 1) {}
        if (end == 1) return null;
        return std.fmt.parseInt(usize, trimmed[1..end], 10) catch null;
    }

    fn nextStartup(
        self: *Viewer,
        n: control.Notification,
    ) []const Action {
        assert(self.state == .startup);

        switch (n) {
            // This is only sent by the DCS parser when we first get
            // DCS 1000p, it should never reach us here.
            .enter => unreachable,

            .exit,
            .broken,
            => return self.defunct(),

            // The initial %begin/%end block is the response to the
            // attach command. Any end (even error) counts.
            .block_end, .block_err => {
                self.startup_got_block = true;
                return self.tryFinishStartup();
            },

            // %session-changed gives us the session ID. tmux currently
            // sends this after the block, but we handle either order.
            .session_changed => |info| {
                self.session_id = info.id;
                {
                    var win_arena = self.windows_arena.promote(self.alloc);
                    defer self.windows_arena = win_arena.state;
                    self.session_name = win_arena.allocator().dupe(u8, info.name) catch "";
                }
                self.startup_got_session = true;
                return self.tryFinishStartup();
            },

            // Startup is a special case of looking for very specific
            // things that are unlikely to expand.
            else => return &.{},
        }
    }

    /// Check if both startup prerequisites are met and transition to
    /// command_queue if so.
    fn tryFinishStartup(self: *Viewer) []const Action {
        if (!self.startup_got_block or !self.startup_got_session) return &.{};

        var arena = self.action_arena.promote(self.alloc);
        defer self.action_arena = arena.state;
        _ = arena.reset(.free_all);

        // Enable pause-after flow control but DO NOT send a client size: a
        // sizeless control client is ignored for window sizing, so tmux keeps
        // each window at the size it was left at on the previous detach instead
        // of reflowing every app to our (possibly stale/narrow) gateway grid on
        // attach (the lossy shrink-then-grow this avoids). The app's first
        // layout pass sizes the viewport via a normal `client_size`, one
        // deliberate resize like a regular `tmux attach`. ROOTSHELL-TMUX
        // (id=viewer-startup-pause-only)
        const arena_alloc = arena.allocator();
        const cmd_actions = self.enterCommandQueue(
            arena_alloc,
            &.{ .enable_pause, .tmux_version, .list_windows },
        ) catch {
            log.warn("failed to queue command, becoming defunct", .{});
            return self.defunct();
        };

        // Also deliver the attached session's identity (captured from the
        // startup %session-changed) to the app. On OOM fall back to just
        // the command action — session_info is best-effort cosmetics/
        // persistence, the command MUST go out. ROOTSHELL-TMUX
        // (id=viewer-session-info)
        var list: std.ArrayList(Action) = .empty;
        list.append(arena_alloc, .{ .session_info = .{
            .id = self.session_id,
            .name = self.session_name,
        } }) catch return cmd_actions;
        list.appendSlice(arena_alloc, cmd_actions) catch return cmd_actions;
        return list.items;
    }

    fn nextCommand(
        self: *Viewer,
        n: control.Notification,
    ) []const Action {
        // We have to be in a command queue, but the command queue MAY
        // be empty. If it is empty, then receivedCommandOutput will
        // handle it by ignoring any command output. That's okay!
        assert(self.state == .command_queue);

        // Clear our prior arena so it is ready to be used for any actions
        // immediately. Retained (not freed) since this runs per notification;
        // the limit keeps a one-off topology snapshot from staying resident.
        // ROOTSHELL-TMUX (id=viewer-output-batch)
        {
            var arena = self.action_arena.promote(self.alloc);
            _ = arena.reset(.{ .retain_with_limit = action_arena_retain_bytes });
            self.action_arena = arena.state;
        }

        // Setup our empty actions list that commands can populate.
        var actions: std.ArrayList(Action) = .empty;

        // Track whether the in-flight command slot is available. Starts true
        // if no command is currently awaiting a response. Set to true when a
        // command completes (block_end/block_err) or the queue is reset
        // (session_changed).
        var command_consumed = !self.command_in_flight;

        // Until the new client listed its windows, a change to them would be
        // applied to the ones we kept, and pass for that list.
        // ROOTSHELL-TMUX (id=viewer-new-client)
        if (self.input_suspended) switch (n) {
            .enter, .exit, .broken, .block_end, .block_err, .session_changed => {},
            // tmux says this once and then stays quiet. Queued ahead of the
            // capture that recovers what it discarded.
            .pause => |info| {
                self.queueCommands(&.{.{ .continue_pane = info.pane_id }}) catch
                    log.warn("failed to queue continue_pane for pane={}", .{info.pane_id});
                return actions.items;
            },
            else => return actions.items,
        };

        switch (n) {
            .enter => unreachable,
            .exit,
            .broken,
            => return self.defunct(),

            inline .block_end,
            .block_err,
            => |block, tag| {
                const is_server_originated = block.info.flags & 1 == 0;
                if (is_server_originated) {
                    // tmux uses flags bit 0 to mark client-originated command
                    // replies. Server-originated blocks can appear due to hooks
                    // or async tmux activity; they are not replies to our FIFO
                    // command stream and must not complete command_in_flight or
                    // advance the pump.
                    log.debug("ignoring server-originated tmux block in command queue err={}", .{tag == .block_err});
                    command_consumed = false;
                    return actions.items;
                }

                if (self.command_in_flight) {
                    if (self.command_queue.first()) |cmd| {
                        if (cmd.* == .pane_snapshot and tag != .block_err) {
                            const complete = self.receiveSnapshotBlock(cmd.pane_snapshot, block.content) catch
                                return self.defunct();
                            if (!complete) return actions.items;
                        }
                    }
                    self.receivedCommandOutput(
                        &actions,
                        block.content,
                        tag == .block_err,
                    ) catch {
                        log.warn("failed to process command output, becoming defunct", .{});
                        return self.defunct();
                    };
                    self.command_in_flight = false;
                } else {
                    self.last_error = .unexpected_block; // ROOTSHELL-TMUX (id=control-error-code)
                    log.info("unexpected client-originated block output (no command in flight) err={}", .{tag == .block_err});
                    var arena = self.action_arena.promote(self.alloc);
                    defer self.action_arena = arena.state;
                    actions.append(arena.allocator(), .recover) catch return self.defunct();
                    command_consumed = false;
                    return actions.items;
                }

                // Slot is available because a client-originated block completed
                // the tracked command in flight.
                command_consumed = true;
            },

            .output => |out| {
                self.handlePaneOutput(out.pane_id, out.data);
                self.applyStagedIfUnbatched(&actions);
            },

            // Extended output: sent instead of %output when pause-after
            // flow control is enabled. Treated identically to %output;
            // the age_ms field is informational for flow control timing.
            .extended_output => |out| {
                self.handlePaneOutput(out.pane_id, out.data);
                self.applyStagedIfUnbatched(&actions);
            },

            // Session changed means we switched to a different tmux session.
            // We need to reset our state and start fresh with list-windows.
            // This completely replaces the viewer, so treat it like a fresh start.
            .session_changed => |info| {
                self.sessionChanged(
                    &actions,
                    info.id,
                    info.name,
                ) catch {
                    log.warn("failed to handle session change, becoming defunct", .{});
                    return self.defunct();
                };

                // Command is consumed because sessionChanged resets
                // our entire viewer.
                command_consumed = true;
            },

            // Layout changed of a single window.
            .layout_change => |info| self.layoutChanged(
                &actions,
                info.window_id,
                info.layout,
                info.visible_layout,
                info.raw_flags,
            ) catch {
                // Note: in the future, we can probably handle a failure
                // here with a fallback to remove this one window, list
                // windows again, and try again.
                log.warn("failed to handle layout change, becoming defunct", .{});
                return self.defunct();
            },

            // A window was added to this session.
            .window_add => self.refreshWindowList() catch {
                log.warn("failed to handle window add, becoming defunct", .{});
                return self.defunct();
            },

            // The active window changed in the session. Refresh the
            // window list so that layout reconciliation can update
            // the active window/pane focus. Only react if this
            // notification is for our current session.
            .session_window_changed => |info| {
                if (info.session_id == self.session_id) {
                    self.refreshWindowList() catch {
                        log.warn("failed to handle session window change, becoming defunct", .{});
                        return self.defunct();
                    };
                }
            },

            // A window was closed in this session.
            .window_close => self.refreshWindowList() catch {
                log.warn("failed to handle window close, becoming defunct", .{});
                return self.defunct();
            },

            // The active pane changed in tmux. Forward to the caller
            // so it can update focus to the correct window and pane.
            .window_pane_changed => |info| {
                // The notification can race ahead of the pane's creation (a
                // split's %window-pane-changed can land before our layout
                // refresh tracked the new pane). Recording an untracked id
                // would project a focus op for a nonexistent pane into every
                // later reconcile; refresh the window list instead, which
                // re-reads layouts AND active panes. Must NOT return early:
                // the command-pump tail below is what emits the queued
                // list-windows when nothing is in flight. ROOTSHELL-TMUX
                // (id=viewer-pane-changed-untracked)
                if (!self.panes.contains(info.pane_id)) {
                    log.info("window-pane-changed for untracked pane={}, refreshing window list", .{info.pane_id});
                    self.refreshWindowList() catch {
                        log.warn("failed to handle window pane change, becoming defunct", .{});
                        return self.defunct();
                    };
                } else {
                    for (self.windows.items) |*window| {
                        if (window.id == info.window_id) {
                            window.active_pane_id = info.pane_id;
                            break;
                        }
                    }

                    var arena = self.action_arena.promote(self.alloc);
                    defer self.action_arena = arena.state;
                    actions.append(arena.allocator(), .{
                        .focus = .{
                            .window_id = info.window_id,
                            .pane_id = info.pane_id,
                        },
                    }) catch {
                        log.warn("failed to queue focus action for window={} pane={}", .{
                            info.window_id,
                            info.pane_id,
                        });
                    };
                }
            },

            // A session was created or destroyed somewhere on the server.
            // If it was our own session we will get an exit notification
            // very soon. Either way, forward an action so the app can
            // refresh any visible session list (dashboard).
            // ROOTSHELL-TMUX (id=viewer-sessions-changed)
            .sessions_changed => {
                var act_arena = self.action_arena.promote(self.alloc);
                defer self.action_arena = act_arena.state;
                actions.append(act_arena.allocator(), .sessions_changed) catch {
                    log.warn("failed to queue sessions_changed action", .{});
                };
            },

            // Update the window name and notify the caller so it can
            // update the tab title.
            .window_renamed => |info| {
                var win_arena = self.windows_arena.promote(self.alloc);
                defer self.windows_arena = win_arena.state;
                const win_alloc = win_arena.allocator();

                for (self.windows.items) |*window| {
                    if (window.id == info.id) {
                        // Dupe the new name onto the windows arena. The old
                        // name leaks on the arena until the next full reset
                        // (receivedListWindows). This is bounded in practice:
                        // renames are infrequent, and any topology change
                        // (add/close/switch) triggers list_windows which
                        // resets the arena via free_all.
                        window.name = win_alloc.dupe(u8, info.name) catch {
                            log.warn("failed to dupe window name for rename", .{});
                            break;
                        };
                        // Emit through the shared precedence helper: the
                        // active-pane title (#T) keeps priority over the
                        // window name (#W) when one is set.
                        self.emitWindowTitle(&actions, info.id);
                        return actions.items;
                    }
                }
            },

            // A pane's mode changed (e.g., entered/exited copy mode).
            // Query the actual mode since the notification only provides
            // the pane ID, not the mode name.
            .pane_mode_changed => |info| {
                if (self.panes.contains(info.pane_id)) {
                    self.queueCommands(&.{
                        .{ .pane_mode_query = info.pane_id },
                    }) catch {
                        log.warn("failed to queue pane mode query for pane={}", .{info.pane_id});
                    };
                }
            },

            // Update the session name and notify the caller so it can
            // update the Ghostty window title. The old name leaks on
            // windows_arena until the next receivedListWindows reset
            // (see window_renamed for the same bounded-leak rationale).
            //
            // tmux BROADCASTS this to every control client with no session
            // gate (control-notify.c control_notify_session_renamed, unlike
            // control_notify_window_renamed just above it), so a rename of
            // ANY session on the server lands here. Applying a foreign one
            // would relabel this gateway with another session's name and
            // corrupt the attached-session identity the app's tab-menu
            // "Rename Session" then targets. Those only get the list-churn
            // nudge. ROOTSHELL-TMUX (id=viewer-session-renamed-scope)
            .session_renamed => |info| {
                var act_arena = self.action_arena.promote(self.alloc);
                defer self.action_arena = act_arena.state;
                const act_alloc = act_arena.allocator();

                if (info.id != self.session_id) {
                    actions.append(act_alloc, .sessions_changed) catch {
                        log.warn("failed to queue sessions_changed action", .{});
                    };
                    return actions.items;
                }

                var win_arena = self.windows_arena.promote(self.alloc);
                defer self.windows_arena = win_arena.state;
                const win_alloc = win_arena.allocator();

                self.session_name = win_alloc.dupe(u8, info.name) catch {
                    log.warn("failed to dupe session name for rename", .{});
                    return actions.items;
                };
                actions.append(act_alloc, .{ .session_title = .{
                    .name = self.session_name,
                } }) catch {
                    log.warn("failed to queue session_title action", .{});
                    return actions.items;
                };
                // Renames also update the app's persisted session identity
                // (reconnect-by-name). ROOTSHELL-TMUX (id=viewer-session-info)
                actions.append(act_alloc, .{ .session_info = .{
                    .id = self.session_id,
                    .name = self.session_name,
                } }) catch {
                    log.warn("failed to queue session_info action", .{});
                };
                // A dashboard open on THIS gateway lists every session on the
                // server, so its row for us is now stale too.
                actions.append(act_alloc, .sessions_changed) catch {
                    log.warn("failed to queue sessions_changed action", .{});
                };
                return actions.items;
            },

            // A subscribed format value changed (`refresh-client -B`). We
            // subscribe to `@*:#{pane_title}`, so each notification carries a
            // window id and that window's active-pane title (#T). Store it and
            // refresh the tab title (pane title preferred, window name as the
            // fallback). Unsolicited like the other %-notifications, so fall
            // through and leave the command-slot bookkeeping untouched.
            .subscription_changed => |info| {
                if (std.mem.eql(u8, info.name, control.title_subscription_name)) {
                    self.setPaneTitle(info.window_id, info.value) catch {
                        log.warn("failed to store pane title for window={}", .{info.window_id});
                    };
                    self.emitWindowTitle(&actions, info.window_id);
                } else if (std.mem.eql(u8, info.name, control.layout_subscription_name)) {
                    // ROOTSHELL-TMUX (id=tmux-floating-panes)
                    // A failed rebuild can leave the windows pointing at
                    // freed memory, as with `%layout-change`.
                    self.subscribedLayoutChanged(&actions, info.window_id, info.value) catch |err| {
                        log.warn("failed to apply subscribed layout window={} err={}, becoming defunct", .{ info.window_id, err });
                        return self.defunct();
                    };
                }
            },

            // Pause/continue relate to refresh-client -A pause-after flow
            // control. When a pane falls `pause-after` seconds behind (e.g.
            // the iOS app was backgrounded and stopped draining the link),
            // tmux PAUSES the pane: it DISCARDS that pane's queued output
            // (tmux control.c control_pause_pane -> control_discard_pane,
            // control_check_age) and sends %pause. %continue does NOT replay
            // the discarded gap — control_continue_pane just resets the
            // offset to the pane's CURRENT content — so the only way to
            // recover the lost bytes is to re-capture the pane. We therefore
            // auto-continue AND re-fetch the pane's history+visible state.
            // ROOTSHELL-TMUX (id=pause-after-recover)
            .pause => |info| {
                if (self.panes.getEntry(info.pane_id)) |entry| {
                    const pane = entry.value_ptr.*;
                    pane.paused = true;
                    var act_arena = self.action_arena.promote(self.alloc);
                    defer self.action_arena = act_arena.state;
                    actions.append(act_arena.allocator(), .{ .pane_paused = .{
                        .pane_id = info.pane_id,
                        .paused = true,
                    } }) catch {
                        log.warn("failed to queue pane_paused action for pane={}", .{info.pane_id});
                    };
                    // Auto-continue: resume live %output. This resets tmux's
                    // offset to the current pane content, so the bytes
                    // discarded while paused are gone from the stream.
                    const owner: CommandOwner = if (self.recovery_jobs.items.len > 0)
                        .recovery
                    else
                        .ordinary;
                    self.queueCommandsWithOwner(
                        &.{.{ .continue_pane = info.pane_id }},
                        owner,
                    ) catch {
                        log.warn("failed to queue continue_pane for pane={}", .{info.pane_id});
                    };
                    // Re-capture to recover the discarded gap, but ONLY when
                    // the pane is already initialized: a still-capturing pane
                    // is mid-startup-batch, and stacking another batch would
                    // corrupt the command FIFO (we just re-send continue for
                    // it). Park the pane uninitialized + capture_pending so
                    // live %output is suppressed during the history replay
                    // (which blanks the active area; see
                    // id=viewer-pane-bounded-lock) and so the trailing
                    // session-wide pane_state can't re-initialize OTHER panes
                    // that are mid-recapture. The pane_state re-initializes
                    // THIS pane (completion arm in receivedPaneState).
                    if (pane.initialized) {
                        log.info("tmux pane {} paused (pause-after); re-capturing to recover discarded output", .{info.pane_id});
                        pane.initialized = false;
                        pane.capture_pending = true;
                        pane.pause_recapture = true;
                        self.queueCommands(&.{
                            .{ .pane_history = .{ .id = info.pane_id, .screen_key = .primary } },
                            .{ .pane_visible = .{ .id = info.pane_id, .screen_key = .primary } },
                            .{ .pane_history = .{ .id = info.pane_id, .screen_key = .alternate } },
                            .{ .pane_visible = .{ .id = info.pane_id, .screen_key = .alternate } },
                            .{ .pane_state = self.session_id },
                        }) catch {
                            // OOM: re-arm so live output isn't suppressed
                            // forever (degrade to no-recapture, not a wedge).
                            pane.initialized = true;
                            pane.capture_pending = false;
                            pane.pause_recapture = false;
                            log.warn("failed to queue pause recapture for pane={}", .{info.pane_id});
                        };
                    } else if (pane.pause_recapture or pane.snapshot_requested) {
                        // A queued/in-flight/deferred atomic snapshot is also a
                        // recapture: %pause invalidates it even if it did not start
                        // as pause recovery. The replacement must follow continue.
                        // Already mid pause-recapture and tmux discarded ANOTHER
                        // gap (the link is still congested). The in-flight batch
                        // may have captured BEFORE this newest gap, so schedule a
                        // FRESH recapture to run after the current batch completes
                        // (handled in the pane_state completion arm). We do NOT
                        // stack a second batch now — that would corrupt the
                        // command FIFO. Self-healing: pauses keep scheduling
                        // recaptures until the link quiets. ROOTSHELL-TMUX
                        // (id=pause-after-recover)
                        pane.recapture_again = true;
                        log.info("tmux pane {} re-paused mid-recapture; scheduling another recapture", .{info.pane_id});
                    } else {
                        // Uninitialized because of the STARTUP capture sequence,
                        // not a pause recapture: the in-flight capture-pane will
                        // fetch the current content, so just continue. (A real
                        // %pause here is near-impossible — a freshly attached
                        // pane has ~0s of lag — but handle it safely.)
                        log.info("tmux pane {} paused (pause-after) during startup capture; continue only", .{info.pane_id});
                    }
                }
            },
            .@"continue" => |info| {
                if (self.panes.getEntry(info.pane_id)) |entry| {
                    entry.value_ptr.*.paused = false;
                    var act_arena = self.action_arena.promote(self.alloc);
                    defer self.action_arena = act_arena.state;
                    actions.append(act_arena.allocator(), .{ .pane_paused = .{
                        .pane_id = info.pane_id,
                        .paused = false,
                    } }) catch {
                        log.warn("failed to queue pane_paused action for pane={}", .{info.pane_id});
                    };
                }
            },

            // A message from the tmux server. Forward as an action so
            // the runtime can surface it (status bar, toast, etc.).
            .message => |info| {
                var act_arena = self.action_arena.promote(self.alloc);
                defer self.action_arena = act_arena.state;
                const act_alloc = act_arena.allocator();

                const text = act_alloc.dupe(u8, info.text) catch {
                    log.warn("failed to dupe message text", .{});
                    return actions.items;
                };
                actions.append(act_alloc, .{ .message = .{
                    .text = text,
                } }) catch {
                    log.warn("failed to queue message action", .{});
                    return actions.items;
                };
                return actions.items;
            },

            // These are about OTHER clients (for us we'd get `exit` or
            // `session_changed` instead), but they change what a session
            // list displays — `session_attached` counts and which session
            // each client is on — so forward the same refresh nudge as
            // `%sessions-changed`. ROOTSHELL-TMUX (id=viewer-sessions-changed)
            .client_detached,
            .client_session_changed,
            => {
                var act_arena = self.action_arena.promote(self.alloc);
                defer self.action_arena = act_arena.state;
                actions.append(act_arena.allocator(), .sessions_changed) catch {
                    log.warn("failed to queue sessions_changed action", .{});
                };
            },
        }

        // After processing commands, we add our next command to
        // execute if we have one. We do this last because command
        // processing may itself queue more commands. We only emit a
        // command if a prior command was consumed (or never existed).
        if (self.state == .command_queue and command_consumed) {
            self.ensureRecoveryCommandQueued() catch {
                log.warn("failed to queue incremental tmux recovery command", .{});
                return self.defunct();
            };
            if (self.command_queue.first()) |next_command| {
                // We should not have any commands, because our nextCommand
                // always queues them.
                if (comptime std.debug.runtime_safety) {
                    for (actions.items) |action| {
                        if (action == .command) assert(false);
                    }
                }

                var arena = self.action_arena.promote(self.alloc);
                defer self.action_arena = arena.state;
                const arena_alloc = arena.allocator();

                var builder: std.Io.Writer.Allocating = .init(arena_alloc);
                next_command.formatCommand(&builder.writer) catch
                    return self.defunct();
                actions.append(
                    arena_alloc,
                    .{ .command = builder.writer.buffered() },
                ) catch return self.defunct();
                self.command_in_flight = true;
            }
        }

        return actions.items;
    }

    /// When the layout changes for a single window, a pane may be added
    /// or removed that we've never seen, in addition to the layout itself
    /// physically changing.
    ///
    /// To handle this, its similar to list-windows except we expect the
    /// window to already exist. We update the layout, do the initLayout
    /// call for any diffs, setup commands to capture any new panes,
    /// prune any removed panes.
    fn layoutChanged(
        self: *Viewer,
        actions: *std.ArrayList(Action),
        window_id: usize,
        layout_str: []const u8,
        visible_str: []const u8,
        raw_flags: []const u8,
    ) !void {
        // Find the window this layout change is for.
        const window: *Window = window: for (self.windows.items) |*w| {
            if (w.id == window_id) break :window w;
        } else {
            log.info("layout change for unknown window id={}", .{window_id});
            return;
        };

        // Update the zoom state from the window-flags field of %layout-change so a
        // live `prefix-z` toggle is reflected without waiting for a list-windows
        // refresh. The 'Z' flag means the active pane is shown fullscreen.
        // ROOTSHELL-TMUX (id=tmux-zoom)
        window.zoomed = std.mem.indexOfScalar(u8, raw_flags, 'Z') != null;
        window.layout_hash = layoutHash(layout_str, visible_str, window.zoomed);

        // Validate the layout string before doing any destructive arena
        // work. The arena reset below invalidates all existing layout
        // pointers, so a parse failure after that point would leave
        // dangling references. Validating first keeps state intact on
        // bad input from tmux.
        {
            var check_arena: ArenaAllocator = .init(self.alloc);
            defer check_arena.deinit();
            const checked = Layout.parseServer(check_arena.allocator(), layout_str) catch {
                log.info(
                    "failed to parse window layout id={} layout={s}",
                    .{ window_id, layout_str },
                );
                return;
            };

            // Topology cap: %layout-change grows panes without passing
            // through receivedListWindows' caps, so a hostile server could
            // otherwise inflate every window one layout-change at a time.
            // Reject (keep the old layout) when the session's total pane
            // count would exceed the cap; per-layout width is already
            // bounded by the parser's node cap. ROOTSHELL-TMUX
            // (id=viewer-topology-caps)
            var total_panes: usize = checked.countPanes();
            for (self.windows.items) |w| {
                if (w.id == window_id) continue;
                total_panes += w.layout.countPanes();
            }
            if (total_panes > MAX_TOTAL_PANES) {
                log.warn(
                    "topology cap: rejecting layout change for window id={} ({} total panes > {})",
                    .{ window_id, total_panes, MAX_TOTAL_PANES },
                );
                return;
            }
        }

        // Clone unchanged windows' layouts into a temporary arena BEFORE
        // resetting the shared arena. After arena.reset(.retain_capacity),
        // the backing pages are reused and old layout pointers become
        // invalid — new allocations from the same arena will overwrite
        // the old data. We must preserve the unchanged layouts in
        // separate memory first.
        var tmp_arena: ArenaAllocator = .init(self.alloc);
        defer tmp_arena.deinit();
        const tmp_alloc = tmp_arena.allocator();

        for (self.windows.items) |*w| {
            // Window names live on the SAME shared arena (receivedListWindows
            // and %window-renamed both dupe onto it), so the reset below
            // invalidates them too — including the changed window's, which is
            // why this is unconditional while the layout clone skips it.
            // A dangling name silently becomes whatever the fresh layout
            // allocations overwrite it with, and resolveWindowTitle hands it
            // straight to the tab title for any window whose #{pane_title} is
            // empty: the garbage tab titles seen when a second, smaller client
            // attaches and floods %layout-change with no list-windows between.
            // ROOTSHELL-TMUX (id=layout-change-preserve-window-name)
            w.name = try tmp_alloc.dupe(u8, w.name);

            if (w.id == window_id) continue;
            w.layout = try w.layout.clone(tmp_alloc);
        }

        // Reset the shared windows arena and rebuild all layouts. We must
        // rebuild all windows because their layout data shares the arena.
        // Window count is small so this is cheap.
        var win_arena = self.windows_arena.promote(self.alloc);
        defer self.windows_arena = win_arena.state;

        // Save session_name to the stack before resetting, since it
        // lives on this arena and the reset invalidates the pointer.
        var saved_name_buf: [256]u8 = undefined;
        const saved_name_len = @min(self.session_name.len, saved_name_buf.len);
        @memcpy(saved_name_buf[0..saved_name_len], self.session_name[0..saved_name_len]);

        _ = win_arena.reset(.retain_capacity);
        const win_alloc = win_arena.allocator();

        // Re-dupe session_name from the stack copy onto the fresh arena.
        self.session_name = win_alloc.dupe(u8, saved_name_buf[0..saved_name_len]) catch "";

        // Parse the layout. Validation above confirmed the string is
        // well-formed, so only allocation failure is possible here.
        const new_layout: Layout = try Layout.parseServer(win_alloc, layout_str);
        window.layout = new_layout;
        try self.applyFloatState(win_alloc, window, visible_str);

        // Track the size tmux actually resolved. Without this, width/height are
        // only ever written by receivedListWindows, so after a foreign client
        // clamps the session the ensure_window op keeps reporting the old, larger
        // size. The app reads that as the window having GROWN and re-pushes its
        // own size, tmux clamps it again, and the resulting %layout-change
        // sustains the loop. ROOTSHELL-TMUX (id=layout-change-track-window-size)
        // A lone floating pane's layout has no window size; keep the reported
        // one. ROOTSHELL-TMUX (id=tmux-floating-panes)
        if (new_layout.width > 0 and new_layout.height > 0) {
            window.width = new_layout.width;
            window.height = new_layout.height;
        }

        // Re-clone unchanged windows' layouts from the temporary arena
        // onto the fresh shared arena. The tmp_arena data is still valid
        // since we haven't freed it yet (deferred above).
        for (self.windows.items) |*w| {
            // Re-dupe from the tmp_arena copy taken above; unconditional for
            // the same reason. ROOTSHELL-TMUX (id=layout-change-preserve-window-name)
            w.name = try win_alloc.dupe(u8, w.name);

            if (w.id == window_id) continue;
            w.layout = try w.layout.clone(win_alloc);
        }

        // Reset our action arena so we can build up actions.
        var arena = self.action_arena.promote(self.alloc);
        defer self.action_arena = arena.state;
        const arena_alloc = arena.allocator();

        // Our initial action is to definitely let the caller know that
        // some windows changed.
        try actions.append(arena_alloc, .{ .windows = self.windows.items });

        // Sync up our panes
        try self.syncLayouts(self.windows.items);
    }

    /// Refresh the full window list from tmux. Used by window add, close,
    /// and session-window-changed notifications — all of which discard the
    /// individual window ID and do a full list-windows query instead.
    ///
    /// Coalesces duplicate requests: if a `.list_windows` command is already
    /// queued (or in-flight as the first entry), no additional one is appended.
    /// Back-to-back add/close/switch notifications during session restructuring
    /// would otherwise grow the queue with redundant full refreshes.
    fn refreshWindowList(self: *Viewer) !void {
        // Check whether list_windows is already queued.
        var it = self.command_queue.iterator(.forward);
        while (it.next()) |cmd| {
            if (cmd.* == .list_windows) return;
        }
        try self.queueCommands(&.{.list_windows});
    }

    /// Store the active-pane title for a window (from the `#{pane_title}`
    /// subscription). Owns a copy on `self.alloc`, freeing any prior value.
    /// No-op when the value is unchanged.
    fn setPaneTitle(self: *Viewer, window_id: usize, value: []const u8) Allocator.Error!void {
        if (self.pane_titles.get(window_id)) |existing| {
            if (std.mem.eql(u8, existing, value)) return;
        }
        const dup = try self.alloc.dupe(u8, value);
        errdefer self.alloc.free(dup);
        const gop = try self.pane_titles.getOrPut(self.alloc, window_id);
        if (gop.found_existing) self.alloc.free(gop.value_ptr.*);
        gop.value_ptr.* = dup;
    }

    /// Resolve a window's tab title applying the title precedence: the
    /// active-pane title (`#T`, from the `pane_titles` cache) wins; the tmux
    /// window name (`#W`) is the fallback. Shared by `emitWindowTitle` (the
    /// live `%subscription-changed` / `%window-renamed` path) and the topology
    /// snapshot (`apprt/surface_tmux.zig`) so a full `planTmuxReconcile` rebuild
    /// preserves `#T` for inactive windows that tmux won't re-send (it dedups
    /// subscription values server-side). Returns "" when neither is known.
    /// ROOTSHELL-TMUX (id=viewer-resolve-window-title).
    pub fn resolveWindowTitle(self: *const Viewer, window_id: usize, window_name: []const u8) []const u8 {
        const pane_title: []const u8 = if (self.pane_titles.get(window_id)) |t| t else "";
        return if (pane_title.len > 0) pane_title else window_name;
    }

    /// Append a `.title` action for a window, applying the title precedence via
    /// `resolveWindowTitle`: the active-pane title (`#T`) wins; the tmux window
    /// name (`#W`) is the fallback when the pane has no title set. Mirrors a
    /// regular `tmux attach` with `set-titles-string '#T'`. No-op if neither is
    /// known yet. The title slice (pane title on `self.alloc`, or window name on
    /// the windows arena) stays valid through the synchronous action processing
    /// in the caller.
    fn emitWindowTitle(self: *Viewer, actions: *std.ArrayList(Action), window_id: usize) void {
        const window_name: []const u8 = name: {
            for (self.windows.items) |w| {
                if (w.id == window_id) break :name w.name;
            }
            break :name "";
        };
        const title: []const u8 = self.resolveWindowTitle(window_id, window_name);
        if (title.len == 0) return;

        // Same value the app already has: skip the message and the reconcile.
        if (self.last_emitted_titles.get(window_id)) |last| {
            if (std.mem.eql(u8, last, title)) return;
        }

        var act_arena = self.action_arena.promote(self.alloc);
        defer self.action_arena = act_arena.state;
        actions.append(act_arena.allocator(), .{ .title = .{
            .window_id = window_id,
            .name = title,
        } }) catch {
            log.warn("failed to queue title action for window={}", .{window_id});
            return;
        };
        // Recorded only once queued; a later mailbox drop calls
        // forgetEmittedTitle so the next event re-sends.
        self.rememberEmittedTitle(window_id, title) catch {
            log.warn("failed to record emitted title for window={}", .{window_id});
        };
    }

    /// The app never received the last emitted title for this window (the
    /// surface mailbox dropped it); let the next resolve send it again.
    pub fn forgetEmittedTitle(self: *Viewer, window_id: usize) void {
        if (self.last_emitted_titles.fetchRemove(window_id)) |kv| self.alloc.free(kv.value);
    }

    fn rememberEmittedTitle(self: *Viewer, window_id: usize, title: []const u8) Allocator.Error!void {
        const dup = try self.alloc.dupe(u8, title);
        errdefer self.alloc.free(dup);
        const gop = try self.last_emitted_titles.getOrPut(self.alloc, window_id);
        if (gop.found_existing) self.alloc.free(gop.value_ptr.*);
        gop.value_ptr.* = dup;
    }

    /// Forget every emitted title so the next resolve for each window is sent
    /// again. Keeps the map's capacity.
    fn clearEmittedTitles(self: *Viewer) void {
        var it = self.last_emitted_titles.iterator();
        while (it.next()) |kv| self.alloc.free(kv.value_ptr.*);
        self.last_emitted_titles.clearRetainingCapacity();
    }

    fn windowForActivePane(self: *const Viewer, pane_id: usize) ?usize {
        for (self.windows.items) |window| {
            if (window.active_pane_id == pane_id) return window.id;
        }
        return null;
    }

    fn emitPaneTitle(self: *Viewer, actions: *std.ArrayList(Action), pane_id: usize, title: []const u8) void {
        const window_id = self.windowForActivePane(pane_id) orelse return;
        self.setPaneTitle(window_id, title) catch {
            log.warn("failed to store pane title for window={}", .{window_id});
            return;
        };
        self.emitWindowTitle(actions, window_id);
    }

    const CaptureTransaction = struct {
        id: usize,
        count: u3 = 0,
        replies: [5]?[]u8 = @splat(null),

        fn deinit(self: *CaptureTransaction, alloc: Allocator) void {
            for (self.replies) |reply| if (reply) |bytes| alloc.free(bytes);
            self.* = .{ .id = self.id };
        }
    };

    fn clearCaptureTransaction(self: *Viewer) void {
        if (self.capture_transaction) |*snapshot| snapshot.deinit(self.alloc);
        self.capture_transaction = null;
    }

    fn clearPaneSnapshot(self: *Viewer, pane: *Pane) void {
        if (pane.pending_snapshot) |*snapshot| snapshot.deinit(self.alloc);
        pane.pending_snapshot = null;
        pane.snapshot_requested = false;
        pane.capture_dirty = false;
    }

    fn queuePaneSnapshot(self: *Viewer, id: usize) !void {
        const pane = self.panes.get(id) orelse return;
        if (pane.snapshot_requested) return;
        const owner: CommandOwner = if (pane.recovery_pending) .recovery else .ordinary;
        try self.queueCommandsWithOwner(&.{.{ .pane_snapshot = id }}, owner);
        pane.initialized = false;
        pane.snapshot_requested = true;
    }

    fn receiveSnapshotBlock(self: *Viewer, id: usize, content: []const u8) !bool {
        if (self.capture_transaction == null) self.capture_transaction = .{ .id = id };
        const snapshot = &self.capture_transaction.?;
        assert(snapshot.id == id and snapshot.count < 5);
        snapshot.replies[snapshot.count] = try self.alloc.dupe(u8, content);
        snapshot.count += 1;
        return snapshot.count == 5;
    }

    // Caller holds the renderer lock. A completed snapshot may wait here for a
    // bounded lock; output AFTER its state block spills until it can be applied.
    fn applyPendingSnapshot(self: *Viewer, pane: *Pane, id: usize) !void {
        var snapshot = pane.pending_snapshot.?;
        pane.pending_snapshot = null;
        defer snapshot.deinit(self.alloc);
        if (pane.pending_dropped or pane.recapture_again) {
            pane.staged.clearRetainingCapacity();
            pane.pending_vt.clearRetainingCapacity();
            pane.pending_dropped = false;
            pane.recapture_again = false;
            pane.snapshot_requested = false;
            try self.queuePaneSnapshot(id);
            return;
        }
        var state = std.mem.splitScalar(u8, std.mem.trim(u8, snapshot.replies[4].?, " \t\r\n"), ' ');
        const cols = try std.fmt.parseInt(size.CellCountInt, state.next() orelse return error.InvalidSnapshotSize, 10);
        const rows = try std.fmt.parseInt(size.CellCountInt, state.next() orelse return error.InvalidSnapshotSize, 10);
        if (cols == 0 or rows == 0) return error.InvalidSnapshotSize;
        const line = state.rest();
        const data = try output.parseFormatStruct(Format.list_panes.Struct(), line, Format.list_panes.delim);
        if (data.pane_id != id) return error.InvalidSnapshotPane;
        const private_modes_present = delimitedFieldNonEmpty(line, Format.list_panes.delim, comptime formatFieldIndex(Format.list_panes, .pane_private_modes));
        // Old partial escape sequences and query effects belong to the replaced
        // stream, not the post-snapshot bytes waiting in pending_vt.
        pane.deinitStreams();
        pane.stream = pane.terminal.vtStream();
        installPaneStreamEffects(pane, self.default_cursor_style, self.default_cursor_blink, self.report_background);
        pane.capture_pending = false;
        pane.state_pending = false;
        // Restore at the captured dimensions, then reflow to the grid the
        // SURVIVING journal starts from — its own resizes carry the pane the
        // rest of the way. Jumping straight to `grid_size` would replay the
        // journal's early output at a width it was never produced for. With no
        // journal that base IS the authoritative size, which is what keeps a
        // recovery that discarded an unapplied resize from stranding the pane
        // at its old width. ROOTSHELL-TMUX (id=viewer-output-batch)
        const target = if (pane.staged.items.len > 0)
            pane.staged_base_size
        else
            pane.grid_size;
        try pane.terminal.resize(self.alloc, .{ .cols = cols, .rows = rows, .cell_size_px = pane.cellSizePx() });
        try self.applyPaneHistory(pane, .primary, snapshot.replies[0].?);
        try self.applyPaneHistory(pane, .alternate, snapshot.replies[2].?);
        try self.receivedPaneVisible(.primary, id, snapshot.replies[1].?);
        try self.receivedPaneVisible(.alternate, id, snapshot.replies[3].?);
        try self.applyPaneState(pane, data, private_modes_present);
        try pane.terminal.resize(self.alloc, .{ .cols = target.cols, .rows = target.rows, .cell_size_px = pane.cellSizePx() });
        pane.initialized = true;
        pane.snapshot_requested = false;
        pane.capture_dirty = false;
        pane.pause_recapture = false;
        pane.capture_retries = 0;
        pane.recovery_pending = false;
        if (recoveryWindowForPane(self.windows.items, id)) |window_id|
            self.completeRecoveryWindow(window_id);
    }

    /// Handle output (or extended output) for a pane. Suppresses data for
    /// panes that haven't completed their capture-pane initialization
    /// sequence — processing output before capture completes would corrupt
    /// the terminal state being built up by receivedPaneHistory/Visible.
    fn handlePaneOutput(self: *Viewer, pane_id: usize, data: []const u8) void {
        const pane = if (self.panes.getEntry(pane_id)) |entry|
            entry.value_ptr.*
        else
            null;
        if (pane != null and !pane.?.initialized and pane.?.pending_snapshot == null) {
            pane.?.capture_dirty = true;
            log.debug("suppressing output for uninitialized pane id={}", .{pane_id});
        } else {
            self.receivedOutput(pane_id, data);
        }
    }

    /// Free retired panes whose child surface has detached (its `threadExit`
    /// cleared `renderer_mutex`). Safe to call any time; still-attached panes
    /// stay retired until their child goes away (or the viewer deinits).
    fn reapRetiredPanes(self: *Viewer) void {
        var i: usize = 0;
        while (i < self.retired_panes.items.len) {
            const pane = self.retired_panes.items[i];
            if (!pane.isRetained()) {
                pane.deinit(self.alloc);
                self.alloc.destroy(pane);
                _ = self.retired_panes.swapRemove(i);
            } else {
                i += 1;
            }
        }
    }

    fn recoveryWindowForPane(windows: []const Window, pane_id: usize) ?usize {
        for (windows) |window| {
            if (layoutContainsPane(window.layout, pane_id)) return window.id;
        }
        return null;
    }

    fn recoveryHasWindow(self: *const Viewer, window_id: usize) bool {
        for (self.recovery_jobs.items) |job| {
            if (job.window_id == window_id) return true;
        }
        return false;
    }

    fn recoveryWindowIndex(self: *const Viewer, window_id: usize) usize {
        for (self.windows.items) |window| {
            if (window.id == window_id) return window.index;
        }
        return std.math.maxInt(usize);
    }

    fn nextRecoveryWindow(self: *const Viewer) ?usize {
        if (self.recovery_priority_window) |preferred| {
            if (self.recoveryHasWindow(preferred)) return preferred;
        }
        var result: ?usize = null;
        var result_index: usize = std.math.maxInt(usize);
        for (self.recovery_jobs.items) |job| {
            const index = self.recoveryWindowIndex(job.window_id);
            if (result == null or index < result_index or
                (index == result_index and job.window_id < result.?))
            {
                result = job.window_id;
                result_index = index;
            }
        }
        return result;
    }

    /// Add exactly one recovery command when no ordinary tracked command is
    /// waiting. The pull pump calls this after every command completion, making
    /// background work interruptible without ever canceling a streaming block.
    /// ROOTSHELL-TMUX (id=viewer-active-first-recovery)
    fn ensureRecoveryCommandQueued(self: *Viewer) Allocator.Error!void {
        if (self.recovery_queued != null or self.recovery_jobs.items.len == 0) return;
        if (!self.command_queue.empty()) {
            assert(self.command_queue.len() == self.command_owners.len());
            var owners = self.command_owners.iterator(.forward);
            while (owners.next()) |owner| {
                if (owner.* == .ordinary) {
                    // Ordinary tracked work may be inserted between incremental
                    // capture steps (resize, query, pause recapture, topology
                    // refresh, etc.). While it runs the pane remains gated, so
                    // preserving an earlier history/visible step can leave output
                    // that scrolled during the interruption in neither snapshot.
                    // Recovery-owned commands are deliberately ignored: rewinding
                    // for our own color/state/title work makes multi-pane recovery
                    // repeat quadratically.
                    var rewound = false;
                    for (self.recovery_jobs.items) |*job| {
                        if (job.completed > 0) {
                            job.completed = 0;
                            rewound = true;
                        }
                    }
                    if (rewound) {
                        log.info("tmux discard recovery interrupted; rewinding partial captures", .{});
                    }
                    break;
                }
            }
            return;
        }
        const window_id = self.nextRecoveryWindow() orelse return;

        for (self.recovery_jobs.items) |*job| {
            if (job.window_id != window_id or job.completed >= 4) continue;
            if (job.colors_before_capture) {
                job.colors_before_capture = false;
                try self.queuePaneColorReports(job.pane_id, .recovery);
                if (!self.command_queue.empty()) return;
            }
            const command: Command = switch (job.completed) {
                0 => .{ .pane_history = .{ .id = job.pane_id, .screen_key = .primary } },
                1 => .{ .pane_visible = .{ .id = job.pane_id, .screen_key = .primary } },
                2 => .{ .pane_history = .{ .id = job.pane_id, .screen_key = .alternate } },
                3 => .{ .pane_visible = .{ .id = job.pane_id, .screen_key = .alternate } },
                else => unreachable,
            };
            try self.queueRecoveryCommands(&.{command});
            self.recovery_queued = .{
                .window_id = window_id,
                .pane_id = job.pane_id,
                .step = job.completed,
            };
            return;
        }

        // Every pane in this window has all four captures. Apply state only to
        // this window, then release its live output independently of background
        // windows.
        try self.queueRecoveryCommands(&.{.{ .window_pane_state = window_id }});
        self.recovery_queued = .{
            .window_id = window_id,
            .pane_id = null,
            .step = 4,
        };
    }

    fn completeRecoveryCommand(self: *Viewer, command: Command) void {
        const queued = self.recovery_queued orelse {
            // A renderer-lock retry appends its own scoped state command after
            // the scheduler's original one. When that retry succeeds there is
            // no recovery_queued slot left, but it can complete the window
            // directly instead of making the scheduler send a third copy.
            if (command == .window_pane_state) {
                self.completeRecoveryWindow(command.window_pane_state);
            }
            return;
        };
        const matches = recoveryCommandMatches(queued, command);
        if (!matches) return;
        self.recovery_queued = null;

        // The capture result may already have reached the pane parser, but the
        // job was rewound when another window took priority. Do not preserve
        // this stale step: recovery will recapture history through visible as
        // one uninterrupted sequence when it returns to this pane.
        if (queued.preempted) return;

        if (queued.step < 4) {
            for (self.recovery_jobs.items) |*job| {
                // Capture commands target a pane id, so their result remains
                // valid if authoritative topology moved that pane to another
                // window while the command was in flight.
                if (job.pane_id == queued.pane_id.?) {
                    if (job.completed == queued.step) job.completed += 1;
                    return;
                }
            }
            return;
        }

        self.completeRecoveryWindow(queued.window_id);
    }

    fn recoveryCommandMatches(queued: RecoveryQueued, command: Command) bool {
        return switch (command) {
            .pane_history => |cap| match: {
                const expected: ScreenSet.Key = if (queued.step == 0) .primary else .alternate;
                break :match (queued.step == 0 or queued.step == 2) and
                    queued.pane_id == cap.id and cap.screen_key == expected;
            },
            .pane_visible => |cap| match: {
                const expected: ScreenSet.Key = if (queued.step == 1) .primary else .alternate;
                break :match (queued.step == 1 or queued.step == 3) and
                    queued.pane_id == cap.id and cap.screen_key == expected;
            },
            .window_pane_state => |window_id| queued.step == 4 and
                queued.window_id == window_id,
            else => false,
        };
    }

    fn completeRecoveryWindow(self: *Viewer, window_id: usize) void {
        var has_jobs = false;
        for (self.recovery_jobs.items) |job| {
            if (job.window_id != window_id) continue;
            has_jobs = true;
            if (self.panes.get(job.pane_id)) |pane| {
                if (pane.recovery_pending) return;
            }
        }
        if (!has_jobs) return;

        var i: usize = 0;
        while (i < self.recovery_jobs.items.len) {
            if (self.recovery_jobs.items[i].window_id == window_id) {
                _ = self.recovery_jobs.orderedRemove(i);
            } else i += 1;
        }
        if (self.recovery_priority_window == window_id) {
            self.recovery_priority_window = null;
        }

        const elapsed_ms = if (self.recovery_started) |started|
            started.durationTo(.now(self.io, .awake)).toMilliseconds()
        else
            0;
        if (!self.recovery_first_window_ready) {
            self.recovery_first_window_ready = true;
            log.info(
                "tmux discard recovery selected-ready window=@{} elapsed_ms={} pending_windows={}",
                .{ window_id, elapsed_ms, self.recoveryPendingWindowCount() },
            );
            // Titles are no longer on the selected-window critical path. Restore
            // the subscription now, before incremental background recovery.
            if (!self.title_subscription_queued) {
                self.queueRecoveryCommands(&.{.subscribe_titles}) catch {
                    log.warn("failed to restore tmux title subscription after selected-ready", .{});
                    return;
                };
                if (anyJsonLayout(self.windows.items)) self.queueRecoveryCommands(&.{.subscribe_layouts}) catch {
                    log.warn("failed to restore tmux layout subscription after selected-ready", .{});
                };
                self.title_subscription_queued = true;
            }
        }
        if (self.recovery_jobs.items.len == 0) {
            log.info("tmux discard recovery all-ready elapsed_ms={}", .{elapsed_ms});
            self.recovery_started = null;
            self.recovery_new_panes_incrementally = false;
        }
    }

    fn recoveryPendingWindowCount(self: *const Viewer) usize {
        var count: usize = 0;
        for (self.recovery_jobs.items, 0..) |job, index| {
            var seen = false;
            for (self.recovery_jobs.items[0..index]) |prior| {
                if (prior.window_id == job.window_id) {
                    seen = true;
                    break;
                }
            }
            if (!seen) count += 1;
        }
        return count;
    }

    fn prioritizeRecoveryWindow(self: *Viewer, window_id: usize) void {
        self.reset_preferred_window = window_id;
        if (self.recoveryHasWindow(window_id)) {
            // A pane is not live until its full capture sequence and scoped
            // pane-state application finish. If we preserve partial progress
            // while another window recovers, output that scrolls between the
            // history and visible snapshots can fall into neither. Rewind all
            // displaced partial jobs, and invalidate a displaced in-flight
            // reply, so they resume from a fresh history snapshot.
            const finishing_window: ?usize = if (self.recovery_queued) |queued|
                if (queued.step == 4) queued.window_id else null
            else
                null;
            for (self.recovery_jobs.items) |*job| {
                if (job.window_id != window_id and
                    job.window_id != finishing_window and
                    job.completed > 0)
                {
                    job.completed = 0;
                }
            }
            if (self.recovery_queued) |*queued| {
                if (queued.window_id != window_id and queued.step < 4) {
                    queued.preempted = true;
                }
            }
            self.recovery_priority_window = window_id;
            log.info("tmux discard recovery reprioritized window=@{}", .{window_id});
        }
    }

    fn syncLayouts(
        self: *Viewer,
        windows: []const Window,
    ) !void {
        // Reap any panes pruned earlier whose child surfaces have since
        // detached, before we churn the pane map again.
        self.reapRetiredPanes();

        // Apply staged output (with side effects) before `initLayout` reflows
        // any pane; it falls back to the in-lock apply there on a miss.
        // ROOTSHELL-TMUX (id=viewer-output-batch)
        self.flushAllDeferredPanes(null, 0);

        // Go through the window layout and setup all our panes. We move
        // this into a new panes map so that we can easily prune our old
        // list.
        var panes: PanesMap = .empty;
        errdefer {
            // Clear out all the new panes.
            var panes_it = panes.iterator();
            while (panes_it.next()) |kv| {
                if (!self.panes.contains(kv.key_ptr.*)) {
                    kv.value_ptr.*.deinit(self.alloc);
                    self.alloc.destroy(kv.value_ptr.*);
                }
            }
            panes.deinit(self.alloc);
        }
        for (windows) |window| try initLayout(
            self.io,
            self.alloc,
            self.colors,
            self.default_cursor_style,
            self.default_cursor_blink,
            self.report_background,
            &self.panes,
            &panes,
            window.layout,
            // When the window is zoomed, tmux renders the active pane at the
            // full window content size, but window_layout still reports the
            // saved (unzoomed) leaf dims. Override that one pane's grid to the
            // layout root size (= window content size) so output doesn't wrap
            // at the pre-zoom width. The hidden panes keep their saved dims,
            // matching tmux's actual pane sizes. ROOTSHELL-TMUX
            // (id=tmux-zoom-grid-size)
            if (window.zoomed) .{
                .pane_id = window.zoomed_pane_id orelse window.active_pane_id,
                .width = window.width,
                .height = window.height,
            } else null,
        );

        // Reconcile unfinished recovery against authoritative topology. Closed
        // panes/windows disappear. A pane move invalidates any partial capture:
        // while recovery of its new window is delayed, output can scroll across
        // the old history/visible boundary even though the pane remains gated.
        // Rewind it to history and drain any displaced in-flight capture without
        // applying it. A window-scoped state reply remains valid for the panes
        // that stayed in its window; the moved pane is excluded below because
        // its job now belongs to the new window and is back at step zero.
        var recovery_i: usize = 0;
        while (recovery_i < self.recovery_jobs.items.len) {
            const pane_id = self.recovery_jobs.items[recovery_i].pane_id;
            const window_id = recoveryWindowForPane(windows, pane_id) orelse {
                _ = self.recovery_jobs.orderedRemove(recovery_i);
                continue;
            };
            if (!panes.contains(pane_id)) {
                _ = self.recovery_jobs.orderedRemove(recovery_i);
                continue;
            }
            const job = &self.recovery_jobs.items[recovery_i];
            if (job.window_id != window_id) {
                job.window_id = window_id;
                job.completed = 0;
                if (self.recovery_queued) |*queued| {
                    if (queued.pane_id == pane_id and queued.step < 4) {
                        queued.preempted = true;
                    }
                }
            }
            recovery_i += 1;
        }
        if (self.recovery_priority_window) |preferred| {
            if (!self.recoveryHasWindow(preferred)) self.recovery_priority_window = null;
        }
        if (self.recovery_jobs.items.len == 0) {
            // All unfinished work disappeared with authoritative topology.
            // Drop its timing/priority slot so a later reset starts fresh.
            self.recovery_queued = null;
            self.recovery_priority_window = null;
            self.recovery_started = null;
            self.recovery_first_window_ready = false;
        }

        // Build up the list of removed panes.
        var removed: std.ArrayList(usize) = removed: {
            var removed: std.ArrayList(usize) = .empty;
            errdefer removed.deinit(self.alloc);
            var panes_it = self.panes.iterator();
            while (panes_it.next()) |kv| {
                if (panes.contains(kv.key_ptr.*)) continue;
                try removed.append(self.alloc, kv.key_ptr.*);
            }

            break :removed removed;
        };
        defer removed.deinit(self.alloc);

        // Ensure we can add the windows
        try self.windows.ensureTotalCapacity(self.alloc, windows.len);
        const recovery_jobs_start = self.recovery_jobs.items.len;
        errdefer self.recovery_jobs.shrinkRetainingCapacity(recovery_jobs_start);

        // Get our list of added panes and setup our command queue
        // to populate them.
        //
        // If queueCommands fails partway through (OOM), some capture-pane
        // commands may already be queued for panes that won't be added
        // (because the panes errdefer above cleans up the new pane map).
        // This is safe: receivedPaneHistory and receivedPaneVisible both
        // check panes.getEntry() and gracefully skip untracked pane IDs.
        // CircBuf has no deleteNewest operation, and snapshotting head/full
        // is unsafe across potential resize+rotate, so we rely on the
        // response handlers' existing resilience rather than rolling back.
        {
            var panes_it = panes.iterator();
            var added: bool = false;
            while (panes_it.next()) |kv| {
                const pane_id: usize = kv.key_ptr.*;
                // A full surface RESET (`forceReset`) flags every existing pane
                // `reset_recapture` so it is re-captured HERE instead of reused —
                // recovering content a lossy discard dropped. The flag lives on the
                // (shared) Pane pointer initLayout carried over by id, so read+clear
                // it via the new map's value_ptr. Read-and-clear for ALL panes so it
                // can never leak into a later wedge `forceResync` (which never sets
                // it → reused, no recapture). ROOTSHELL-TMUX (id=viewer-force-reset)
                const pane_ptr = kv.value_ptr.*;
                const force_recapture = pane_ptr.reset_recapture;
                pane_ptr.reset_recapture = false;
                const existed = self.panes.contains(pane_id);
                if ((force_recapture and existed) or
                    (self.recovery_new_panes_incrementally and !existed))
                {
                    const window_id = recoveryWindowForPane(windows, pane_id) orelse {
                        // The pane is no longer present in authoritative
                        // topology; don't leave its old child suppressed.
                        pane_ptr.initialized = true;
                        pane_ptr.recovery_pending = false;
                        continue;
                    };
                    // A cold viewer has no prior local panes: these are
                    // already-running server panes reconstructed from the
                    // first topology. Their colors are scheduled per priority
                    // window. With any prior pane present, !existed means tmux
                    // really created this process during live recovery, and
                    // its report must be admitted immediately.
                    const cold_reconstruction = !existed and self.panes.count() == 0;
                    self.recovery_jobs.append(self.alloc, .{
                        .window_id = window_id,
                        .pane_id = pane_id,
                        .colors_before_capture = cold_reconstruction or
                            (existed and self.recolor_kept_panes),
                    }) catch |err| {
                        // Same OOM degradation as the former eager queue: reuse
                        // the pre-discard grid rather than strand the pane.
                        if (existed) {
                            pane_ptr.initialized = true;
                            pane_ptr.recovery_pending = false;
                            continue;
                        }
                        return err;
                    };
                    // A genuinely new pane's process may issue OSC 10/11 as
                    // soon as tmux starts it. Publish the client colors at
                    // admission, ahead of its first recovery capture, so tmux
                    // can answer that already-pending query. Existing panes
                    // being recaptured retain their prior reports.
                    // ROOTSHELL-TMUX (id=viewer-incremental-pane-colors)
                    if (!existed and !cold_reconstruction) {
                        try self.queuePaneColorReports(pane_id, .recovery);
                    }
                    pane_ptr.recovery_pending = true;
                    continue;
                }
                if (existed) continue;
                added = true;
                self.queueCommands(&.{
                    .{ .pane_history = .{ .id = pane_id, .screen_key = .primary } },
                    .{ .pane_visible = .{ .id = pane_id, .screen_key = .primary } },
                    .{ .pane_history = .{ .id = pane_id, .screen_key = .alternate } },
                    .{ .pane_visible = .{ .id = pane_id, .screen_key = .alternate } },
                }) catch |err| {
                    // OOM: for a reset-forced recapture of an EXISTING pane, degrade
                    // to reuse-without-recapture (re-mark initialized so live
                    // %output isn't suppressed forever) instead of tearing the whole
                    // viewer down. A genuinely new pane has no prior content to fall
                    // back on, so keep the original propagate-to-defunct.
                    if (force_recapture) {
                        pane_ptr.initialized = true;
                        continue;
                    }
                    return err;
                };

                // Hand tmux this pane's fg/bg up front so it can answer the
                // app's OSC 10/11 color queries instead of returning nothing
                // (which hangs apps like opencode that probe the background on
                // startup; see the `pane_color_report` command docs). Only sent
                // when we have concrete colors: the gateway terminal always does
                // (its defaults come from config), while tests/plain init use
                // `.default` (unset) colors and correctly skip the report.
                // Foreground (10) and background (11) go as two separate
                // commands: tmux parses only one OSC sequence per report.
                try self.queuePaneColorReports(pane_id, .ordinary);

                // Other terminal queries an app makes inside the pane (kitty
                // keyboard `\x1b[?u`, DECRQM of modes tmux ignores like 2026,
                // OSC 4 palette, OSC 12 cursor) hang for a `-CC` client because
                // tmux answers none of them. We answer those from the pane
                // terminal itself: tmux relays the app's raw query bytes in
                // `%output`, so the pane stream sees them and its `write_pty`
                // router (installed in `initLayout`) turns the reply into a
                // `send-keys` back to the app (see `flushPaneResponses` /
                // `reportColorQuery`). Queries tmux DOES answer (DA, DSR,
                // OSC 10/11, XTVERSION) are dropped by `tmuxAnswersResponse` so
                // the app never gets a double reply.
                //
                // Still unanswered (deliberate gaps; rare on startup, higher
                // cost, untested against the target app): OSC 52 clipboard reads
                // and XTGETTCAP (`\x1bP+q…`). If a capture shows an app stalling
                // on one of these, add its reply generation in
                // `stream_terminal.zig` the same way as `reportColorQuery`.
            }

            // If we added any panes, then we also want to resync the pane
            // state (terminal modes and cursor positions and so on). The
            // session id targets list-panes at the whole session so EVERY
            // window's panes are covered (ROOTSHELL-TMUX).
            if (added) try self.queueCommands(&.{.{ .pane_state = self.session_id }});
        }

        // No more errors after this point. We're about to replace all
        // our owned state with our temporary state, and our errdefers
        // above will double-free if there is an error.
        errdefer comptime unreachable;

        // Replace our window list if it changed. We assume it didn't
        // change if our pointer is pointing to the same data.
        if (windows.ptr != self.windows.items.ptr) {
            self.windows.clearRetainingCapacity();
            self.windows.appendSliceAssumeCapacity(windows);
        }

        // Replace our panes
        {
            // First remove our old panes. If a pane still has a child
            // surface's renderer attached, we must not free its terminal now
            // (the child's renderer thread reads it). Retire it for deferred
            // free once the child detaches; otherwise free it immediately.
            for (removed.items) |id| if (self.panes.fetchSwapRemove(
                id,
            )) |entry_const| {
                const pane = entry_const.value;
                if (pane.isRetained()) {
                    // Child still attached/en route, or an in-flight snapshot or
                    // reconcile payload still holds a raw pointer to it: defer the
                    // free. On allocation failure we leak rather than free under a
                    // live (or imminent) renderer / pointer holder.
                    self.retired_panes.append(self.alloc, pane) catch {};
                } else {
                    pane.deinit(self.alloc);
                    self.alloc.destroy(pane);
                }
            };
            // We can now deinit self.panes because the existing
            // entries are preserved.
            self.panes.deinit(self.alloc);
            self.panes = panes;
        }

        if (self.recovery_jobs.items.len > 0) {
            if (self.recovery_started == null) {
                self.recovery_started = .now(self.io, .awake);
                self.recovery_first_window_ready = false;
            }
            if (self.recovery_priority_window == null) {
                if (self.reset_preferred_window) |preferred| {
                    if (self.recoveryHasWindow(preferred)) {
                        self.recovery_priority_window = preferred;
                    }
                }
            }
            if (self.recovery_priority_window == null) {
                self.recovery_priority_window = self.nextRecoveryWindow();
            }
            log.info(
                "tmux discard recovery queued preferred=@{?} windows={} panes={}",
                .{ self.recovery_priority_window, self.recoveryPendingWindowCount(), self.recovery_jobs.items.len },
            );
            self.ensureRecoveryCommandQueued() catch {
                // Allocation failure: preserve liveness using the old grids.
                for (self.recovery_jobs.items) |job| {
                    if (self.panes.get(job.pane_id)) |pane| {
                        pane.initialized = true;
                        pane.recovery_pending = false;
                    }
                }
                self.clearRecoveryJobs();
            };
        } else {
            self.recovery_new_panes_incrementally = false;
        }
    }

    /// When a session changes, we have to basically reset our whole state.
    /// To do this, we emit an empty windows event (so callers can clear all
    /// windows), reset ourself, and start all over.
    fn sessionChanged(
        self: *Viewer,
        actions: *std.ArrayList(Action),
        session_id: usize,
        session_name: []const u8,
    ) (Allocator.Error || std.Io.Writer.Error)!void {
        // Deliver pane side effects staged earlier in this chunk before the old
        // panes die with the viewer below: `%output` carrying an OSC 52 yank
        // followed by `%session-changed` would otherwise lose the write. The
        // actions land on the DYING arena, so copy the payloads out and re-emit
        // them on the replacement's arena after the swap. Titles are dropped —
        // the windows they name are being pruned.
        // ROOTSHELL-TMUX (id=viewer-output-batch)
        var rescued: std.ArrayList(struct { kind: u8, data: []u8 }) = .empty;
        defer {
            for (rescued.items) |cw| self.alloc.free(cw.data);
            rescued.deinit(self.alloc);
        }
        {
            var staged_actions: std.ArrayList(Action) = .empty;
            self.flushAllDeferredPanes(&staged_actions, PANE_LOCK_QUICK_BUDGET_NS);
            for (staged_actions.items) |a| switch (a) {
                .pane_clipboard_write => |cw| {
                    const copy = self.alloc.dupe(u8, cw.data) catch continue;
                    rescued.append(self.alloc, .{
                        .kind = cw.kind,
                        .data = copy,
                    }) catch self.alloc.free(copy);
                },
                else => {},
            };
        }

        // Build up a new viewer. Its the easiest way to reset ourselves.
        // Carry forward the current client size.
        var replacement: Viewer = try .init(self.io, self.alloc, self.client_cols, self.client_rows);
        errdefer replacement.deinit();
        // The gateway is mid-read-chunk; the replacement must keep staging so
        // the rest of the chunk stays batched.
        // ROOTSHELL-TMUX (id=viewer-output-batch)
        replacement.batching = self.batching;
        // Carry the themed pane colors forward across the session reset.
        try replacement.setColors(self.colors);
        replacement.report_background = self.report_background; // ROOTSHELL (id=config-osc-color-report-background)
        // This is the same tmux control client, so its acknowledged size remains
        // valid across a session switch just like its stored current dimensions.
        replacement.last_applied_client_size = self.last_applied_client_size;
        replacement.input_suspended = self.input_suspended; // ROOTSHELL-TMUX (id=viewer-new-client)
        replacement.detach_requested = self.detach_requested;

        // Our actions must start out empty so we don't mix arenas
        assert(actions.items.len == 0);
        errdefer actions.* = .empty;

        // Build actions: empty windows notification + list-windows command
        var arena = replacement.action_arena.promote(replacement.alloc);
        const arena_alloc = arena.allocator();
        try actions.append(arena_alloc, .{ .windows = &.{} });

        // Fail every pending app query back to the app BEFORE the old
        // viewer (and its command queue) is deinited below — otherwise the
        // app-side continuations hang until their timeout. Tags are
        // scalars and the body is an empty literal, so nothing here
        // aliases the dying viewer. ROOTSHELL-TMUX (id=viewer-user-query)
        {
            var it = self.command_queue.iterator(.forward);
            while (it.next()) |command| switch (command.*) {
                .user_query => |q| try actions.append(arena_alloc, .{
                    .command_response = .{
                        .tag = q.tag,
                        .body = "",
                        .is_err = true,
                    },
                }),
                else => {},
            };
        }

        // Setup our command queue and put ourselves in the command queue
        // state.
        try replacement.queueCommands(&.{.list_windows});
        replacement.state = .command_queue;

        // Transfer preserved version to replacement
        replacement.tmux_version = try replacement.alloc.dupe(u8, self.tmux_version);
        replacement.server_id = try replacement.alloc.dupe(u8, self.server_id);

        // Save arena state back before swap
        replacement.action_arena = arena.state;

        // Swap our self, no more error handling after this.
        errdefer comptime unreachable;
        self.deinit();
        self.* = replacement;

        // Set our session ID and name, jump directly to the list
        self.session_id = session_id;
        {
            var win_arena = self.windows_arena.promote(self.alloc);
            defer self.windows_arena = win_arena.state;
            self.session_name = win_arena.allocator().dupe(u8, session_name) catch "";
        }

        // Tell the app which session we are attached to now (it persists
        // the name for reconnect and marks the dashboard's current row).
        // Appended on the (new) action arena post-swap; the name lives on
        // the new windows arena. ROOTSHELL-TMUX (id=viewer-session-info)
        {
            var act_arena = self.action_arena.promote(self.alloc);
            defer self.action_arena = act_arena.state;
            actions.append(act_arena.allocator(), .{ .session_info = .{
                .id = self.session_id,
                .name = self.session_name,
            } }) catch log.warn("failed to queue session_info action", .{});

            // Re-emit the clipboard writes rescued from the old panes.
            // ROOTSHELL-TMUX (id=viewer-output-batch)
            for (rescued.items) |cw| {
                const data = act_arena.allocator().dupe(u8, cw.data) catch continue;
                actions.append(act_arena.allocator(), .{ .pane_clipboard_write = .{
                    .kind = cw.kind,
                    .data = data,
                } }) catch log.warn("failed to queue rescued clipboard write", .{});
            }
        }

        assert(self.state == .command_queue);
    }

    fn receivedCommandOutput(
        self: *Viewer,
        actions: *std.ArrayList(Action),
        content: []const u8,
        is_err: bool,
    ) !void {
        // Get the command we're expecting output for. We need to get the
        // non-pointer value because we are deleting it from the circular
        // buffer immediately. This shallow copy is all we need since
        // all the memory in Command is owned by GPA.
        const command: Command = if (self.command_queue.first()) |ptr| switch (ptr.*) {
            // I truly can't explain this. A simple `ptr.*` copy will cause
            // our memory to become undefined when deleteOldest is called
            // below. I logged all the pointers and they don't match so I
            // don't know how its being set to undefined. But a copy like
            // this does work.
            inline else => |v, tag| @unionInit(
                Command,
                @tagName(tag),
                v,
            ),
        } else {
            // If we have no pending commands, this is unexpected.
            log.info("unexpected block output err={}", .{is_err});
            return;
        };
        assert(self.command_queue.len() == self.command_owners.len());
        const command_owner = self.command_owners.first().?.*;
        self.command_queue.deleteOldest(1);
        self.command_owners.deleteOldest(1);
        defer command.deinit(self.alloc);

        // ROOTSHELL-TMUX (id=viewer-command-error): tmux answered this command with
        // `%error` instead of `%end`. The block body is a human-readable error
        // string, NOT the command's expected output, so feeding it to the
        // per-command parser would corrupt state — an `%error` on `list-windows`
        // parses as ZERO windows and prunes every pane; an `%error` on
        // `capture-pane` injects the error text into the pane's scrollback. The
        // command is already consumed (deleteOldest above), so just skip parsing.
        // tmux's serial command queue means the NEXT command's response is
        // unaffected. (Don't log the body: it can carry sensitive context.)
        if (is_err) {
            if (command == .pane_snapshot) {
                self.clearCaptureTransaction();
                if (self.panes.get(command.pane_snapshot)) |pane| {
                    self.clearPaneSnapshot(pane);
                    pane.initialized = true;
                    pane.capture_pending = false;
                    pane.recovery_pending = false;
                }
                try self.queueCommands(&.{.list_windows});
            }
            self.last_error = .control_error; // ROOTSHELL-TMUX (id=control-error-code)
            log.info("tmux command {s} returned %error", .{@tagName(command)});
            if (self.input_suspended) switch (command) {
                .list_windows => return self.retryNewClientTopology(),
                // The detach that follows the last retry.
                .user => if (self.detach_requested) return error.NoTopology,
                else => {},
            };
            // pane_state is the LAST command of the capture sequence and is what
            // un-gates live output (marks panes initialized). Even when it errors
            // we must still mark panes initialized — otherwise live %output for
            // them stays suppressed (handlePaneOutput) and the projected panes are
            // blank/frozen until recreated. We only skip PARSING the error body as
            // pane state. ROOTSHELL-TMUX (id=viewer-command-error)
            //
            // BUT honor the same mid-batch guards as the success completion
            // arm — even when erroring this pane_state must not strand a
            // pane that still has recovery work pending:
            //  - capture_pending/state_pending: a pane whose OWN capture/state
            //    batch is still queued (e.g. a concurrent pause recapture)
            //    must NOT be force-initialized off a FOREIGN pane's erroring
            //    session-wide pane_state — live %output would interleave
            //    before its history/visible replay and corrupt the screen. Its
            //    own trailing pane_state (success or error, once its captures
            //    cleared capture_pending) initializes it.
            //  - recapture_again: the pane paused AGAIN mid-recapture, so tmux
            //    discarded a fresh gap. Even though this pane_state errored, we
            //    must re-run the recapture (NOT initialize) or that second gap
            //    is lost. Mirrors the success arm: re-queue the history/visible
            //    batch + a shared trailing pane_state.
            // ROOTSHELL-TMUX (id=pause-after-recover)
            const state_tag = std.meta.activeTag(command);
            if (state_tag == .pane_state or state_tag == .window_pane_state) {
                const recovery_window: ?usize = if (state_tag == .window_pane_state)
                    command.window_pane_state
                else
                    null;
                var requeue_state = false;
                var panes_it = self.panes.iterator();
                while (panes_it.next()) |kv| {
                    const pane = kv.value_ptr.*;
                    if (!self.paneIncludedInStateCompletion(
                        kv.key_ptr.*,
                        pane,
                        recovery_window,
                    )) continue;
                    if (pane.capture_pending or pane.state_pending) continue;
                    if (pane.capture_dirty) {
                        try self.queuePaneSnapshot(kv.key_ptr.*);
                        continue;
                    }
                    if (pane.recapture_again) {
                        try self.queueCommandsWithOwner(&.{
                            .{ .pane_history = .{ .id = kv.key_ptr.*, .screen_key = .primary } },
                            .{ .pane_visible = .{ .id = kv.key_ptr.*, .screen_key = .primary } },
                            .{ .pane_history = .{ .id = kv.key_ptr.*, .screen_key = .alternate } },
                            .{ .pane_visible = .{ .id = kv.key_ptr.*, .screen_key = .alternate } },
                        }, command_owner);
                        pane.recapture_again = false;
                        pane.capture_pending = true;
                        requeue_state = true;
                        continue;
                    }
                    // ROOTSHELL-TMUX (id=alt-screen-fix): receivedPaneState was
                    // SKIPPED for this %error (the error body is not pane state), so
                    // this pane's stashed visible captures were never applied. Apply
                    // them best-effort to their own capture screen (no alternate_on
                    // available on error, so no alt-aware crossing — this mirrors the
                    // pre-defer eager behavior) before initializing, else the active
                    // area is blank with live %output resumed on top. Lock like the
                    // success path; on a lock timeout drop the stash (degraded — this
                    // is already the error path).
                    if (pane.captured_visible_primary != null or
                        pane.captured_visible_alternate != null)
                    {
                        var applied = false;
                        if (self.lockPaneBounded(
                            pane,
                            kv.key_ptr.*,
                            PANE_LOCK_CAPTURE_BUDGET_NS,
                        )) |rm| {
                            defer pane.unlockRenderer(rm);
                            applyCapturedVisible(pane, .primary, pane.captured_visible_primary) catch {};
                            applyCapturedVisible(pane, .alternate, pane.captured_visible_alternate) catch {};
                            applied = true;
                        }
                        self.freeStashedVisibles(pane);
                        // Wake the child renderer so the just-applied capture is
                        // drawn — an attached idle child won't redraw on its own.
                        // Mirrors the success path's wakePane. ROOTSHELL-TMUX
                        // (id=alt-screen-fix)
                        if (applied) wakePane(pane);
                    }
                    if (pane.capture_dirty) {
                        try self.queuePaneSnapshot(kv.key_ptr.*);
                        continue;
                    }
                    pane.initialized = true;
                    pane.pause_recapture = false;
                    if (recovery_window != null) pane.recovery_pending = false;
                }
                if (requeue_state) {
                    const state_command: Command = if (recovery_window) |window_id|
                        .{ .window_pane_state = window_id }
                    else
                        .{ .pane_state = self.session_id };
                    try self.queueCommandsWithOwner(&.{state_command}, command_owner);
                }
            }
            // An app-issued query still gets its answer: the %error body is
            // the human-readable failure (e.g. "duplicate session: x") that
            // the app surfaces inline. ROOTSHELL-TMUX (id=viewer-user-query)
            if (std.meta.activeTag(command) == .user_query) {
                var err_arena = self.action_arena.promote(self.alloc);
                defer self.action_arena = err_arena.state;
                const err_alloc = err_arena.allocator();
                try actions.append(err_alloc, .{ .command_response = .{
                    .tag = command.user_query.tag,
                    .body = try err_alloc.dupe(u8, content),
                    .is_err = true,
                } });
            }
            self.completeRecoveryCommand(command);
            return;
        }

        // A newly selected window invalidated this partial capture. Drain the
        // tmux reply without applying it to the pane: the rewound job will
        // replace it with a fresh history-to-visible sequence after priority
        // recovery, and skipping here also prevents renderer-lock retry work
        // from escaping the incremental scheduler.
        if (self.recovery_queued) |queued| {
            if (queued.preempted and recoveryCommandMatches(queued, command)) {
                self.completeRecoveryCommand(command);
                return;
            }
        }

        // We'll use our arena for the return value here so we can
        // easily accumulate actions.
        var arena = self.action_arena.promote(self.alloc);
        defer self.action_arena = arena.state;
        const arena_alloc = arena.allocator();

        // Process our command
        switch (command) {
            .pane_snapshot => |id| {
                if (self.panes.get(id)) |pane| {
                    if (pane.pending_snapshot) |*old| old.deinit(self.alloc);
                    pane.pending_snapshot = self.capture_transaction;
                    self.capture_transaction = null;
                    // This snapshot includes all output preceding its replies.
                    pane.capture_dirty = false;
                    pane.staged.clearRetainingCapacity();
                    pane.pending_vt.clearRetainingCapacity();
                    pane.pending_dropped = false;
                    if (self.lockPaneBounded(pane, id, PANE_LOCK_CAPTURE_BUDGET_NS)) |m| {
                        defer pane.unlockRenderer(m);
                        self.flushPaneDeferred(actions, pane, id);
                        wakePane(pane);
                    }
                } else self.clearCaptureTransaction();
            },
            .client_size => |cs| self.last_applied_client_size = .{
                .cols = cs.cols,
                .rows = cs.rows,
            },

            .user, .enable_pause, .continue_pane, .pane_color_report, .subscribe_titles, .subscribe_layouts => {},

            // Deliver the query's block content back to the app, correlated
            // by tag. ROOTSHELL-TMUX (id=viewer-user-query)
            .user_query => |q| try actions.append(arena_alloc, .{ .command_response = .{
                .tag = q.tag,
                .body = try arena_alloc.dupe(u8, content),
                .is_err = false,
            } }),

            inline .pane_state, .window_pane_state => |_, tag| {
                const recovery_window: ?usize = if (tag == .window_pane_state)
                    command.window_pane_state
                else
                    null;
                try self.receivedPaneState(content, recovery_window);

                // The pane_state command is the last in the capture
                // sequence. Mark all panes as initialized so they
                // can start receiving live output notifications.
                // Panes whose state application timed out on the renderer
                // lock stay uninitialized (their alt-screen swap is gated on
                // !initialized). While uninitialized, their live %output is
                // suppressed and pane_state does not carry content — so
                // re-fetch each affected pane's visible area (covers output
                // dropped in the window) and THEN re-run pane_state, in the
                // startup sequence's order. ROOTSHELL-TMUX
                // (id=viewer-pane-bounded-lock)
                var requeue_state = false;
                var panes_it = self.panes.iterator();
                while (panes_it.next()) |kv| {
                    const pane = kv.value_ptr.*;
                    if (!self.paneIncludedInStateCompletion(
                        kv.key_ptr.*,
                        pane,
                        recovery_window,
                    )) continue;
                    if (pane.state_pending) {
                        requeue_state = true;
                        try self.queueCommandsWithOwner(&.{
                            .{ .pane_visible = .{
                                .id = kv.key_ptr.*,
                                .screen_key = .primary,
                            } },
                            .{ .pane_visible = .{
                                .id = kv.key_ptr.*,
                                .screen_key = .alternate,
                            } },
                        }, command_owner);
                        continue;
                    }
                    if (pane.capture_pending) {
                        // A capture retry suffix (with its own trailing
                        // pane_state) is still queued for this pane; keep it
                        // uninitialized until that lands so live %output
                        // can't interleave before the replay.
                        continue;
                    }
                    if (pane.recapture_again) {
                        // The pane paused AGAIN while this pause-recapture was
                        // in flight, so tmux discarded a fresh gap. Re-run the
                        // recapture instead of initializing: re-queue the
                        // history/visible batch and keep the pane uninitialized
                        // + capture_pending (so live %output and foreign
                        // pane_states can't init it mid-replay). The shared
                        // trailing pane_state queued below (requeue_state)
                        // re-initializes it once these captures land.
                        // ROOTSHELL-TMUX (id=pause-after-recover)
                        try self.queueCommandsWithOwner(&.{
                            .{ .pane_history = .{ .id = kv.key_ptr.*, .screen_key = .primary } },
                            .{ .pane_visible = .{ .id = kv.key_ptr.*, .screen_key = .primary } },
                            .{ .pane_history = .{ .id = kv.key_ptr.*, .screen_key = .alternate } },
                            .{ .pane_visible = .{ .id = kv.key_ptr.*, .screen_key = .alternate } },
                        }, command_owner);
                        pane.recapture_again = false;
                        pane.capture_pending = true;
                        requeue_state = true;
                        continue;
                    }
                    if (pane.capture_dirty) {
                        try self.queuePaneSnapshot(kv.key_ptr.*);
                        continue;
                    }
                    pane.initialized = true;
                    pane.pause_recapture = false;
                    if (recovery_window != null) pane.recovery_pending = false;
                }
                if (requeue_state) {
                    const state_command: Command = if (recovery_window) |window_id|
                        .{ .window_pane_state = window_id }
                    else
                        .{ .pane_state = self.session_id };
                    try self.queueCommandsWithOwner(&.{state_command}, command_owner);
                }
            },

            .list_windows => {
                // ROOTSHELL-TMUX (id=viewer-new-client)
                if (self.input_suspended and !self.listsWindow(content))
                    return self.retryNewClientTopology();
                try self.receivedListWindows(arena_alloc, actions, content);
                self.input_suspended = false;
                self.recolor_kept_panes = false;
            },

            .pane_history => |cap| try self.receivedPaneHistory(
                cap.screen_key,
                cap.id,
                content,
                command_owner,
            ),

            .pane_visible => |cap| try self.receivedPaneVisible(
                cap.screen_key,
                cap.id,
                content,
            ),

            .tmux_version => try self.receivedTmuxVersion(content),

            .pane_mode_query => |pane_id| try self.receivedPaneMode(
                arena_alloc,
                actions,
                pane_id,
                content,
            ),
        }
        self.completeRecoveryCommand(command);
    }

    fn receivedTmuxVersion(
        self: *Viewer,
        content: []const u8,
    ) !void {
        const line = std.mem.trim(u8, content, " \t\r\n");
        if (line.len == 0) return;

        var fields = std.mem.splitScalar(u8, line, Format.tmux_version.delim);
        const version = fields.first();
        const server_id = fields.rest();
        if (!std.mem.eql(u8, server_id, self.server_id)) {
            const new_id = try self.alloc.dupe(u8, server_id);
            const restarted = self.server_id.len > 0;
            self.alloc.free(self.server_id);
            self.server_id = new_id;
            // Input is held until list-windows, so none can be meant for what
            // these panes used to show. ROOTSHELL-TMUX (id=viewer-new-client)
            if (restarted and self.input_suspended) try self.forgetServer();
        }

        // Dupe into a temp BEFORE freeing the old buffer: if the dupe fails
        // (OOM), `self.tmux_version` must keep pointing at valid memory, not a
        // freed buffer with len > 0 (which deinit and sessionChanged would then
        // double-free / read-after-free). ROOTSHELL-TMUX (id=viewer-version-dupe)
        const dup = try self.alloc.dupe(u8, version);
        if (self.tmux_version.len > 0) {
            self.alloc.free(self.tmux_version);
        }
        self.tmux_version = dup;
    }

    /// Drops what the last server's windows were called and what its panes
    /// showed. The new client is sent all of it again.
    /// ROOTSHELL-TMUX (id=viewer-new-client)
    fn forgetServer(self: *Viewer) !void {
        for ([_]*PaneTitlesMap{ &self.pane_titles, &self.minimized_panes }) |map| {
            var values = map.valueIterator();
            while (values.next()) |value| self.alloc.free(value.*);
            map.clearRetainingCapacity();
        }
        var it = self.panes.iterator();
        while (it.next()) |kv| {
            const pane = kv.value_ptr.*;
            const render_mutex = self.lockPaneBounded(
                pane,
                kv.key_ptr.*,
                PANE_LOCK_CAPTURE_BUDGET_NS,
            ) orelse continue;
            defer pane.unlockRenderer(render_mutex);
            try self.applyPaneHistory(pane, .alternate, "");
            try self.applyPaneHistory(pane, .primary, "");
            wakePane(pane);
        }
    }

    fn supportsPaneColorReport(self: *const Viewer) bool {
        // `refresh-client -r` landed in tmux 3.5. Older servers reject the
        // command with %error, so skip OSC 10/11 pre-answering there.
        return tmuxVersionAtLeast(self.tmux_version, 3, 5);
    }

    fn queuePaneColorReports(
        self: *Viewer,
        pane_id: usize,
        owner: CommandOwner,
    ) !void {
        if (!self.supportsPaneColorReport()) return;
        if (self.colors.foreground.get()) |fg| {
            try self.queueCommandsWithOwner(&.{.{ .pane_color_report = .{
                .pane_id = pane_id,
                .code = 10,
                .color = fg,
            } }}, owner);
        }
        if (self.reportedBackground()) |bg| {
            try self.queueCommandsWithOwner(&.{.{ .pane_color_report = .{
                .pane_id = pane_id,
                .code = 11,
                .color = bg,
            } }}, owner);
        }
    }

    fn receivedPaneMode(
        self: *Viewer,
        arena_alloc: Allocator,
        actions: *std.ArrayList(Action),
        pane_id: usize,
        content: []const u8,
    ) !void {
        const line = std.mem.trim(u8, content, " \t\r\n");

        // Parse the response — a single pane_mode field.
        const data = output.parseFormatStruct(
            Format.pane_mode.Struct(),
            line,
            Format.pane_mode.delim,
        ) catch {
            log.info("failed to parse pane mode response: {s}", .{line});
            return;
        };

        const entry = self.panes.getEntry(pane_id) orelse {
            log.info("pane mode response for unknown pane={}", .{pane_id});
            return;
        };

        const mode = PaneMode.fromString(data.pane_mode);
        entry.value_ptr.*.mode = mode;

        try actions.append(arena_alloc, .{ .pane_mode_changed = .{
            .pane_id = pane_id,
            .mode = mode,
        } });
    }

    /// Whether a list-windows reply holds at least one usable window. Checked
    /// before the kept panes are replaced by what it says.
    /// ROOTSHELL-TMUX (id=viewer-new-client)
    fn listsWindow(self: *const Viewer, content: []const u8) bool {
        var arena: ArenaAllocator = .init(self.alloc);
        defer arena.deinit();
        var it = std.mem.splitScalar(u8, content, '\n');
        while (it.next()) |line_raw| {
            const line = std.mem.trim(u8, line_raw, " \t\r");
            if (line.len == 0) continue;
            const data = output.parseFormatStruct(
                Format.list_windows.Struct(),
                line,
                Format.list_windows.delim,
            ) catch continue;
            _ = Layout.parseServer(arena.allocator(), data.window_layout) catch continue;
            return true;
        }
        return false;
    }

    /// Nothing works until the new client's windows are known, so ask again,
    /// and detach rather than leave the panes dead. The client still answers;
    /// just dropping the viewer would leave it writing into the shell.
    /// ROOTSHELL-TMUX (id=viewer-new-client)
    fn retryNewClientTopology(self: *Viewer) !void {
        if (self.topology_retries >= 3) return self.requestDetach();
        self.topology_retries += 1;
        try self.queueCommands(&.{.list_windows});
    }

    fn receivedListWindows(
        self: *Viewer,
        arena_alloc: Allocator,
        actions: *std.ArrayList(Action),
        content: []const u8,
    ) !void {
        // If there is an error, reset our actions to what it was before. Capture
        // the length NOW — `shrinkRetainingCapacity(actions.items.len)` evaluated
        // at errdefer time would shrink to the current (already-grown) length, a
        // no-op that leaves half-built actions in place. ROOTSHELL-TMUX
        // (id=viewer-listwindows-errdefer)
        const actions_start_len = actions.items.len;
        errdefer actions.shrinkRetainingCapacity(actions_start_len);

        // Reset the shared windows arena so all layout allocations start
        // fresh. This is safe because every Window's layout data lives on
        // this arena and we are about to rebuild all of them.
        //
        // Save session_name to the stack first since it also lives on
        // this arena and the reset frees the underlying pages.
        var saved_name_buf: [256]u8 = undefined;
        const saved_name_len = @min(self.session_name.len, saved_name_buf.len);
        @memcpy(saved_name_buf[0..saved_name_len], self.session_name[0..saved_name_len]);

        var win_arena = self.windows_arena.promote(self.alloc);
        errdefer self.windows_arena = win_arena.state;
        _ = win_arena.reset(.free_all);
        const win_alloc = win_arena.allocator();

        // A rebuild re-projects every window on the app side; let the live
        // title route re-send once per window afterwards.
        self.clearEmittedTitles();

        // Re-dupe session_name from the stack copy onto the fresh arena.
        self.session_name = win_alloc.dupe(u8, saved_name_buf[0..saved_name_len]) catch "";

        // This stores our new window state from this list-windows output.
        var windows: std.ArrayList(Window) = .empty;
        defer windows.deinit(self.alloc);

        // Track the active window's ID and its active pane for initial focus.
        var active_window_id: ?usize = null;
        var active_pane_id: ?usize = null;

        // Running pane total for the topology caps. ROOTSHELL-TMUX
        // (id=viewer-topology-caps)
        var total_panes: usize = 0;
        var dropped_windows: usize = 0;

        // Parse all our windows
        var it = std.mem.splitScalar(u8, content, '\n');
        while (it.next()) |line_raw| {
            const line = std.mem.trim(u8, line_raw, " \t\r");
            if (line.len == 0) continue;
            const data = output.parseFormatStruct(
                Format.list_windows.Struct(),
                line,
                Format.list_windows.delim,
            ) catch {
                log.info("failed to parse list-windows line: {s}", .{line});
                continue;
            };

            // Parse the layout onto the shared windows arena
            const layout: Layout = Layout.parseServer(
                win_alloc,
                data.window_layout,
            ) catch {
                log.info(
                    "failed to parse window layout id={} layout={s}",
                    .{ data.window_id, data.window_layout },
                );
                continue;
            };

            // Topology caps: a hostile/buggy server can list thousands of
            // windows or panes, each of which becomes a Terminal grid here
            // and a Metal view in the app. Drop windows beyond the caps
            // (whole-window granularity keeps every materialized window's
            // layout internally consistent) instead of OOMing the client.
            // Dropped windows never reach self.windows, so the reconcile
            // neither ensures nor focuses them. ROOTSHELL-TMUX
            // (id=viewer-topology-caps)
            const layout_panes = layout.countPanes();
            if (windows.items.len >= MAX_WINDOWS or
                total_panes + layout_panes > MAX_TOTAL_PANES)
            {
                dropped_windows += 1;
                continue;
            }
            total_panes += layout_panes;

            // Record the active window and its current pane
            if (data.window_active) {
                active_window_id = data.window_id;
                active_pane_id = data.pane_id;
            }

            try windows.append(self.alloc, .{
                .id = data.window_id,
                .width = data.window_width,
                .height = data.window_height,
                .layout = layout,
                .active_pane_id = data.pane_id,
                .index = data.window_index,
                .zoomed = data.window_zoomed_flag,
                .layout_hash = layoutHash(data.window_layout, data.window_visible_layout, data.window_zoomed_flag),
                .name = try win_alloc.dupe(u8, data.window_name),
            });
            try self.applyFloatState(win_alloc, &windows.items[windows.items.len - 1], data.window_visible_layout);
        }

        if (dropped_windows > 0) {
            log.warn(
                "topology cap: dropped {} window(s) (kept {} windows / {} panes, caps {}/{})",
                .{ dropped_windows, windows.items.len, total_panes, MAX_WINDOWS, MAX_TOTAL_PANES },
            );
        }

        // Save arena state before we hand off to syncLayouts/actions
        self.windows_arena = win_arena.state;

        // A legacy reset has no app-selected preference. Use tmux's active
        // window from this authoritative reply, then syncLayouts falls back to
        // the lowest window index if that window disappeared or was capped.
        // ROOTSHELL-TMUX (id=viewer-active-first-recovery)
        var resetting = false;
        var panes_it = self.panes.iterator();
        while (panes_it.next()) |kv| {
            if (kv.value_ptr.*.reset_recapture) {
                resetting = true;
                break;
            }
        }
        if (resetting) {
            const preferred_exists = exists: {
                const preferred = self.reset_preferred_window orelse break :exists false;
                for (windows.items) |window| {
                    if (window.id == preferred) break :exists true;
                }
                break :exists false;
            };
            if (!preferred_exists) self.reset_preferred_window = active_window_id;
        }

        // Sync up our layouts first — this copies windows into
        // self.windows so the action can reference the persistent
        // field. Using the local windows.items would be a
        // use-after-free since defer windows.deinit frees it.
        try self.syncLayouts(windows.items);

        // Subscribe (once) to each window's active-pane title now that the
        // initial capture/pane_state commands are queued. Appended last so it
        // trails — rather than interrupts — the startup command flow. The tmux
        // subscription then drives live tab-title updates via
        // %subscription-changed. See title_subscription_name.
        if (!self.title_subscription_queued and self.recovery_jobs.items.len == 0) {
            try self.queueCommands(&.{.subscribe_titles});
            if (anyJsonLayout(self.windows.items)) try self.queueCommands(&.{.subscribe_layouts});
            self.title_subscription_queued = true;
        }

        // Setup our windows action so the caller can process GUI
        // window changes. Uses self.windows.items (persistent) to
        // match the layoutChanged pattern.
        try actions.append(arena_alloc, .{ .windows = self.windows.items });

        // A cold prioritized resume restores the app's locally selected tab,
        // which may differ from tmux's server-active window. Keep that local
        // selection for the initial focus action as well as capture scheduling;
        // otherwise a fresh controller immediately navigates the UI to an
        // unrecovered background tab. If the preference vanished, retain the
        // authoritative server-active fallback.
        // ROOTSHELL-TMUX (id=viewer-cold-resume-focus)
        var focus_window_id = active_window_id;
        var focus_pane_id = active_pane_id;
        if (self.recovery_jobs.items.len > 0) {
            if (self.reset_preferred_window) |preferred| {
                for (self.windows.items) |window| {
                    if (window.id != preferred) continue;
                    focus_window_id = window.id;
                    focus_pane_id = window.active_pane_id;
                    break;
                }
            }
        }
        if (focus_window_id) |win_id| {
            if (focus_pane_id) |pane_id| {
                try actions.append(arena_alloc, .{
                    .focus = .{
                        .window_id = win_id,
                        .pane_id = pane_id,
                    },
                });
            }
        }
    }

    fn receivedPaneState(
        self: *Viewer,
        content: []const u8,
        recovery_window: ?usize,
    ) !void {
        var it = std.mem.splitScalar(u8, content, '\n');
        while (it.next()) |line_raw| {
            const line = std.mem.trim(u8, line_raw, " \t\r");
            if (line.len == 0) continue;

            const data = output.parseFormatStruct(
                Format.list_panes.Struct(),
                line,
                Format.list_panes.delim,
            ) catch {
                log.info("failed to parse list-panes line: {s}", .{line});
                continue;
            };
            const private_modes_present = delimitedFieldNonEmpty(
                line,
                Format.list_panes.delim,
                comptime formatFieldIndex(Format.list_panes, .pane_private_modes),
            );

            // Get the pane for this ID
            const entry = self.panes.getEntry(data.pane_id) orelse {
                log.info("received pane state for untracked pane id={}", .{data.pane_id});
                continue;
            };
            const pane: *Pane = entry.value_ptr.*;
            if (!self.paneIncludedInStateCompletion(data.pane_id, pane, recovery_window)) {
                continue;
            }

            if (pane.capture_dirty and !pane.capture_pending) {
                try self.queuePaneSnapshot(data.pane_id);
                continue;
            }

            // Bounded lock: on timeout, flag the pane so the completion arm
            // skips marking it initialized and re-queues a pane_state (the
            // alt-screen swap is gated on !initialized and must not be
            // skipped). ROOTSHELL-TMUX (id=viewer-pane-bounded-lock)
            const render_mutex = self.lockPaneBounded(
                pane,
                data.pane_id,
                PANE_LOCK_CAPTURE_BUDGET_NS,
            ) orelse {
                if (pane.capture_retries < PANE_CAPTURE_RETRY_MAX) {
                    pane.capture_retries += 1;
                    pane.state_pending = true;
                } else {
                    // Retries exhausted: clear the flag so the completion arm
                    // marks the pane initialized (degraded — possibly wrong
                    // alt-screen mapping) instead of requeueing pane_state
                    // forever. ROOTSHELL-TMUX (id=viewer-pane-bounded-lock)
                    pane.state_pending = false;
                    // We never acquired the lock to apply this pane's stashed
                    // visibles, and the completion arm is about to initialize it.
                    // DROP the stash so a later session-wide pane_state (gated only
                    // on !capture_pending) can't replay this stale capture content
                    // over the now-live pane. ROOTSHELL-TMUX (id=alt-screen-fix)
                    self.freeStashedVisibles(pane);
                    log.warn(
                        "pane {} state application dropped after retries",
                        .{data.pane_id},
                    );
                }
                continue;
            };
            defer pane.unlockRenderer(render_mutex);
            if (!pane.capture_pending) pane.capture_retries = 0;
            pane.state_pending = false;
            // Null sink: this reply path has no action list, and a title
            // carried in staged output still self-heals via the
            // #{pane_title} subscription.
            self.flushPaneDeferred(null, pane, data.pane_id);

            try self.applyPaneState(pane, data, private_modes_present);
            wakePane(pane);
        }
    }

    // Caller holds the pane renderer lock.
    fn applyPaneState(self: *Viewer, pane: *Pane, data: Format.list_panes.Struct(), private_modes_present: bool) !void {
        const t: *Terminal = &pane.terminal;

        // ROOTSHELL-TMUX (id=alt-screen-fix): apply the deferred VISIBLE
        // captures (stashed by `receivedPaneVisible`) to their FINAL screens
        // now that `alternate_on` is known. tmux's `capture-pane` (no `-a`)
        // returns the ACTIVE grid and `-a` the SAVED grid; when a pane is in
        // its alternate screen the alt-screen app is the no-`-a` visible and
        // the normal screen's last visible row(s) are the `-a` visible — they
        // belong to OPPOSITE terminal screens. The normal-screen SCROLLBACK is
        // the no-`-a` `pane_history`, already replayed into `.primary` (which
        // keeps the real scrollback budget). We DO NOT swap the `Screen`
        // objects (the old approach): that moved the scrollback onto the
        // 0-scrollback alternate screen (history lost when the app exits) AND
        // made that 0-scrollback object the live primary ("rubber band": no
        // new scrollback could ever accumulate). Routing the visibles here
        // instead keeps `.primary` as the real scrollback-bearing screen.
        //
        // This applies to BOTH a fresh capture/recapture (uninitialized pane)
        // AND a live `pending_dropped` visible re-fetch of an already-initialized
        // pane (`flushPaneDeferred` re-fetches visible+state) — in both cases the
        // freshly stashed buffers must reach the screen, so the gate is "captures
        // done", NOT "!initialized". Gate on `!capture_pending` so a pane whose
        // capture suffix is still being retried waits for its FINAL trailing
        // pane_state (when both screens' visibles are stashed together); else a
        // partial re-stash could drop one screen. `applyCapturedVisible` no-ops on
        // a null buffer, so a session-wide pane_state revisiting a pane with
        // nothing freshly stashed does nothing. Free the buffers once applied; a
        // pause/force-reset recapture re-stashes fresh before re-applying.
        if (!pane.capture_pending) {
            if (data.alternate_on) {
                // normal-screen visible = the `-a` capture -> .primary;
                // alt-screen app = the no-`-a` capture -> .alternate.
                try applyCapturedVisible(pane, .primary, pane.captured_visible_alternate);
                try applyCapturedVisible(pane, .alternate, pane.captured_visible_primary);
            } else {
                // No alternate screen: the no-`-a` capture is the normal
                // screen's visible -> .primary.
                try applyCapturedVisible(pane, .primary, pane.captured_visible_primary);
            }
            self.freeStashedVisibles(pane);
        }

        // Determine which screen to use based on alternate_on
        const screen_key: ScreenSet.Key = if (data.alternate_on) .alternate else .primary;

        // Switch the terminal to the correct active screen. The visible
        // application above and the capture sequence may leave the terminal
        // on either screen, so pin it here.
        _ = try t.switchScreen(screen_key);

        // Classify the cursor shape tmux reports for this pane. tmux encodes
        // a default cursor (app set no DECSCUSR) as empty OR literal
        // "default"; an explicit block/underline/bar means the app chose it.
        // A default follows the configured `cursor-style`/`cursor-style-blink`.
        // Recording this on the handler's `default_cursor` flag keeps a later
        // config reload (`updateCursorDefaults`) from clobbering an app-set
        // cursor — the capture replay never re-emits DECSCUSR, so the flag
        // must be reconstructed here. ROOTSHELL-TMUX (id=viewer-cursor-style-default)
        const shape_is_default = data.cursor_shape.len == 0 or
            std.mem.eql(u8, data.cursor_shape, "default");
        const shape_is_explicit =
            std.mem.eql(u8, data.cursor_shape, "block") or
            std.mem.eql(u8, data.cursor_shape, "underline") or
            std.mem.eql(u8, data.cursor_shape, "bar");
        if (shape_is_default or shape_is_explicit) {
            pane.terminal.cursor.is_default = shape_is_default;
        }

        // Set cursor position on the appropriate screen (tmux uses 0-based)
        if (t.screens.get(screen_key)) |screen| {
            cursor: {
                if (screen_key == .primary and pane.primary_locally_cleared) break :cursor;
                const cursor_x = std.math.cast(
                    size.CellCountInt,
                    data.cursor_x,
                ) orelse break :cursor;
                const cursor_y = std.math.cast(
                    size.CellCountInt,
                    data.cursor_y,
                ) orelse break :cursor;
                if (cursor_x >= screen.pages.cols or
                    cursor_y >= screen.pages.rows) break :cursor;
                screen.cursorAbsolute(cursor_x, cursor_y);
            }

            // Set cursor shape on this screen; "default" follows the config.
            // ROOTSHELL-TMUX (id=viewer-cursor-style-default)
            if (std.mem.eql(u8, data.cursor_shape, "block")) {
                screen.cursor.cursor_style = .block;
            } else if (std.mem.eql(u8, data.cursor_shape, "underline")) {
                screen.cursor.cursor_style = .underline;
            } else if (std.mem.eql(u8, data.cursor_shape, "bar")) {
                screen.cursor.cursor_style = .bar;
            } else if (shape_is_default) {
                screen.cursor.cursor_style = self.default_cursor_style;
            }
            // unrecognized non-empty shape: leave the live cursor as-is
        }

        // Restore the saved cursor for the INACTIVE screen.
        //
        // tmux's alternate_saved_x/y is the cursor that was saved when the
        // pane entered the alternate screen via mode 1049 — i.e. the primary
        // screen's cursor to restore when the alt-screen app exits. When
        // alternate_on we must seed the primary screen's DECSC saved-cursor
        // SLOT (not just its live cursor): the live `ESC[?1049l` the app emits
        // on exit calls `restoreCursor()`, which reads `saved_cursor` and
        // DEFAULTS TO (0,0) when it is null — so without this the cursor snaps
        // to the top-left after the app quits (the wrong-location report on
        // detach/reattach). ROOTSHELL-TMUX (id=alt-screen-cursor-restore). We
        // also set the live cursor so the position is right if the screen is
        // shown by a non-1049 path. When alternate_on is false this targets the
        // alternate screen (tmux usually sends MAX_INT — no saved position).
        {
            const saved_screen_key: ScreenSet.Key = if (data.alternate_on) .primary else .alternate;
            if (t.screens.get(saved_screen_key)) |saved_screen| cursor: {
                if (saved_screen_key == .primary and pane.primary_locally_cleared) break :cursor;
                const alt_x = std.math.cast(
                    size.CellCountInt,
                    data.alternate_saved_x,
                ) orelse break :cursor;
                const alt_y = std.math.cast(
                    size.CellCountInt,
                    data.alternate_saved_y,
                ) orelse break :cursor;

                // If our coordinates are outside our screen we ignore it.
                // tmux actually sends MAX_INT for when there isn't a set
                // cursor position, so this isn't theoretical.
                if (alt_x >= saved_screen.pages.cols or
                    alt_y >= saved_screen.pages.rows) break :cursor;

                saved_screen.cursorAbsolute(alt_x, alt_y);
                // Seed the DECSC saved-cursor slot the app's exit `1049l`
                // restoreCursor() reads (mirrors Terminal.saveCursor; pen/
                // charset from the just-replayed screen, pending_wrap cleared
                // since we positioned absolutely).
                saved_screen.saved_cursor = .{
                    .x = alt_x,
                    .y = alt_y,
                    .style = saved_screen.cursor.style,
                    .protected = saved_screen.cursor.protected,
                    .pending_wrap = false,
                    .origin = t.modes.get(.origin),
                    .charset = saved_screen.charset,
                };
            }
        }

        // Set cursor visibility
        t.modes.set(.cursor_visible, data.cursor_flag);

        // Set cursor blinking. A default-shape cursor uses the configured
        // blink only when explicitly set; otherwise (and for an explicit
        // shape) it honors tmux's reported blink — so an unconfigured default
        // doesn't force a steady cursor to blink on attach/recapture.
        // ROOTSHELL-TMUX (id=viewer-cursor-style-default)
        t.modes.set(
            .cursor_blinking,
            if (shape_is_default)
                (self.default_cursor_blink orelse data.cursor_blinking)
            else
                data.cursor_blinking,
        );

        // Terminal modes
        t.modes.set(.insert, data.insert_flag);
        t.modes.set(.wraparound, data.wrap_flag);
        t.modes.set(.keypad_keys, data.keypad_flag);
        t.modes.set(.cursor_keys, data.keypad_cursor_flag);
        t.modes.set(.origin, data.origin_flag);

        // Mouse modes. tmux's mouse_any_flag is an aggregate
        // ALL_MOUSE_MODES indicator; the concrete mutually exclusive
        // modes are standard/button/all.
        t.modes.set(.mouse_event_x10, false);
        t.modes.set(.mouse_event_normal, data.mouse_standard_flag);
        t.modes.set(.mouse_event_button, data.mouse_button_flag);
        t.modes.set(.mouse_event_any, data.mouse_all_flag);
        t.modes.set(.mouse_format_utf8, data.mouse_utf8_flag);
        t.modes.set(.mouse_format_sgr, data.mouse_sgr_flag);
        t.flags.mouse_event = if (data.mouse_all_flag)
            .any
        else if (data.mouse_button_flag)
            .button
        else if (data.mouse_standard_flag)
            .normal
        else
            .none;
        t.flags.mouse_format = if (data.mouse_sgr_flag)
            .sgr
        else if (data.mouse_utf8_flag)
            .utf8
        else
            .x10;

        // Focus reporting. `pane_private_modes` expands empty both on tmux
        // without the variable (< 3.8) and when no modes are set. Only a
        // server known to have it may treat empty as "no modes"; otherwise
        // an empty field fails closed and leaves the live mode untouched.
        const private_modes_authoritative = private_modes_present or
            tmuxVersionAtLeast(self.tmux_version, 3, 8);
        if (private_modes_authoritative) {
            t.modes.set(
                .focus_event,
                output.privateModesContain(data.pane_private_modes, 1004),
            );
        }

        // Force synchronized output (DECSET 2026) off. A completed
        // capture-pane snapshot is a settled, non-synchronized frame —
        // tmux has no persistent sync flag, it's transient. During attach
        // the balancing `2026l` can be dropped (uninitialized-pane output
        // suppression / spill overflow), latching the bit ON with no live
        // stream to clear it; the renderer then skips every frame and the
        // pane stays blank. Mirrors the resize-path clear in c/terminal.zig.
        // ROOTSHELL-TMUX (id=viewer-sync-output-attach-clear)
        t.modes.set(.synchronized_output, false);

        // Bracketed paste is intentionally NOT synced from tmux. tmux
        // exposes no `bracketed_paste` format variable — `#{bracketed_paste}`
        // returns empty on every tmux through 3.6 — so syncing it would
        // clobber the value the pane's own `%output` stream already tracks
        // (from the app's `\033[?2004h`/`l`) down to a constant `false`,
        // leaving every paste into the pane un-bracketed. The live stream is
        // authoritative; mirror iTerm2, whose `pasteHelperShouldBracket`
        // reads its own per-pane screen mode and never asks tmux.
        // ROOTSHELL-TMUX (id=tmux-pane-bracketed-paste)

        // Scroll region (tmux uses 0-based, inclusive). Clamp to the pane's
        // current rows and require a valid (top < bottom) region, mirroring
        // `Terminal.setTopAndBottomMargin`'s bounds but WITHOUT its
        // cursor-home side effect (the cursor was already restored above). A
        // tmux-reported region taller than the pane terminal's current rows
        // (a real transient during resize/relayout) would otherwise feed OOB
        // row math, and top >= bottom would underflow the region height. On a
        // degenerate report we leave the default full-screen region.
        // ROOTSHELL-TMUX (id=viewer-pane-state-scroll-clamp)
        scroll: {
            if (t.rows == 0) break :scroll;
            const upper = std.math.cast(
                size.CellCountInt,
                data.scroll_region_upper,
            ) orelse break :scroll;
            const lower = std.math.cast(
                size.CellCountInt,
                data.scroll_region_lower,
            ) orelse break :scroll;
            const max_row: size.CellCountInt = @intCast(t.rows - 1);
            const scroll_top = @min(upper, max_row);
            const scroll_bottom = @min(lower, max_row);
            if (scroll_top >= scroll_bottom) break :scroll;
            t.scrolling_region.top = scroll_top;
            t.scrolling_region.bottom = scroll_bottom;
        }

        // Tab stops - parse comma-separated list and set
        t.tabstops.reset(0); // Clear all tabstops first
        if (data.pane_tabs.len > 0) {
            var tabs_it = std.mem.splitScalar(u8, data.pane_tabs, ',');
            while (tabs_it.next()) |tab_str| {
                const col = std.fmt.parseInt(usize, tab_str, 10) catch continue;
                const col_cell = std.math.cast(size.CellCountInt, col) orelse continue;
                if (col_cell >= t.cols) continue;
                t.tabstops.set(col_cell);
            }
        }
    }

    fn paneIncludedInStateCompletion(
        self: *const Viewer,
        pane_id: usize,
        pane: *const Pane,
        recovery_window: ?usize,
    ) bool {
        if (pane.snapshot_requested) return false;
        if (recovery_window) |window_id| {
            // A topology change can add a new pane while this window-scoped
            // state command is already in flight. Layout membership alone is
            // therefore insufficient: only a job whose four captures already
            // completed may consume this response. A zero-progress new-pane job
            // stays gated and prevents completeRecoveryWindow from draining the
            // window until its own capture sequence and a later state command.
            if (!pane.recovery_pending) return false;
            var capture_complete = false;
            for (self.recovery_jobs.items) |job| {
                if (job.window_id == window_id and
                    job.pane_id == pane_id and
                    job.completed == 4)
                {
                    capture_complete = true;
                    break;
                }
            }
            if (!capture_complete) return false;
            for (self.windows.items) |window| {
                if (window.id == window_id) {
                    return layoutContainsPane(window.layout, pane_id);
                }
            }
            return false;
        }
        // Session-scoped state belongs to startup/new-pane/pause recovery. It
        // must never release a pane whose discard recapture has not run yet.
        return !pane.recovery_pending;
    }

    fn receivedPaneHistory(
        self: *Viewer,
        screen_key: ScreenSet.Key,
        id: usize,
        content: []const u8,
        command_owner: CommandOwner,
    ) !void {
        // Get our pane
        const entry = self.panes.getEntry(id) orelse {
            log.info("received pane history for untracked pane id={}", .{id});
            return;
        };
        const pane: *Pane = entry.value_ptr.*;

        // Bounded lock: on timeout, re-queue the capture (tmux re-sends the
        // content) instead of blocking the control channel; bounded retries
        // so a permanently-stuck pane renderer degrades instead of looping.
        // The retry goes to the queue TAIL, behind this pane's possibly
        // already-applied visible/state — and a late history replay BLANKS
        // the active area — so the retry re-queues the full ordered suffix
        // (history -> visible -> state) to restore the capture invariants.
        // ROOTSHELL-TMUX (id=viewer-pane-bounded-lock)
        const render_mutex = self.lockPaneBounded(
            pane,
            id,
            PANE_LOCK_CAPTURE_BUDGET_NS,
        ) orelse {
            if (pane.capture_retries < PANE_CAPTURE_RETRY_MAX) {
                pane.capture_retries += 1;
                // Keep the pane uninitialized until the RETRY's pane_state:
                // if the original pane_state (already queued) marked it
                // initialized, live %output would interleave before the late
                // history replay and corrupt the screen/scrollback. A
                // SEPARATE flag from state_pending so a successful earlier
                // pane_state can't release the hold while this retry is
                // still queued.
                pane.capture_pending = true;
                try self.queueCommandsWithOwner(&.{
                    .{ .pane_history = .{ .id = id, .screen_key = screen_key } },
                    .{ .pane_visible = .{ .id = id, .screen_key = screen_key } },
                    .{ .pane_state = self.session_id },
                }, command_owner);
            } else {
                pane.capture_pending = false;
                self.freeStashedVisibles(pane);
                log.warn("pane {} history capture dropped after retries", .{id});
            }
            return;
        };
        defer pane.unlockRenderer(render_mutex);
        pane.capture_retries = 0;
        pane.capture_pending = false;
        // Null sink: see receivedPaneState.
        self.flushPaneDeferred(null, pane, id);

        try self.applyPaneHistory(pane, screen_key, content);
    }

    // Caller holds the pane renderer lock.
    fn applyPaneHistory(_: *Viewer, pane: *Pane, screen_key: ScreenSet.Key, content: []const u8) !void {
        const t: *Terminal = &pane.terminal;
        _ = try t.switchScreen(screen_key);
        prepareCaptureReplay(t);

        // Make the history apply idempotent: a RETRIED history (after a lock
        // timeout) lands on a screen that may already hold visible content,
        // which the replay below would otherwise push into scrollback as
        // duplicated lines. Clearing is a no-op for the normal flow (fresh
        // terminal). ROOTSHELL-TMUX (id=viewer-pane-bounded-lock)
        if (screen_key == .primary) pane.primary_locally_cleared = false;
        t.eraseDisplay(.scrollback, false);
        t.eraseDisplay(.complete, false);
        t.setCursorPos(1, 1);

        const screen: *Screen = t.screens.active;

        // Get a VT stream from the terminal so we can send data as-is into
        // it. This will populate the active area too so it won't be exactly
        // correct but we'll get the active contents soon.
        var stream = t.vtStream();
        defer stream.deinit();
        replayCapture(&stream, content);
        stream.nextSlice("\x1b[0m");

        // Populate the active area to be empty since this is only history.
        // We'll fill it with blanks and move the cursor to the top-left.
        t.carriageReturn();
        for (0..t.rows) |_| try t.index();
        t.setCursorPos(1, 1);

        // Our active area should be empty
        if (comptime std.debug.runtime_safety) {
            var discarding: std.Io.Writer.Discarding = .init(&.{});
            screen.dumpString(&discarding.writer, .{
                .tl = screen.pages.getTopLeft(.active),
                .unwrap = false,
            }) catch unreachable;
            assert(discarding.count == 0);
        }

        // History replay deliberately leaves the active area blank until the
        // matching visible captures and trailing pane_state are available.
        // Waking here exposes that internal frame (and the alternate-history
        // frame after it) to fast UI consumers such as tab expose, making a new
        // attach appear to render its scrollback two or three times. The final
        // pane_state application wakes once with the complete coherent frame.
    }

    fn receivedPaneVisible(
        self: *Viewer,
        screen_key: ScreenSet.Key,
        id: usize,
        content: []const u8,
    ) !void {
        // Get our pane
        const entry = self.panes.getEntry(id) orelse {
            log.info("received pane visible for untracked pane id={}", .{id});
            return;
        };
        const pane: *Pane = entry.value_ptr.*;

        // ROOTSHELL-TMUX (id=alt-screen-fix): STASH the visible capture; do not
        // replay it into the terminal here. Which terminal screen a visible
        // capture belongs to depends on the pane's `alternate_on` state, which
        // isn't known until the trailing session-wide `pane_state` reply — so
        // `receivedPaneState` applies these to the correct FINAL screens (no
        // more whole-`Screen` swap, which used to strand the normal-screen
        // scrollback on the 0-scrollback alternate screen). Because we don't
        // touch the terminal here, no renderer lock / bounded-lock retry is
        // needed (the stash can't fail on a lock). Dup so the bytes survive past
        // this control block; freed in `receivedPaneState` or `Pane.deinit`. A
        // re-queued capture (history/state lock-timeout retry) simply overwrites
        // the prior stash.
        const buf = try self.alloc.dupe(u8, content);
        switch (screen_key) {
            .primary => {
                if (pane.captured_visible_primary) |old| self.alloc.free(old);
                pane.captured_visible_primary = buf;
            },
            .alternate => {
                if (pane.captured_visible_alternate) |old| self.alloc.free(old);
                pane.captured_visible_alternate = buf;
            },
        }
    }

    /// ROOTSHELL-TMUX (id=alt-screen-fix): replay a stashed VISIBLE `capture-pane`
    /// reply into the given terminal screen's active area. No-op when `content` is
    /// null (the capture was absent — e.g. the `-a` visible of a pane with no
    /// alternate screen, or a capture dropped after retries). Mirrors the
    /// erase-active + `vtStream` replay the inline `receivedPaneVisible` used
    /// before the visible application was deferred to `receivedPaneState` (so the
    /// correct final screen could be chosen from `alternate_on`).
    fn applyCapturedVisible(
        pane: *Pane,
        key: ScreenSet.Key,
        content: ?[]const u8,
    ) !void {
        const bytes = content orelse return;
        const t = &pane.terminal;
        _ = try t.switchScreen(key);
        if (key == .primary) pane.primary_locally_cleared = false;
        prepareCaptureReplay(t);
        t.eraseDisplay(.complete, false);
        t.setCursorPos(1, 1);
        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice("\x1b[0m");
        replayCapture(&stream, bytes);
        stream.nextSlice("\x1b[0m");
    }

    // Captures describe full grids, not writes through the live application's
    // margins/modes. A same-size resize does not reset these. Restore the
    // captured modes and scroll region only AFTER all capture replay finishes.
    fn prepareCaptureReplay(t: *Terminal) void {
        t.modes.set(.origin, false);
        t.modes.set(.insert, false);
        t.modes.set(.wraparound, true);
        t.scrolling_region = .{
            .top = 0,
            .bottom = t.rows - 1,
            .left = 0,
            .right = t.cols - 1,
        };
    }

    // capture-pane serializes hard row boundaries as LF. A PTY may add CR,
    // but a pipe need not; replay each hard row from column zero in both cases.
    // Soft wraps joined by -J contain no LF and still reflow naturally.
    fn replayCapture(stream: anytype, content: []const u8) void {
        var start: usize = 0;
        for (content, 0..) |byte, i| {
            if (byte != '\n') continue;
            stream.nextSlice(content[start..i]);
            stream.nextSlice("\r\n");
            start = i + 1;
        }
        stream.nextSlice(content[start..]);
    }

    /// ROOTSHELL-TMUX (id=alt-screen-fix): free + null a pane's stashed VISIBLE
    /// captures after they've been applied (success path in `receivedPaneState`,
    /// degraded path in the `%error` arm). Safe on already-null buffers.
    fn freeStashedVisibles(self: *Viewer, pane: *Pane) void {
        if (pane.captured_visible_primary) |b| {
            self.alloc.free(b);
            pane.captured_visible_primary = null;
        }
        if (pane.captured_visible_alternate) |b| {
            self.alloc.free(b);
            pane.captured_visible_alternate = null;
        }
    }

    /// Returns true if `c` is an octal digit (0-7).
    fn isOctalDigit(c: u8) bool {
        return c >= '0' and c <= '7';
    }

    /// Wake the child surface's renderer (if one is attached) so it redraws
    /// the pane after the viewer has written to its terminal. No-op when no
    /// child is attached (`wake_fn == null`). See `Pane.wake_fn`.
    fn wakePane(pane: *Pane) void {
        // ROOTSHELL (id=nonvisual-output): this wake draws everything the
        // pane stream has applied so far.
        pane.stream.handler.visual_output = false;
        pane.wake();
    }

    /// Bounded pane renderer-lock with debug-progress stamping. Returns the
    /// (possibly null) locked mutex to pass to `unlockRenderer`, or null on
    /// timeout (the registration is already dropped; the caller must defer
    /// its work via the pane's pending state instead of blocking).
    /// ROOTSHELL-TMUX (id=viewer-pane-bounded-lock)
    fn lockPaneBounded(
        self: *Viewer,
        pane: *Pane,
        pane_id: usize,
        budget_ns: u64,
    ) ??*std.Io.Mutex {
        if (self.debug_progress) |dp| {
            dp.site.store(DebugProgress.site_pane_lock, .monotonic);
            dp.pane.store(
                @intCast(@min(pane_id, std.math.maxInt(u32))),
                .monotonic,
            );
        }
        defer if (self.debug_progress) |dp| {
            dp.site.store(DebugProgress.site_parsing, .monotonic);
            dp.pane.store(0, .monotonic);
        };
        switch (pane.lockRendererBounded(budget_ns)) {
            .acquired => |m| return m,
            .timeout => {
                if (self.debug_progress) |dp|
                    _ = dp.pane_lock_timeouts.fetchAdd(1, .monotonic);
                log.warn(
                    "pane {} renderer lock contended past {}ms; deferring write",
                    .{ pane_id, budget_ns / std.time.ns_per_ms },
                );
                return null;
            },
        }
    }

    /// Apply staged pane state at the START of every successful pane lock
    /// window: a capture snapshot first, then either the re-fetch for a dropped
    /// journal or the journal itself via `applyStaged`. Delivers no side
    /// effects; see `panePostApply`.
    /// ROOTSHELL-TMUX (id=viewer-pane-bounded-lock, id=viewer-output-batch)
    fn flushPaneDeferred(
        self: *Viewer,
        actions: ?*std.ArrayList(Action),
        pane: *Pane,
        pane_id: usize,
    ) void {
        if (pane.pending_snapshot != null) {
            self.applyPendingSnapshot(pane, pane_id) catch |err| {
                log.warn("pane {} snapshot application failed: {}", .{ pane_id, err });
                self.clearPaneSnapshot(pane);
                pane.staged.clearRetainingCapacity();
                pane.pending_vt.clearRetainingCapacity();
                pane.pending_dropped = false;
                self.queuePaneSnapshot(pane_id) catch {};
                return;
            };
        }

        if (pane.pending_dropped) {
            pane.pending_dropped = false;
            pane.staged.clearRetainingCapacity();
            pane.pending_vt.clearRetainingCapacity();
            self.queuePaneSnapshot(pane_id) catch |err| {
                log.warn("failed to queue dropped-work snapshot for pane {} err={}", .{ pane_id, err });
            };
            return;
        }

        self.applyStaged(actions, pane, pane_id);

        // Backstop: land on the size tmux reported even if a resize op was lost
        // (a failed reflow, a discarded journal).
        // ROOTSHELL-TMUX (id=viewer-output-batch)
        if (pane.terminal.cols != pane.grid_size.cols or
            pane.terminal.rows != pane.grid_size.rows)
        {
            pane.terminal.resize(self.alloc, .{
                .cols = pane.grid_size.cols,
                .rows = pane.grid_size.rows,
                .cell_size_px = pane.cellSizePx(),
            }) catch |err| {
                log.warn("pane {} size reconcile failed err={}", .{ pane_id, err });
            };
        }
    }

    fn titleFingerprint(title: ?[:0]const u8) u64 {
        const slice: []const u8 = title orelse "";
        var hasher = std.hash.Wyhash.init(slice.len);
        hasher.update(slice);
        return hasher.final();
    }

    /// Discard a pane's staged work and re-fetch its visible content from tmux
    /// rather than replaying around a hole. Frees the byte buffer: the capacity
    /// that got us here is by definition oversized. A dropped RESIZE recovers
    /// too — the snapshot carries the pane's size.
    /// ROOTSHELL-TMUX (id=viewer-output-batch)
    fn dropStaged(alloc: Allocator, pane: *Pane, id: usize) void {
        pane.pending_dropped = true;
        pane.staged.clearRetainingCapacity();
        pane.pending_vt.clearAndFree(alloc);
        log.warn("pane {} staged work dropped; will re-fetch visible content", .{id});
    }

    /// Record a resize behind everything already staged for this pane. Adjacent
    /// resizes coalesce (nothing observed the intermediate size); a resize after
    /// output does not, or those bytes would replay at the wrong width.
    /// ROOTSHELL-TMUX (id=viewer-output-batch)
    fn stageResize(
        alloc: Allocator,
        pane: *Pane,
        id: usize,
        cols: size.CellCountInt,
        rows: size.CellCountInt,
    ) void {
        // Recorded even when the journal entry cannot be, so a recovery path
        // that discards `staged` still knows the pane's real size.
        if (pane.staged.items.len == 0) pane.staged_base_size = pane.grid_size;
        pane.grid_size = .{ .cols = cols, .rows = rows };
        if (pane.pending_dropped) return;
        if (pane.staged.items.len > 0) {
            const last = &pane.staged.items[pane.staged.items.len - 1];
            if (last.* == .resize) {
                last.* = .{ .resize = .{ .cols = cols, .rows = rows } };
                return;
            }
        }
        pane.staged.append(alloc, .{
            .resize = .{ .cols = cols, .rows = rows },
        }) catch dropStaged(alloc, pane, id);
    }

    /// tmux input_state_dcs_handler_table treats CAN, SUB and C1 ST as data.
    /// After Ghostty exits early, queries up to and including the next
    /// undoubled ESC \ are invisible to tmux. Resume filtering only after
    /// processing that terminator, which can itself generate a reply.
    fn applyOutput(pane: *Pane, data: []const u8) void {
        const stream = &pane.stream;
        var rest = data;
        while (rest.len > 0) {
            if (!stream.handler.tmux_dcs_open) {
                // Stop at DCS entry, then at ground so we notice an early
                // exit before parsing the next query in the same record.
                const before = pane.responses.items.len;
                const stop = stream.nextSliceUntil(rest, if (stream.parser.state == .ground)
                    .initOne(.dcs_start)
                else
                    .initMany(&.{ .dcs_start, .ground })) orelse return;
                rest = rest[stop.consumed..];
                // input_enter_dcs starts tmux's five-second ground timer.
                // Estimate that deadline locally, even if ESC and P were
                // split across records. No clock reads for ordinary text.
                if (stop.start != null) {
                    const now = std.Io.Timestamp.now(pane.io, .awake);
                    pane.tmux_dcs_deadline_ms = now.toMilliseconds() + 5 * std.time.ms_per_s;
                } else if (stream.handler.tmux_dcs_open and pane.responses.items.len > before) {
                    // C1 ST ends a raw DECRQSS locally. Send its reply at
                    // flush unless tmux sees its own ST first. A wrapped
                    // reply is never eligible, even if its envelope used C1.
                    const reply = &pane.responses.items[before];
                    if (reply.tmux_may_reply) {
                        reply.tmux_may_reply = false;
                        pane.tmux_dcs_reply = before;
                    }
                }
                continue;
            }

            if (std.Io.Timestamp.now(pane.io, .awake).toMilliseconds() < pane.tmux_dcs_deadline_ms) {
                for (rest, 0..) |byte, i| {
                    if (!pane.tmux_dcs_esc) {
                        pane.tmux_dcs_esc = byte == 0x1B;
                        continue;
                    }
                    pane.tmux_dcs_esc = false;
                    if (byte != '\\') continue;
                    // tmux dispatches the original query here. Apply the
                    // usual version filter to it alone, even if this ST
                    // also completes a later query in Ghostty.
                    if (pane.tmux_dcs_reply) |idx| pane.responses.items[idx].tmux_may_reply = true;
                    stream.nextSlice(rest[0 .. i + 1]);
                    rest = rest[i + 1 ..];
                    break;
                } else return stream.nextSlice(rest);
            }
            stream.handler.tmux_dcs_open = false;
            pane.tmux_dcs_esc = false;
            pane.tmux_dcs_reply = null;
        }
    }

    /// Apply everything staged for this pane, in arrival order, under a held
    /// renderer lock. The ONLY place staged work reaches the pane terminal, so
    /// output/resize ordering and title detection live in one spot.
    /// ROOTSHELL-TMUX (id=viewer-output-batch)
    fn applyStaged(
        self: *Viewer,
        actions: ?*std.ArrayList(Action),
        pane: *Pane,
        pane_id: usize,
    ) void {
        if (pane.staged.items.len == 0) return;

        const title_before = titleFingerprint(pane.terminal.getTitle());
        var off: usize = 0;
        for (pane.staged.items) |op| switch (op) {
            .output => |len| {
                applyOutput(pane, pane.pending_vt.items[off..][0..len]);
                off += len;
            },
            .resize => |r| pane.terminal.resize(self.alloc, .{
                .cols = r.cols,
                .rows = r.rows,
                // cell_size_px keeps pixel geometry in step with the cell grid
                // so auto-sized images don't collapse.
                // ROOTSHELL-TMUX (id=tmux-pane-pixel-geometry)
                .cell_size_px = pane.cellSizePx(),
            }) catch |err| {
                log.warn("staged pane {} resize failed err={}", .{ pane_id, err });
            },
        };
        pane.staged.clearRetainingCapacity();
        pane.pending_vt.clearRetainingCapacity();

        if (titleFingerprint(pane.terminal.getTitle()) != title_before) {
            if (actions) |a| {
                const title: []const u8 = pane.terminal.getTitle() orelse "";
                self.emitPaneTitle(a, pane_id, title);
            }
        }
    }

    /// Stage one `%output` payload: unescape into the pane's buffer, take no
    /// renderer lock and issue no wake. The chunk-end flush applies the whole
    /// journal under ONE lock and ONE wake per pane, instead of one of each per
    /// notification. ROOTSHELL-TMUX (id=viewer-output-batch)
    fn receivedOutput(
        self: *Viewer,
        id: usize,
        data: []const u8,
    ) void {
        const entry = self.panes.getEntry(id) orelse {
            log.info("received output for untracked pane id={}", .{id});
            return;
        };
        const pane: *Pane = entry.value_ptr.*;

        // A prior overflow already discarded the staged bytes and queued a
        // re-fetch from tmux; staging more would replay around a hole.
        if (pane.pending_dropped) return;

        // Cap BEFORE reserving, else an oversized notification allocates past
        // the cap and leaves that capacity resident. Decoding never grows the
        // input, so `data.len` bounds it. ROOTSHELL-TMUX (id=viewer-output-batch)
        if (pane.pending_vt.items.len + data.len > PANE_PENDING_VT_MAX) {
            dropStaged(self.alloc, pane, id);
            return;
        }

        // tmux escapes control bytes (< 0x20) and the backslash itself as
        // `\ooo` (a backslash followed by exactly three octal digits) in
        // %output and %extended-output. We must unescape before feeding the
        // VT stream, otherwise sequences such as ESC (`\033`) render as literal
        // text. A `\ooo` escape never spans a single notification, so no
        // cross-call state is needed, and the decoded length never exceeds the
        // input length.
        //
        // Because tmux escapes EVERY real control byte, any RAW control byte
        // (< 0x20) still present in the payload is line-driver framing noise the
        // SSH/PTY discipline sprinkled in (a stray CR), never pane data. We drop
        // it, and when reading the three octal digits of a `\ooo` escape we skip
        // any such noise injected between them. The line-level trailing-CR strip
        // only caught the END of the line; a CR landing mid-payload would
        // otherwise reach the pane VT stream and snap the cursor to column 0 (the
        // helix scroll / gutter corruption).
        // ROOTSHELL-TMUX (id=control-strip-trailing-cr)
        //
        // NOTE: the upstream octal-decode PRs (#11217, #12076) were not merged
        // (code-quality review), so this is a fork-local fix on the one path
        // that actually writes pane output to a terminal.
        //
        // Decoded straight into the staging buffer (reserve `data.len`, shrink
        // to the decoded count), which replaces a malloc/free per notification.
        // ROOTSHELL-TMUX (id=viewer-output-batch)
        const buf = pane.pending_vt.addManyAsSlice(self.alloc, data.len) catch {
            dropStaged(self.alloc, pane, id);
            return;
        };
        var n: usize = 0;
        var i: usize = 0;
        while (i < data.len) {
            const c = data[i];
            if (c == '\\') {
                // Read exactly three octal digits, skipping any raw control byte
                // (a CR the line driver inserted) between them.
                var value: u16 = 0;
                var digits: usize = 0;
                var j = i + 1;
                while (digits < 3 and j < data.len) : (j += 1) {
                    const d = data[j];
                    if (d < ' ') continue; // line-driver noise mid-escape
                    if (!isOctalDigit(d)) break;
                    value = (value << 3) | @as(u16, d - '0');
                    digits += 1;
                }
                if (digits == 3) {
                    // tmux only ever escapes single bytes (<= 0o377).
                    buf[n] = @truncate(value);
                    n += 1;
                    i = j;
                } else {
                    // Not a valid escape (split/garbled): keep the literal
                    // backslash; the next iteration handles whatever follows.
                    buf[n] = '\\';
                    n += 1;
                    i += 1;
                }
            } else if (c < ' ') {
                // Raw control byte = line-driver framing noise. Drop it.
                i += 1;
            } else {
                buf[n] = c;
                n += 1;
                i += 1;
            }
        }

        // Shrink to the decoded length.
        assert(n <= data.len);
        pane.pending_vt.items.len -= data.len - n;
        if (n == 0) return;

        if (pane.staged.items.len == 0) pane.staged_base_size = pane.grid_size;

        // One entry per notification, never merged — see `StagedOp`.
        pane.staged.append(self.alloc, .{ .output = n }) catch {
            pane.pending_vt.items.len -= n;
            dropStaged(self.alloc, pane, id);
        };
    }

    /// Deliver buffered query replies and clipboard writes after a pane apply.
    /// The caller wakes the pane.
    fn panePostApply(
        self: *Viewer,
        actions: ?*std.ArrayList(Action),
        pane: *Pane,
        id: usize,
    ) void {
        // Route any query replies the pane terminal generated (kitty-keyboard,
        // DECRQM, OSC 4/12, ...) back to the app via send-keys. tmux relays the
        // app's raw queries in %output, so the pane terminal sees and answers
        // them here for the subset tmux itself leaves unanswered.
        self.flushPaneResponses(id, pane) catch |err| {
            log.warn("failed to flush pane {} query replies err={}", .{ id, err });
        };

        // Route OSC 52 SETs to the system clipboard (tmux never does it for a
        // -CC client). With no sink they stay buffered for the next flush that
        // has one, never dropped. ROOTSHELL-TMUX (id=viewer-clipboard)
        if (actions) |a| self.flushPaneClipboard(a, pane);
    }

    /// `write_pty` effect installed on each pane's live stream: buffer one
    /// query reply per call for later routing (see `flushPaneResponses`).
    /// Recovers the owning `Pane` from the handler's terminal pointer, which
    /// always points at `pane.terminal` (set by `vtStream`).
    fn paneWritePty(handler: *TerminalStreamHandler, data: []const u8) void {
        const pane: *Pane = @fieldParentPtr("terminal", handler.terminal);
        const alloc = handler.terminal.gpa();
        const copy = alloc.dupe(u8, data) catch return;
        pane.responses.append(alloc, .{
            .data = copy,
            // Wrapped commands and queries inside a DCS still open on the
            // server never reach tmux's query handlers.
            .tmux_may_reply = handler == &pane.stream.handler and !handler.tmux_dcs_open,
        }) catch alloc.free(copy);
    }

    /// `clipboard_write` effect installed on each pane's live stream: buffer one
    /// OSC 52 SET per call for emission as a `pane_clipboard_write` action after
    /// the `%output` feed (see `flushPaneClipboard`). Recovers the owning `Pane`
    /// from the handler's terminal pointer (always `pane.terminal`, set by
    /// `vtStream`).
    ///
    /// Upstream's protocol-neutral effect hands us DECODED contents, but the
    /// rest of this path feeds `apprt.surface.Message.clipboard_write`, whose
    /// payload `Surface.clipboardWrite` base64-decodes — the same contract the
    /// non-tmux OSC 52 path uses. So re-encode here and keep the pane action
    /// byte-identical to the normal path. ROOTSHELL-TMUX (id=viewer-clipboard)
    fn paneClipboardWrite(
        handler: *TerminalStreamHandler,
        write: clipboard.Write,
    ) void {
        const pane: *Pane = @fieldParentPtr("terminal", handler.terminal);
        const alloc = handler.terminal.gpa();

        const kind: u8 = switch (write.location) {
            .selection => 's',
            .primary => 'p',
            else => 'c',
        };

        // An empty contents slice clears the destination; OSC 52 spells that
        // as an empty payload, which needs no encoding.
        if (write.contents.len == 0) {
            const empty = alloc.alloc(u8, 0) catch return write.reply(.io_error);
            pane.clipboard_writes.append(alloc, .{
                .kind = kind,
                .data = empty,
            }) catch {
                alloc.free(empty);
                return write.reply(.io_error);
            };
            return write.reply(.{ .success = .{} });
        }

        // The pane action carries text only; prefer a text representation
        // when the program offered several (Kitty clipboard protocol).
        const content = for (write.contents) |c| {
            if (clipboard.isTextMime(c.mime)) break c;
        } else return write.reply(.unsupported);

        const enc = std.base64.standard.Encoder;
        const data = content.data;
        const copy = alloc.alloc(u8, enc.calcSize(data.len)) catch return write.reply(.io_error);
        _ = enc.encode(copy, data);
        pane.clipboard_writes.append(alloc, .{
            .kind = kind,
            .data = copy,
        }) catch {
            alloc.free(copy);
            return write.reply(.io_error);
        };
        write.reply(.{ .success = .{} });
    }

    /// Dispatch a confirmed envelope synchronously, before the next raw byte
    /// can move the cursor or query the terminal. tmux can split %output at
    /// any byte, and one wrapped command can span several envelopes. Feeding
    /// a separate stream keeps the next envelope's framing out of that command
    /// and avoids re-entering the parser that owns the borrowed payload.
    /// ROOTSHELL-TMUX (id=streamterm-tmux-passthrough)
    fn paneDcsPassthrough(handler: *TerminalStreamHandler, data: []const u8) void {
        const pane: *Pane = @fieldParentPtr("terminal", handler.terminal);
        if (pane.passthrough_depth == pane.passthrough.len) {
            log.warn("tmux passthrough nesting limit reached, dropping envelope", .{});
            return;
        }

        const slot = &pane.passthrough[pane.passthrough_depth];
        const inner = slot.* orelse init: {
            const stream = pane.terminal.gpa().create(TerminalStream) catch return;
            stream.* = pane.terminal.vtStream();
            stream.handler.effects = handler.effects;
            slot.* = stream;
            break :init stream;
        };
        pane.passthrough_depth += 1;
        defer pane.passthrough_depth -= 1;

        inner.handler.report_background = handler.report_background;
        inner.nextSlice(data);
        if (inner.handler.visual_output) handler.visual_output = true;
        inner.handler.visual_output = false;
    }

    /// `device_attributes` effect: answer a pane app's DA query. Apps that detect
    /// $TMUX (yazi, etc.) send their terminal-probe — XTVERSION + a Kitty query +
    /// a primary DA — WRAPPED in `ESC P tmux;` passthrough, and wait for the DA
    /// reply as the sentinel that all responses arrived. tmux does NOT answer the
    /// wrapped DA, so the unwrapped query reaches this pane terminal and we must.
    /// The reply bypasses the raw query filter in flushPaneResponses since
    /// tmux never saw it. Default `Attributes{}` encodes the standard primary DA
    /// `\e[?62;22c`. A RAW (unwrapped) DA still gets dropped by
    /// `tmuxAnswersResponse` (tmux answers those), so no double reply.
    /// ROOTSHELL-TMUX (id=streamterm-tmux-passthrough)
    fn paneDeviceAttributes(_: *TerminalStreamHandler) device_attributes.Attributes {
        return .{};
    }

    /// `size` effect: report the pane's pixel geometry for CSI 14/16/18 t queries
    /// (yazi needs the cell pixel size to scale images). Returns null until the
    /// child surface has reported pixel dimensions (width_px/height_px), so the
    /// query is simply unanswered rather than reporting a bogus zero size.
    /// ROOTSHELL-TMUX (id=streamterm-tmux-passthrough)
    fn paneSize(handler: *TerminalStreamHandler) ?size_report.Size {
        const t = handler.terminal;
        if (t.width_px == 0 or t.height_px == 0 or t.cols == 0 or t.rows == 0) return null;
        return .{
            .rows = t.rows,
            .columns = t.cols,
            .cell_width = t.width_px / @as(u32, @intCast(t.cols)),
            .cell_height = t.height_px / @as(u32, @intCast(t.rows)),
        };
    }

    /// `progress_report` / `pwd_report` / `desktop_notification` effects installed
    /// on each pane's live stream. Unlike clipboard (global → gateway), these are
    /// per-pane: forward them straight to the pane's OWN child surface via
    /// `postOscEvent` (no buffering / no gateway round-trip). The borrowed strings
    /// are copied synchronously by the message-builder in `termio/Tmux.zig`.
    /// ROOTSHELL-TMUX (id=viewer-pane-osc)
    fn paneProgressReport(handler: *TerminalStreamHandler, report: osc.Command.ProgressReport) void {
        const pane: *Pane = @fieldParentPtr("terminal", handler.terminal);
        pane.postOscEvent(.{ .progress = report });
    }

    fn paneProgramStatus(
        handler: *TerminalStreamHandler,
        report: osc.Command.ProgramStatus.Report,
    ) void {
        const pane: *Pane = @fieldParentPtr("terminal", handler.terminal);
        pane.postOscEvent(.{ .program_status = report });
    }

    fn panePwdReport(handler: *TerminalStreamHandler, pwd: []const u8) void {
        const pane: *Pane = @fieldParentPtr("terminal", handler.terminal);
        pane.postOscEvent(.{ .pwd = pwd });
    }

    fn paneDesktopNotification(
        handler: *TerminalStreamHandler,
        notification: TerminalStream.Action.ShowDesktopNotification,
    ) void {
        const pane: *Pane = @fieldParentPtr("terminal", handler.terminal);
        pane.postOscEvent(.{ .notification = .{
            .title = notification.title,
            .body = notification.body,
        } });
    }

    /// Drain the pane's buffered OSC 52 clipboard SETs into
    /// `pane_clipboard_write` actions (payload duplicated onto the action arena,
    /// valid until the next `next()`), then free the buffer. The gateway's full
    /// StreamHandler turns each action into a `clipboard_write` surface message.
    /// ROOTSHELL-TMUX (id=viewer-clipboard)
    fn flushPaneClipboard(self: *Viewer, actions: *std.ArrayList(Action), pane: *Pane) void {
        if (pane.clipboard_writes.items.len == 0) return;
        defer {
            for (pane.clipboard_writes.items) |cw| self.alloc.free(cw.data);
            pane.clipboard_writes.clearRetainingCapacity();
        }

        var act_arena = self.action_arena.promote(self.alloc);
        defer self.action_arena = act_arena.state;
        for (pane.clipboard_writes.items) |cw| {
            const data = act_arena.allocator().dupe(u8, cw.data) catch {
                log.warn("failed to allocate clipboard write payload", .{});
                continue;
            };
            actions.append(act_arena.allocator(), .{ .pane_clipboard_write = .{
                .kind = cw.kind,
                .data = data,
            } }) catch {
                log.warn("failed to queue clipboard write action", .{});
            };
        }
    }

    /// Send the replies collected by paneWritePty back to the pane app.
    fn flushPaneResponses(self: *Viewer, pane_id: usize, pane: *Pane) !void {
        if (pane.responses.items.len == 0) return;
        defer pane.clearResponses(self.alloc);

        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(self.alloc);
        for (pane.responses.items) |reply| {
            if (reply.tmux_may_reply and tmuxAnswersResponse(self.tmux_version, reply.data)) continue;
            try payload.appendSlice(self.alloc, reply.data);
        }
        if (payload.items.len == 0) return;

        const cmd = try formatSendKeys(self.alloc, pane_id, payload.items);
        self.queueCommands(&.{.{ .user = cmd }}) catch |err| {
            self.alloc.free(cmd);
            return err;
        };
    }

    /// Format `send-keys -H -t %<id> XX XX ...\n` (space-separated uppercase
    /// hex) for `data`. Caller owns the returned slice. Matches the encoding in
    /// `termio/Tmux.zig` so relayed bytes reach the pane app's stdin intact.
    fn formatSendKeys(alloc: Allocator, pane_id: usize, data: []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);
        try out.appendSlice(alloc, "send-keys -H -t %");
        var idbuf: [20]u8 = undefined;
        const ids = std.fmt.bufPrint(&idbuf, "{d}", .{pane_id}) catch unreachable;
        try out.appendSlice(alloc, ids);
        const hex = "0123456789ABCDEF";
        for (data) |b| {
            try out.append(alloc, ' ');
            try out.append(alloc, hex[b >> 4]);
            try out.append(alloc, hex[b & 0x0F]);
        }
        try out.append(alloc, '\n');
        return try out.toOwnedSlice(alloc);
    }

    /// Drop duplicate answers to raw queries. Wrapped queries bypass this
    /// filter because tmux forwards their payload without interpreting it.
    fn tmuxAnswersResponse(version: []const u8, resp: []const u8) bool {
        // Since 3.6, input_handle_decrqss replies to each dispatched DECRQSS, including
        // a failure reply for settings it doesn't recognize (such as SGR).
        if (std.mem.startsWith(u8, resp, "\x1bP1$r") or
            std.mem.startsWith(u8, resp, "\x1bP0$r"))
            return tmuxVersionAtLeast(version, 3, 6);
        // XTVERSION: DCS > | ... ST
        if (std.mem.startsWith(u8, resp, "\x1bP>|")) return true;
        // DSR operating status: CSI 0 n
        if (std.mem.eql(u8, resp, "\x1b[0n")) return true;
        if (std.mem.startsWith(u8, resp, "\x1b[")) {
            const last = resp[resp.len - 1];
            // DSR cursor position report: CSI <row> ; <col> R
            if (last == 'R') return true;
            // Primary/secondary DA report: CSI ? ... c  /  CSI > ... c. tmux
            // answers DA for RAW pane queries; we also install a
            // device_attributes effect on the pane (to answer WRAPPED
            // `ESC Ptmux;` queries — e.g. yazi's primary-DA sentinel), so the
            // raw-feed copy must be dropped here to avoid a double reply that
            // echoes to the screen. The wrapped-DA reply bypasses this filter
            // in flushPaneResponses. ROOTSHELL-TMUX
            // (id=streamterm-tmux-passthrough)
            if (last == 'c' and resp.len >= 3 and (resp[2] == '?' or resp[2] == '>')) return true;
            // XTWINOPS size report: CSI 4 ; H ; W t (pixels) / CSI 6 ; H ; W t
            // (cell px) / CSI 8 ; rows ; cols t (chars). We install a `.size`
            // effect on every pane so a WRAPPED passthrough size query is
            // answered (yazi needs the cell pixel size to scale images), which
            // means a RAW size query now also produces a local reply. tmux
            // answers raw XTWINOPS itself, so drop our duplicate here.
            // Wrapped replies bypass this filter in flushPaneResponses. ROOTSHELL-TMUX
            // (id=streamterm-tmux-passthrough)
            if (last == 't' and resp.len >= 4 and resp[3] == ';' and
                (resp[2] == '4' or resp[2] == '6' or resp[2] == '8')) return true;
            // DECRQM report: CSI ? <mode> ; <val> $ y. tmux answers a fixed set.
            if (last == 'y' and resp.len >= 4 and resp[2] == '?') {
                var i: usize = 3;
                var mode: usize = 0;
                while (i < resp.len and resp[i] >= '0' and resp[i] <= '9') : (i += 1) {
                    mode = mode * 10 + (resp[i] - '0');
                }
                return switch (mode) {
                    12, 1004, 1006, 2004 => true,
                    else => false,
                };
            }
        }
        return false;
    }

    /// Grid-size override for the zoomed pane of a zoomed window: tmux shows
    /// that pane at the full window content size while `window_layout` (which
    /// ignores zoom) still carries its saved leaf dims. ROOTSHELL-TMUX
    /// (id=tmux-zoom-grid-size)
    const ZoomOverride = struct {
        pane_id: usize,
        width: usize,
        height: usize,
    };

    fn initLayout(
        io: std.Io,
        gpa_alloc: Allocator,
        colors: Terminal.Colors,
        default_cursor_style: Screen.CursorStyle,
        default_cursor_blink: ?bool,
        report_background: ?color.RGB, // ROOTSHELL (id=config-osc-color-report-background)
        panes_old: *const PanesMap,
        panes_new: *PanesMap,
        layout: Layout,
        zoom: ?ZoomOverride,
    ) !void {
        // Floating panes are sized like a leaf of their own. ROOTSHELL-TMUX
        // (id=tmux-floating-panes)
        for (layout.floating) |f| try initLayout(
            io,
            gpa_alloc,
            colors,
            default_cursor_style,
            default_cursor_blink,
            report_background,
            panes_old,
            panes_new,
            .{ .width = f.width, .height = f.height, .x = 0, .y = 0, .content = .{ .pane = f.pane } },
            zoom,
        );

        switch (layout.content) {
            .empty => {},

            // Nested layouts, continue going.
            .horizontal, .vertical => |layouts| {
                for (layouts) |l| {
                    try initLayout(
                        io,
                        gpa_alloc,
                        colors,
                        default_cursor_style,
                        default_cursor_blink,
                        report_background,
                        panes_old,
                        panes_new,
                        l,
                        zoom,
                    );
                }
            },

            // A leaf! Initialize.
            .pane => |id| pane: {
                // The zoomed pane's real grid is the full window content
                // size, not the saved layout's leaf dims. ROOTSHELL-TMUX
                // (id=tmux-zoom-grid-size)
                var width = layout.width;
                var height = layout.height;
                if (zoom) |z| if (z.pane_id == id) {
                    width = z.width;
                    height = z.height;
                };

                // Validate dimensions before inserting into the map to
                // avoid leaving an uninitialized entry on overflow.
                const cols: size.CellCountInt = std.math.cast(size.CellCountInt, width) orelse {
                    log.info("pane {} width {} overflows CellCountInt, skipping", .{ id, width });
                    break :pane;
                };
                const rows: size.CellCountInt = std.math.cast(size.CellCountInt, height) orelse {
                    log.info("pane {} height {} overflows CellCountInt, skipping", .{ id, height });
                    break :pane;
                };

                const gop = try panes_new.getOrPut(gpa_alloc, id);
                if (gop.found_existing) break :pane;
                errdefer _ = panes_new.swapRemove(gop.key_ptr.*);

                // If we already have this pane, it is already initialized
                // so just copy it over (and resize if the layout changed).
                if (panes_old.getEntry(id)) |entry| {
                    gop.value_ptr.* = entry.value_ptr.*;
                    const pane = gop.value_ptr.*;

                    // Stage the resize BEHIND anything already staged rather
                    // than resizing here: output that arrived first was
                    // produced for the old grid and must replay on it. The
                    // flush applies the journal in order under the pane's
                    // renderer mutex, which is also what keeps the reflow from
                    // racing the child's renderer thread (a relayout during
                    // heavy output used to crash in updateFrame).
                    // ROOTSHELL-TMUX (id=viewer-output-batch,
                    // id=viewer-pane-bounded-lock)
                    if (pane.grid_size.cols != cols or pane.grid_size.rows != rows) {
                        stageResize(gpa_alloc, pane, id, cols, rows);
                        // Nothing else wakes the renderer for a pure resize, so
                        // an idle pane would keep drawing its old-size frame.
                        // ROOTSHELL-TMUX (id=viewer-wake-on-resize)
                        wakePane(pane);
                    }
                    break :pane;
                }

                // Each pane terminal owns (and frees) its own palette copy.
                // ROOTSHELL-TMUX (id=viewer-pane-palette-owner)
                var pane_colors = colors;
                pane_colors.palette = try clonePalette(gpa_alloc, &colors.palette);
                var t: Terminal = Terminal.init(io, gpa_alloc, .{
                    .cols = cols,
                    .rows = rows,
                    // tmux replays each pane's recent history via `capture-pane
                    // -S -N` (bounded by PANE_HISTORY_MAX_LINES, and by tmux's
                    // own history-limit, default 2000 lines). The Terminal
                    // default max_scrollback is only 10_000 bytes (~a few lines), which
                    // would discard almost all of it, so give panes a real scrollback
                    // budget matching ghostty's default scrollback-limit (10 MiB).
                    // Actual memory tracks content and is bounded by tmux's own
                    // history-limit, so this is a ceiling, not a reservation.
                    .max_scrollback_bytes = 10 * 1024 * 1024,
                    // Use the gateway terminal's themed colors so default-background
                    // cells match the app theme rather than the built-in dark default
                    // (`.default` colors leave background `.unset`).
                    .colors = pane_colors,
                }) catch |err| {
                    pane_colors.palette.deinit(gpa_alloc);
                    return err;
                };
                errdefer t.deinit(gpa_alloc);

                // Seed the configured cursor style/blink so a fresh pane honors
                // `cursor-style`/`cursor-style-blink` (the handler default is
                // seeded in installPaneStreamEffects, below). Only set blink when
                // configured; otherwise leave the Terminal default until the
                // pane_state replay supplies tmux's value. ROOTSHELL-TMUX
                // (id=viewer-cursor-style-default)
                t.screens.active.cursor.cursor_style = default_cursor_style;
                if (default_cursor_blink) |b| t.modes.set(.cursor_blinking, b);

                const pane = try gpa_alloc.create(Pane);
                errdefer gpa_alloc.destroy(pane);
                pane.* = .{
                    .io = io,
                    .terminal = t,
                    .stream = undefined,
                    .grid_size = .{ .cols = cols, .rows = rows },
                    .staged_base_size = .{ .cols = cols, .rows = rows },
                    // A child surface will be created for this new pane (the
                    // reconcile emits an ensure_pane op). Mark it en route so no
                    // free path reclaims it before that child attaches.
                    .pending_attach = true,
                };
                pane.stream = pane.terminal.vtStream();
                installPaneStreamEffects(pane, default_cursor_style, default_cursor_blink, report_background);
                gop.value_ptr.* = pane;
            },
        }
    }

    /// Install the per-pane effect routers on a freshly-created `pane.stream`,
    /// and seed the handler's configured cursor defaults so DECSCUSR reset
    /// (`CSI 0 q`) returns to `cursor-style` rather than hardcoded block. Shared
    /// by `initLayout` (new pane) and the discard-reset stream re-creation
    /// (`flagAllPanesForReset`) so the two never drift. ROOTSHELL-TMUX
    /// (id=viewer-force-reset, id=viewer-cursor-style-default)
    fn installPaneStreamEffects(
        pane: *Pane,
        default_cursor_style: Screen.CursorStyle,
        default_cursor_blink: ?bool,
        report_background: ?color.RGB,
    ) void {
        // Kitty OSC 21 is answered here, not by tmux; match its OSC 11 reply.
        // ROOTSHELL (id=config-osc-color-report-background)
        pane.stream.handler.report_background = report_background;
        pane.terminal.cursor.default_style = default_cursor_style;
        // `orelse true` mirrors how a normal surface resolves DECSCUSR 0.
        pane.terminal.cursor.default_blink = default_cursor_blink orelse true;
        // Query-reply router: this pane answers the terminal queries tmux does NOT
        // handle for a control client (kitty-keyboard, DECRQM of unknown modes,
        // OSC 4/12, etc.). Replies are buffered on the pane and routed back to the
        // app via `send-keys` after each `%output` feed; queries tmux DOES answer
        // are dropped in `flushPaneResponses` to avoid double replies. (vtStream
        // defaults to readonly, so capture replays and other vtStream users are
        // unaffected.)
        pane.stream.handler.effects.write_pty = &paneWritePty;
        // Forward OSC 52 clipboard SETs from this pane to the app's system
        // clipboard — tmux never sets the clipboard for a -CC client (no tty).
        // ROOTSHELL-TMUX (id=viewer-clipboard)
        pane.stream.handler.effects.clipboard_write = &paneClipboardWrite;
        // Apply wrapped Kitty graphics, OSC and queries as each envelope closes.
        // ROOTSHELL-TMUX (id=streamterm-tmux-passthrough)
        pane.stream.handler.effects.dcs_passthrough = &paneDcsPassthrough;
        // Answer DA / pixel-size queries the pane app sends. These matter for apps
        // (yazi) that wrap their terminal probe in `ESC Ptmux;` passthrough: tmux
        // doesn't answer the wrapped query, so the unwrapped copy must be answered
        // here and routed unfiltered (the primary-DA reply is yazi's response-batch
        // sentinel — without it yazi reports "Terminal response timeout"). RAW
        // (unwrapped) DA/size replies are still dropped by `tmuxAnswersResponse` to
        // avoid double-answering what tmux already handles. ROOTSHELL-TMUX
        // (id=streamterm-tmux-passthrough)
        pane.stream.handler.effects.device_attributes = &paneDeviceAttributes;
        pane.stream.handler.effects.size = &paneSize;
        // Forward OSC 9;4 progress / OSC 7 pwd / OSC 9 notifications to this pane's
        // own child surface (the normal terminal-surface path handles them
        // downstream). ROOTSHELL-TMUX (id=viewer-pane-osc)
        pane.stream.handler.effects.progress_report = &paneProgressReport;
        pane.stream.handler.effects.program_status = &paneProgramStatus; // ROOTSHELL-TMUX (id=viewer-pane-program-status)
        pane.stream.handler.effects.pwd_report = &panePwdReport;
        pane.stream.handler.effects.desktop_notification = &paneDesktopNotification;
    }

    /// Enters the command queue state from any other state, queueing
    /// the commands and returning an action to execute the first command.
    fn enterCommandQueue(
        self: *Viewer,
        arena_alloc: Allocator,
        commands: []const Command,
    ) Allocator.Error![]const Action {
        assert(self.state != .command_queue);
        assert(commands.len > 0);

        // Build our command string to send for the action.
        var builder: std.Io.Writer.Allocating = .init(arena_alloc);
        commands[0].formatCommand(&builder.writer) catch return error.OutOfMemory;
        const action: Action = .{ .command = builder.writer.buffered() };

        // Add our commands
        const queued = self.command_queue.len();
        try self.command_queue.ensureUnusedCapacity(self.alloc, commands.len + 1);
        try self.command_owners.ensureUnusedCapacity(self.alloc, commands.len + 1);
        for (commands) |cmd| {
            self.command_queue.appendAssumeCapacity(cmd);
            self.command_owners.appendAssumeCapacity(.ordinary);
        }

        // Whatever the app queued during a resync goes behind them: the head
        // has to be the command being sent. ROOTSHELL-TMUX
        // (id=viewer-new-client)
        for (0..queued) |_| {
            const cmd = self.command_queue.first().?.*;
            const owner = self.command_owners.first().?.*;
            self.command_queue.deleteOldest(1);
            self.command_owners.deleteOldest(1);
            self.command_queue.appendAssumeCapacity(cmd);
            self.command_owners.appendAssumeCapacity(owner);
        }

        // Move into the command queue state
        self.state = .command_queue;
        self.command_in_flight = true;

        return self.singleAction(action);
    }

    /// Queue multiple commands to execute. This doesn't add anything
    /// to the actions queue or return actions or anything because the
    /// command_queue state will automatically send the next command when
    /// it receives output.
    fn queueCommands(
        self: *Viewer,
        commands: []const Command,
    ) Allocator.Error!void {
        try self.queueCommandsWithOwner(commands, .ordinary);
    }

    fn queueRecoveryCommands(
        self: *Viewer,
        commands: []const Command,
    ) Allocator.Error!void {
        try self.queueCommandsWithOwner(commands, .recovery);
    }

    fn queueCommandsWithOwner(
        self: *Viewer,
        commands: []const Command,
        owner: CommandOwner,
    ) Allocator.Error!void {
        try self.command_queue.ensureUnusedCapacity(
            self.alloc,
            commands.len,
        );
        try self.command_owners.ensureUnusedCapacity(
            self.alloc,
            commands.len,
        );
        for (commands) |command| {
            self.command_queue.appendAssumeCapacity(command);
            self.command_owners.appendAssumeCapacity(owner);
        }
    }

    /// Update the first queued-but-unsent `.client_size` command in place
    /// instead of appending another one. Rapid resizes (keyboard show/hide,
    /// window drags) would otherwise pile up stale sizes that each cost a
    /// full server round-trip — the server visibly steps through obsolete
    /// sizes long after the resize settles, and every step SIGWINCH-storms
    /// the pane apps mid-output. The head entry is skipped while a command
    /// is in flight: its bytes were already formatted and written, and the
    /// response FIFO depends on it staying put. In-place mutation preserves
    /// FIFO/sent-FIFO alignment exactly (no add/remove). Only the dims are
    /// updated — `enable_pause` is preserved (the resync rebuild queues its
    /// client_size with the pause flag set). Returns true when coalesced.
    /// ROOTSHELL-TMUX (id=viewer-coalesce-client-size)
    fn coalescePendingClientSize(
        self: *Viewer,
        cols: size.CellCountInt,
        rows: size.CellCountInt,
    ) bool {
        var it = self.command_queue.iterator(.forward);
        if (self.command_in_flight) _ = it.next();
        while (it.next()) |entry| {
            if (entry.* == .client_size) {
                entry.client_size.cols = cols;
                entry.client_size.rows = rows;
                return true;
            }
        }
        return false;
    }

    /// For a per-window size push `refresh-client -C @<id>:<W>x<H>\n`,
    /// return its `refresh-client -C @<id>:` prefix (digits required between
    /// '@' and ':'); null for any other command.
    /// ROOTSHELL-TMUX (id=viewer-coalesce-window-refresh)
    fn windowRefreshPrefix(cmd: []const u8) ?[]const u8 {
        const lead = "refresh-client -C @";
        if (!std.mem.startsWith(u8, cmd, lead)) return null;
        const colon = std.mem.indexOfScalarPos(u8, cmd, lead.len, ':') orelse return null;
        if (colon == lead.len) return null;
        for (cmd[lead.len..colon]) |c| if (!std.ascii.isDigit(c)) return null;
        return cmd[0 .. colon + 1];
    }

    /// Replace a queued-but-unsent per-window size refresh (`refresh-client
    /// -C @<id>:WxH`) for the SAME window with the newer bytes, in place.
    /// Same head-skip and FIFO rationale as `coalescePendingClientSize`. The
    /// old `.user` buffer is freed and replaced with a gpa-owned dupe of
    /// `cmd` (ownership identical to the append path; `Command.deinit` frees
    /// `.user`). The dupe happens BEFORE the free so an allocation failure
    /// leaves the queue intact. Returns true when coalesced.
    /// ROOTSHELL-TMUX (id=viewer-coalesce-window-refresh)
    fn coalescePendingWindowRefresh(
        self: *Viewer,
        cmd: []const u8,
    ) Allocator.Error!bool {
        const prefix = windowRefreshPrefix(cmd) orelse return false;
        var it = self.command_queue.iterator(.forward);
        if (self.command_in_flight) _ = it.next();
        while (it.next()) |entry| {
            if (entry.* != .user) continue;
            if (!std.mem.startsWith(u8, entry.user, prefix)) continue;
            const copy = try self.alloc.dupe(u8, cmd);
            self.alloc.free(entry.user);
            entry.user = copy;
            return true;
        }
        return false;
    }

    /// Queue a raw, pre-formatted tmux command (already including its trailing
    /// newline) that was issued out-of-band by a child pane backend —
    /// `resize-pane`, `select-pane`, `select-window`. Routing it through the
    /// command queue (rather than writing it straight to tmux) is essential:
    /// the queue serializes it AFTER any in-flight capture-pane sequence and
    /// consumes its (empty) %begin/%end response, so it can never inject a
    /// stray block that shifts the response FIFO — which otherwise mis-matches
    /// pane_visible/pane_state and strands a pane on the wrong (scrollback-less)
    /// screen on attach. The bytes are copied; the copy is freed in
    /// `Command.deinit` via the `.user` arm.
    ///
    /// A per-window size refresh coalesces into a pending one for the same
    /// window (see `coalescePendingWindowRefresh`) instead of appending.
    pub fn queueUserCommand(self: *Viewer, cmd: []const u8) Allocator.Error!void {
        if (try self.coalescePendingWindowRefresh(cmd)) return;
        const copy = try self.alloc.dupe(u8, cmd);
        errdefer self.alloc.free(copy);
        try self.queueCommands(&.{.{ .user = copy }});
    }

    /// Detach this client, now or once a resync has a client to tell.
    /// ROOTSHELL-TMUX (id=viewer-new-client)
    pub fn requestDetach(self: *Viewer) Allocator.Error!void {
        self.detach_requested = true;
        if (self.state != .resync) try self.queueUserCommand("detach-client\n");
    }

    /// Queue an app-issued query command whose response is delivered back
    /// as a `command_response` action carrying `tag`. Same serialization
    /// rationale as `queueUserCommand`. A missing trailing newline is
    /// appended (the `.command` action contract requires it).
    /// ROOTSHELL-TMUX (id=viewer-user-query)
    pub fn queueUserQuery(self: *Viewer, cmd: []const u8, tag: u32) Allocator.Error!void {
        const needs_nl = cmd.len == 0 or cmd[cmd.len - 1] != '\n';
        const copy = copy: {
            if (!needs_nl) break :copy try self.alloc.dupe(u8, cmd);
            const buf = try self.alloc.alloc(u8, cmd.len + 1);
            @memcpy(buf[0..cmd.len], cmd);
            buf[cmd.len] = '\n';
            break :copy buf;
        };
        errdefer self.alloc.free(copy);
        try self.queueCommands(&.{.{ .user_query = .{ .cmd = copy, .tag = tag } }});
    }

    /// Invoke `cb` with the tag of every queued (including in-flight)
    /// `user_query` command. The stream handler uses this to error pending
    /// app queries back before a queue-clearing reset (`forceResync`) or
    /// viewer teardown — otherwise the app-side continuations would hang
    /// until their timeout. ROOTSHELL-TMUX (id=viewer-user-query)
    pub fn forEachPendingQueryTag(
        self: *Viewer,
        ctx: anytype,
        comptime cb: fn (@TypeOf(ctx), u32) void,
    ) void {
        var it = self.command_queue.iterator(.forward);
        while (it.next()) |command| switch (command.*) {
            .user_query => |q| cb(ctx, q.tag),
            else => {},
        };
    }

    /// Queue a command relayed out-of-band from a child pane backend
    /// (`termio.Tmux`): `resize-pane` (the pane's grid changed — keyboard,
    /// font, rotation), `select-pane`, `select-window`. Most are forwarded
    /// verbatim like `queueUserCommand`, with ONE translation:
    ///
    /// A `resize-pane` targeting a pane that is the ONLY pane in its window is
    /// rewritten to a `client_size` (`refresh-client -C`). In a single-pane
    /// window the pane fills the window, whose size equals the control client
    /// size, so tmux treats `resize-pane` as a no-op — the window only reflows
    /// when the client size changes. The pane's grid (computed by the child
    /// surface, already cell-, font-, and inset-aware exactly like a normal
    /// surface) IS the desired window/client size, so we forward it as such.
    /// This keeps the whole resize path in the core/Zig layer — the apprt only
    /// drives `ghostty_surface_set_size`, identical to a non-tmux surface.
    ///
    /// Multi-pane `resize-pane` (a split-divider drag) is forwarded unchanged.
    pub fn queueRelayedPaneCommand(self: *Viewer, cmd: []const u8) Allocator.Error!void {
        if (parseSelectWindow(cmd)) |window_id| {
            self.prioritizeRecoveryWindow(window_id);
        }
        if (parseResizePane(cmd)) |rp| {
            if (self.windowIsSinglePane(rp.pane_id)) {
                // Single-pane window: the pane fills the window, so its grid IS
                // the desired client size. Reuse setClientSize: it stores the
                // dims and queues a tracked client_size ONLY in the command_queue
                // state (during startup it just stores, so the size is sent by
                // tryFinishStartup and never injected mid-startup-sequence).
                self.setClientSize(rp.cols, rp.rows);
                return;
            }

            // Multi-pane window: tmux owns the per-pane split. The apprt must NOT
            // echo a per-pane `resize-pane` here: a pane's grid is a pixel-rounded
            // cell count that never exactly matches tmux's cell-exact layout, so
            // forwarding it makes tmux nudge the layout, which re-renders the pane
            // off-by-one again on the next reconcile — an unbounded relayout loop
            // (hit by ANY multi-pane tmux window, from Cmd-D or tmux's own split
            // binding). The WHOLE-window size is driven instead from the apprt's
            // split container via `refresh-client -C`
            // (ghostty_surface_tmux_set_client_size); tmux distributes that across
            // the panes. So a multi-pane per-pane resize is intentionally dropped.
            // ROOTSHELL-TMUX (id=viewer-drop-multipane-resize)
            return;
        }
        // The window selected above is still recovered first.
        // ROOTSHELL-TMUX (id=viewer-new-client)
        if (self.input_suspended) return;
        try self.queueUserCommand(cmd);
    }

    /// Parse the exact command emitted by Rootshell when a projected tmux tab
    /// becomes selected. Keeping this private wire recognition avoids another
    /// public ABI while still allowing unfinished recovery to jump windows.
    /// ROOTSHELL-TMUX (id=viewer-active-first-recovery)
    fn parseSelectWindow(cmd: []const u8) ?usize {
        const trimmed = std.mem.trim(u8, cmd, " \r\n");
        var it = std.mem.tokenizeScalar(u8, trimmed, ' ');
        if (!std.mem.eql(u8, it.next() orelse return null, "select-window")) return null;
        if (!std.mem.eql(u8, it.next() orelse return null, "-t")) return null;
        const target = it.next() orelse return null;
        if (it.next() != null or target.len < 2 or target[0] != '@') return null;
        return std.fmt.parseInt(usize, target[1..], 10) catch null;
    }

    const ResizePane = struct {
        pane_id: usize,
        cols: size.CellCountInt,
        rows: size.CellCountInt,
    };

    /// Parse `resize-pane -t %<id> -x <cols> -y <rows>` — the exact format
    /// emitted by `termio.Tmux.resize`. Returns null for any other command.
    /// Byte-level, no allocation.
    fn parseResizePane(cmd: []const u8) ?ResizePane {
        const trimmed = std.mem.trim(u8, cmd, " \r\n");
        if (!std.mem.startsWith(u8, trimmed, "resize-pane ")) return null;
        var it = std.mem.tokenizeScalar(u8, trimmed, ' ');
        _ = it.next() orelse return null; // resize-pane
        var pane_id: ?usize = null;
        var cols: ?size.CellCountInt = null;
        var rows: ?size.CellCountInt = null;
        while (it.next()) |tok| {
            const val = it.next() orelse break;
            if (std.mem.eql(u8, tok, "-t")) {
                if (val.len < 2 or val[0] != '%') return null;
                pane_id = std.fmt.parseInt(usize, val[1..], 10) catch return null;
            } else if (std.mem.eql(u8, tok, "-x")) {
                cols = std.fmt.parseInt(size.CellCountInt, val, 10) catch return null;
            } else if (std.mem.eql(u8, tok, "-y")) {
                rows = std.fmt.parseInt(size.CellCountInt, val, 10) catch return null;
            }
        }
        return .{
            .pane_id = pane_id orelse return null,
            .cols = cols orelse return null,
            .rows = rows orelse return null,
        };
    }

    /// A layout subscription value: `<layout> <visible-layout> <raw-flags>
    /// <minimized panes>`. Applied like `%layout-change` unless that already
    /// delivered it; a change of minimized panes alone re-marks the floats.
    /// ROOTSHELL-TMUX (id=tmux-floating-panes)
    fn subscribedLayoutChanged(
        self: *Viewer,
        actions: *std.ArrayList(Action),
        window_id: usize,
        value: []const u8,
    ) !void {
        var it = std.mem.splitScalar(u8, value, ' ');
        const layout = it.next() orelse return;
        const visible = it.next() orelse return;
        const flags = it.next() orelse "";
        if (layout.len == 0 or visible.len == 0) return;
        // Kept for a window list-windows has yet to report.
        const minimized_changed = try self.setMinimizedPanes(window_id, it.rest());
        const zoomed = std.mem.indexOfScalar(u8, flags, 'Z') != null;
        const window: *Window = for (self.windows.items) |*w| {
            if (w.id == window_id) break w;
        } else return;
        if (window.layout_hash != layoutHash(layout, visible, zoomed)) {
            return self.layoutChanged(actions, window_id, layout, visible, flags);
        }
        if (!minimized_changed) return;
        var win_arena = self.windows_arena.promote(self.alloc);
        defer self.windows_arena = win_arena.state;
        try self.applyFloatState(win_arena.allocator(), window, visible);
        var arena = self.action_arena.promote(self.alloc);
        defer self.action_arena = arena.state;
        try actions.append(arena.allocator(), .{ .windows = self.windows.items });
    }

    /// Stores a window's minimized panes; false when unchanged.
    fn setMinimizedPanes(self: *Viewer, window_id: usize, value: []const u8) Allocator.Error!bool {
        if (self.minimized_panes.get(window_id)) |existing| {
            if (std.mem.eql(u8, existing, value)) return false;
        } else if (value.len == 0) return false;
        const dup = try self.alloc.dupe(u8, value);
        errdefer self.alloc.free(dup);
        const gop = try self.minimized_panes.getOrPut(self.alloc, window_id);
        if (gop.found_existing) self.alloc.free(gop.value_ptr.*);
        gop.value_ptr.* = dup;
        return true;
    }

    fn isMinimized(self: *const Viewer, window_id: usize, pane_id: usize) bool {
        const list = self.minimized_panes.get(window_id) orelse return false;
        var it = std.mem.tokenizeScalar(u8, list, ' ');
        while (it.next()) |tok| {
            if (tok.len < 2 or tok[0] != '%') continue;
            const id = std.fmt.parseInt(usize, tok[1..], 10) catch continue;
            if (id == pane_id) return true;
        }
        return false;
    }

    fn layoutHash(layout: []const u8, visible: []const u8, zoomed: bool) u64 {
        var hasher: std.hash.Wyhash = .init(0);
        hasher.update(layout);
        hasher.update(" ");
        hasher.update(visible);
        hasher.update(if (zoomed) "Z" else "-");
        return hasher.final();
    }

    /// Whether the server sends JSON layouts (tmux 3.8+), which floating
    /// panes need and the layout subscription serves.
    fn anyJsonLayout(windows: []const Window) bool {
        for (windows) |w| if (w.layout.format == 2) return true;
        return false;
    }

    /// Marks a JSON-layout window's floating panes: those minimized, and
    /// while zoomed, those kept above the zoom (`new-pane -A`). The zoomed
    /// pane comes from the visible layout too (its tiled root): the active
    /// pane may be one of those floats. ROOTSHELL-TMUX (id=tmux-floating-panes)
    fn applyFloatState(
        self: *const Viewer,
        win_alloc: Allocator,
        window: *Window,
        visible_str: []const u8,
    ) Allocator.Error!void {
        window.zoomed_pane_id = null;
        if (window.layout.format != 2) return;
        var arena: ArenaAllocator = .init(self.alloc);
        defer arena.deinit();
        const visible: ?Layout = if (window.zoomed)
            Layout.parseServer(arena.allocator(), visible_str) catch null
        else
            null;
        if (visible) |v| window.zoomed_pane_id = switch (v.content) {
            .pane => |id| id,
            else => null,
        };
        if (window.layout.floating.len == 0) return;
        const floats = try win_alloc.dupe(Layout.Floating, window.layout.floating);
        for (floats) |*f| {
            f.above_zoom = false;
            // Above the zoom it moves and resizes in a cell of its own, which
            // tmux copies back on unzoom.
            if (visible) |v| for (v.floating) |shown| {
                if (shown.pane != f.pane) continue;
                f.above_zoom = true;
                f.x = shown.x;
                f.y = shown.y;
                f.width = shown.width;
                f.height = shown.height;
                f.z = shown.z;
            };
            f.minimized = self.isMinimized(window.id, f.pane);
        }
        if (visible != null) std.mem.sort(Layout.Floating, floats, {}, Layout.Floating.backToFront);
        window.layout.floating = floats;
    }

    /// Whether `pane_id` is the sole pane in its window (its window's layout
    /// root is a single leaf). Returns false when the pane's window is unknown
    /// — be conservative and forward the `resize-pane` rather than resizing the
    /// whole client.
    fn windowIsSinglePane(self: *const Viewer, pane_id: usize) bool {
        // The sole TILED pane fills the window even with panes floating
        // over it; a floating pane never does. ROOTSHELL-TMUX
        // (id=tmux-floating-panes)
        for (self.windows.items) |w| switch (w.layout.content) {
            .pane => |id| if (id == pane_id) return true,
            else => {},
        };
        return false;
    }

    fn layoutContainsPane(layout: Layout, pane_id: usize) bool {
        return layout.containsPane(pane_id);
    }

    /// Helper to return a single action. The input action may use the arena
    /// for allocated memory; this will not touch the arena.
    fn singleAction(self: *Viewer, action: Action) []const Action {
        // Make our single action slice.
        self.action_single[0] = action;
        return &self.action_single;
    }

    fn defunct(self: *Viewer) []const Action {
        // Record a generic defunct reason if a more specific error wasn't
        // already set on the way here. ROOTSHELL-TMUX (id=control-error-code)
        if (self.last_error == .none) self.last_error = .defunct;
        self.state = .defunct;
        return self.singleAction(.exit);
    }
};

const State = enum {
    /// We start in this state just after receiving the initial
    /// DCS 1000p opening sequence. We need two things before we can
    /// proceed: (1) the initial %begin/%end block for the attach
    /// command, and (2) a %session-changed notification for the
    /// session ID. tmux currently sends the block first, but we
    /// handle either order for robustness.
    startup,

    /// We entered this state on a control-mode RESUME: the iOS app
    /// relaunched and tssh reattached a still-live `tmux -CC` pty, so
    /// there is no fresh `ESC P 1000 p` handshake to wait for — the
    /// reattached stream resumes mid-protocol and may carry buffered
    /// output and in-flight `%begin/%end` blocks from before the
    /// relaunch. We drop everything until a `display-message` probe
    /// echoes our `resync_marker` back (proving the stream is clean
    /// from here), then transition to `command_queue` and rebuild the
    /// full topology with list-windows. See `nextResync`. ROOTSHELL-TMUX
    /// (id=viewer-state-resync)
    resync,

    /// Tmux has closed the control mode connection
    defunct,

    /// We're sitting on the command queue waiting for command output
    /// in the order provided in the `command_queue` field. This field
    /// isn't part of the state because it can be queued at any state.
    ///
    /// Precondition: if self.command_queue.len > 0, then the first
    /// command in the queue has already been sent to tmux (via a
    /// `command` Action). The next output is assumed to be the result
    /// of this command.
    ///
    /// To satisfy the above, any transitions INTO this state should
    /// send a command Action for the first command in the queue.
    command_queue,
};

const Command = union(enum) {
    /// List all windows so we can sync our window state.
    list_windows,

    /// Repair an interrupted capture with four captures + matching state in one
    /// synchronous tmux command group. Each command has its own guard block.
    pane_snapshot: usize,

    /// Capture history for the given pane ID.
    pane_history: CapturePane,

    /// Capture visible area for the given pane ID.
    pane_visible: CapturePane,

    /// Capture the pane terminal state as best we can. The pane ID(s)
    /// are part of the output so we can map it back to our panes. The
    /// payload is the session id: pane_state is targeted via
    /// `list-panes -s -t $<id>` so the state for EVERY window's panes is
    /// returned, not just the current window's. Without session scope,
    /// panes in non-active windows never get switched back to their real
    /// screen and stay stranded blank on the alternate screen.
    /// ROOTSHELL-TMUX
    pane_state: usize,

    /// Window-scoped pane state used by incremental discard recovery. This is
    /// what lets one selected window become interactive while other windows
    /// remain safely uninitialized in the background.
    /// ROOTSHELL-TMUX (id=viewer-active-first-recovery)
    window_pane_state: usize,

    /// Get the tmux server version.
    tmux_version,

    /// Enable control-mode pause-after flow control WITHOUT asserting a client
    /// size (`refresh-client -f pause-after=<n>`, no `-C`). Sent as the first
    /// startup command so tmux pauses a lagging pane instead of killing the
    /// client at CONTROL_MAXIMUM_AGE, while leaving the control client SIZELESS.
    /// A sizeless control client is ignored for window sizing, so tmux keeps
    /// each window at the size it was left at on the previous detach rather than
    /// reflowing every app to our (possibly stale/narrow) gateway grid on
    /// attach. The app's first layout pass then sets the real viewport via a
    /// normal `client_size`, giving one deliberate resize like a regular
    /// `tmux attach` instead of a lossy shrink-then-grow. ROOTSHELL-TMUX
    /// (id=viewer-startup-pause-only)
    enable_pause,

    /// Subscribe to each window's active-pane title via `refresh-client -B`.
    /// tmux then emits `%subscription-changed` whenever a window's
    /// `#{pane_title}` (`#T`) changes, which the viewer maps onto the tab
    /// title. The subscription is client-scoped and persists across session
    /// changes, so it is issued once during startup. See
    /// `title_subscription_name`.
    subscribe_titles,

    /// Subscribe to each window's layout, visible layout and flags. Only for
    /// servers that send JSON layouts. See `layout_subscription_name`.
    /// ROOTSHELL-TMUX (id=tmux-floating-panes)
    subscribe_layouts,

    /// Query the current mode of a specific pane via display-message.
    /// Used to determine whether a pane is in copy-mode, view-mode, etc.
    pane_mode_query: usize,

    /// Set the control client size. tmux uses this (along with other
    /// attached clients) to determine window dimensions. When
    /// `enable_pause` is set, the pause-after flow control flag is
    /// also sent in the same refresh-client command.
    client_size: struct {
        cols: size.CellCountInt,
        rows: size.CellCountInt,
        enable_pause: bool = false,
    },

    /// Resume a paused pane. Sent as `refresh-client -A '%<id>:continue'`.
    continue_pane: usize,

    /// Report one of this pane's colors to tmux via
    /// `refresh-client -r "%<id>:<OSC report>"`. tmux stores it in
    /// `wp->control_fg`/`wp->control_bg` and uses it to answer an app's
    /// `OSC 10`/`OSC 11` color queries (`window_pane_get_fg_control_client` /
    /// `window_pane_get_bg_control_client`). Without this, tmux has no client
    /// color, `input_osc_colour_reply` returns nothing for the query, and the
    /// app (e.g. opencode) blocks forever waiting for a background-color reply.
    /// This mirrors iTerm2's per-pane `refresh-client -r` color reporting.
    ///
    /// Foreground (`code = 10`) and background (`code = 11`) MUST be sent as two
    /// SEPARATE commands: tmux's `cmd_refresh_report` calls `tty_keys_colours`
    /// once and it parses exactly one OSC sequence, so a combined buffer would
    /// only register the first color (iTerm2 sends two reports for the same
    /// reason).
    pane_color_report: struct {
        pane_id: usize,
        /// OSC code: 10 (foreground) or 11 (background).
        code: u8,
        color: color.RGB,
    },

    /// User command. This is a command provided by the user. Since
    /// this is user provided, we can't be sure what it is.
    user: []const u8,

    /// App-issued query: like `user`, but the block response (or `%error`
    /// body) is delivered back to the app as a `command_response` action,
    /// correlated by the app-provided tag. Used by the session dashboard
    /// (`list-sessions`, `list-windows -t`, `new-session -P`, ...).
    /// ROOTSHELL-TMUX (id=viewer-user-query)
    user_query: struct {
        /// gpa-owned, freed in deinit. Includes the trailing newline.
        cmd: []const u8,
        /// Opaque app-side correlation tag, echoed back verbatim.
        tag: u32,
    },

    const CapturePane = struct {
        id: usize,
        screen_key: ScreenSet.Key,
    };

    pub fn deinit(self: Command, alloc: Allocator) void {
        return switch (self) {
            .list_windows,
            .pane_snapshot,
            .pane_history,
            .pane_visible,
            .pane_state,
            .window_pane_state,
            .tmux_version,
            .enable_pause,
            .subscribe_titles,
            .subscribe_layouts,
            .pane_mode_query,
            .client_size,
            .continue_pane,
            .pane_color_report,
            => {},
            .user => |v| alloc.free(v),
            .user_query => |v| alloc.free(v.cmd),
        };
    }

    /// Format the command into the command that should be executed
    /// by tmux. Trailing newlines are appended so this can be sent as-is
    /// to tmux.
    pub fn formatCommand(
        self: Command,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        switch (self) {
            .pane_snapshot => |id| {
                // One complete line prevents network fragmentation from letting
                // tmux service pane output between the synchronous captures.
                for ([_]Command{
                    .{ .pane_history = .{ .id = id, .screen_key = .primary } },
                    .{ .pane_visible = .{ .id = id, .screen_key = .primary } },
                    .{ .pane_history = .{ .id = id, .screen_key = .alternate } },
                    .{ .pane_visible = .{ .id = id, .screen_key = .alternate } },
                }) |cmd| {
                    var buf: [256]u8 = undefined;
                    var part: std.Io.Writer = .fixed(&buf);
                    try cmd.formatCommand(&part);
                    const bytes = part.buffered();
                    try writer.writeAll(bytes[0 .. bytes.len - 1]);
                    try writer.writeAll(" ; ");
                }
                try writer.print("display-message -p -t %{d} '#{{pane_width}} #{{pane_height}} {s}'\n", .{ id, comptime Format.list_panes.comptimeFormat() });
            },
            .list_windows => try writer.writeAll(std.fmt.comptimePrint(
                "list-windows -F '{s}'\n",
                .{comptime Format.list_windows.comptimeFormat()},
            )),

            .pane_history => |cap| try writer.print(
                // -p = output to stdout instead of buffer
                // -e = output escape sequences for SGR
                // -J = join wrapped lines (id=capture-join-wrapped). This is the
                //   only flag that omits the `\n` between a soft-wrapped row and
                //   its continuation (tmux cmd-capture-pane.c: a newline is emitted
                //   iff the row is NOT GRID_LINE_WRAPPED). Feeding that joined,
                //   newline-free run into the pane terminal lets it re-wrap at the
                //   current width, so reattached scrollback reflows on a later
                //   resize — matching how a native `tmux attach` behaves. The
                //   tradeoff: `-J` implies `-T`, which makes tmux serialize each
                //   line only to its last glyph (`cellused`, not `cellsize`), so a
                //   background an app painted past that point with `\x1b[K` is
                //   dropped (slightly ragged colored rectangles in reattached
                //   scrollback, e.g. Claude Code diffs). The alternative, `-N`,
                //   keeps the full per-cell background but emits a hard `\n` after
                //   every row, hard-breaking soft-wrapped lines so they can never
                //   reflow. Reflow correctness wins (iTerm2 makes the same choice);
                //   recovering both would need a dual -N/-J capture + merge.
                // -a = capture alternate screen (only valid for alternate)
                // -q = quiet, don't error if alternate screen doesn't exist
                // -S -N = start at most N lines above the visible top (tmux
                //   clamps to available history). Bounded so a huge-history
                //   pane can't produce a multi-MB reply in one block (see
                //   PANE_HISTORY_MAX_LINES, id=pane-history-max-lines).
                // -E -1 = end at the last line of history (1 before the
                //   visible area is -1).
                // -t %{d} = target a specific pane ID
                "capture-pane -p -e -J {s}-q -S -{d} -E -1 -t %{d}\n",
                .{
                    if (cap.screen_key == .alternate) "-a " else "",
                    PANE_HISTORY_MAX_LINES,
                    cap.id,
                },
            ),

            .pane_visible => |cap| try writer.print(
                // See pane_history for the flags. (no -S/-E = visible area only)
                "capture-pane -p -e -J {s}-q -t %{d}\n",
                .{
                    if (cap.screen_key == .alternate) "-a " else "",
                    cap.id,
                },
            ),

            // ROOTSHELL-TMUX: `-s -t $<session>` lists panes for the WHOLE
            // session (every window), not just the current window. Without
            // `-s`, tmux returns only the current window's panes, so panes in
            // other windows never receive their pane_state and stay stranded
            // on the blank alternate screen (no scrollback). Mirrors iTerm2's
            // `list-panes -s -t $<sessionId>` (TmuxController.m).
            .pane_state => |session_id| try writer.print(
                "list-panes -s -t ${d} -F '{s}'\n",
                .{ session_id, comptime Format.list_panes.comptimeFormat() },
            ),

            .window_pane_state => |window_id| try writer.print(
                "list-panes -t @{d} -F '{s}'\n",
                .{ window_id, comptime Format.list_panes.comptimeFormat() },
            ),

            .tmux_version => try writer.writeAll(std.fmt.comptimePrint(
                "display-message -p '{s}'\n",
                .{comptime Format.tmux_version.comptimeFormat()},
            )),

            // Enable pause-after flow control without setting a size: no `-C`,
            // so the control client stays sizeless and tmux preserves each
            // window's pre-detach size on attach. ROOTSHELL-TMUX
            // (id=viewer-startup-pause-only)
            .enable_pause => try writer.print(
                "refresh-client -f {s}\n",
                .{CLIENT_FLAGS},
            ),

            // Subscribe to every window's display title. `@*` = all windows;
            // the format is evaluated in each window's context. Single-quoted
            // so tmux stores the literal format (expanded per tick), not at
            // parse time.
            //
            // The format resolves the title precedence server-side:
            // `automatic-rename` is a flag option (expands 1/0 in formats),
            // so a window with an automatic name shows its active pane's
            // title (`#T`, rich), while a MANUALLY renamed window (any
            // client's rename-window flips automatic-rename off) shows the
            // chosen window name (`#W`). Without the conditional,
            // rename-window was invisible: `#T` always won and shells rewrite
            // it constantly. tmux re-evaluates the subscription whenever
            // either input changes, so renames and pane-title updates both
            // stream in live. ROOTSHELL-TMUX (id=viewer-title-subscription-rename)
            //
            // `#T` is never EMPTY, so the `resolveWindowTitle` fallback can't
            // catch an untitled pane: window_pane_create seeds every pane's
            // title with gethostname(), and a plain shell under tmux never
            // overwrites it (the macOS /etc/{bash,zsh}rc title hooks are gated
            // on an xterm*-class TERM, and TERM is screen-256color in tmux). A
            // fresh window therefore reported the tmux SERVER's host name as
            // its tab title instead of the running command. Detect that default
            // and fall through to `#W`, which under automatic-rename is
            // `#{pane_current_command}`. We match `#{host_short}` and
            // `#{host_short}.*` rather than plain `#{host}` because macOS
            // flips its host name between `Name.local` and `Name.localdomain`
            // as the network changes, and a pane created under the old suffix
            // would no longer compare equal to the current `#{host}`.
            // ROOTSHELL-TMUX (id=viewer-title-subscription-host-default)
            .subscribe_titles => try writer.writeAll(
                "refresh-client -B '" ++ control.title_subscription_name ++
                    ":@*:#{?automatic-rename," ++
                    "#{?#{||:#{==:#{pane_title},#{host_short}}," ++
                    "#{m:#{host_short}.*,#{pane_title}}}," ++
                    "#{window_name},#{pane_title}}," ++
                    "#{window_name}}'\n",
            ),

            .subscribe_layouts => try writer.writeAll(
                "refresh-client -B '" ++ control.layout_subscription_name ++
                    ":@*:#{window_layout} #{window_visible_layout} #{window_raw_flags} " ++
                    "#{P:#{?" ++ control.minimized_option ++ ",#{pane_id} ,}}'\n",
            ),

            .pane_mode_query => |pane_id| try writer.print(
                "display-message -p -t %{d} '{s}'\n",
                .{ pane_id, comptime Format.pane_mode.comptimeFormat() },
            ),

            .client_size => |cs| {
                try writer.print("refresh-client -C {d}x{d}", .{ cs.cols, cs.rows });
                if (cs.enable_pause) {
                    // pause-after (SECONDS) enables control-mode pause so tmux
                    // pauses a lagging pane instead of killing the client at
                    // CONTROL_MAXIMUM_AGE.
                    //
                    // Do NOT add `wait-exit` here. It makes the `tmux -CC` client
                    // BLOCK reading stdin after it prints `%exit` (client.c) until
                    // it receives an empty line. The app's gateway-detach path does
                    // not drain that handshake, so wait-exit leaves the gateway's
                    // `tmux -CC` stuck after an ESC detach (gateway never returns to
                    // its shell). ROOTSHELL-TMUX (id=client-flags)
                    try writer.print(" -f {s}", .{CLIENT_FLAGS});
                }
                try writer.writeAll("\n");
            },

            .continue_pane => |pane_id| try writer.print(
                "refresh-client -A '%{d}:continue'\n",
                .{pane_id},
            ),

            .pane_color_report => |r| {
                // Hand tmux one color (OSC 10 fg or OSC 11 bg) so it can answer
                // the pane app's color query. The control bytes are written as
                // the ASCII-escaped octal `\033` (NOT a raw 0x1B) and the ST's
                // trailing backslash as `\\`: tmux's command lexer
                // (`yylex_token_escape`) unescapes `\033`->ESC and `\\`->`\`
                // inside the double-quoted argument, then `cmd_refresh_report`
                // feeds the resulting raw OSC reply to `tty_keys_colours`.
                // Because the bytes on the wire carry no 0x1B, the app-side
                // gateway report stripper (which drops any raw escape on the
                // command channel) leaves this command intact. The doubled-hex
                // (`{x:0>2}` twice per channel) matches tmux's own
                // `input_osc_colour_reply` 16-bit `rgb:RRRR/GGGG/BBBB` format.
                try writer.print(
                    "refresh-client -r \"%{d}:" ++
                        "\\033]{d};rgb:{x:0>2}{x:0>2}/{x:0>2}{x:0>2}/{x:0>2}{x:0>2}\\033\\\\\"\n",
                    .{
                        r.pane_id,
                        r.code,
                        r.color.r,
                        r.color.r,
                        r.color.g,
                        r.color.g,
                        r.color.b,
                        r.color.b,
                    },
                );
            },

            .user => |v| try writer.writeAll(v),

            .user_query => |v| try writer.writeAll(v.cmd),
        }
    }
};

/// Format strings used for commands in our viewer.
const Format = struct {
    /// The variables included in this format, in order.
    vars: []const output.Variable,

    /// The delimiter to use between variables. This must be a character
    /// guaranteed to not appear in any of the variable outputs.
    delim: u8,

    const list_panes: Format = .{
        .delim = ';',
        .vars = &.{
            .pane_id,
            // Cursor position & appearance
            .cursor_x,
            .cursor_y,
            .cursor_flag,
            .cursor_shape,
            .cursor_blinking,
            // Alternate screen
            .alternate_on,
            .alternate_saved_x,
            .alternate_saved_y,
            // Terminal modes
            .insert_flag,
            .wrap_flag,
            .keypad_flag,
            .keypad_cursor_flag,
            .origin_flag,
            // Mouse modes
            //
            // tmux variable names differ from Ghostty's xterm mode names:
            //   mouse_standard_flag -> mouse_event_normal (DECSET 1000)
            //   mouse_button_flag   -> mouse_event_button (DECSET 1002)
            //   mouse_all_flag      -> mouse_event_any    (DECSET 1003)
            //   mouse_any_flag      -> any of the above modes is active
            .mouse_all_flag,
            .mouse_any_flag,
            .mouse_button_flag,
            .mouse_standard_flag,
            .mouse_utf8_flag,
            .mouse_sgr_flag,
            // Focus reporting (mode 1004) is derived from pane_private_modes.
            // Must not be the last field: a trailing string consumes rest().
            .pane_private_modes,
            // bracketed_paste is requested for format-shape stability but its
            // value is deliberately IGNORED in receivedPaneState: tmux exposes
            // no such variable (`#{bracketed_paste}` expands to empty on every
            // tmux through 3.6), so applying it would clobber the pane's own
            // live DECSET-2004 tracking. See id=tmux-pane-bracketed-paste.
            .bracketed_paste,
            // Scroll region
            .scroll_region_upper,
            .scroll_region_lower,
            // Tab stops
            .pane_tabs,
        },
    };

    const list_windows: Format = .{
        .delim = ' ',
        .vars = &.{
            .session_id,
            .window_id,
            .window_active,
            .window_index,
            .window_zoomed_flag,
            .pane_id,
            .window_width,
            .window_height,
            .window_layout,
            .window_visible_layout,
            .window_name,
        },
    };

    const tmux_version: Format = .{
        .delim = ' ',
        .vars = &.{ .version, .pid, .start_time },
    };

    const pane_mode: Format = .{
        .delim = ' ',
        .vars = &.{.pane_mode},
    };

    /// The format string, available at comptime.
    pub fn comptimeFormat(comptime self: Format) []const u8 {
        return output.comptimeFormat(self.vars, self.delim);
    }

    /// The struct that can contain the parsed output.
    pub fn Struct(comptime self: Format) type {
        return output.FormatStruct(self.vars);
    }
};

const TestStep = struct {
    input: Viewer.Input,
    contains_tags: []const std.meta.Tag(Viewer.Action) = &.{},
    contains_command: []const u8 = "",
    check: ?*const fn (viewer: *Viewer, []const Viewer.Action) anyerror!void = null,
    check_command: ?*const fn (viewer: *Viewer, []const u8) anyerror!void = null,

    fn run(self: TestStep, viewer: *Viewer) !void {
        const actions = viewer.next(self.input);
        defer {
            for (actions) |action| {
                if (action == .windows) {
                    var it = viewer.panes.iterator();
                    while (it.next()) |kv| kv.value_ptr.*.clearPendingAttach();
                }
            }
        }

        // Common mistake, forgetting the newline on a command.
        for (actions) |action| {
            if (action == .command) {
                try testing.expect(std.mem.endsWith(u8, action.command, "\n"));
            }
        }

        for (self.contains_tags) |tag| {
            var found = false;
            for (actions) |action| {
                if (action == tag) {
                    found = true;
                    break;
                }
            }
            try testing.expect(found);
        }

        if (self.contains_command.len > 0) {
            var found = false;
            for (actions) |action| {
                if (action == .command and
                    std.mem.startsWith(u8, action.command, self.contains_command))
                {
                    found = true;
                    break;
                }
            }
            try testing.expect(found);
        }

        if (self.check) |check_fn| {
            try check_fn(viewer, actions);
        }

        if (self.check_command) |check_fn| {
            var found = false;
            for (actions) |action| {
                if (action == .command) {
                    found = true;
                    try check_fn(viewer, action.command);
                }
            }
            try testing.expect(found);
        }
    }
};

fn testBlock(content: []const u8, flags: usize) control.Block {
    return .{
        .content = content,
        .info = .{
            .time = 0,
            .command_id = 0,
            .flags = flags,
        },
    };
}

fn blockEnd(content: []const u8) control.Notification {
    return .{ .block_end = testBlock(content, 1) };
}

fn blockErr(content: []const u8) control.Notification {
    return .{ .block_err = testBlock(content, 1) };
}

fn serverBlockEnd(content: []const u8) control.Notification {
    return .{ .block_end = testBlock(content, 0) };
}

fn delimitedFieldNonEmpty(line: []const u8, delim: u8, index: usize) bool {
    var it = std.mem.splitScalar(u8, line, delim);
    var i: usize = 0;
    while (it.next()) |field| : (i += 1) {
        if (i == index) return field.len > 0;
    }
    return false;
}

fn formatFieldIndex(comptime format: Format, comptime variable: output.Variable) usize {
    inline for (format.vars, 0..) |field, i| {
        if (field == variable) return i;
    }
    @compileError("format does not contain requested variable");
}

fn parseLeadingVersionNumber(s: []const u8, start: *usize) ?u32 {
    var i = start.*;
    if (i >= s.len or !std.ascii.isDigit(s[i])) return null;

    var value: u32 = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
        const digit: u32 = @intCast(s[i] - '0');
        value = std.math.mul(u32, value, 10) catch return null;
        value = std.math.add(u32, value, digit) catch return null;
    }
    start.* = i;
    return value;
}

fn tmuxVersionAtLeast(version: []const u8, min_major: u32, min_minor: u32) bool {
    const trimmed = std.mem.trim(u8, version, " \t\r\n");
    var i = std.mem.indexOfAny(u8, trimmed, "0123456789") orelse return false;
    const major = parseLeadingVersionNumber(trimmed, &i) orelse return false;

    var minor: u32 = 0;
    if (i < trimmed.len and trimmed[i] == '.') {
        i += 1;
        minor = parseLeadingVersionNumber(trimmed, &i) orelse 0;
    }

    if (major != min_major) return major > min_major;
    return minor >= min_minor;
}

test "client_size command formats refresh-client" {
    const cmd: Command = .{ .client_size = .{ .cols = 120, .rows = 36 } };
    var builder: std.Io.Writer.Allocating = .init(testing.allocator);
    defer builder.deinit();
    try cmd.formatCommand(&builder.writer);
    const result = builder.writer.buffered();
    try testing.expectEqualStrings("refresh-client -C 120x36\n", result);
}

test "client_size with enable_pause formats pause-after flag" {
    const cmd: Command = .{ .client_size = .{ .cols = 80, .rows = 24, .enable_pause = true } };
    var builder: std.Io.Writer.Allocating = .init(testing.allocator);
    defer builder.deinit();
    try cmd.formatCommand(&builder.writer);
    const result = builder.writer.buffered();
    try testing.expectEqualStrings("refresh-client -C 80x24 -f pause-after=200,new-layouts\n", result);
}

test "continue_pane command formats refresh-client -A" {
    const cmd: Command = .{ .continue_pane = 42 };
    var builder: std.Io.Writer.Allocating = .init(testing.allocator);
    defer builder.deinit();
    try cmd.formatCommand(&builder.writer);
    const result = builder.writer.buffered();
    try testing.expectEqualStrings("refresh-client -A '%42:continue'\n", result);
}

test "subscribe_titles command formats refresh-client -B" {
    const cmd: Command = .subscribe_titles;
    var builder: std.Io.Writer.Allocating = .init(testing.allocator);
    defer builder.deinit();
    try cmd.formatCommand(&builder.writer);
    const result = builder.writer.buffered();
    try testing.expectEqualStrings(
        "refresh-client -B 'ghostty_title:@*:#{?automatic-rename," ++
            "#{?#{||:#{==:#{pane_title},#{host_short}}," ++
            "#{m:#{host_short}.*,#{pane_title}}}," ++
            "#{window_name},#{pane_title}}," ++
            "#{window_name}}'\n",
        result,
    );
}

test "capture-pane always uses -J (reflow) and never -N" {
    // -J joins soft-wrapped rows (no `\n` between a wrapped row and its
    // continuation), so reattached scrollback re-wraps at the current width and
    // reflows on resize. -N would keep the full per-cell trailing background but
    // hard-break every row, killing reflow. Reflow wins (see formatCommand), so
    // both pane_history and pane_visible must always emit -J and never -N.
    inline for (&[_][]const u8{ "pane_history", "pane_visible" }) |field| {
        inline for (&[_]ScreenSet.Key{ .primary, .alternate }) |screen_key| {
            const cmd: Command = @unionInit(Command, field, .{
                .id = 7,
                .screen_key = screen_key,
            });
            var builder: std.Io.Writer.Allocating = .init(testing.allocator);
            defer builder.deinit();
            try cmd.formatCommand(&builder.writer);
            const result = builder.writer.buffered();
            try testing.expect(std.mem.containsAtLeast(u8, result, 1, "-J "));
            try testing.expect(!std.mem.containsAtLeast(u8, result, 1, "-N"));
        }
    }
}

test "pane_history bounds the replay depth (-S -N, never -S - )" {
    // ROOTSHELL-TMUX (id=pane-history-max-lines): an unbounded `-S -` makes
    // the attach replay proportional to the pane's entire history; a
    // huge-history pane then answers with a multi-MB block whose burst can
    // stall the transport. The start line must be the bounded constant.
    inline for (&[_]ScreenSet.Key{ .primary, .alternate }) |screen_key| {
        const cmd: Command = .{ .pane_history = .{
            .id = 7,
            .screen_key = screen_key,
        } };
        var builder: std.Io.Writer.Allocating = .init(testing.allocator);
        defer builder.deinit();
        try cmd.formatCommand(&builder.writer);
        const result = builder.writer.buffered();
        try testing.expect(std.mem.containsAtLeast(u8, result, 1, "-S -10000 "));
        try testing.expect(!std.mem.containsAtLeast(u8, result, 1, "-S - "));
    }
}

test "pane_state formats session-scoped list-panes" {
    // ROOTSHELL-TMUX: pane_state MUST be `-s -t $<session>` so tmux returns
    // panes for EVERY window in the session, not just the current window.
    // Without session scope, panes in non-active windows never get switched
    // back to their real screen on attach and stay stranded blank on the
    // alternate screen (the multi-window scrollback-restore bug).
    const cmd: Command = .{ .pane_state = 3 };
    var builder: std.Io.Writer.Allocating = .init(testing.allocator);
    defer builder.deinit();
    try cmd.formatCommand(&builder.writer);
    const result = builder.writer.buffered();
    try testing.expect(std.mem.startsWith(u8, result, "list-panes -s -t $3 -F '"));
    try testing.expect(std.mem.endsWith(u8, result, "'\n"));
}

test "window_pane_state formats window-scoped list-panes" {
    const cmd: Command = .{ .window_pane_state = 7 };
    var builder: std.Io.Writer.Allocating = .init(testing.allocator);
    defer builder.deinit();
    try cmd.formatCommand(&builder.writer);
    const result = builder.writer.buffered();
    try testing.expect(std.mem.startsWith(u8, result, "list-panes -t @7 -F '"));
    try testing.expect(std.mem.endsWith(u8, result, "'\n"));
}

test "window recovery state only releases panes enrolled in recovery" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupTwoWindows(&viewer);

    const pane0 = viewer.panes.get(0).?;
    const pane1 = viewer.panes.get(1).?;
    pane0.recovery_pending = false;
    pane1.recovery_pending = true;
    try viewer.recovery_jobs.append(testing.allocator, .{
        .window_id = 1,
        .pane_id = 1,
        .completed = 4,
    });

    // %0 is in @0, but represents a pane added after @0's scoped state was
    // sent. Merely sharing the window must not let that older completion
    // initialize it. %1 is in @1, explicitly enrolled, and capture-complete,
    // so it matches.
    try testing.expect(!viewer.paneIncludedInStateCompletion(0, pane0, 0));
    try testing.expect(viewer.paneIncludedInStateCompletion(1, pane1, 1));
    try testing.expect(!viewer.paneIncludedInStateCompletion(1, pane1, 0));
}

test "pane_color_report formats refresh-client -r with escaped OSC 11 (bg)" {
    const cmd: Command = .{ .pane_color_report = .{
        .pane_id = 2,
        .code = 11,
        .color = .{ .r = 0x00, .g = 0x10, .b = 0x20 },
    } };
    var builder: std.Io.Writer.Allocating = .init(testing.allocator);
    defer builder.deinit();
    try cmd.formatCommand(&builder.writer);
    const result = builder.writer.buffered();
    // On the wire the control bytes are the literal ASCII octal escape `\033`
    // and the ST's trailing backslash is doubled (`\\`); tmux's command lexer
    // unescapes both inside the double-quoted argument before handing the raw
    // OSC reply to `cmd_refresh_report`/`tty_keys_colours`.
    try testing.expectEqualStrings(
        "refresh-client -r \"%2:\\033]11;rgb:0000/1010/2020\\033\\\\\"\n",
        result,
    );
}

test "pane_color_report formats OSC 10 (fg)" {
    const cmd: Command = .{ .pane_color_report = .{
        .pane_id = 5,
        .code = 10,
        .color = .{ .r = 0xc0, .g = 0xc1, .b = 0xc2 },
    } };
    var builder: std.Io.Writer.Allocating = .init(testing.allocator);
    defer builder.deinit();
    try cmd.formatCommand(&builder.writer);
    const result = builder.writer.buffered();
    try testing.expectEqualStrings(
        "refresh-client -r \"%5:\\033]10;rgb:c0c0/c1c1/c2c2\\033\\\\\"\n",
        result,
    );
}

test "tmuxAnswersResponse drops tmux-handled replies, forwards the rest" {
    // Dropped: tmux answers these itself, so a second reply would corrupt input.
    try testing.expect(Viewer.tmuxAnswersResponse("3.6", "\x1bP0$r\x1b\\")); // DECRQSS failure
    try testing.expect(Viewer.tmuxAnswersResponse("3.6", "\x1b[4;1R")); // DSR cursor position
    try testing.expect(Viewer.tmuxAnswersResponse("3.6", "\x1b[0n")); // DSR operating status
    try testing.expect(Viewer.tmuxAnswersResponse("3.6", "\x1bP>|tmux 3.6\x1b\\")); // XTVERSION
    try testing.expect(Viewer.tmuxAnswersResponse("3.6", "\x1b[?2004;1$y")); // DECRQM bracketed paste
    try testing.expect(Viewer.tmuxAnswersResponse("3.6", "\x1b[?12;1$y")); // DECRQM cursor blink
    try testing.expect(Viewer.tmuxAnswersResponse("3.6", "\x1b[?62;22c")); // primary DA
    try testing.expect(Viewer.tmuxAnswersResponse("3.6", "\x1b[>1;95;0c")); // secondary DA
    try testing.expect(Viewer.tmuxAnswersResponse("3.6", "\x1b[8;24;80t")); // XTWINOPS text-area (chars)
    try testing.expect(Viewer.tmuxAnswersResponse("3.6", "\x1b[6;18;9t")); // XTWINOPS cell size (px)
    try testing.expect(Viewer.tmuxAnswersResponse("3.6", "\x1b[4;432;720t")); // XTWINOPS text-area (px)

    // Forwarded: tmux ignores these for a -CC client, so we must deliver them.
    try testing.expect(!Viewer.tmuxAnswersResponse("3.6", "\x1b[?2026;2$y")); // DECRQM synchronized output
    try testing.expect(!Viewer.tmuxAnswersResponse("3.6", "\x1b[?0u")); // kitty keyboard
    try testing.expect(!Viewer.tmuxAnswersResponse("3.6", "\x1b]4;1;rgb:0000/0000/0000\x1b\\")); // OSC 4
    try testing.expect(!Viewer.tmuxAnswersResponse("3.6", "\x1b]12;rgb:ffff/ffff/ffff\x07")); // OSC 12
}

test "formatSendKeys hex-encodes bytes targeting the pane" {
    const cmd = try Viewer.formatSendKeys(testing.allocator, 5, "\x1b[?0u");
    defer testing.allocator.free(cmd);
    try testing.expectEqualStrings("send-keys -H -t %5 1B 5B 3F 30 75\n", cmd);
}

test "pane DCS terminates and doesn't swallow the rest of the stream" {
    // Regression: opencode (and other apps that detect $TMUX) emit
    // `ESC P tmux; ...` passthrough DCS in %output. The fork's parse table keeps
    // the parser in dcs_passthrough on ESC/C1 (so the gateway control-mode DCS
    // isn't cut short), so without the pane handler's own ST detection the DCS
    // would eat the following `1049h` and the entire UI -> blank pane.
    const dcs_prefixes = [_][]const u8{
        "\x1bPt\x1b\\", // minimal DCS, 7-bit ST
        "\x1bPtmux;\x1b\\", // tmux passthrough, empty
        "\x1bPtmux;\x1b\x1b[?1016$p\x1b\\", // tmux passthrough with doubled escapes
        "\x1bPq\x1b\\", // sixel-style
        "\x1bP+q544E\x1b\\", // XTGETTCAP
        "\x1bPt\x9c", // 8-bit C1 ST
        "\x1bPqÜ远\x1b\\", // 0x9C as a UTF-8 continuation byte is not ST
        "\x1bPtmux;\x1b\x1b]0;Ü远\x07\x1b\\", // same inside a tmux envelope
        "\x1bPq\xe0\x9c", // malformed UTF-8: 0x9C is a real 8-bit ST
        "\x1bPtmux;\xf4\x9c", // same inside a tmux envelope
    };
    for (dcs_prefixes) |prefix| {
        var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 100, .rows = 30 });
        defer t.deinit(testing.allocator);
        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice(prefix);
        // A mode-set and a print after the DCS must take effect.
        stream.nextSlice("\x1b[?1049h");
        try testing.expectEqual(.alternate, t.screens.active_key);
        stream.nextSlice("ABC");
        const str = try t.plainString(testing.allocator);
        defer testing.allocator.free(str);
        try testing.expect(std.mem.indexOf(u8, str, "ABC") != null);
    }
}

test "pane_color_report contains no raw ESC so it survives the gateway strip" {
    // The app-side `stripTerminalReports` drops any raw 0x1B on the tmux command
    // channel. This command MUST carry only ASCII-escaped `\033` (never a raw
    // ESC) so the color report actually reaches tmux instead of being stripped.
    const cmd: Command = .{ .pane_color_report = .{
        .pane_id = 7,
        .code = 11,
        .color = .{ .r = 0x1b, .g = 0x1b, .b = 0x1b },
    } };
    var builder: std.Io.Writer.Allocating = .init(testing.allocator);
    defer builder.deinit();
    try cmd.formatCommand(&builder.writer);
    const result = builder.writer.buffered();
    try testing.expect(std.mem.indexOfScalar(u8, result, 0x1b) == null);
}

test "pane_color_report is gated to tmux versions with refresh-client -r" {
    try testing.expect(!tmuxVersionAtLeast("3.4", 3, 5));
    try testing.expect(!tmuxVersionAtLeast("3.4a", 3, 5));
    try testing.expect(tmuxVersionAtLeast("3.5", 3, 5));
    try testing.expect(tmuxVersionAtLeast("3.5a", 3, 5));
    try testing.expect(tmuxVersionAtLeast("next-3.5", 3, 5));
    try testing.expect(tmuxVersionAtLeast("3.10", 3, 5));
}

test "setClientSize queues command in command_queue state" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Standard startup
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "refresh-client",
        },
        // Receive client_size response, which triggers version query
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
        },
        // Complete capture-pane sequence + pane_state + subscribe_titles.
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
    });

    // Now in command_queue state with empty queue and no command in flight.
    try testing.expectEqual(.command_queue, viewer.state);
    try testing.expect(!viewer.command_in_flight);
    try testing.expect(viewer.command_queue.empty());

    // setClientSize should queue a client_size command.
    viewer.setClientSize(132, 43);
    try testing.expectEqual(@as(size.CellCountInt, 132), viewer.client_cols);
    try testing.expectEqual(@as(size.CellCountInt, 43), viewer.client_rows);
    try testing.expect(!viewer.command_queue.empty());

    // Next notification should trigger sending the queued command.
    try testViewer(&viewer, &.{
        .{
            .input = .{ .tmux = .{ .output = .{ .pane_id = 0, .data = "x" } } },
            .contains_command = "refresh-client -C 132x43",
        },
        // Response to the refresh-client command
        .{ .input = .{ .tmux = blockEnd("") } },
    });

    // Queue should be empty again, no command in flight.
    try testing.expect(viewer.command_queue.empty());
    try testing.expect(!viewer.command_in_flight);
}

test "takePendingCommand flushes an idle-queued resize and keeps FIFO order" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Standard startup
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "refresh-client",
        },
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
        },
        // Drain the capture-pane sequence + pane_state + subscribe_titles.
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
    });

    // Idle command_queue: nothing to flush yet.
    try testing.expectEqual(.command_queue, viewer.state);
    try testing.expect(!viewer.command_in_flight);
    {
        var arena: ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        try testing.expect((try viewer.takePendingCommand(arena.allocator())) == null);
    }

    // A resize queues a client_size command. takePendingCommand should now
    // format + return it and mark it in flight (this is the idle-session flush
    // that the pull-based pump would otherwise miss).
    viewer.setClientSize(132, 43);
    {
        var arena: ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const cmd = (try viewer.takePendingCommand(arena.allocator())).?;
        try testing.expectEqualStrings("refresh-client -C 132x43\n", cmd);
        try testing.expect(viewer.command_in_flight);

        // A second resize before the first response must NOT be flushed early:
        // it waits behind the in-flight command so the response FIFO stays in
        // order.
        viewer.setClientSize(100, 50);
        try testing.expect((try viewer.takePendingCommand(arena.allocator())) == null);
    }

    // The first command's response sends the second in order via the pull pump.
    try testViewer(&viewer, &.{
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "refresh-client -C 100x50",
        },
        .{ .input = .{ .tmux = blockEnd("") } },
    });
    try testing.expect(viewer.command_queue.empty());
    try testing.expect(!viewer.command_in_flight);
}

// ROOTSHELL-TMUX (id=viewer-sent-fifo): drive a fresh viewer to a steady
// command_queue state with exactly one window, leaving the queue empty and
// nothing in flight. The sent-FIFO is intentionally left empty (these helpers
// drive `next` directly, mirroring how the real flow has consumed every startup
// marker by steady state), so a test can then drive its own record/classify
// sequence with full control.
fn driveStartupOneWindow(viewer: *Viewer) !void {
    try testViewer(viewer, &.{
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{ .id = 1, .name = "test" } } },
            .contains_command = "refresh-client",
        },
        .{ .input = .{ .tmux = blockEnd("") }, .contains_command = "display-message" },
        .{ .input = .{ .tmux = blockEnd("3.5a") }, .contains_command = "list-windows" },
        .{
            .input = .{ .tmux = blockEnd("$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash") },
            .contains_tags = &.{ .windows, .command },
        },
    });
    // Drain the capture-pane sequence + pane_state + title subscription until
    // the queue is fully idle, regardless of the exact command count.
    var guard: usize = 0;
    while (!viewer.command_queue.empty() or viewer.command_in_flight) {
        _ = viewer.next(.{ .tmux = blockEnd("") });
        guard += 1;
        if (guard > 50) return error.TestDrainStuck;
    }
    try testing.expectEqual(.command_queue, viewer.state);
    try testing.expectEqual(@as(usize, 1), viewer.windows.items.len);
}

fn driveStartupTwoWindows(viewer: *Viewer) !void {
    try testViewer(viewer, &.{
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{ .id = 1, .name = "test" } } },
            .contains_command = "refresh-client",
        },
        .{ .input = .{ .tmux = blockEnd("") }, .contains_command = "display-message" },
        .{ .input = .{ .tmux = blockEnd("3.5a") }, .contains_command = "list-windows" },
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 80 24 b25d,80x24,0,0,0 b25d,80x24,0,0,0 bash
                \\$0 @1 0 1 0 %1 80 24 b25e,80x24,0,0,1 b25e,80x24,0,0,1 codex
            ) },
            .contains_tags = &.{ .windows, .command },
        },
    });
    var guard: usize = 0;
    while (!viewer.command_queue.empty() or viewer.command_in_flight) {
        _ = viewer.next(.{ .tmux = blockEnd("") });
        guard += 1;
        if (guard > 30) return error.TestDrainStuck;
    }
    try testing.expectEqual(.command_queue, viewer.state);
    try testing.expectEqual(@as(usize, 2), viewer.windows.items.len);
    try testing.expectEqual(@as(usize, 2), viewer.panes.count());
}

fn acknowledgeClientSize(
    viewer: *Viewer,
    cols: size.CellCountInt,
    rows: size.CellCountInt,
) !void {
    viewer.setClientSize(cols, rows);
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    _ = (try viewer.takePendingCommand(arena.allocator())).?;
    _ = viewer.next(.{ .tmux = blockEnd("") });
    try testing.expectEqual(cols, viewer.last_applied_client_size.?.cols);
    try testing.expectEqual(rows, viewer.last_applied_client_size.?.rows);
}

fn firstCommandAction(actions: []const Viewer.Action) ?[]const u8 {
    for (actions) |action| {
        if (action == .command) return action.command;
    }
    return null;
}

test "pane_state keeps input beside an unmarked prompt after local clear" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);
    const pane = viewer.panes.get(0).?;
    const t = &pane.terminal;
    try viewer.receivedPaneState(
        \\%0;0;0;1;;0;0;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;;0;0;43;8,16
    , null);
    try testing.expectEqual(.primary, t.screens.active_key);
    for (0..43) |_| try t.printString("old\n");
    try t.printString("$ ");
    try testing.expect(!t.cursorIsAtPrompt());
    try testing.expectEqual(43, t.screens.active.cursor.y);

    // The unmarked-prompt path in Termio.clearScreen.
    t.eraseDisplay(.scrollback, false);
    t.screens.active.eraseActive(t.screens.active.cursor.y - 1);
    pane.primary_locally_cleared = true;
    try testing.expectEqual(0, t.screens.active.cursor.y);

    // Adding a pane refreshes all cursor positions, but only captures the new grid.
    try viewer.receivedPaneState(
        \\%0;2;43;1;;0;0;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;;0;0;43;8,16
    , null);
    try testing.expectEqual(0, t.screens.active.cursor.y);
    try t.printString("x");
    const visible = try t.plainString(testing.allocator);
    defer testing.allocator.free(visible);
    try testing.expectEqualStrings("$ x", visible);

    // A state-only reply while an alternate-screen app is running must
    // update that app's cursor without overwriting the saved primary cursor.
    pane.stream.nextSlice("\x1b[?1049h");
    try viewer.receivedPaneState(
        \\%0;4;8;1;;0;1;3;43;0;1;0;0;0;0;0;0;0;0;0;;0;0;43;8,16
    , null);
    try testing.expectEqual(8, t.screens.active.cursor.y);
    pane.stream.nextSlice("\x1b[?1049l");
    try testing.expectEqual(0, t.screens.active.cursor.y);
    try testing.expectEqual(3, t.screens.active.cursor.x);

    // The reported cursor is deliberately not at the end of the replay.
    try viewer.receivedPaneVisible(.primary, 0, "first\nsecond");
    try viewer.receivedPaneState(
        \\%0;3;0;1;;0;0;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;;0;0;43;8,16
    , null);
    try testing.expect(!pane.primary_locally_cleared);
    try testing.expectEqual(0, t.screens.active.cursor.y);
    try testing.expectEqual(3, t.screens.active.cursor.x);
}

test "pane_state leaves focus_event unchanged when pane_private_modes is empty" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    const pane = viewer.panes.get(0).?;
    const t: *Terminal = &pane.terminal;
    t.modes.set(.focus_event, true);

    // Empty field: tmux without the variable, or no modes set. Fail closed.
    try viewer.receivedPaneState(
        \\%0;10;2;0;;0;1;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;;0;0;23;8,16
    ,
        null,
    );
    try testing.expect(t.modes.get(.focus_event));

    // Modes listed without 1004: focus reporting is authoritatively off.
    try viewer.receivedPaneState(
        \\%0;10;2;0;;0;1;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;1,25;0;0;23;8,16
    ,
        null,
    );
    try testing.expect(!t.modes.get(.focus_event));

    // Exact 1004 token among other modes turns it on.
    try viewer.receivedPaneState(
        \\%0;10;2;0;;0;1;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;1,1004,2004;0;0;23;8,16
    ,
        null,
    );
    try testing.expect(t.modes.get(.focus_event));

    // A superstring token is not 1004.
    try viewer.receivedPaneState(
        \\%0;10;2;0;;0;1;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;11004;0;0;23;8,16
    ,
        null,
    );
    try testing.expect(!t.modes.get(.focus_event));
}

test "pane_state clears focus_event on empty pane_private_modes from tmux >= 3.8" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);
    try viewer.receivedTmuxVersion("next-3.8");

    const pane = viewer.panes.get(0).?;
    const t: *Terminal = &pane.terminal;
    t.modes.set(.focus_event, true);

    // A server that has the variable reports empty only when no private
    // modes are set, so the stale focus mode must be cleared.
    try viewer.receivedPaneState(
        \\%0;10;2;0;;0;1;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;;0;0;23;8,16
    ,
        null,
    );
    try testing.expect(!t.modes.get(.focus_event));
}

test "tmuxVersionAtLeast handles release and next- prefixed versions" {
    try testing.expect(tmuxVersionAtLeast("next-3.8", 3, 8));
    try testing.expect(tmuxVersionAtLeast("3.8", 3, 8));
    try testing.expect(tmuxVersionAtLeast("4.0", 3, 8));
    try testing.expect(!tmuxVersionAtLeast("3.7c", 3, 8));
    try testing.expect(!tmuxVersionAtLeast("3.5a", 3, 8));
    try testing.expect(!tmuxVersionAtLeast("", 3, 8));
}

test "pane history retry cap survives capture-pending pane_state acquires" {
    // Regression for a livelock where a timed-out pane_history set
    // capture_pending, then an interleaved pane_state acquired the pane lock
    // and reset capture_retries without applying capture content. With the
    // counter reset defeated, repeated history lock timeouts reach the cap,
    // drop the stale capture, and the trailing pane_state initializes the pane.
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    _ = viewer.next(.{ .tmux = blockEnd("") });
    _ = viewer.next(.{ .tmux = .{ .session_changed = .{ .id = 1, .name = "test" } } });
    _ = viewer.next(.{ .tmux = blockEnd("") });
    _ = viewer.next(.{ .tmux = blockEnd("3.5a") });
    var actions = viewer.next(.{ .tmux = blockEnd(
        \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash
    ) });
    var panes_it = viewer.panes.iterator();
    while (panes_it.next()) |kv| kv.value_ptr.*.clearPendingAttach();

    const pane = viewer.panes.get(0).?;
    try testing.expect(!pane.initialized);

    var render_mutex: std.Io.Mutex = .init;
    var dummy_ctx: u8 = 0;
    const wake_fn = struct {
        fn wake(_: ?*anyopaque) void {}
    }.wake;
    const osc_post_fn = struct {
        fn post(_: ?*anyopaque, _: Viewer.PaneOscEvent) void {}
    }.post;
    pane.attachRenderer(&render_mutex, &dummy_ctx, wake_fn, &dummy_ctx, osc_post_fn);
    defer pane.detachRenderer();

    var current_command = firstCommandAction(actions) orelse return error.MissingCommand;
    var history_timeouts: usize = 0;
    var guard: usize = 0;
    while ((!viewer.command_queue.empty() or viewer.command_in_flight) and guard < 80) : (guard += 1) {
        const is_history =
            std.mem.containsAtLeast(u8, current_command, 1, "capture-pane") and
            std.mem.containsAtLeast(u8, current_command, 1, "-S -10000");
        const is_state = std.mem.startsWith(u8, current_command, "list-panes -s");

        if (is_history) {
            render_mutex.lockUncancelable(testing.io);
            history_timeouts += 1;
        }
        actions = viewer.next(.{ .tmux = blockEnd(if (is_state)
            \\%0;10;2;0;;0;1;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;0;0;0;23;8,16
        else if (is_history)
            "HISTORY"
        else
            "VISIBLE") });
        if (is_history) render_mutex.unlock(testing.io);

        current_command = firstCommandAction(actions) orelse "";
        if (current_command.len == 0 and viewer.command_in_flight) {
            return error.MissingCommand;
        }
    }

    try testing.expect(guard < 80);
    try testing.expect(history_timeouts >= PANE_CAPTURE_RETRY_MAX + 1);
    try testing.expect(pane.initialized);
    try testing.expect(!pane.capture_pending);
    try testing.expectEqual(@as(u8, 0), pane.capture_retries);
    try testing.expect(pane.captured_visible_primary == null);
    try testing.expect(pane.captured_visible_alternate == null);
}

test "untracked send-keys ack is swallowed, not matched to a tracked command" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    // Reproduce the tab-switch ordering: a focus-report send-keys is written
    // first (untracked), THEN a tracked command is sent and goes in flight. tmux
    // acks in write order: [send-keys block, tracked block].
    viewer.recordUntrackedSends(1);
    try viewer.queueUserCommand("select-window -t @0\n");
    {
        var arena: ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const cmd = (try viewer.takePendingCommand(arena.allocator())).?;
        try testing.expect(std.mem.startsWith(u8, cmd, "select-window"));
    }
    viewer.recordTrackedSend();
    try testing.expect(viewer.command_in_flight);
    try testing.expectEqual(@as(usize, 1), viewer.command_queue.len());

    // Block 1 = the send-keys ack. It MUST classify as untracked and be
    // swallowed by the caller — the tracked command stays in flight and queued,
    // NOT falsely consumed.
    try testing.expectEqual(Viewer.BlockClass.untracked, viewer.classifyBlock());
    try testing.expect(viewer.command_in_flight);
    try testing.expectEqual(@as(usize, 1), viewer.command_queue.len());

    // Block 2 = the real tracked ack. Classified tracked → fed to next, which
    // consumes the queued command.
    try testing.expectEqual(Viewer.BlockClass.tracked, viewer.classifyBlock());
    _ = viewer.next(.{ .tmux = blockEnd("") });
    try testing.expect(!viewer.command_in_flight);
    try testing.expect(viewer.command_queue.empty());

    // The swallowed block never corrupted the window list.
    try testing.expectEqual(@as(usize, 1), viewer.windows.items.len);
}

test "server-originated block does not consume command in flight" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    try viewer.queueUserCommand("display-message -p '#{version}'\n");
    {
        var arena: ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const cmd = (try viewer.takePendingCommand(arena.allocator())).?;
        try testing.expect(std.mem.startsWith(u8, cmd, "display-message"));
    }
    try testing.expect(viewer.command_in_flight);

    const actions = viewer.next(.{ .tmux = serverBlockEnd("hook output") });
    try testing.expectEqual(@as(usize, 0), actions.len);
    try testing.expect(viewer.command_in_flight);
}

test "unexpected client-originated block requests recovery" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);
    try testing.expect(!viewer.command_in_flight);

    const actions = viewer.next(.{ .tmux = blockEnd("orphan response") });
    try testing.expectEqual(@as(usize, 1), actions.len);
    try testing.expect(actions[0] == .recover);
    try testing.expectEqual(control.ErrorCode.unexpected_block, viewer.last_error);
}

test "window list survives a send-keys block landing before list-windows" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    // A focus-report send-keys is written (untracked); then a topology change
    // queues + sends a tracked list-windows. tmux acks send-keys first.
    viewer.recordUntrackedSends(1);
    _ = viewer.next(.{ .tmux = .{ .window_add = .{ .id = 1 } } });
    try testing.expect(viewer.command_in_flight); // list-windows in flight
    viewer.recordTrackedSend();

    // Block 1 = send-keys ack → swallowed (NOT fed to next). Block 2 = the real
    // list-windows response → fed to next. WITHOUT the swallow, the empty
    // send-keys ack would be parsed as the list-windows response → zero windows →
    // empty topology snapshot → every tmux tab pruned. WITH it, the real window
    // survives.
    try testing.expectEqual(Viewer.BlockClass.untracked, viewer.classifyBlock());
    try testing.expectEqual(Viewer.BlockClass.tracked, viewer.classifyBlock());
    const actions = viewer.next(.{ .tmux = blockEnd("$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash") });
    var found_windows = false;
    for (actions) |a| {
        if (a == .windows) {
            found_windows = true;
            try testing.expectEqual(@as(usize, 1), a.windows.len);
        }
    }
    try testing.expect(found_windows);
    try testing.expectEqual(@as(usize, 1), viewer.windows.items.len);
}

test "topology cap drops excess windows from list-windows" {
    // A hostile server listing thousands of windows must not materialize a
    // Terminal per pane past the caps. ROOTSHELL-TMUX (id=viewer-topology-caps)
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    // A topology change queues + sends a tracked list-windows.
    _ = viewer.next(.{ .tmux = .{ .window_add = .{ .id = 1 } } });
    try testing.expect(viewer.command_in_flight);
    viewer.recordTrackedSend();

    // Build a response listing more windows than MAX_WINDOWS; each is a
    // single-pane 2x2 layout with a freshly computed checksum.
    const Checksum = @import("layout.zig").Checksum;
    var body: std.Io.Writer.Allocating = .init(testing.allocator);
    defer body.deinit();
    for (0..MAX_WINDOWS + 10) |i| {
        var layout_buf: [64]u8 = undefined;
        const layout = try std.fmt.bufPrint(&layout_buf, "2x2,0,0,{d}", .{i});
        const checksum_str = Checksum.calculate(layout).asString();
        try body.writer.print(
            "$0 @{d} {d} {d} 0 %{d} 2 2 {s},{s} w{d}\n",
            .{ i, @intFromBool(i == 0), i, i, checksum_str, layout, i },
        );
    }

    try testing.expectEqual(Viewer.BlockClass.tracked, viewer.classifyBlock());
    _ = viewer.next(.{ .tmux = blockEnd(body.writer.buffered()) });
    // No child surfaces in this test: clear the en-route flag like the
    // TestStep harness does, or deinit orphans every new pane (= test leak).
    {
        var it = viewer.panes.iterator();
        while (it.next()) |kv| kv.value_ptr.*.clearPendingAttach();
    }

    // Only the first MAX_WINDOWS windows survive; the excess is dropped.
    try testing.expectEqual(@as(usize, MAX_WINDOWS), viewer.windows.items.len);
}

test "paste produces multiple untracked markers, all swallowed" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    // A paste batches multiple send-keys command lines into one write; the
    // drain point records one marker per line in a single bulk call.
    viewer.recordUntrackedSends(3);
    try testing.expectEqual(Viewer.BlockClass.untracked, viewer.classifyBlock());
    try testing.expectEqual(Viewer.BlockClass.untracked, viewer.classifyBlock());
    try testing.expectEqual(Viewer.BlockClass.untracked, viewer.classifyBlock());
    // Command queue / in-flight / windows are untouched.
    try testing.expect(viewer.command_queue.empty());
    try testing.expect(!viewer.command_in_flight);
    try testing.expectEqual(@as(usize, 1), viewer.windows.items.len);
}

test "bulk untracked markers interleave correctly with a tracked command" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    // A batched paste (2 command lines) is written, then a tracked command
    // goes in flight. tmux acks in write order.
    viewer.recordUntrackedSends(2);
    try viewer.queueUserCommand("select-window -t @0\n");
    {
        var arena: ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        _ = (try viewer.takePendingCommand(arena.allocator())).?;
    }
    viewer.recordTrackedSend();

    try testing.expectEqual(Viewer.BlockClass.untracked, viewer.classifyBlock());
    try testing.expectEqual(Viewer.BlockClass.untracked, viewer.classifyBlock());
    try testing.expectEqual(Viewer.BlockClass.tracked, viewer.classifyBlock());
    try testing.expectEqual(Viewer.BlockClass.empty, viewer.classifyBlock());
}

test "recordUntrackedSends zero is a no-op" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    viewer.recordUntrackedSends(0);
    try testing.expectEqual(Viewer.BlockClass.empty, viewer.classifyBlock());
}

test "classifyBlock on empty FIFO returns empty and startup still completes" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    // Empty FIFO (the startup attach block we never wrote) classifies as empty,
    // so the caller falls through to the normal handling.
    try testing.expectEqual(Viewer.BlockClass.empty, viewer.classifyBlock());
    try driveStartupOneWindow(&viewer);
    try testing.expectEqual(.command_queue, viewer.state);
    try testing.expectEqual(@as(usize, 1), viewer.windows.items.len);
}

test "resync drops stale stream then rebuilds on probe marker" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 100, 40);
    defer viewer.deinit();

    // tmuxResume creates a fresh viewer in .startup then flips it to .resync.
    viewer.enterResync();
    try testing.expectEqual(.resync, viewer.state);

    // Buffered pre-reattach noise is dropped: a stale command block (e.g. a
    // capture-pane response in flight at relaunch) and stale %output produce no
    // actions and leave us in .resync. Critically, the stale block is NOT fed to
    // receivedCommandOutput (which would desync the rebuild FIFO).
    try testing.expectEqual(@as(usize, 0), viewer.next(.{ .tmux = blockEnd("stale capture output\nmore lines") }).len);
    try testing.expectEqual(.resync, viewer.state);
    try testing.expectEqual(@as(usize, 0), viewer.next(.{ .tmux = .{
        .output = .{ .pane_id = 0, .data = "junk" },
    } }).len);
    try testing.expectEqual(.resync, viewer.state);

    // The probe response (marker + session id) proves the stream is clean: we
    // parse the session id, move to command_queue, and emit the rebuild's first
    // command (client_size as refresh-client -C).
    {
        const actions = viewer.next(.{ .tmux = blockEnd(Viewer.resync_marker ++ " $7") });
        var found = false;
        for (actions) |a| {
            if (a == .command and std.mem.startsWith(u8, a.command, "refresh-client -C")) {
                found = true;
            }
        }
        try testing.expect(found);
    }
    try testing.expectEqual(.command_queue, viewer.state);
    try testing.expectEqual(@as(usize, 7), viewer.session_id);

    // The rebuild then drives the normal version/list-windows flow. Feed the
    // version + a single-window list-windows and confirm the topology rebuilds.
    try testViewer(&viewer, &.{
        .{ .input = .{ .tmux = blockEnd("") }, .contains_command = "display-message" },
        .{ .input = .{ .tmux = blockEnd("3.5a") }, .contains_command = "list-windows" },
        .{
            .input = .{ .tmux = blockEnd("$7 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash") },
            .contains_tags = &.{ .windows, .command },
        },
    });
    try testing.expectEqual(@as(usize, 1), viewer.windows.items.len);
}

test "cold prioritized resume recovers the restored selected window first" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 100, 40);
    defer viewer.deinit();

    viewer.colors.foreground.default = .{ .r = 0x11, .g = 0x22, .b = 0x33 };
    viewer.colors.background.default = .{ .r = 0x44, .g = 0x55, .b = 0x66 };
    viewer.enterResyncPrioritized(1);
    try testing.expect(viewer.recovery_new_panes_incrementally);

    _ = viewer.next(.{ .tmux = blockEnd(Viewer.resync_marker ++ " $7") });
    var actions = viewer.next(.{ .tmux = blockEnd("") });
    try testing.expect(std.mem.startsWith(
        u8,
        firstCommandAction(actions).?,
        "display-message",
    ));
    actions = viewer.next(.{ .tmux = blockEnd("3.5a") });
    try testing.expect(std.mem.startsWith(
        u8,
        firstCommandAction(actions).?,
        "list-windows",
    ));
    try testing.expect(viewer.recovery_new_panes_incrementally);
    actions = viewer.next(.{ .tmux = blockEnd(
        \\$7 @0 1 0 0 %0 80 24 b25d,80x24,0,0,0 b25d,80x24,0,0,0 bash
        \\$7 @1 0 1 0 %1 80 24 b25e,80x24,0,0,1 b25e,80x24,0,0,1 codex
    ) });
    // Cold reconstruction reports only the priority pane's colors first; it
    // must not enqueue color round trips for every background window ahead of
    // the selected capture.
    try testing.expect(std.mem.indexOf(u8, firstCommandAction(actions).?, "\"%1:") != null);
    try testing.expect(std.mem.indexOf(u8, firstCommandAction(actions).?, "\\033]10;") != null);
    try testing.expectEqual(@as(usize, 2), viewer.recovery_jobs.items.len);
    try testing.expectEqual(@as(usize, 2), viewer.command_queue.len());
    try testing.expect(viewer.recovery_queued == null);
    var found_focus = false;
    for (actions) |action| {
        if (action == .focus) {
            // tmux reports @0 active, but the restored app selection is @1.
            // The initial controller focus must not navigate away from the
            // prioritized pane before it has recovered.
            try testing.expectEqual(@as(usize, 1), action.focus.window_id);
            try testing.expectEqual(@as(usize, 1), action.focus.pane_id);
            found_focus = true;
        }
    }
    try testing.expect(found_focus);

    actions = viewer.next(.{ .tmux = blockEnd("") });
    try testing.expect(std.mem.indexOf(u8, firstCommandAction(actions).?, "\"%1:") != null);
    try testing.expect(std.mem.indexOf(u8, firstCommandAction(actions).?, "\\033]11;") != null);
    actions = viewer.next(.{ .tmux = blockEnd("") });
    try testing.expect(std.mem.startsWith(u8, firstCommandAction(actions).?, "capture-pane"));
    try testing.expect(std.mem.indexOf(u8, firstCommandAction(actions).?, "-t %1") != null);
    try testing.expectEqual(@as(usize, 1), viewer.command_queue.len());
    try testing.expectEqual(@as(usize, 1), viewer.recovery_queued.?.window_id);
    try testing.expectEqual(@as(usize, 1), viewer.recovery_queued.?.pane_id.?);
    try testing.expect(viewer.panes.get(0).?.recovery_pending);
    try testing.expect(viewer.panes.get(1).?.recovery_pending);
    // Model the app consuming the topology and either attaching or declining
    // each child surface before the viewer is destroyed.
    var panes_it = viewer.panes.iterator();
    while (panes_it.next()) |kv| kv.value_ptr.*.clearPendingAttach();
}

test "parseResyncSessionId parses $<id>, rejects malformed" {
    try testing.expectEqual(@as(?usize, 7), Viewer.parseResyncSessionId(" $7"));
    try testing.expectEqual(@as(?usize, 12), Viewer.parseResyncSessionId(" $12\n"));
    try testing.expectEqual(@as(?usize, null), Viewer.parseResyncSessionId(" 7"));
    try testing.expectEqual(@as(?usize, null), Viewer.parseResyncSessionId(" $"));
    try testing.expectEqual(@as(?usize, null), Viewer.parseResyncSessionId(""));
}

test "session change resets the sent-FIFO" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    // Outstanding markers at the moment a session change rebuilds the viewer.
    viewer.recordUntrackedSends(1);
    viewer.recordTrackedSend();

    // sessionChanged deinits the old viewer (freeing the old FIFO) and starts a
    // fresh one — no carry-forward (a stale tracked marker could mis-match a new
    // in-flight command). The fresh FIFO is empty.
    _ = viewer.next(.{ .tmux = .{ .session_changed = .{ .id = 2, .name = "two" } } });
    try testing.expectEqual(Viewer.BlockClass.empty, viewer.classifyBlock());
}

// ROOTSHELL (id=config-osc-color-report-background)
test "session change keeps the reported background" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    const report: color.RGB = .{ .r = 0x40, .g = 0x50, .b = 0x60 };
    viewer.colors.background.default = .{ .r = 0x10, .g = 0x20, .b = 0x30 };
    viewer.report_background = report;
    _ = viewer.next(.{ .tmux = .{ .session_changed = .{ .id = 2, .name = "two" } } });
    try testing.expectEqual(report, viewer.reportedBackground().?);
}

test "parseResizePane parses target/cols/rows, rejects others" {
    const rp = Viewer.parseResizePane("resize-pane -t %7 -x 120 -y 40\n").?;
    try testing.expectEqual(@as(usize, 7), rp.pane_id);
    try testing.expectEqual(@as(size.CellCountInt, 120), rp.cols);
    try testing.expectEqual(@as(size.CellCountInt, 40), rp.rows);

    // Not a resize-pane.
    try testing.expect(Viewer.parseResizePane("select-pane -t %7\n") == null);
    try testing.expect(Viewer.parseResizePane("select-window -t @1\n") == null);
    // Missing a dimension.
    try testing.expect(Viewer.parseResizePane("resize-pane -t %7 -x 120\n") == null);
    // Target without the % sigil.
    try testing.expect(Viewer.parseResizePane("resize-pane -t 7 -x 1 -y 1\n") == null);
}

test "queueRelayedPaneCommand rewrites a single-pane resize to client_size" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    // Standard startup leaving a single-pane window @0 with pane %0.
    try testViewer(&viewer, &.{
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{ .id = 1, .name = "test" } } },
            .contains_command = "refresh-client",
        },
        .{ .input = .{ .tmux = blockEnd("") }, .contains_command = "display-message" },
        .{ .input = .{ .tmux = blockEnd("3.5a") }, .contains_command = "list-windows" },
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
        },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
    });
    try testing.expectEqual(.command_queue, viewer.state);
    try testing.expect(viewer.windowIsSinglePane(0));

    // A pane resize for the sole pane is rewritten to `refresh-client -C`.
    try viewer.queueRelayedPaneCommand("resize-pane -t %0 -x 120 -y 40\n");
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const cmd = (try viewer.takePendingCommand(arena.allocator())).?;
    try testing.expectEqualStrings("refresh-client -C 120x40\n", cmd);
}

test "takePendingCommand returns null during startup" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    // In startup state setClientSize only stores dims; nothing is queued, so
    // there is nothing to flush (tryFinishStartup sends the stored size).
    try testing.expectEqual(.startup, viewer.state);
    viewer.setClientSize(100, 50);

    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expect((try viewer.takePendingCommand(arena.allocator())) == null);
}

test "setClientSize stores dimensions but does not queue during startup" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    // Viewer is in startup state
    try testing.expectEqual(.startup, viewer.state);
    viewer.setClientSize(100, 50);
    try testing.expectEqual(@as(size.CellCountInt, 100), viewer.client_cols);
    try testing.expectEqual(@as(size.CellCountInt, 50), viewer.client_rows);

    // Queue should still be empty (no command queued during startup)
    try testing.expect(viewer.command_queue.empty());
}

test "setClientSize ignores below-floor dimensions" {
    // ROOTSHELL-TMUX (id=tmux-size-floor): a transient tiny size (an apprt
    // mid-teardown layout pass through the sole-pane resize-pane rewrite)
    // must neither be stored (a resync would re-send it) nor queued — the
    // control client size clamps the server window DOWN for every attached
    // client and a 1x1 sticks until explicitly corrected.
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    viewer.setClientSize(100, 50);
    viewer.setClientSize(1, 1); // below both floors
    try testing.expectEqual(@as(size.CellCountInt, 100), viewer.client_cols);
    try testing.expectEqual(@as(size.CellCountInt, 50), viewer.client_rows);

    viewer.setClientSize(Viewer.min_client_cols - 1, 50); // cols below floor
    try testing.expectEqual(@as(size.CellCountInt, 100), viewer.client_cols);
    viewer.setClientSize(100, Viewer.min_client_rows - 1); // rows below floor
    try testing.expectEqual(@as(size.CellCountInt, 50), viewer.client_rows);

    // At the floor is accepted.
    viewer.setClientSize(Viewer.min_client_cols, Viewer.min_client_rows);
    try testing.expectEqual(Viewer.min_client_cols, viewer.client_cols);
    try testing.expectEqual(Viewer.min_client_rows, viewer.client_rows);
}

test "setClientSize coalesces a queued-but-unsent client_size" {
    // ROOTSHELL-TMUX (id=viewer-coalesce-client-size): rapid resizes must
    // not pile up one stale size per step — the pending command is updated
    // in place and the pump sends only the newest size.
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    viewer.setClientSize(100, 40);
    viewer.setClientSize(132, 43);
    try testing.expectEqual(@as(usize, 1), viewer.command_queue.len());

    try testViewer(&viewer, &.{
        .{
            .input = .{ .tmux = .{ .output = .{ .pane_id = 0, .data = "x" } } },
            .contains_command = "refresh-client -C 132x43",
        },
        .{ .input = .{ .tmux = blockEnd("") } },
    });
    try testing.expect(viewer.command_queue.empty());
    try testing.expect(!viewer.command_in_flight);
}

test "setClientSize does not mutate the in-flight client_size head" {
    // ROOTSHELL-TMUX (id=viewer-coalesce-client-size): once a command's bytes
    // are written, the response FIFO depends on it staying put; later resizes
    // queue behind it (and coalesce with each other).
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    viewer.setClientSize(100, 40);
    {
        var arena: ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const cmd = (try viewer.takePendingCommand(arena.allocator())).?;
        try testing.expectEqualStrings("refresh-client -C 100x40\n", cmd);
    }

    // The first resize appends behind the in-flight head; the second
    // coalesces into that pending entry.
    viewer.setClientSize(120, 42);
    viewer.setClientSize(132, 43);
    try testing.expectEqual(@as(usize, 2), viewer.command_queue.len());

    // The in-flight response pumps the pending (newest) size.
    try testViewer(&viewer, &.{
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "refresh-client -C 132x43",
        },
        .{ .input = .{ .tmux = blockEnd("") } },
    });
    try testing.expect(viewer.command_queue.empty());
    try testing.expect(!viewer.command_in_flight);
}

test "setClientSize coalescing preserves enable_pause" {
    // ROOTSHELL-TMUX (id=viewer-coalesce-client-size): the resync rebuild
    // queues its client_size with the pause-after re-enable; coalescing a
    // later resize into it must update dims only, never strip the flag.
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    try viewer.queueCommands(&.{.{ .client_size = .{
        .cols = 80,
        .rows = 24,
        .enable_pause = true,
    } }});
    viewer.setClientSize(132, 43);

    try testing.expectEqual(@as(usize, 1), viewer.command_queue.len());
    const entry = viewer.command_queue.first().?;
    try testing.expectEqual(@as(size.CellCountInt, 132), entry.client_size.cols);
    try testing.expectEqual(@as(size.CellCountInt, 43), entry.client_size.rows);
    try testing.expect(entry.client_size.enable_pause);
}

test "queueUserCommand coalesces a per-window size refresh" {
    // ROOTSHELL-TMUX (id=viewer-coalesce-window-refresh): per-window
    // `refresh-client -C @id:WxH` pushes coalesce per window; everything
    // else still appends.
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    try viewer.queueUserCommand("refresh-client -C @1:80x24\n");
    try viewer.queueUserCommand("refresh-client -C @1:100x40\n");
    try testing.expectEqual(@as(usize, 1), viewer.command_queue.len());

    // A different window does NOT coalesce.
    try viewer.queueUserCommand("refresh-client -C @2:80x24\n");
    try testing.expectEqual(@as(usize, 2), viewer.command_queue.len());

    // Non-size commands never match (even repeated).
    try viewer.queueUserCommand("select-pane -t %0\n");
    try viewer.queueUserCommand("select-pane -t %0\n");
    try testing.expectEqual(@as(usize, 4), viewer.command_queue.len());

    // The @1 entry holds the NEWEST bytes.
    const head = viewer.command_queue.first().?;
    try testing.expectEqualStrings("refresh-client -C @1:100x40\n", head.user);
}

test "queueUserCommand does not coalesce into the in-flight head" {
    // ROOTSHELL-TMUX (id=viewer-coalesce-window-refresh)
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    try viewer.queueUserCommand("refresh-client -C @1:80x24\n");
    {
        var arena: ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const cmd = (try viewer.takePendingCommand(arena.allocator())).?;
        try testing.expectEqualStrings("refresh-client -C @1:80x24\n", cmd);
    }

    // Queued behind the in-flight head...
    try viewer.queueUserCommand("refresh-client -C @1:100x40\n");
    try testing.expectEqual(@as(usize, 2), viewer.command_queue.len());
    // ...and a third coalesces into the PENDING entry, not the head.
    try viewer.queueUserCommand("refresh-client -C @1:120x50\n");
    try testing.expectEqual(@as(usize, 2), viewer.command_queue.len());

    // The in-flight response pumps the pending (newest) bytes.
    try testViewer(&viewer, &.{
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "refresh-client -C @1:120x50",
        },
        .{ .input = .{ .tmux = blockEnd("") } },
    });
    try testing.expect(viewer.command_queue.empty());
    try testing.expect(!viewer.command_in_flight);
}

test "startup enables pause-after but sends NO client size" {
    // ROOTSHELL-TMUX (id=viewer-startup-pause-only): the first startup command
    // must enable pause-after WITHOUT a `-C` size, so tmux keeps each window at
    // the size it was left at on detach instead of reflowing every app to our
    // grid on attach. The init dims (132x43) must NOT leak into a startup size.
    var viewer = try Viewer.init(testing.io, testing.allocator, 132, 43);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "refresh-client",
            .check_command = (struct {
                fn check(_: *Viewer, cmd: []const u8) anyerror!void {
                    // Pause-after only, no `-C`, no dimensions.
                    try testing.expectEqualStrings(
                        "refresh-client -f pause-after=200,new-layouts\n",
                        cmd,
                    );
                }
            }).check,
        },
        // Pause-after response triggers the version query (display-message).
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        .{
            .input = .{ .tmux = .exit },
            .contains_tags = &.{.exit},
        },
    });
}

test "post-startup app resize sends a sized refresh-client -C" {
    // After the sizeless startup, the app's first layout reports the real
    // viewport; that MUST go out as a sized `refresh-client -C`, which is what
    // actually drives tmux to (re)size the windows. ROOTSHELL-TMUX
    // (id=viewer-startup-pause-only)
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    viewer.setClientSize(150, 40);
    try testViewer(&viewer, &.{
        .{
            .input = .{ .tmux = .{ .output = .{ .pane_id = 0, .data = "x" } } },
            .contains_command = "refresh-client -C 150x40",
        },
        .{ .input = .{ .tmux = blockEnd("") } },
    });
}

test "message notification produces message action" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Standard startup
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 0,
                .name = "0",
            } } },
            .contains_command = "refresh-client",
        },
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 80 24 b25d,80x24,0,0,0 b25d,80x24,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
        },
        // Complete capture-pane + pane_state
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        // Send a %message notification
        .{
            .input = .{ .tmux = .{ .message = .{
                .text = "Session created session 1",
            } } },
            .contains_tags = &.{.message},
            .check = (struct {
                fn check(_: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    var found = false;
                    for (actions) |action| {
                        if (action == .message) {
                            try testing.expectEqualStrings(
                                "Session created session 1",
                                action.message.text,
                            );
                            found = true;
                        }
                    }
                    try testing.expect(found);
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .exit },
            .contains_tags = &.{.exit},
        },
    });
}

/// A helper to run a series of test steps against a viewer and assert
/// that the expected actions are produced.
///
/// I'm generally not a fan of these types of abstracted tests because
/// it makes diagnosing failures harder, but being able to construct
/// simulated tmux inputs and verify outputs is going to be extremely
/// important since the tmux control mode protocol is very complex and
/// fragile.
fn testViewer(viewer: *Viewer, steps: []const TestStep) !void {
    for (steps, 0..) |step, i| {
        step.run(viewer) catch |err| {
            log.warn("testViewer step failed i={} step={}", .{ i, step });
            return err;
        };
    }
}

test "immediate exit" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        .{
            .input = .{ .tmux = .exit },
            .contains_tags = &.{.exit},
        },
        .{
            .input = .{ .tmux = .exit },
            .check = (struct {
                fn check(_: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(0, actions.len);
                }
            }).check,
        },
    });
}

test "session changed resets state" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Initial startup
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "first",
            } } },
            .contains_command = "refresh-client",
        },
        // Receive client_size response, which triggers version query
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        // Receive version response, which triggers list-windows
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        // Receive window layout with two panes (same format as "initial flow" test)
        .{
            .input = .{ .tmux = blockEnd(
                \\$1 @0 1 0 0 %0 83 44 027b,83x44,0,0[83x20,0,0,0,83x23,0,21,1] 027b,83x44,0,0[83x20,0,0,0,83x23,0,21,1] bash
            ) },
            .contains_tags = &.{ .windows, .command },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(1, v.session_id);
                    try testing.expectEqual(1, v.windows.items.len);
                    try testing.expectEqual(2, v.panes.count());
                    try testing.expectEqualStrings("3.5a", v.tmux_version);
                }
            }).check,
        },
        // Now session changes - should reset everything but keep version
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 2,
                .name = "second",
            } } },
            .contains_tags = &.{ .windows, .command },
            .contains_command = "list-windows",
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    // Session ID should be updated
                    try testing.expectEqual(2, v.session_id);
                    // Windows should be cleared (empty windows action sent)
                    var found_empty_windows = false;
                    for (actions) |action| {
                        if (action == .windows and action.windows.len == 0) {
                            found_empty_windows = true;
                        }
                    }
                    try testing.expect(found_empty_windows);
                    // Old windows should be cleared
                    try testing.expectEqual(0, v.windows.items.len);
                    // Old panes should be cleared
                    try testing.expectEqual(0, v.panes.count());
                    // Version should still be preserved
                    try testing.expectEqualStrings("3.5a", v.tmux_version);
                }
            }).check,
        },
        // Receive new window layout for new session (same layout, different session/window)
        // Uses same pane IDs 0,1 - they should be re-created since old panes were cleared
        .{
            .input = .{ .tmux = blockEnd(
                \\$2 @1 1 1 0 %0 83 44 027b,83x44,0,0[83x20,0,0,0,83x23,0,21,1] 027b,83x44,0,0[83x20,0,0,0,83x23,0,21,1] bash
            ) },
            .contains_tags = &.{ .windows, .command },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(2, v.session_id);
                    try testing.expectEqual(1, v.windows.items.len);
                    try testing.expectEqual(1, v.windows.items[0].id);
                    // Panes 0 and 1 should be created (fresh, since old ones were cleared)
                    try testing.expectEqual(2, v.panes.count());
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .exit },
            .contains_tags = &.{.exit},
        },
    });
}

test "initial flow" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 42,
                .name = "main",
            } } },
            .contains_command = "refresh-client",
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(42, v.session_id);
                }
            }).check,
        },
        // Receive client_size response, which triggers version query
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        // Receive version response, which triggers list-windows
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expectEqualStrings("3.5a", v.tmux_version);
                }
            }).check,
        },
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 027b,83x44,0,0[83x20,0,0,0,83x23,0,21,1] 027b,83x44,0,0[83x20,0,0,0,83x23,0,21,1] bash
            ) },
            .contains_tags = &.{ .windows, .command },
            .contains_command = "capture-pane",
            // pane_history for pane 0 (primary)
            .check_command = (struct {
                fn check(_: *Viewer, command: []const u8) anyerror!void {
                    try testing.expect(std.mem.containsAtLeast(u8, command, 1, "-t %0"));
                    try testing.expect(!std.mem.containsAtLeast(u8, command, 1, "-a"));
                }
            }).check,
            .check = (struct {
                fn check(_: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    // .windows must be emitted before .command so that
                    // the surface layer sees topology before outgoing
                    // commands trigger further protocol traffic.
                    var windows_idx: ?usize = null;
                    var command_idx: ?usize = null;
                    for (actions, 0..) |action, i| {
                        if (windows_idx == null and action == .windows) windows_idx = i;
                        if (command_idx == null and action == .command) command_idx = i;
                    }
                    try testing.expect(windows_idx != null);
                    try testing.expect(command_idx != null);
                    try testing.expect(windows_idx.? < command_idx.?);
                }
            }).check,
        },
        .{
            .input = .{ .tmux = blockEnd(
                \\Hello, world!
            ) },
            // Moves on to pane_visible for pane 0 (primary)
            .contains_command = "capture-pane",
            .check_command = (struct {
                fn check(_: *Viewer, command: []const u8) anyerror!void {
                    try testing.expect(std.mem.containsAtLeast(u8, command, 1, "-t %0"));
                    try testing.expect(!std.mem.containsAtLeast(u8, command, 1, "-a"));
                }
            }).check,
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    const pane: *Viewer.Pane = v.panes.getEntry(0).?.value_ptr.*;
                    const screen: *Screen = pane.terminal.screens.active;
                    {
                        const str = try screen.dumpStringAlloc(
                            testing.allocator,
                            .{ .history = .{} },
                        );
                        defer testing.allocator.free(str);
                        try testing.expectEqualStrings("Hello, world!", str);
                    }
                    {
                        const str = try screen.dumpStringAlloc(
                            testing.allocator,
                            .{ .active = .{} },
                        );
                        defer testing.allocator.free(str);
                        try testing.expectEqualStrings("", str);
                    }
                }
            }).check,
        },
        .{
            .input = .{ .tmux = blockEnd("") },
            // Moves on to pane_history for pane 0 (alternate)
            .contains_command = "capture-pane",
            .check_command = (struct {
                fn check(_: *Viewer, command: []const u8) anyerror!void {
                    try testing.expect(std.mem.containsAtLeast(u8, command, 1, "-t %0"));
                    try testing.expect(std.mem.containsAtLeast(u8, command, 1, "-a"));
                }
            }).check,
        },
        .{
            .input = .{ .tmux = blockEnd("") },
            // Moves on to pane_visible for pane 0 (alternate)
            .contains_command = "capture-pane",
            .check_command = (struct {
                fn check(_: *Viewer, command: []const u8) anyerror!void {
                    try testing.expect(std.mem.containsAtLeast(u8, command, 1, "-t %0"));
                    try testing.expect(std.mem.containsAtLeast(u8, command, 1, "-a"));
                }
            }).check,
        },
        .{
            .input = .{ .tmux = blockEnd("") },
            // Moves on to pane_history for pane 1 (primary)
            .contains_command = "capture-pane",
            .check_command = (struct {
                fn check(_: *Viewer, command: []const u8) anyerror!void {
                    try testing.expect(std.mem.containsAtLeast(u8, command, 1, "-t %1"));
                    try testing.expect(!std.mem.containsAtLeast(u8, command, 1, "-a"));
                }
            }).check,
        },
        .{
            .input = .{ .tmux = blockEnd("") },
            // Moves on to pane_visible for pane 1 (primary)
            .contains_command = "capture-pane",
            .check_command = (struct {
                fn check(_: *Viewer, command: []const u8) anyerror!void {
                    try testing.expect(std.mem.containsAtLeast(u8, command, 1, "-t %1"));
                    try testing.expect(!std.mem.containsAtLeast(u8, command, 1, "-a"));
                }
            }).check,
        },
        .{
            .input = .{ .tmux = blockEnd("") },
            // Moves on to pane_history for pane 1 (alternate)
            .contains_command = "capture-pane",
            .check_command = (struct {
                fn check(_: *Viewer, command: []const u8) anyerror!void {
                    try testing.expect(std.mem.containsAtLeast(u8, command, 1, "-t %1"));
                    try testing.expect(std.mem.containsAtLeast(u8, command, 1, "-a"));
                }
            }).check,
        },
        .{
            .input = .{ .tmux = blockEnd("") },
            // Moves on to pane_visible for pane 1 (alternate)
            .contains_command = "capture-pane",
            .check_command = (struct {
                fn check(_: *Viewer, command: []const u8) anyerror!void {
                    try testing.expect(std.mem.containsAtLeast(u8, command, 1, "-t %1"));
                    try testing.expect(std.mem.containsAtLeast(u8, command, 1, "-a"));
                }
            }).check,
        },
        .{
            .input = .{ .tmux = blockEnd("") },
            // Completes pane_visible(1, alternate), triggers pane_state
            .contains_command = "list-panes",
        },
        .{
            .input = .{ .tmux = blockEnd("") },
            // pane_state response completes initialization
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    // All panes should now be marked as initialized
                    var it = v.panes.iterator();
                    while (it.next()) |kv| {
                        try testing.expect(kv.value_ptr.*.initialized);
                    }
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .{ .output = .{ .pane_id = 0, .data = "new output" } } },
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    // No output action forwarded — the viewer's pane terminal
                    // is now authoritative (single-terminal architecture).
                    try testing.expectEqual(0, actions.len);
                    // Viewer processes output into its own pane terminal.
                    const pane: *Viewer.Pane = v.panes.getEntry(0).?.value_ptr.*;
                    const screen: *Screen = pane.terminal.screens.active;
                    const str = try screen.dumpStringAlloc(
                        testing.allocator,
                        .{ .active = .{} },
                    );
                    defer testing.allocator.free(str);
                    try testing.expect(std.mem.containsAtLeast(u8, str, 1, "new output"));
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .{ .output = .{ .pane_id = 999, .data = "ignored" } } },
            .check = (struct {
                fn check(_: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    // Output for untracked pane is silently dropped.
                    // No action produced.
                    try testing.expectEqual(0, actions.len);
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .exit },
            .contains_tags = &.{.exit},
        },
    });
}

test "startup session before block" {
    // Verify that %session-changed arriving before %begin/%end
    // still completes startup correctly.
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Session arrives first (reversed order from normal)
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 7,
                .name = "reversed",
            } } },
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    // Session info should be stored
                    try testing.expectEqual(7, v.session_id);
                    // But we haven't finished startup yet (no block)
                    try testing.expect(v.state == .startup);
                    // No commands should be emitted yet
                    try testing.expectEqual(0, actions.len);
                }
            }).check,
        },
        // Block arrives second — this should complete startup
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "refresh-client",
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    // Should now be in command_queue state
                    try testing.expect(v.state == .command_queue);
                    try testing.expectEqual(7, v.session_id);
                }
            }).check,
        },
        // Receive client_size response, which triggers version query
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        // Receive version response
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        .{
            .input = .{ .tmux = .exit },
            .contains_tags = &.{.exit},
        },
    });
}

test "layout change" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Initial startup
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "refresh-client",
        },
        // Receive client_size response, which triggers version query
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        // Receive version response, which triggers list-windows
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        // Receive initial window layout with one pane
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(1, v.windows.items.len);
                    try testing.expectEqual(1, v.panes.count());
                    try testing.expect(v.panes.contains(0));
                }
            }).check,
        },
        // Complete all capture-pane commands for pane 0 (primary and alternate),
        // pane_state, and the trailing title subscription.
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        // Now send a layout_change that splits into two panes
        .{
            .input = .{ .tmux = .{ .layout_change = .{
                .window_id = 0,
                .layout = "e07b,83x44,0,0[83x22,0,0,0,83x21,0,23,2]",
                .visible_layout = "e07b,83x44,0,0[83x22,0,0,0,83x21,0,23,2]",
                .raw_flags = "*",
            } } },
            .contains_tags = &.{.windows},
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    // Should still have 1 window
                    try testing.expectEqual(1, v.windows.items.len);
                    // Should now have 2 panes (0 and 2)
                    try testing.expectEqual(2, v.panes.count());
                    try testing.expect(v.panes.contains(0));
                    try testing.expect(v.panes.contains(2));
                    // Commands should be queued for the new pane (4 capture-pane + 1 pane_state)
                    try testing.expectEqual(5, v.command_queue.len());
                    // Pane 0 was 83x44 before the split. After the layout
                    // change it should be resized to 83x22. The resize is
                    // staged behind any pending output, so flush to apply it.
                    v.flushAllDeferredPanes(null, 0);
                    const pane0 = v.panes.get(0).?;
                    try testing.expectEqual(83, pane0.terminal.cols);
                    try testing.expectEqual(22, pane0.terminal.rows);
                    // Pane 2 is new — created at 83x21.
                    const pane2 = v.panes.get(2).?;
                    try testing.expectEqual(83, pane2.terminal.cols);
                    try testing.expectEqual(21, pane2.terminal.rows);
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .exit },
            .contains_tags = &.{.exit},
        },
    });
}

test "updateColors refreshes existing pane terminal colors live" {
    // A theme change (config reload) must update the colors of panes that
    // ALREADY exist, not just future panes. Before the fix this only updated
    // `self.colors` (consumed at pane creation), so live panes stayed stale
    // until a detach/reattach rebuilt them. ROOTSHELL-TMUX
    // (id=viewer-update-existing-pane-colors)
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Startup handshake through the first window layout with one pane.
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{ .id = 1, .name = "test" } } },
            .contains_command = "refresh-client",
        },
        .{ .input = .{ .tmux = blockEnd("") }, .contains_command = "display-message" },
        .{ .input = .{ .tmux = blockEnd("3.5a") }, .contains_command = "list-windows" },
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    const new_fg: color.RGB = .{ .r = 0x11, .g = 0x22, .b = 0x33 };
                    const new_bg: color.RGB = .{ .r = 0xaa, .g = 0xbb, .b = 0xcc };
                    const new_cursor: color.RGB = .{ .r = 0x77, .g = 0x88, .b = 0x99 };
                    const accent: color.RGB = .{ .r = 0x12, .g = 0x34, .b = 0x56 };
                    try testing.expectEqual(1, v.panes.count());
                    const pane0 = v.panes.get(0).?;
                    // Build a themed palette by tweaking one default entry so we
                    // can prove the palette propagates through changeDefault.
                    var new_palette = pane0.terminal.colors.palette.original.*;
                    new_palette[5] = accent;
                    v.updateColors(new_fg, new_bg, new_cursor, new_palette);
                    // The existing pane terminal (what the child renderer reads)
                    // picked up the full new theme live (bg/fg/cursor/palette).
                    try testing.expectEqual(new_fg, pane0.terminal.colors.foreground.default.?);
                    try testing.expectEqual(new_bg, pane0.terminal.colors.background.default.?);
                    try testing.expectEqual(new_cursor, pane0.terminal.colors.cursor.default.?);
                    try testing.expectEqual(accent, pane0.terminal.colors.palette.current[5]);
                    // And it was marked dirty so the next frame fully rebuilds.
                    try testing.expect(pane0.terminal.flags.dirty.palette);
                    // Future panes inherit the same colors via self.colors.
                    try testing.expectEqual(new_fg, v.colors.foreground.default.?);
                    try testing.expectEqual(new_bg, v.colors.background.default.?);
                    try testing.expectEqual(new_cursor, v.colors.cursor.default.?);
                    try testing.expectEqual(accent, v.colors.palette.current[5]);
                }
            }).check,
        },
        .{ .input = .{ .tmux = .exit }, .contains_tags = &.{.exit} },
    });
}

test "layout change resizes existing pane without structural change" {
    // When a tmux window is resized (e.g. the terminal emulator is
    // resized), tmux sends a %layout-change with the same pane
    // structure but different dimensions. The viewer must resize the
    // pane's shadow terminal to match.
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Initial startup
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "refresh-client",
        },
        // Receive client_size response, which triggers version query
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        // Initial window: single pane at 83x44
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    const pane0 = v.panes.get(0).?;
                    try testing.expectEqual(83, pane0.terminal.cols);
                    try testing.expectEqual(44, pane0.terminal.rows);
                }
            }).check,
        },
        // Complete capture-pane commands for pane 0, pane_state, and the
        // trailing title subscription.
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        // Window resized to 120x50 — same pane, different dimensions
        .{
            .input = .{ .tmux = .{ .layout_change = .{
                .window_id = 0,
                .layout = "acfd,120x50,0,0,0",
                .visible_layout = "acfd,120x50,0,0,0",
                .raw_flags = "*",
            } } },
            .contains_tags = &.{.windows},
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    // Still one pane, no new captures queued
                    try testing.expectEqual(1, v.panes.count());
                    try testing.expect(v.command_queue.empty());
                    // Terminal dimensions must match the new layout once the
                    // staged resize is flushed.
                    v.flushAllDeferredPanes(null, 0);
                    const pane0 = v.panes.get(0).?;
                    try testing.expectEqual(120, pane0.terminal.cols);
                    try testing.expectEqual(50, pane0.terminal.rows);
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .exit },
            .contains_tags = &.{.exit},
        },
    });
}

test "layout_change does not return command when queue not empty" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Initial startup
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "refresh-client",
        },
        // Receive client_size response, which triggers version query
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        // Receive version response, which triggers list-windows
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        // Receive initial window layout with one pane
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expect(!v.command_queue.empty());
                }
            }).check,
        },
        // Do NOT complete capture-pane commands - queue still has commands.
        // Send a layout_change that splits into two panes.
        // This should NOT return a command action since queue was not empty.
        .{
            .input = .{ .tmux = .{ .layout_change = .{
                .window_id = 0,
                .layout = "e07b,83x44,0,0[83x22,0,0,0,83x21,0,23,2]",
                .visible_layout = "e07b,83x44,0,0[83x22,0,0,0,83x21,0,23,2]",
                .raw_flags = "*",
            } } },
            .contains_tags = &.{.windows},
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(2, v.panes.count());
                    // Should not contain a command action
                    for (actions) |action| {
                        try testing.expect(action != .command);
                    }
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .exit },
            .contains_tags = &.{.exit},
        },
    });
}

test "layout_change returns command when queue was empty" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Initial startup
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "refresh-client",
        },
        // Receive client_size response, which triggers version query
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        // Receive version response, which triggers list-windows
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        // Receive initial window layout with one pane
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
        },
        // Complete all capture-pane commands for pane 0, pane_state, and the
        // trailing title subscription.
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        // Queue should now be empty
        .{
            .input = .{ .tmux = blockEnd("") },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expect(v.command_queue.empty());
                }
            }).check,
        },
        // Now send a layout_change that splits into two panes.
        // This should return a command action since we're queuing commands
        // for the new pane and the queue was empty.
        .{
            .input = .{ .tmux = .{ .layout_change = .{
                .window_id = 0,
                .layout = "e07b,83x44,0,0[83x22,0,0,0,83x21,0,23,2]",
                .visible_layout = "e07b,83x44,0,0[83x22,0,0,0,83x21,0,23,2]",
                .raw_flags = "*",
            } } },
            .contains_tags = &.{ .windows, .command },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(2, v.panes.count());
                    try testing.expect(!v.command_queue.empty());
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .exit },
            .contains_tags = &.{.exit},
        },
    });
}

test "window_add queues list_windows when queue empty" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Initial startup
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "refresh-client",
        },
        // Receive client_size response, which triggers version query
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        // Receive version response, which triggers list-windows
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        // Receive initial window layout with one pane
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
        },
        // Complete all capture-pane commands for pane 0, then pane_state
        // and the trailing title subscription.
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        // Queue should now be empty
        .{
            .input = .{ .tmux = blockEnd("") },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expect(v.command_queue.empty());
                }
            }).check,
        },
        // Now send window_add - should trigger list-windows command
        .{
            .input = .{ .tmux = .{ .window_add = .{ .id = 1 } } },
            .contains_command = "list-windows",
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    // Command queue should have list_windows
                    try testing.expect(!v.command_queue.empty());
                    try testing.expectEqual(1, v.command_queue.len());
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .exit },
            .contains_tags = &.{.exit},
        },
    });
}

test "window_add queues list_windows when queue not empty" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Initial startup
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "refresh-client",
        },
        // Receive client_size response, which triggers version query
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        // Receive version response, which triggers list-windows
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        // Receive initial window layout with one pane
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    // Queue should have capture-pane commands
                    try testing.expect(!v.command_queue.empty());
                }
            }).check,
        },
        // Do NOT complete capture-pane commands - queue still has commands.
        // Send window_add - should queue list-windows but NOT return command action
        .{
            .input = .{ .tmux = .{ .window_add = .{ .id = 1 } } },
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    // Should not contain a command action since queue was not empty
                    for (actions) |action| {
                        try testing.expect(action != .command);
                    }
                    // But list_windows should be in the queue
                    try testing.expect(!v.command_queue.empty());
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .exit },
            .contains_tags = &.{.exit},
        },
    });
}

test "session_window_changed queues list_windows when queue empty" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Initial startup
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "refresh-client",
        },
        // Receive client_size response, which triggers version query
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        // Receive version response, which triggers list-windows
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        // Receive initial window layout with one pane
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
        },
        // Complete all capture-pane commands for pane 0, then pane_state
        // and the trailing title subscription.
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        // Queue should now be empty
        .{
            .input = .{ .tmux = blockEnd("") },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expect(v.command_queue.empty());
                }
            }).check,
        },
        // Now send session_window_changed - should trigger list-windows command
        .{
            .input = .{ .tmux = .{ .session_window_changed = .{ .session_id = 1, .window_id = 2 } } },
            .contains_command = "list-windows",
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expect(!v.command_queue.empty());
                    try testing.expectEqual(1, v.command_queue.len());
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .exit },
            .contains_tags = &.{.exit},
        },
    });
}

test "session_window_changed queues list_windows when queue not empty" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Initial startup
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "refresh-client",
        },
        // Receive client_size response, which triggers version query
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        // Receive version response, which triggers list-windows
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        // Receive initial window layout with one pane
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expect(!v.command_queue.empty());
                }
            }).check,
        },
        // Do NOT complete capture-pane commands - queue still has commands.
        // Send session_window_changed - should queue list-windows but NOT return command action
        .{
            .input = .{ .tmux = .{ .session_window_changed = .{ .session_id = 1, .window_id = 2 } } },
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    for (actions) |action| {
                        try testing.expect(action != .command);
                    }
                    try testing.expect(!v.command_queue.empty());
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .exit },
            .contains_tags = &.{.exit},
        },
    });
}

test "window_close queues list_windows when queue empty" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Initial startup
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "refresh-client",
        },
        // Receive client_size response, which triggers version query
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        // Receive version response, which triggers list-windows
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        // Receive initial window layout with one pane
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
        },
        // Complete all capture-pane commands for pane 0, then pane_state
        // and the trailing title subscription.
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        // Queue should now be empty
        .{
            .input = .{ .tmux = blockEnd("") },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expect(v.command_queue.empty());
                }
            }).check,
        },
        // Now send window_close - should trigger list-windows command
        .{
            .input = .{ .tmux = .{ .window_close = .{ .id = 0 } } },
            .contains_command = "list-windows",
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    // Command queue should have list_windows
                    try testing.expect(!v.command_queue.empty());
                    try testing.expectEqual(1, v.command_queue.len());
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .exit },
            .contains_tags = &.{.exit},
        },
    });
}

test "window_close queues list_windows when queue not empty" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Initial startup
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "refresh-client",
        },
        // Receive client_size response, which triggers version query
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        // Receive version response, which triggers list-windows
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        // Receive initial window layout with one pane
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    // Queue should have capture-pane commands
                    try testing.expect(!v.command_queue.empty());
                }
            }).check,
        },
        // Do NOT complete capture-pane commands - queue still has commands.
        // Send window_close - should queue list-windows but NOT return command action
        .{
            .input = .{ .tmux = .{ .window_close = .{ .id = 0 } } },
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    // Should not contain a command action since queue was not empty
                    for (actions) |action| {
                        try testing.expect(action != .command);
                    }
                    // But list_windows should be in the queue
                    try testing.expect(!v.command_queue.empty());
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .exit },
            .contains_tags = &.{.exit},
        },
    });
}

test "refreshWindowList coalesces duplicate list_windows" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Initial startup
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "refresh-client",
        },
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        // Receive initial window layout with one pane
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
        },
        // Complete all capture-pane commands for pane 0, then pane_state
        // and the trailing title subscription.
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        // Queue should now be empty
        .{
            .input = .{ .tmux = blockEnd("") },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expect(v.command_queue.empty());
                }
            }).check,
        },
        // Send window_add — queues list_windows
        .{
            .input = .{ .tmux = .{ .window_add = .{ .id = 1 } } },
            .contains_command = "list-windows",
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(1, v.command_queue.len());
                }
            }).check,
        },
        // Send window_close — should NOT add another list_windows (coalesced)
        .{
            .input = .{ .tmux = .{ .window_close = .{ .id = 0 } } },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    // Still exactly 1 list_windows in the queue (coalesced)
                    try testing.expectEqual(1, v.command_queue.len());
                }
            }).check,
        },
        // Send session_window_changed — should also be coalesced
        .{
            .input = .{ .tmux = .{ .session_window_changed = .{
                .session_id = 1,
                .window_id = 1,
            } } },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    // Still exactly 1 list_windows in the queue (coalesced)
                    try testing.expectEqual(1, v.command_queue.len());
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .exit },
            .contains_tags = &.{.exit},
        },
    });
}

test "two pane flow with pane state" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Initial block_end from attach
        .{ .input = .{ .tmux = blockEnd("") } },
        // Session changed notification
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 0,
                .name = "0",
            } } },
            .contains_command = "refresh-client",
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(0, v.session_id);
                }
            }).check,
        },
        // Receive client_size response, which triggers version query
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        // Receive version response, which triggers list-windows
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        // list-windows output with 2 panes in a vertical split
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 165 79 ca97,165x79,0,0[165x40,0,0,0,165x38,0,41,4] ca97,165x79,0,0[165x40,0,0,0,165x38,0,41,4] bash
            ) },
            .contains_tags = &.{ .windows, .command },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(1, v.windows.items.len);
                    const window = v.windows.items[0];
                    try testing.expectEqual(0, window.id);
                    try testing.expectEqual(165, window.width);
                    try testing.expectEqual(79, window.height);
                    try testing.expectEqual(2, v.panes.count());
                    try testing.expect(v.panes.contains(0));
                    try testing.expect(v.panes.contains(4));
                }
            }).check,
        },
        // capture-pane pane 0 primary history
        .{
            .input = .{ .tmux = blockEnd(
                \\prompt %
                \\prompt %
            ) },
        },
        // capture-pane pane 0 primary visible
        .{
            .input = .{ .tmux = blockEnd(
                \\prompt %
            ) },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    const pane: *Viewer.Pane = v.panes.getEntry(0).?.value_ptr.*;
                    const screen: *Screen = pane.terminal.screens.active;
                    {
                        const str = try screen.dumpStringAlloc(
                            testing.allocator,
                            .{ .history = .{} },
                        );
                        defer testing.allocator.free(str);
                        // History has 2 lines with "prompt %" (padded to screen width)
                        try testing.expect(std.mem.containsAtLeast(u8, str, 2, "prompt %"));
                    }
                    {
                        const str = try screen.dumpStringAlloc(
                            testing.allocator,
                            .{ .active = .{} },
                        );
                        defer testing.allocator.free(str);
                        // ROOTSHELL-TMUX (id=alt-screen-fix): the visible capture is
                        // now STASHED, not replayed here — it is applied to the
                        // correct screen by the trailing pane_state once alternate_on
                        // is known. So the active area is still empty at this point.
                        try testing.expectEqualStrings("", str);
                    }
                }
            }).check,
        },
        // capture-pane pane 0 alternate history (empty)
        .{ .input = .{ .tmux = blockEnd("") } },
        // capture-pane pane 0 alternate visible (empty)
        .{ .input = .{ .tmux = blockEnd("") } },
        // capture-pane pane 4 primary history
        .{
            .input = .{ .tmux = blockEnd(
                \\prompt %
            ) },
        },
        // capture-pane pane 4 primary visible
        .{
            .input = .{ .tmux = blockEnd(
                \\prompt %
            ) },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    const pane: *Viewer.Pane = v.panes.getEntry(4).?.value_ptr.*;
                    const screen: *Screen = pane.terminal.screens.active;
                    {
                        const str = try screen.dumpStringAlloc(
                            testing.allocator,
                            .{ .history = .{} },
                        );
                        defer testing.allocator.free(str);
                        try testing.expectEqualStrings("prompt %", str);
                    }
                    {
                        const str = try screen.dumpStringAlloc(
                            testing.allocator,
                            .{ .active = .{} },
                        );
                        defer testing.allocator.free(str);
                        // ROOTSHELL-TMUX (id=alt-screen-fix): the visible capture is
                        // now STASHED, not replayed here — applied by the trailing
                        // pane_state. So the active area is still empty at this point.
                        try testing.expectEqualStrings("", str);
                    }
                }
            }).check,
        },
        // capture-pane pane 4 alternate history (empty)
        .{ .input = .{ .tmux = blockEnd("") } },
        // capture-pane pane 4 alternate visible (empty). Completing the
        // capture sequence emits the trailing pane_state command, which MUST
        // be session-scoped (`list-panes -s -t $<id>`) so tmux returns panes
        // for every window in the session, not just the current window —
        // otherwise non-active windows' panes never get switched back to
        // their real screen and stay stranded blank (ROOTSHELL-TMUX). The
        // `$0` confirms the session id was threaded into the command.
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "list-panes -s -t $0",
        },
        // list-panes output with terminal state
        .{
            .input = .{ .tmux = blockEnd(
                \\%0;42;0;1;;;0;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;;;0;39;8,16,24,32,40,48,56,64,72,80,88,96,104,112,120,128,136,144,152,160
                \\%4;10;5;1;;;0;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;;;0;37;8,16,24,32,40,48,56,64,72,80,88,96,104,112,120,128,136,144,152,160
            ) },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    // Pane 0: cursor at (42, 0), cursor visible, wraparound on
                    {
                        const pane: *Viewer.Pane = v.panes.getEntry(0).?.value_ptr.*;
                        const t: *Terminal = &pane.terminal;
                        const screen: *Screen = t.screens.get(.primary).?;
                        try testing.expectEqual(42, screen.cursor.x);
                        try testing.expectEqual(0, screen.cursor.y);
                        try testing.expect(t.modes.get(.cursor_visible));
                        try testing.expect(t.modes.get(.wraparound));
                        try testing.expect(!t.modes.get(.insert));
                        try testing.expect(!t.modes.get(.origin));
                        try testing.expect(!t.modes.get(.keypad_keys));
                        try testing.expect(!t.modes.get(.cursor_keys));
                        // The deferred primary visible is applied to the active
                        // primary screen once pane_state lands (alternate_on=0).
                        // ROOTSHELL-TMUX (id=alt-screen-fix)
                        try testing.expectEqual(ScreenSet.Key.primary, t.screens.active_key);
                        const vis = try screen.dumpStringAlloc(
                            testing.allocator,
                            .{ .active = .{} },
                        );
                        defer testing.allocator.free(vis);
                        try testing.expectEqualStrings("prompt %", vis);
                    }
                    // Pane 4: cursor at (10, 5), cursor visible, wraparound on
                    {
                        const pane: *Viewer.Pane = v.panes.getEntry(4).?.value_ptr.*;
                        const t: *Terminal = &pane.terminal;
                        const screen: *Screen = t.screens.get(.primary).?;
                        try testing.expectEqual(10, screen.cursor.x);
                        try testing.expectEqual(5, screen.cursor.y);
                        try testing.expect(t.modes.get(.cursor_visible));
                        try testing.expect(t.modes.get(.wraparound));
                        try testing.expect(!t.modes.get(.insert));
                        try testing.expect(!t.modes.get(.origin));
                        try testing.expect(!t.modes.get(.keypad_keys));
                        try testing.expect(!t.modes.get(.cursor_keys));
                        // The deferred primary visible is applied to the active
                        // primary screen once pane_state lands (alternate_on=0).
                        // ROOTSHELL-TMUX (id=alt-screen-fix)
                        try testing.expectEqual(ScreenSet.Key.primary, t.screens.active_key);
                        const vis = try screen.dumpStringAlloc(
                            testing.allocator,
                            .{ .active = .{} },
                        );
                        defer testing.allocator.free(vis);
                        try testing.expectEqualStrings("prompt %", vis);
                    }
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .exit },
            .contains_tags = &.{.exit},
        },
    });
}

test "layout change preserves other windows on shared arena" {
    // Validates that the shared windows_arena correctly preserves
    // layout data AND window names for unchanged windows when layoutChanged
    // rebuilds. Names live on the same arena as layouts, so the reset in
    // layoutChanged invalidates them too unless they're carried across.
    // ROOTSHELL-TMUX (id=layout-change-preserve-window-name)
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    // Static storage for the pre-reset name pointers. Comparing CONTENTS alone
    // can't fail reliably: a dangling slice keeps pointing into the arena's
    // retained pages, and whether the reused bytes actually land on the old
    // name depends on allocation alignment (in this two-window fixture the
    // 8-aligned Layout allocations happen to skip the byte-aligned names).
    // The invariant we actually need is that each name was RE-HOMED onto the
    // fresh arena, which the pointer check tests directly and deterministically.
    const Captured = struct {
        var ptr0: usize = 0;
        var ptr1: usize = 0;
    };
    Captured.ptr0 = 0;
    Captured.ptr1 = 0;

    try testViewer(&viewer, &.{
        // Initial startup
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "refresh-client",
        },
        // Receive client_size response, which triggers version query
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        // Two windows: @0 with pane 0, @1 with pane 1
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 80 24 b25d,80x24,0,0,0 b25d,80x24,0,0,0 bash
                \\$0 @1 0 1 0 %1 80 24 b25e,80x24,0,0,1 b25e,80x24,0,0,1 vim
            ) },
            .contains_tags = &.{ .windows, .command },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(2, v.windows.items.len);
                    try testing.expectEqual(0, v.windows.items[0].id);
                    try testing.expectEqual(1, v.windows.items[1].id);
                    try testing.expectEqual(2, v.panes.count());
                    try testing.expectEqualStrings("bash", v.windows.items[0].name);
                    try testing.expectEqualStrings("vim", v.windows.items[1].name);
                    Captured.ptr0 = @intFromPtr(v.windows.items[0].name.ptr);
                    Captured.ptr1 = @intFromPtr(v.windows.items[1].name.ptr);
                }
            }).check,
        },
        // Complete all capture-pane commands for pane 0 and pane 1
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        // Now send a layout_change for window @0 that splits it
        .{
            .input = .{ .tmux = .{ .layout_change = .{
                .window_id = 0,
                .layout = "e07b,83x44,0,0[83x22,0,0,0,83x21,0,23,2]",
                .visible_layout = "e07b,83x44,0,0[83x22,0,0,0,83x21,0,23,2]",
                .raw_flags = "*",
            } } },
            .contains_tags = &.{.windows},
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    // Should still have 2 windows
                    try testing.expectEqual(2, v.windows.items.len);
                    // Window @0 should now have a vertical split
                    try testing.expect(v.windows.items[0].layout.content == .vertical);
                    // Window @1 should still be a single pane with id 1
                    try testing.expectEqual(1, v.windows.items[1].layout.content.pane);
                    // Pane count should now be 3 (0, 1, 2)
                    try testing.expectEqual(3, v.panes.count());

                    // Both names must survive the arena reset, and must have
                    // been re-homed onto the fresh arena rather than left
                    // pointing at the retained (now reusable) pages. The
                    // pointer check is the load-bearing one; see the comment
                    // at the top of this test.
                    // ROOTSHELL-TMUX (id=layout-change-preserve-window-name)
                    try testing.expectEqualStrings("bash", v.windows.items[0].name);
                    try testing.expectEqualStrings("vim", v.windows.items[1].name);
                    try testing.expect(Captured.ptr0 != 0 and Captured.ptr1 != 0);
                    try testing.expect(
                        @intFromPtr(v.windows.items[0].name.ptr) != Captured.ptr0,
                    );
                    try testing.expect(
                        @intFromPtr(v.windows.items[1].name.ptr) != Captured.ptr1,
                    );

                    // The changed window tracks the size tmux resolved, so the
                    // ensure_window op stops reporting a stale (larger) size
                    // after a foreign client clamps the session.
                    // ROOTSHELL-TMUX (id=layout-change-track-window-size)
                    try testing.expectEqual(83, v.windows.items[0].width);
                    try testing.expectEqual(44, v.windows.items[0].height);
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .exit },
            .contains_tags = &.{.exit},
        },
    });
}

test "Action.format preserves normal formatting for command action" {
    // Regression guard: non-output actions should still format
    // their payload contents normally.
    const action: Viewer.Action = .{ .command = "list-windows\n" };

    var builder: std.Io.Writer.Allocating = .init(testing.allocator);
    defer builder.deinit();
    try action.format(&builder.writer);
    const result = builder.writer.buffered();

    try testing.expect(std.mem.indexOf(u8, result, "command") != null);
    try testing.expect(std.mem.indexOf(u8, result, "list-windows") != null);
}

test "Action.format handles exit action" {
    const action: Viewer.Action = .exit;

    var builder: std.Io.Writer.Allocating = .init(testing.allocator);
    defer builder.deinit();
    try action.format(&builder.writer);
    const result = builder.writer.buffered();

    try testing.expect(std.mem.indexOf(u8, result, "exit") != null);
}

test "window_pane_changed produces focus action" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Initial startup
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "refresh-client",
        },
        // Receive client_size response, which triggers version query
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        // Receive version response, which triggers list-windows
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        // Receive initial window layout with two panes
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 027b,83x44,0,0[83x20,0,0,0,83x23,0,21,1] 027b,83x44,0,0[83x20,0,0,0,83x23,0,21,1] bash
            ) },
            .contains_tags = &.{ .windows, .command },
        },
        // Complete all capture-pane commands (4 per pane × 2 panes = 8),
        // then pane_state and the trailing title subscription.
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        // Queue should now be empty
        .{
            .input = .{ .tmux = blockEnd("") },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expect(v.command_queue.empty());
                }
            }).check,
        },
        // Send window_pane_changed - should produce .focus action
        .{
            .input = .{ .tmux = .{ .window_pane_changed = .{
                .window_id = 0,
                .pane_id = 1,
            } } },
            .contains_tags = &.{.focus},
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(@as(usize, 1), v.windows.items[0].active_pane_id);
                    var found = false;
                    for (actions) |action| {
                        if (action == .focus) {
                            try testing.expectEqual(@as(usize, 0), action.focus.window_id);
                            try testing.expectEqual(@as(usize, 1), action.focus.pane_id);
                            found = true;
                        }
                    }
                    try testing.expect(found);
                }
            }).check,
        },
    });
}

test "window_pane_changed for untracked pane refreshes window list" {
    // ROOTSHELL-TMUX (id=viewer-pane-changed-untracked): a
    // %window-pane-changed naming a pane we don't track yet (it raced ahead
    // of the layout refresh) must NOT record the id or emit focus for the
    // ghost pane; it re-queries list-windows instead.
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Initial startup
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "refresh-client",
        },
        // Receive client_size response, which triggers version query
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        // Receive version response, which triggers list-windows
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        // Receive initial window layout with one pane
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
        },
        // Complete all capture-pane commands for pane 0, then pane_state
        // and the trailing title subscription.
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        // Queue should now be empty
        .{
            .input = .{ .tmux = blockEnd("") },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expect(v.command_queue.empty());
                }
            }).check,
        },
        // window_pane_changed for a pane we never tracked: no focus action,
        // active pane untouched, list-windows re-queried.
        .{
            .input = .{ .tmux = .{ .window_pane_changed = .{
                .window_id = 0,
                .pane_id = 99,
            } } },
            .contains_command = "list-windows",
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(@as(usize, 0), v.windows.items[0].active_pane_id);
                    for (actions) |action| try testing.expect(action != .focus);
                }
            }).check,
        },
    });
}

test "forceResync drops buffered pane responses" {
    // ROOTSHELL-TMUX (id=viewer-force-resync-drop-responses): panes survive a
    // live resync, so query replies buffered before the desync must be dropped
    // or they'd flush as stale bytes into the pane app after recovery.
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Initial startup
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "refresh-client",
        },
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
        },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = blockEnd("") },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expect(v.command_queue.empty());
                }
            }).check,
        },
    });

    const pane = viewer.panes.get(0).?;
    Viewer.paneWritePty(&pane.stream.handler, "\x1b[?0u");
    try testing.expectEqual(@as(usize, 1), pane.responses.items.len);

    viewer.forceResync();
    try testing.expect(viewer.isResyncing());
    try testing.expectEqual(@as(usize, 0), pane.responses.items.len);
}

test "forceReset recaptures every pane on the resync rebuild" {
    // ROOTSHELL-TMUX (id=viewer-force-reset): a full reset for a lossy discard
    // re-captures EVERY existing pane (recovering dropped %output) while reusing
    // panes by id (no flicker). syncLayouts honors the per-pane reset_recapture
    // flag and queues capture-pane for the reused pane; the flag is consumed. The
    // reset also re-arms the title subscription so tmux re-pushes current titles.
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try driveStartupOneWindow(&viewer);
    try acknowledgeClientSize(&viewer, 80, 24);
    try testing.expect(viewer.panes.contains(0));
    // Startup already issued the title subscription once.
    try testing.expect(viewer.title_subscription_queued);

    viewer.forceReset();
    try testing.expect(viewer.isResyncing());
    try testing.expect(viewer.panes.get(0).?.reset_recapture);
    try testing.expect(!viewer.title_subscription_queued);

    // Probe marker reply → live reset requests topology directly, reusing
    // the already-valid size/version/pause/color metadata.
    const marker_actions = viewer.next(.{ .tmux = blockEnd(Viewer.resync_marker ++ " $0") });
    try testing.expectEqual(.command_queue, viewer.state);
    try testing.expect(std.mem.indexOf(u8, firstCommandAction(marker_actions).?, "list-windows") != null);

    // Same window @0 / pane %0 is reused by id. Only ONE incremental recovery
    // command is queued, and titles remain deferred until this window is ready.
    try testViewer(&viewer, &.{
        .{
            .input = .{ .tmux = blockEnd("$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash") },
            .contains_command = "capture-pane",
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expect(!v.panes.get(0).?.reset_recapture);
                    try testing.expect(v.panes.get(0).?.recovery_pending);
                    try testing.expectEqual(@as(usize, 1), v.command_queue.len());
                    try testing.expect(!v.title_subscription_queued);
                }
            }).check,
        },
    });

    // Four captures + window-scoped state make this window live, then titles
    // are restored. The scheduler leaves no background work for one window.
    var guard: usize = 0;
    while (!viewer.command_queue.empty() or viewer.command_in_flight) {
        _ = viewer.next(.{ .tmux = blockEnd("") });
        guard += 1;
        if (guard > 20) return error.TestDrainStuck;
    }
    try testing.expect(viewer.panes.get(0).?.initialized);
    try testing.expect(!viewer.panes.get(0).?.recovery_pending);
    try testing.expect(viewer.title_subscription_queued);
    try testing.expectEqual(@as(usize, 0), viewer.recovery_jobs.items.len);
}

test "live reset resends a client size newer than the last acknowledgement" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);
    try acknowledgeClientSize(&viewer, 80, 24);

    // Model a rotation/keyboard resize queued immediately before the discard.
    // forceReset drops that unsent command, but retains the newer dimensions.
    viewer.setClientSize(132, 43);
    try testing.expectEqual(@as(usize, 1), viewer.command_queue.len());
    try testing.expect(!viewer.command_in_flight);
    viewer.forceReset();
    try testing.expect(viewer.command_queue.empty());

    var actions = viewer.next(.{ .tmux = blockEnd(Viewer.resync_marker ++ " $0") });
    try testing.expectEqualStrings(
        "refresh-client -C 132x43 -f pause-after=200,new-layouts\n",
        firstCommandAction(actions).?,
    );

    // The size acknowledgement must precede topology/capture so every pane is
    // rebuilt against tmux's newly resolved geometry.
    actions = viewer.next(.{ .tmux = blockEnd("") });
    try testing.expect(std.mem.indexOf(u8, firstCommandAction(actions).?, "list-windows") != null);
    try testing.expectEqual(@as(size.CellCountInt, 132), viewer.last_applied_client_size.?.cols);
    try testing.expectEqual(@as(size.CellCountInt, 43), viewer.last_applied_client_size.?.rows);
}

test "retry window state completes recovery without another state command" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupTwoWindows(&viewer);

    const pane = viewer.panes.get(1).?;
    pane.initialized = false;
    pane.recovery_pending = true;
    try viewer.recovery_jobs.append(testing.allocator, .{
        .window_id = 1,
        .pane_id = 1,
        .completed = 4,
    });
    viewer.recovery_started = .now(testing.io, .awake);
    try viewer.queueRecoveryCommands(&.{.{ .window_pane_state = 1 }});
    viewer.recovery_queued = .{
        .window_id = 1,
        .pane_id = null,
        .step = 4,
    };
    viewer.command_in_flight = true;

    var render_mutex: std.Io.Mutex = .init;
    var dummy_ctx: u8 = 0;
    const wake_fn = struct {
        fn wake(_: ?*anyopaque) void {}
    }.wake;
    const osc_post_fn = struct {
        fn post(_: ?*anyopaque, _: Viewer.PaneOscEvent) void {}
    }.post;
    pane.attachRenderer(&render_mutex, &dummy_ctx, wake_fn, &dummy_ctx, osc_post_fn);
    defer pane.detachRenderer();

    const pane_state =
        \\%1;0;0;1;;0;0;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;0;0;0;23;8,16
    ;

    // Exercise the real pump: the first scoped state times out on the renderer
    // lock and queues two visible retries plus another state command. Clearing
    // recovery_queued for the original completion must not make the scheduler
    // classify that retry suffix as an ordinary interruption and rewind the
    // completed capture boundary.
    render_mutex.lockUncancelable(testing.io);
    var actions = viewer.next(.{ .tmux = blockEnd(pane_state) });
    render_mutex.unlock(testing.io);
    try testing.expectEqual(@as(u3, 4), viewer.recovery_jobs.items[0].completed);
    try testing.expectEqual(@as(usize, 3), viewer.command_queue.len());
    try testing.expect(std.mem.indexOf(u8, firstCommandAction(actions).?, "capture-pane") != null);

    actions = viewer.next(.{ .tmux = blockEnd("") });
    try testing.expect(std.mem.indexOf(u8, firstCommandAction(actions).?, "capture-pane") != null);
    actions = viewer.next(.{ .tmux = blockEnd("") });
    try testing.expect(std.mem.startsWith(u8, firstCommandAction(actions).?, "list-panes -t @1 "));
    actions = viewer.next(.{ .tmux = blockEnd(pane_state) });

    try testing.expect(viewer.recovery_jobs.items.len == 0);
    try testing.expect(viewer.recovery_started == null);
    try testing.expect(viewer.command_queue.empty());
    try testing.expect(firstCommandAction(actions) == null);
}

test "recovery color reports do not rewind completed panes in the same window" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    viewer.colors.foreground.default = .{ .r = 0x11, .g = 0x22, .b = 0x33 };
    viewer.colors.background.default = .{ .r = 0x44, .g = 0x55, .b = 0x66 };
    try viewer.recovery_jobs.appendSlice(testing.allocator, &.{
        .{ .window_id = 0, .pane_id = 0, .completed = 4 },
        .{ .window_id = 0, .pane_id = 2, .colors_before_capture = true },
    });

    // Pane A is already captured when pane B queues both cold-resume color
    // reports. A second pump while those reports occupy the queue must retain
    // A's completed boundary instead of resetting it to history.
    try viewer.ensureRecoveryCommandQueued();
    try testing.expectEqual(@as(usize, 2), viewer.command_queue.len());
    try testing.expectEqual(@as(u3, 4), viewer.recovery_jobs.items[0].completed);
    try viewer.ensureRecoveryCommandQueued();
    try testing.expectEqual(@as(u3, 4), viewer.recovery_jobs.items[0].completed);

    var owners = viewer.command_owners.iterator(.forward);
    while (owners.next()) |owner| {
        try testing.expectEqual(Viewer.CommandOwner.recovery, owner.*);
    }
}

test "recovery history lock retry retains scheduler ownership" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    const pane = viewer.panes.get(0).?;
    pane.initialized = false;
    pane.recovery_pending = true;
    try viewer.recovery_jobs.append(testing.allocator, .{
        .window_id = 0,
        .pane_id = 0,
    });
    try viewer.queueRecoveryCommands(&.{.{ .pane_history = .{
        .id = 0,
        .screen_key = .primary,
    } }});
    viewer.recovery_queued = .{
        .window_id = 0,
        .pane_id = 0,
        .step = 0,
    };
    viewer.command_in_flight = true;

    var render_mutex: std.Io.Mutex = .init;
    var dummy_ctx: u8 = 0;
    const wake_fn = struct {
        fn wake(_: ?*anyopaque) void {}
    }.wake;
    const osc_post_fn = struct {
        fn post(_: ?*anyopaque, _: Viewer.PaneOscEvent) void {}
    }.post;
    pane.attachRenderer(&render_mutex, &dummy_ctx, wake_fn, &dummy_ctx, osc_post_fn);
    defer pane.detachRenderer();

    // The scheduler's primary-history result times out on the renderer lock.
    // Its history/visible/state retry suffix must inherit recovery ownership,
    // so the pump preserves step 1 instead of rewinding the job to step 0.
    render_mutex.lockUncancelable(testing.io);
    var actions = viewer.next(.{ .tmux = blockEnd("HISTORY") });
    render_mutex.unlock(testing.io);
    try testing.expectEqual(@as(u3, 1), viewer.recovery_jobs.items[0].completed);
    try testing.expectEqual(@as(usize, 3), viewer.command_queue.len());
    var owners = viewer.command_owners.iterator(.forward);
    while (owners.next()) |owner| {
        try testing.expectEqual(Viewer.CommandOwner.recovery, owner.*);
    }
    try testing.expect(std.mem.indexOf(u8, firstCommandAction(actions).?, "capture-pane") != null);

    // Drain the owned retry suffix. Its session-scoped state intentionally
    // cannot release a recovery pane; after it acks, the scheduler advances
    // directly to the original step 1 visible capture.
    actions = viewer.next(.{ .tmux = blockEnd("HISTORY") });
    try testing.expect(std.mem.indexOf(u8, firstCommandAction(actions).?, "capture-pane") != null);
    actions = viewer.next(.{ .tmux = blockEnd("VISIBLE") });
    try testing.expect(std.mem.startsWith(u8, firstCommandAction(actions).?, "list-panes -s "));
    actions = viewer.next(.{ .tmux = blockEnd("") });
    try testing.expectEqual(@as(u3, 1), viewer.recovery_jobs.items[0].completed);
    try testing.expectEqual(@as(u3, 1), viewer.recovery_queued.?.step);
    try testing.expect(std.mem.indexOf(u8, firstCommandAction(actions).?, "capture-pane") != null);
}

test "incremental pane reports colors before its first recovery capture" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    viewer.colors.foreground.default = .{ .r = 0x11, .g = 0x22, .b = 0x33 };
    viewer.colors.background.default = .{ .r = 0x44, .g = 0x55, .b = 0x66 };
    viewer.recovery_new_panes_incrementally = true;

    // Model a split created while another recovery is active. Its color
    // reports must lead the incremental capture sequence, not trail the final
    // pane-state response after an app's query has already gone unanswered.
    var layout_arena: ArenaAllocator = .init(testing.allocator);
    defer layout_arena.deinit();
    const split_windows = [_]Viewer.Window{.{
        .id = 0,
        .width = 83,
        .height = 44,
        .layout = try Layout.parse(
            layout_arena.allocator(),
            "83x44,0,0[83x22,0,0,0,83x21,0,23,2]",
        ),
    }};
    try viewer.syncLayouts(&split_windows);
    const pane2 = viewer.panes.get(2).?;
    pane2.clearPendingAttach();

    try testing.expectEqual(@as(usize, 1), viewer.recovery_jobs.items.len);
    try testing.expectEqual(@as(usize, 2), viewer.recovery_jobs.items[0].pane_id);
    try testing.expectEqual(@as(usize, 2), viewer.command_queue.len());
    try testing.expect(viewer.recovery_queued == null);

    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const fg_command = (try viewer.takePendingCommand(arena.allocator())).?;
    try testing.expect(std.mem.indexOf(u8, fg_command, "\\033]10;") != null);
    var actions = viewer.next(.{ .tmux = blockEnd("") });
    try testing.expect(std.mem.indexOf(u8, firstCommandAction(actions).?, "\\033]11;") != null);
    actions = viewer.next(.{ .tmux = blockEnd("") });
    try testing.expect(std.mem.indexOf(u8, firstCommandAction(actions).?, "capture-pane") != null);
    try testing.expect(std.mem.indexOf(u8, firstCommandAction(actions).?, "-t %2") != null);
}

test "pane move rewinds partial recovery and invalidates its in-flight capture" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupTwoWindows(&viewer);

    try viewer.recovery_jobs.append(testing.allocator, .{
        .window_id = 0,
        .pane_id = 0,
        .completed = 1,
    });
    viewer.recovery_queued = .{
        .window_id = 0,
        .pane_id = 0,
        .step = 1,
    };

    var layout_arena: ArenaAllocator = .init(testing.allocator);
    defer layout_arena.deinit();
    const moved_windows = [_]Viewer.Window{
        .{
            .id = 0,
            .width = 80,
            .height = 24,
            .layout = try Layout.parse(layout_arena.allocator(), "80x24,0,0,1"),
        },
        .{
            .id = 1,
            .width = 80,
            .height = 24,
            .layout = try Layout.parse(layout_arena.allocator(), "80x24,0,0,0"),
        },
    };
    try viewer.syncLayouts(&moved_windows);

    try testing.expectEqual(@as(usize, 1), viewer.recovery_jobs.items[0].window_id);
    try testing.expectEqual(@as(u3, 0), viewer.recovery_jobs.items[0].completed);
    try testing.expect(viewer.recovery_queued.?.preempted);

    // The reply from the old window boundary is drained but not applied or
    // counted. Recovery in @1 must restart at primary history.
    viewer.completeRecoveryCommand(.{ .pane_visible = .{
        .id = 0,
        .screen_key = .primary,
    } });

    try testing.expect(viewer.recovery_queued == null);
    try testing.expectEqual(@as(usize, 1), viewer.recovery_jobs.items[0].window_id);
    try testing.expectEqual(@as(u3, 0), viewer.recovery_jobs.items[0].completed);
    try viewer.ensureRecoveryCommandQueued();
    try testing.expectEqual(@as(usize, 0), viewer.recovery_queued.?.pane_id.?);
    try testing.expectEqual(@as(u3, 0), viewer.recovery_queued.?.step);
}

test "in-flight window state cannot release a newly added recovery pane" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    const pane0 = viewer.panes.get(0).?;
    pane0.initialized = false;
    pane0.recovery_pending = true;
    try viewer.recovery_jobs.append(testing.allocator, .{
        .window_id = 0,
        .pane_id = 0,
        .completed = 4,
    });
    viewer.recovery_queued = .{
        .window_id = 0,
        .pane_id = null,
        .step = 4,
    };
    viewer.recovery_new_panes_incrementally = true;

    // A split arrives after @0's state command was sent. The new %2 pane is in
    // the response's current layout, but its recovery job has captured nothing.
    var layout_arena: ArenaAllocator = .init(testing.allocator);
    defer layout_arena.deinit();
    const split_windows = [_]Viewer.Window{.{
        .id = 0,
        .width = 83,
        .height = 44,
        .layout = try Layout.parse(
            layout_arena.allocator(),
            "83x44,0,0[83x22,0,0,0,83x21,0,23,2]",
        ),
    }};
    try viewer.syncLayouts(&split_windows);
    const pane2 = viewer.panes.get(2).?;
    pane2.clearPendingAttach();

    try testing.expectEqual(@as(usize, 2), viewer.recovery_jobs.items.len);
    try testing.expect(viewer.paneIncludedInStateCompletion(0, pane0, 0));
    try testing.expect(!viewer.paneIncludedInStateCompletion(2, pane2, 0));

    // Model the old response applying only to %0. %2 must keep the window job
    // alive and become the scheduler's next history capture.
    pane0.initialized = true;
    pane0.recovery_pending = false;
    viewer.completeRecoveryCommand(.{ .window_pane_state = 0 });
    try testing.expect(viewer.recovery_queued == null);
    try testing.expectEqual(@as(usize, 2), viewer.recovery_jobs.items.len);
    try testing.expect(pane2.recovery_pending);
    try testing.expect(!pane2.initialized);

    try viewer.ensureRecoveryCommandQueued();
    try testing.expectEqual(@as(usize, 2), viewer.recovery_queued.?.pane_id.?);
    try testing.expectEqual(@as(u3, 0), viewer.recovery_queued.?.step);
}

test "reprioritizing recovery rewinds a preempted partial pane" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupTwoWindows(&viewer);

    try viewer.recovery_jobs.appendSlice(testing.allocator, &.{
        .{ .window_id = 0, .pane_id = 0, .completed = 1 },
        .{ .window_id = 1, .pane_id = 1 },
    });
    viewer.recovery_queued = .{
        .window_id = 0,
        .pane_id = 0,
        .step = 1,
    };

    // The visible capture for %0 was already in flight when @1 became active.
    // Its earlier history snapshot cannot be paired with this late reply after
    // @1 recovery, so both pieces are discarded as job progress and %0 must
    // begin again at primary history.
    viewer.prioritizeRecoveryWindow(1);
    try testing.expectEqual(@as(u3, 0), viewer.recovery_jobs.items[0].completed);
    try testing.expect(viewer.recovery_queued.?.preempted);

    viewer.completeRecoveryCommand(.{ .pane_visible = .{
        .id = 0,
        .screen_key = .primary,
    } });
    try testing.expect(viewer.recovery_queued == null);
    try testing.expectEqual(@as(u3, 0), viewer.recovery_jobs.items[0].completed);

    // Once the priority window is gone, the displaced pane restarts with its
    // history command rather than resuming at the stale visible step.
    _ = viewer.recovery_jobs.orderedRemove(1);
    viewer.recovery_priority_window = null;
    try viewer.ensureRecoveryCommandQueued();
    try testing.expectEqual(@as(u3, 0), viewer.recovery_queued.?.step);
    try testing.expectEqual(@as(usize, 0), viewer.recovery_queued.?.pane_id.?);
}

test "ordinary tracked work rewinds an interrupted partial pane" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupTwoWindows(&viewer);

    try viewer.recovery_jobs.append(testing.allocator, .{
        .window_id = 0,
        .pane_id = 0,
        .completed = 2,
    });
    try viewer.queueRelayedPaneCommand("display-message -p interrupted\n");

    // A user/query/resize/topology command already owns the next command
    // boundary. The pane stays gated during it, so its earlier primary
    // history+visible pair cannot safely be reused afterward.
    try viewer.ensureRecoveryCommandQueued();
    try testing.expect(viewer.recovery_queued == null);
    try testing.expectEqual(@as(u3, 0), viewer.recovery_jobs.items[0].completed);
}

test "continue for a recovering pane does not rewind its partial capture" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    const pane = viewer.panes.get(0).?;
    pane.initialized = false;
    pane.recovery_pending = true;
    try viewer.recovery_jobs.append(testing.allocator, .{
        .window_id = 0,
        .pane_id = 0,
        .completed = 2,
    });

    // %pause always needs a continue, but an uninitialized recovery pane does
    // not need a separate pause-recapture batch. The continue is recovery-owned
    // liveness work and must not invalidate the history/visible pair already
    // captured by the scheduler.
    const actions = viewer.next(.{ .tmux = .{ .pause = .{ .pane_id = 0 } } });
    try testing.expectEqual(@as(u3, 2), viewer.recovery_jobs.items[0].completed);
    try testing.expectEqual(@as(usize, 1), viewer.command_queue.len());
    try testing.expect(std.mem.startsWith(
        u8,
        firstCommandAction(actions).?,
        "refresh-client -A '%0:continue'",
    ));
}

test "history capture does not expose an intermediate redraw" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    const pane = viewer.panes.get(0).?;
    pane.initialized = false;
    const S = struct {
        var wakes: usize = 0;
        fn wake(_: ?*anyopaque) void {
            wakes += 1;
        }
        fn post(_: ?*anyopaque, _: Viewer.PaneOscEvent) void {}
    };
    S.wakes = 0;
    var render_mutex: std.Io.Mutex = .init;
    var dummy_ctx: u8 = 0;
    pane.attachRenderer(&render_mutex, &dummy_ctx, S.wake, &dummy_ctx, S.post);
    defer pane.detachRenderer();

    try viewer.receivedPaneHistory(.primary, 0, "saved history", .ordinary);
    try testing.expectEqual(@as(usize, 0), S.wakes);

    // Sanity-check the installed callback: only the final state boundary should
    // invoke this in the real capture sequence.
    pane.wake();
    try testing.expectEqual(@as(usize, 1), S.wakes);
}

test "prioritized reset makes the selected window ready before background windows" {
    // ROOTSHELL-TMUX (id=viewer-active-first-recovery): selected-ready latency
    // must not grow with the number/history size of background tabs. Recovery
    // keeps exactly one capture command queued and applies window-scoped state
    // before starting the next window.
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupTwoWindows(&viewer);
    try acknowledgeClientSize(&viewer, 80, 24);

    viewer.forceResetPrioritized(1);
    const marker_actions = viewer.next(.{ .tmux = blockEnd(Viewer.resync_marker ++ " $0") });
    try testing.expect(std.mem.indexOf(u8, firstCommandAction(marker_actions).?, "list-windows") != null);

    const topology =
        \\$0 @0 1 0 0 %0 80 24 b25d,80x24,0,0,0 b25d,80x24,0,0,0 bash
        \\$0 @1 0 1 0 %1 80 24 b25e,80x24,0,0,1 b25e,80x24,0,0,1 codex
    ;
    var actions = viewer.next(.{ .tmux = blockEnd(topology) });
    try testing.expect(std.mem.indexOf(u8, firstCommandAction(actions).?, "-t %1") != null);
    try testing.expectEqual(@as(usize, 1), viewer.command_queue.len());
    try testing.expect(viewer.panes.get(0).?.recovery_pending);
    try testing.expect(viewer.panes.get(1).?.recovery_pending);
    try testing.expect(!viewer.title_subscription_queued);

    // Finish %1's four captures. Every intermediate command stays on %1;
    // the fifth command is state scoped to @1, never the whole session.
    for (0..4) |step| {
        actions = viewer.next(.{ .tmux = blockEnd("") });
        const cmd = firstCommandAction(actions).?;
        if (step < 3) {
            try testing.expect(std.mem.indexOf(u8, cmd, "-t %1") != null);
        } else {
            try testing.expect(std.mem.startsWith(u8, cmd, "list-panes -t @1 "));
        }
        try testing.expectEqual(@as(usize, 1), viewer.command_queue.len());
    }

    // Window @1 is now interactive. @0 remains gated until its own complete
    // capture; titles are restored between selected and background recovery.
    actions = viewer.next(.{ .tmux = blockEnd("") });
    try testing.expect(std.mem.indexOf(u8, firstCommandAction(actions).?, "refresh-client -B") != null);
    try testing.expect(viewer.panes.get(1).?.initialized);
    try testing.expect(!viewer.panes.get(1).?.recovery_pending);
    try testing.expect(!viewer.panes.get(0).?.initialized);
    try testing.expect(viewer.panes.get(0).?.recovery_pending);
    try testing.expect(viewer.title_subscription_queued);

    // Once the title refresh acks, background recovery advances one command.
    actions = viewer.next(.{ .tmux = blockEnd("") });
    try testing.expect(std.mem.indexOf(u8, firstCommandAction(actions).?, "-t %0") != null);
    try testing.expectEqual(@as(usize, 1), viewer.command_queue.len());
}

test "select-window reprioritizes discard recovery at the next command boundary" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupTwoWindows(&viewer);
    try acknowledgeClientSize(&viewer, 80, 24);

    viewer.forceResetPrioritized(1);
    _ = viewer.next(.{ .tmux = blockEnd(Viewer.resync_marker ++ " $0") });
    const topology =
        \\$0 @0 1 0 0 %0 80 24 b25d,80x24,0,0,0 b25d,80x24,0,0,0 bash
        \\$0 @1 0 1 0 %1 80 24 b25e,80x24,0,0,1 b25e,80x24,0,0,1 codex
    ;
    var actions = viewer.next(.{ .tmux = blockEnd(topology) });
    try testing.expect(std.mem.indexOf(u8, firstCommandAction(actions).?, "-t %1") != null);

    // The active %1 capture is never canceled. The exact Rootshell tab-select
    // command queues behind it and changes the scheduler preference to @0.
    try viewer.queueRelayedPaneCommand("select-window -t @0\n");
    try testing.expectEqual(@as(usize, 2), viewer.command_queue.len());
    actions = viewer.next(.{ .tmux = blockEnd("") });
    try testing.expectEqualStrings("select-window -t @0\n", firstCommandAction(actions).?);

    // After select-window acks, recovery jumps to @0 rather than issuing %1's
    // second capture. There is still only one recovery command in the queue.
    actions = viewer.next(.{ .tmux = blockEnd("") });
    try testing.expect(std.mem.indexOf(u8, firstCommandAction(actions).?, "-t %0") != null);
    try testing.expectEqual(@as(usize, 1), viewer.command_queue.len());
}

test "a new client renegotiates everything and recaptures panes" {
    // ROOTSHELL-TMUX (id=viewer-new-client)
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);
    try acknowledgeClientSize(&viewer, 80, 24);

    viewer.colors.foreground.default = .{ .r = 1, .g = 2, .b = 3 };
    // The link drops, possibly more than once, then a new client starts.
    viewer.restartForNewClient(true);
    viewer.restartForNewClient(true);
    try testing.expect(viewer.awaiting_client);
    try testing.expect(viewer.panes.contains(0));
    // A command queued meanwhile must not displace the handshake.
    try viewer.queueUserCommand("select-pane -t %0\n");
    viewer.restartForNewClient(false);
    try testing.expect(!viewer.awaiting_client);
    try testing.expect(viewer.command_queue.empty());
    try viewer.queueUserCommand("select-pane -t %0\n");

    // Its startup handshake is not the answer to our probe, and input would
    // desync the FIFO until that arrives.
    try testing.expectEqual(@as(usize, 0), viewer.next(.{ .tmux = blockEnd("") }).len);
    try testing.expectEqual(@as(usize, 0), viewer.next(.{ .tmux = .{
        .session_changed = .{ .id = 7, .name = "other" },
    } }).len);
    try testing.expect(viewer.input_suspended);

    var actions = viewer.next(.{ .tmux = blockEnd(Viewer.resync_marker ++ " $7") });
    try testing.expectEqual(@as(usize, 7), actions[0].session_info.id);
    try testing.expectEqualStrings("other", actions[0].session_info.name);
    // No size: the app sends them all once the windows are known.
    try testing.expectEqualStrings(
        "refresh-client -f " ++ CLIENT_FLAGS ++ "\n",
        firstCommandAction(actions).?,
    );
    // Ids may be reused by a restarted server: nothing until its topology is in.
    try testing.expect(viewer.input_suspended);
    const queued = viewer.command_queue.len();
    try viewer.queueRelayedPaneCommand("kill-pane -t %0\n");
    try testing.expectEqual(@as(usize, 0), viewer.next(.{ .tmux = .{ .window_add = .{ .id = 5 } } }).len);
    try testing.expectEqual(queued, viewer.command_queue.len());
    actions = viewer.next(.{ .tmux = blockEnd("") });
    try testing.expect(std.mem.startsWith(u8, firstCommandAction(actions).?, "display-message"));
    actions = viewer.next(.{ .tmux = blockEnd("3.8a") });
    try testing.expect(std.mem.startsWith(u8, firstCommandAction(actions).?, "list-windows"));
    try testing.expect(!viewer.title_subscription_queued);
    // A theme change must not report to panes that may be gone.
    const listing = viewer.command_queue.len();
    viewer.updateColors(.{ .r = 1, .g = 2, .b = 3 }, .{ .r = 4, .g = 5, .b = 6 }, null, null);
    try testing.expectEqual(listing, viewer.command_queue.len());
    // Neither an error nor an empty list is a topology: ask again, keep panes.
    actions = viewer.next(.{ .tmux = blockErr("no such session") });
    try testing.expect(std.mem.startsWith(u8, firstCommandAction(actions).?, "select-pane"));
    actions = viewer.next(.{ .tmux = blockEnd("") });
    try testing.expect(std.mem.startsWith(u8, firstCommandAction(actions).?, "list-windows"));
    actions = viewer.next(.{ .tmux = blockEnd("garbage") });
    try testing.expect(std.mem.startsWith(u8, firstCommandAction(actions).?, "list-windows"));
    try testing.expect(viewer.input_suspended and viewer.panes.contains(0));
    actions = viewer.next(.{ .tmux = blockEnd("$7 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash") });
    try testing.expect(!viewer.input_suspended);
    // A restarted server has no colors for a pane id we already knew.
    try testing.expect(std.mem.startsWith(u8, firstCommandAction(actions).?, "refresh-client -r"));
    actions = viewer.next(.{ .tmux = blockEnd("") });
    try testing.expect(std.mem.startsWith(u8, firstCommandAction(actions).?, "refresh-client -r"));
    actions = viewer.next(.{ .tmux = blockEnd("") });
    try testing.expect(std.mem.startsWith(u8, firstCommandAction(actions).?, "capture-pane"));
    try testing.expect(viewer.panes.get(0).?.recovery_pending);
}

test "a restarted server's panes do not show the old contents" {
    // ROOTSHELL-TMUX (id=viewer-new-client)
    inline for (.{ .{ "3.8a 10 1000", true }, .{ "3.8a 11 2000", false } }) |case| {
        var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
        defer viewer.deinit();
        try driveStartupOneWindow(&viewer);
        viewer.server_id = try testing.allocator.dupe(u8, "10 1000");
        const pane = viewer.panes.get(0).?;
        try pane.terminal.printString("old program");
        try viewer.setPaneTitle(0, "old title");
        _ = try viewer.setMinimizedPanes(0, "%0 ");

        viewer.restartForNewClient(false);
        _ = viewer.next(.{ .tmux = blockEnd(Viewer.resync_marker ++ " $0") });
        _ = viewer.next(.{ .tmux = blockEnd("") });
        _ = viewer.next(.{ .tmux = blockEnd(case[0]) });
        try testing.expect(viewer.input_suspended);
        const shown = try pane.terminal.plainString(testing.allocator);
        defer testing.allocator.free(shown);
        try testing.expectEqual(case[1], std.mem.indexOf(u8, shown, "old program") != null);
        try testing.expectEqualStrings(if (case[1]) "old title" else "zsh", viewer.resolveWindowTitle(0, "zsh"));
        try testing.expectEqual(case[1], viewer.isMinimized(0, 0));
        try testing.expectEqualStrings("3.8a", viewer.tmux_version);
        try testing.expectEqualStrings(case[0][5..], viewer.server_id);
    }
}

test "a pane paused before the new client listed its windows continues" {
    // ROOTSHELL-TMUX (id=viewer-new-client)
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);
    viewer.restartForNewClient(false);
    _ = viewer.next(.{ .tmux = blockEnd(Viewer.resync_marker ++ " $0") });
    _ = viewer.next(.{ .tmux = blockEnd("") });
    _ = viewer.next(.{ .tmux = blockEnd("3.8a") });
    try testing.expectEqual(@as(usize, 0), viewer.next(.{ .tmux = .{ .pause = .{ .pane_id = 0 } } }).len);
    const actions = viewer.next(.{ .tmux = blockEnd("$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash") });
    try testing.expectEqualStrings("refresh-client -A '%0:continue'\n", firstCommandAction(actions).?);
    // The capture follows it.
    try testing.expect(viewer.panes.get(0).?.recovery_pending);
}

test "a lost client's leftovers do not end the wait for the next one" {
    // ROOTSHELL-TMUX (id=viewer-new-client)
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);
    const session_id = viewer.session_id;
    viewer.restartForNewClient(true);
    try testing.expectEqual(@as(usize, 0), viewer.next(.{ .tmux = .{
        .session_changed = .{ .id = 9, .name = "stale" },
    } }).len);
    try testing.expectEqual(@as(usize, 0), viewer.next(.{ .tmux = blockEnd(Viewer.resync_marker ++ " $9") }).len);
    try testing.expect(viewer.isResyncing());
    try testing.expect(viewer.awaiting_client and viewer.input_suspended);
    try testing.expectEqual(session_id, viewer.session_id);
}

test "a new client that never lists a window ends control mode" {
    // ROOTSHELL-TMUX (id=viewer-new-client)
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);
    viewer.restartForNewClient(false);
    _ = viewer.next(.{ .tmux = blockEnd(Viewer.resync_marker ++ " $0") });
    _ = viewer.next(.{ .tmux = blockEnd("") });
    _ = viewer.next(.{ .tmux = blockEnd("3.8a") });
    for (0..3) |_| {
        const actions = viewer.next(.{ .tmux = blockErr("no") });
        try testing.expect(std.mem.startsWith(u8, firstCommandAction(actions).?, "list-windows"));
    }
    const actions = viewer.next(.{ .tmux = blockErr("no") });
    try testing.expectEqualStrings("detach-client\n", firstCommandAction(actions).?);
    try testing.expect(viewer.input_suspended);
    _ = viewer.next(.{ .tmux = blockErr("no") });
    try testing.expectEqual(.defunct, viewer.state);
}

test "a detach requested during an outage reaches the next client" {
    // ROOTSHELL-TMUX (id=viewer-new-client)
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);
    viewer.restartForNewClient(true);
    try viewer.requestDetach();
    try testing.expect(viewer.command_queue.empty());
    viewer.restartForNewClient(true);
    viewer.restartForNewClient(false);
    const actions = viewer.next(.{ .tmux = blockEnd(Viewer.resync_marker ++ " $0") });
    try testing.expectEqualStrings("detach-client\n", firstCommandAction(actions).?);
    // Exactly once, and nothing behind it.
    try testing.expectEqual(@as(usize, 1), viewer.command_queue.len());
}

test "forceResync does NOT recapture a reused pane (wedge regression guard)" {
    // ROOTSHELL-TMUX (id=viewer-force-resync): the wedge recovery PRESERVES and
    // reuses panes with NO recapture (their grids are intact). This guards that
    // the forceReset recapture path does not leak into the wedge path.
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try driveStartupOneWindow(&viewer);
    try testing.expect(viewer.panes.contains(0));

    viewer.forceResync();
    try testing.expect(viewer.isResyncing());
    try testing.expect(!viewer.panes.get(0).?.reset_recapture);

    _ = viewer.next(.{ .tmux = blockEnd(Viewer.resync_marker ++ " $0") });
    try testing.expectEqual(.command_queue, viewer.state);

    try testViewer(&viewer, &.{
        .{ .input = .{ .tmux = blockEnd("") }, .contains_command = "display-message" },
        .{ .input = .{ .tmux = blockEnd("3.5a") }, .contains_command = "list-windows" },
        .{
            .input = .{ .tmux = blockEnd("$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash") },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    // No capture-pane queued: the pane is reused as-is.
                    var it = v.command_queue.iterator(.forward);
                    while (it.next()) |cmd| switch (cmd.*) {
                        .pane_history, .pane_visible => return error.UnexpectedRecapture,
                        else => {},
                    };
                }
            }).check,
        },
    });
}

test "forceReset resets each pane's live VT parser to ground" {
    // ROOTSHELL-TMUX (id=viewer-force-reset): a discard can truncate %output
    // mid-sequence, stranding the pane's LONG-LIVED parser; forceReset must reset
    // it (and the utf8 decoder) so the first post-recovery %output parses cleanly.
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    const pane = viewer.panes.get(0).?;
    // Strand both parsers mid-CSI, as a discard-truncated escape would.
    pane.stream.nextSlice("\x1bPtmux;\x1b\x1b[2\x1b\\");
    pane.stream.nextSlice("\x1b[1");
    try testing.expect(pane.stream.parser.state != .ground);

    viewer.forceReset();
    try testing.expect(viewer.isResyncing());
    try testing.expect(pane.stream.parser.state == .ground);
    try testing.expect(pane.stream.utf8decoder.state == 0);
    // A stale inner CSI would consume the 'X' as its final byte.
    const x = pane.terminal.screens.active.cursor.x;
    pane.stream.nextSlice("\x1bPtmux;X\x1b\\");
    try testing.expectEqual(x + 1, pane.terminal.screens.active.cursor.x);
}

test "reset requested during an in-flight resync upgrades the rebuild to recapture" {
    // ROOTSHELL-TMUX (id=viewer-force-reset): a discard landing while a cheaper
    // wedge forceResync is already in flight must NOT be lost. forceReset can't
    // run (needs .command_queue), so requestReset records it; the resync's marker
    // handler honors it and upgrades the rebuild into a full recapture.
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);
    try acknowledgeClientSize(&viewer, 80, 24);
    try testing.expect(viewer.panes.contains(0));

    // A wedge resync is in flight (would rebuild with NO recapture on its own).
    viewer.forceResync();
    try testing.expect(viewer.isResyncing());
    try testing.expect(!viewer.panes.get(0).?.reset_recapture);

    // Discard mid-resync: forceReset no-ops; requestReset records the intent.
    viewer.requestReset();
    try testing.expect(viewer.reset_pending);

    // The resync marker arrives → honor point flags every pane for recapture.
    _ = viewer.next(.{ .tmux = blockEnd(Viewer.resync_marker ++ " $0") });
    try testing.expectEqual(.command_queue, viewer.state);
    try testing.expect(!viewer.reset_pending);
    try testing.expect(viewer.panes.get(0).?.reset_recapture);

    // The upgraded live rebuild reuses metadata and recaptures the pane.
    try testViewer(&viewer, &.{
        .{
            .input = .{ .tmux = blockEnd("$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash") },
            .contains_command = "capture-pane",
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expect(!v.panes.get(0).?.reset_recapture);
                    try testing.expect(v.panes.get(0).?.recovery_pending);
                    try testing.expectEqual(@as(usize, 1), v.command_queue.len());
                }
            }).check,
        },
    });
}

test "forceResync interrupting a reset's captures re-flags stranded panes" {
    // ROOTSHELL-TMUX (id=viewer-force-resync-reflag): a desync landing DURING a
    // reset's own capture stream (common — the reset was itself caused by a
    // lossy link) drops the queued captures via resetCommandPipeline. But
    // syncLayouts already consumed the pane's reset_recapture flag when it
    // queued them, so without the re-flag the follow-up rebuild would reuse the
    // pane WITHOUT recapture, stranding it uninitialized forever (live %output
    // suppressed) — the frozen/blank background-tab bug.
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);
    try acknowledgeClientSize(&viewer, 80, 24);

    // A lossy-discard reset, then its rebuild through list-windows: the reused
    // pane's captures are queued and its reset_recapture flag is consumed.
    viewer.forceReset();
    try testing.expect(viewer.isResyncing());
    _ = viewer.next(.{ .tmux = blockEnd(Viewer.resync_marker ++ " $0") });
    try testing.expectEqual(.command_queue, viewer.state);
    try testViewer(&viewer, &.{
        .{
            .input = .{ .tmux = blockEnd("$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash") },
            .contains_command = "capture-pane",
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    // Mid-capture: flag consumed, pane not yet initialized.
                    try testing.expect(!v.panes.get(0).?.reset_recapture);
                    try testing.expect(!v.panes.get(0).?.initialized);
                }
            }).check,
        },
    });

    // A second loss event interrupts the capture stream. The pipeline reset
    // drops the queued captures; the still-uninitialized pane must be
    // re-flagged for recapture (this is the fix; it was stranded before).
    viewer.forceResync();
    try testing.expect(viewer.isResyncing());
    try testing.expect(!viewer.panes.get(0).?.initialized);
    try testing.expect(viewer.panes.get(0).?.reset_recapture);

    // The follow-up rebuild recaptures it...
    _ = viewer.next(.{ .tmux = blockEnd(Viewer.resync_marker ++ " $0") });
    try testing.expectEqual(.command_queue, viewer.state);
    try testViewer(&viewer, &.{
        .{ .input = .{ .tmux = blockEnd("") }, .contains_command = "display-message" },
        .{ .input = .{ .tmux = blockEnd("3.5a") }, .contains_command = "list-windows" },
        .{
            .input = .{ .tmux = blockEnd("$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash") },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expect(!v.panes.get(0).?.reset_recapture);
                    var it = v.command_queue.iterator(.forward);
                    var has_capture = false;
                    while (it.next()) |cmd| switch (cmd.*) {
                        .pane_history, .pane_visible => has_capture = true,
                        else => {},
                    };
                    try testing.expect(has_capture);
                }
            }).check,
        },
    });

    // ...and once the captures + pane_state land, the pane is live again.
    var guard: usize = 0;
    while (!viewer.command_queue.empty() or viewer.command_in_flight) {
        _ = viewer.next(.{ .tmux = blockEnd("") });
        guard += 1;
        if (guard > 50) return error.TestDrainStuck;
    }
    try testing.expect(viewer.panes.get(0).?.initialized);
    _ = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 0, .data = "post-reset output" } } });
    {
        const pane0: *Viewer.Pane = viewer.panes.getEntry(0).?.value_ptr.*;
        const screen: *Screen = pane0.terminal.screens.active;
        const str = try screen.dumpStringAlloc(
            testing.allocator,
            .{ .active = .{} },
        );
        defer testing.allocator.free(str);
        try testing.expect(std.mem.containsAtLeast(u8, str, 1, "post-reset output"));
    }
}

test "forceResync interrupting a new pane's initial captures re-flags only that pane" {
    // ROOTSHELL-TMUX (id=viewer-force-resync-reflag): steady-state variant — a
    // wedge resync drops a NEW pane's initial captures. The new pane must be
    // re-flagged (else stranded uninitialized); the already-initialized pane
    // keeps the wedge path's reuse-without-recapture (no flicker).
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    // Split: new pane %2 appears; its captures are queued; %0 stays initialized.
    _ = viewer.next(.{ .tmux = .{ .layout_change = .{
        .window_id = 0,
        .layout = "e07b,83x44,0,0[83x22,0,0,0,83x21,0,23,2]",
        .visible_layout = "e07b,83x44,0,0[83x22,0,0,0,83x21,0,23,2]",
        .raw_flags = "*",
    } } });
    try testing.expectEqual(2, viewer.panes.count());
    try testing.expect(viewer.panes.get(0).?.initialized);
    try testing.expect(!viewer.panes.get(2).?.initialized);

    // Desync mid-capture: only the uninitialized pane is re-flagged.
    viewer.forceResync();
    try testing.expect(viewer.isResyncing());
    try testing.expect(viewer.panes.get(2).?.reset_recapture);
    try testing.expect(viewer.panes.get(0).?.initialized);
    try testing.expect(!viewer.panes.get(0).?.reset_recapture);

    // Rebuild: captures are re-queued for %2 only.
    _ = viewer.next(.{ .tmux = blockEnd(Viewer.resync_marker ++ " $0") });
    try testing.expectEqual(.command_queue, viewer.state);
    try testViewer(&viewer, &.{
        .{ .input = .{ .tmux = blockEnd("") }, .contains_command = "display-message" },
        .{ .input = .{ .tmux = blockEnd("3.5a") }, .contains_command = "list-windows" },
        .{
            .input = .{ .tmux = blockEnd("$0 @0 1 0 0 %0 83 44 e07b,83x44,0,0[83x22,0,0,0,83x21,0,23,2] e07b,83x44,0,0[83x22,0,0,0,83x21,0,23,2] bash") },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    var it = v.command_queue.iterator(.forward);
                    var has_capture = false;
                    while (it.next()) |cmd| switch (cmd.*) {
                        .pane_history => |c| {
                            try testing.expectEqual(2, c.id);
                            has_capture = true;
                        },
                        .pane_visible => |c| {
                            try testing.expectEqual(2, c.id);
                            has_capture = true;
                        },
                        else => {},
                    };
                    try testing.expect(has_capture);
                }
            }).check,
        },
    });

    // Drain; %2 initializes.
    var guard: usize = 0;
    while (!viewer.command_queue.empty() or viewer.command_in_flight) {
        _ = viewer.next(.{ .tmux = blockEnd("") });
        guard += 1;
        if (guard > 50) return error.TestDrainStuck;
    }
    try testing.expect(viewer.panes.get(2).?.initialized);
}

test "pane OSC 52 emits a pane_clipboard_write action" {
    // ROOTSHELL-TMUX (id=viewer-clipboard): a -CC pane app that emits OSC 52
    // (relayed raw by tmux in %output — tmux never sets the clipboard itself for
    // a control client) must surface a clipboard write action to the app.
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{ .id = 1, .name = "test" } } },
            .contains_command = "refresh-client",
        },
        .{ .input = .{ .tmux = blockEnd("") }, .contains_command = "display-message" },
        .{ .input = .{ .tmux = blockEnd("3.5a") }, .contains_command = "list-windows" },
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
        },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
    });

    // Mark the pane initialized so live %output is processed (capture-pane
    // completion normally does this).
    const pane = viewer.panes.get(0).?;
    pane.initialized = true;

    // tmux octal-escapes control bytes in %output: ESC=\033, BEL=\007.
    // "aGVsbG8=" is base64("hello"); it must reach the action still encoded.
    const actions = viewer.next(.{ .tmux = .{ .output = .{
        .pane_id = 0,
        .data = "\\033]52;c;aGVsbG8=\\007",
    } } });

    var found = false;
    for (actions) |action| {
        if (action == .pane_clipboard_write) {
            found = true;
            try testing.expectEqual(@as(u8, 'c'), action.pane_clipboard_write.kind);
            try testing.expectEqualStrings("aGVsbG8=", action.pane_clipboard_write.data);
        }
    }
    try testing.expect(found);
}

test "pane wrapped OSC 9 with 0x9C in body notifies once and prints nothing" {
    // ROOTSHELL-TMUX (id=streamterm-tmux-passthrough): a `tmux;` passthrough
    // whose UTF-8 payload contains 0x9C continuation bytes must reach its real
    // `ESC \`; cutting it early leaked the body tail into the pane grid.
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{ .id = 1, .name = "test" } } },
            .contains_command = "refresh-client",
        },
        .{ .input = .{ .tmux = blockEnd("") }, .contains_command = "display-message" },
        .{ .input = .{ .tmux = blockEnd("3.5a") }, .contains_command = "list-windows" },
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
        },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
    });

    const pane = viewer.panes.get(0).?;
    pane.initialized = true;

    const S = struct {
        var count: usize = 0;
        var last_body: []const u8 = "";
        fn post(_: ?*anyopaque, event: Viewer.PaneOscEvent) void {
            switch (event) {
                .notification => |n| {
                    count += 1;
                    last_body = testing.allocator.dupe(u8, n.body) catch @panic("OOM");
                },
                else => {},
            }
        }
        fn wake(_: ?*anyopaque) void {}
    };
    S.count = 0;
    S.last_body = "";
    defer if (S.last_body.len > 0) testing.allocator.free(S.last_body);

    var render_mutex: std.Io.Mutex = .init;
    var dummy_ctx: u8 = 0;
    pane.attachRenderer(&render_mutex, &dummy_ctx, S.wake, &dummy_ctx, S.post);
    defer pane.detachRenderer();

    const body = "构建完成，共有 3 个远程分支已更新 Ü";
    _ = viewer.next(.{ .tmux = .{ .output = .{
        .pane_id = 0,
        .data = "\\033Ptmux;\\033\\033]9;" ++ body ++ "\\007\\033\\134",
    } } });
    _ = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 0, .data = "OK" } } });

    try testing.expectEqual(@as(usize, 1), S.count);
    try testing.expectEqualStrings(body, S.last_body);
    const str = try pane.terminal.plainString(testing.allocator);
    defer testing.allocator.free(str);
    try testing.expectEqualStrings("OK", str);
}

test "Action.format handles focus action" {
    const action: Viewer.Action = .{ .focus = .{
        .window_id = 5,
        .pane_id = 12,
    } };

    var builder: std.Io.Writer.Allocating = .init(testing.allocator);
    defer builder.deinit();
    try action.format(&builder.writer);
    const result = builder.writer.buffered();

    try testing.expect(std.mem.indexOf(u8, result, "focus") != null);
}

test "attach snapshot recovers banner and first prompt lost during capture" {
    for ([_][]const u8{ "Disk Usage :", "" }) |partial| {
        var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
        defer viewer.deinit();
        try driveStartupOneWindow(&viewer);
        const pane = viewer.panes.get(0).?;
        pane.initialized = false;
        try viewer.queueCommands(&.{
            .{ .pane_history = .{ .id = 0, .screen_key = .primary } },
            .{ .pane_visible = .{ .id = 0, .screen_key = .primary } },
            .{ .pane_history = .{ .id = 0, .screen_key = .alternate } },
            .{ .pane_visible = .{ .id = 0, .screen_key = .alternate } },
            .{ .pane_state = 1 },
        });
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        _ = (try viewer.takePendingCommand(arena.allocator())).?;
        _ = viewer.next(.{ .tmux = blockEnd("") });
        _ = viewer.next(.{ .tmux = blockEnd(partial) });
        // The old implementation drops these bytes, then applies the later
        // cursor position to an earlier (possibly empty) visible capture.
        _ = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 0, .data = "MOTD tail\\015\\012starship> " } } });
        _ = viewer.next(.{ .tmux = blockEnd("") });
        _ = viewer.next(.{ .tmux = blockEnd("") });
        const actions = viewer.next(.{ .tmux = blockEnd(snapshotTestState[6..]) });
        try testing.expect(!pane.initialized);
        const cmd = firstCommandAction(actions).?;
        try testing.expectEqual(@as(usize, 4), std.mem.count(u8, cmd, "capture-pane"));
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, cmd, "\n"));
        try testing.expect(std.mem.indexOf(u8, cmd, "display-message -p -t %0") != null);
        viewer.recordTrackedSend();
        // A later send-keys ack must remain behind ALL five snapshot replies.
        viewer.recordUntrackedSends(1);
        const full = "Disk Usage :\r\nMOTD tail\r\nstarship> ";
        try feedSnapshotTest(&viewer, full, snapshotTestState);
        try testing.expect(pane.initialized);
        try testing.expectEqual(Viewer.BlockClass.untracked, viewer.classifyBlock());
        const str = try pane.terminal.screens.active.dumpStringAlloc(testing.allocator, .{ .active = .{} });
        defer testing.allocator.free(str);
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, str, "MOTD tail"));
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, str, "starship>"));
        try testing.expectEqual(@as(usize, 9), pane.terminal.screens.active.cursor.x);
        try testing.expectEqual(@as(usize, 2), pane.terminal.screens.active.cursor.y);
        _ = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 0, .data = "echo ok" } } });
        const after = try pane.terminal.screens.active.dumpStringAlloc(testing.allocator, .{ .active = .{} });
        defer testing.allocator.free(after);
        try testing.expect(std.mem.indexOf(u8, after, "starship>echo ok") != null);
    }
}

const snapshotTestState = "83 44 %0;9;2;1;;1;0;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;;0;0;43;8,16";

fn feedSnapshotTest(viewer: *Viewer, visible: []const u8, state: []const u8) !void {
    for ([_][]const u8{ "", visible, "", "", state }, 0..) |reply, i| {
        try testing.expectEqual(Viewer.BlockClass.tracked, viewer.classifyBlock());
        const actions = viewer.next(.{ .tmux = blockEnd(reply) });
        if (i < 4) {
            try testing.expect(viewer.command_in_flight);
            try testing.expect(firstCommandAction(actions) == null);
        }
    }
}

test "attach snapshot error cancels only its remaining replies" {
    for (0..5) |failed_at| {
        var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
        defer viewer.deinit();
        try driveStartupOneWindow(&viewer);
        try viewer.queuePaneSnapshot(0);
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        _ = (try viewer.takePendingCommand(arena.allocator())).?;
        viewer.recordTrackedSend();
        viewer.recordUntrackedSends(1);
        for (0..failed_at) |_| {
            try testing.expectEqual(Viewer.BlockClass.tracked, viewer.classifyBlock());
            _ = viewer.next(.{ .tmux = blockEnd("unused") });
        }
        try testing.expectEqual(Viewer.BlockClass.tracked, viewer.classifyBlockResult(true));
        const failed = blockEnd("pane no longer exists");
        _ = viewer.next(.{ .tmux = .{ .block_err = failed.block_end } });
        try testing.expect(viewer.capture_transaction == null);
        try testing.expectEqual(Viewer.BlockClass.untracked, viewer.classifyBlock());
        try testing.expectEqual(Viewer.BlockClass.empty, viewer.classifyBlock());
        try testing.expect(!viewer.panes.get(0).?.snapshot_requested);
    }
}

test "attach snapshot defers under renderer lock and preserves following output" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);
    const pane = viewer.panes.get(0).?;
    try viewer.queuePaneSnapshot(0);
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    _ = (try viewer.takePendingCommand(arena.allocator())).?;
    viewer.recordTrackedSend();
    var mutex: std.Io.Mutex = .init;
    var ctx: u8 = 0;
    const callbacks = struct {
        fn wake(_: ?*anyopaque) void {}
        fn post(_: ?*anyopaque, _: Viewer.PaneOscEvent) void {}
    };
    pane.attachRenderer(&mutex, &ctx, callbacks.wake, &ctx, callbacks.post);
    defer pane.detachRenderer();
    mutex.lockUncancelable(testing.io);
    var locked = true;
    defer if (locked) mutex.unlock(testing.io);
    try feedSnapshotTest(&viewer, "Disk Usage :\r\nMOTD tail\r\nstarship> ", snapshotTestState);
    try testing.expect(pane.pending_snapshot != null);
    _ = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 0, .data = "echo ok" } } });
    try testing.expectEqualStrings("echo ok", pane.pending_vt.items);
    Viewer.stageResize(testing.allocator, pane, 0, 100, 50);
    mutex.unlock(testing.io);
    locked = false;
    viewer.flushAllDeferredPanes(null, PANE_LOCK_OUTPUT_BUDGET_NS);
    try testing.expect(pane.initialized);
    try testing.expectEqual(@as(usize, 100), pane.terminal.cols);
    try testing.expectEqual(@as(usize, 50), pane.terminal.rows);
    try testing.expect(pane.pending_snapshot == null);
    const str = try pane.terminal.screens.active.dumpStringAlloc(testing.allocator, .{ .active = .{} });
    defer testing.allocator.free(str);
    try testing.expect(std.mem.indexOf(u8, str, "starship>echo ok") != null);
}

test "attach snapshot restores alternate screen without losing primary history" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);
    try viewer.queuePaneSnapshot(0);
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    _ = (try viewer.takePendingCommand(arena.allocator())).?;
    for ([_][]const u8{
        "history one\nhistory two",
        "VIM",
        "",
        "SHELL",
        "83 44 %0;1;0;1;;1;1;5;0;0;1;0;0;0;0;0;0;0;0;0;;0;0;43;8,16",
    }) |reply| _ = viewer.next(.{ .tmux = blockEnd(reply) });
    const pane = viewer.panes.get(0).?;
    try testing.expectEqual(ScreenSet.Key.alternate, pane.terminal.screens.active_key);
    const primary = pane.terminal.screens.get(.primary).?;
    const history = try primary.dumpStringAlloc(testing.allocator, .{ .history = .{} });
    defer testing.allocator.free(history);
    try testing.expectEqualStrings("history one\nhistory two", history);
    const active = try pane.terminal.screens.active.dumpStringAlloc(testing.allocator, .{ .active = .{} });
    defer testing.allocator.free(active);
    try testing.expectEqualStrings("VIM", active);
    const saved = try primary.dumpStringAlloc(testing.allocator, .{ .active = .{} });
    defer testing.allocator.free(saved);
    try testing.expectEqualStrings("SHELL", saved);
}

test "attach snapshot resync discards partial replies and rearms pane recovery" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);
    try viewer.queuePaneSnapshot(0);
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    _ = (try viewer.takePendingCommand(arena.allocator())).?;
    _ = viewer.next(.{ .tmux = blockEnd("old history") });
    _ = viewer.next(.{ .tmux = blockEnd("old prompt") });
    try testing.expect(viewer.capture_transaction != null);
    viewer.forceResync();
    try testing.expect(viewer.capture_transaction == null);
    const pane = viewer.panes.get(0).?;
    try testing.expect(!pane.snapshot_requested);
    try testing.expect(pane.reset_recapture);
    try testing.expect(viewer.isResyncing());
}

test "attach snapshot spill overflow requests a fresh snapshot before going live" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);
    try viewer.queuePaneSnapshot(0);
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    _ = (try viewer.takePendingCommand(arena.allocator())).?;
    const pane = viewer.panes.get(0).?;
    // Stage the final response behind a contended renderer.
    var mutex: std.Io.Mutex = .init;
    var ctx: u8 = 0;
    const callbacks = struct {
        fn wake(_: ?*anyopaque) void {}
        fn post(_: ?*anyopaque, _: Viewer.PaneOscEvent) void {}
    };
    pane.attachRenderer(&mutex, &ctx, callbacks.wake, &ctx, callbacks.post);
    defer pane.detachRenderer();
    mutex.lockUncancelable(testing.io);
    var locked = true;
    defer if (locked) mutex.unlock(testing.io);
    for ([_][]const u8{ "", "stale", "", "", snapshotTestState }) |reply|
        _ = viewer.next(.{ .tmux = blockEnd(reply) });
    const big = try testing.allocator.alloc(u8, PANE_PENDING_VT_MAX + 1);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    _ = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 0, .data = big } } });
    try testing.expect(pane.pending_dropped);
    mutex.unlock(testing.io);
    locked = false;
    viewer.flushAllDeferredPanes(null, 0);
    try testing.expect(!pane.initialized);
    try testing.expect(pane.pending_snapshot == null);
    try testing.expect(pane.snapshot_requested);
    try testing.expectEqual(@as(usize, 0), pane.pending_vt.items.len);
    _ = (try viewer.takePendingCommand(arena.allocator())).?;
    viewer.recordTrackedSend();
    try feedSnapshotTest(&viewer, "fresh snapshot", snapshotTestState);
    try testing.expect(pane.initialized);
    const visible = try pane.terminal.screens.active.dumpStringAlloc(testing.allocator, .{ .active = .{} });
    defer testing.allocator.free(visible);
    try testing.expectEqualStrings("fresh snapshot", visible);
}

test "attach snapshot normalizes restricted replay modes then restores captured state" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);
    const pane = viewer.panes.get(0).?;
    pane.terminal.modes.set(.origin, true);
    pane.terminal.modes.set(.insert, true);
    pane.terminal.modes.set(.wraparound, false);
    pane.terminal.scrolling_region = .{ .top = 5, .bottom = 10, .left = 4, .right = 40 };
    // Exercise the real spill-overflow entrypoint, at the SAME dimensions.
    pane.pending_dropped = true;
    viewer.flushAllDeferredPanes(null, 0);
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    _ = (try viewer.takePendingCommand(arena.allocator())).?;
    for ([_][]const u8{
        "history one\nhistory two",
        "first line\nsecond line",
        "",
        "",
        "83 44 %0;9;2;1;;1;0;4294967295;4294967295;1;0;0;0;1;0;0;0;0;0;0;;0;5;10;8,16",
    }) |reply| _ = viewer.next(.{ .tmux = blockEnd(reply) });
    try testing.expect(pane.initialized);
    const history = try pane.terminal.screens.active.dumpStringAlloc(testing.allocator, .{ .history = .{} });
    defer testing.allocator.free(history);
    try testing.expectEqualStrings("history one\nhistory two", history);
    const visible = try pane.terminal.screens.active.dumpStringAlloc(testing.allocator, .{ .active = .{} });
    defer testing.allocator.free(visible);
    try testing.expectEqualStrings("first line\nsecond line", visible);
    try testing.expect(pane.terminal.modes.get(.origin));
    try testing.expect(pane.terminal.modes.get(.insert));
    try testing.expect(!pane.terminal.modes.get(.wraparound));
    try testing.expectEqual(@as(usize, 5), pane.terminal.scrolling_region.top);
    try testing.expectEqual(@as(usize, 10), pane.terminal.scrolling_region.bottom);
}

test "attach snapshot pause invalidates deferred content and recaptures after continue" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);
    const pane = viewer.panes.get(0).?;
    try viewer.queuePaneSnapshot(0);
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    _ = (try viewer.takePendingCommand(arena.allocator())).?;
    var mutex: std.Io.Mutex = .init;
    var ctx: u8 = 0;
    const callbacks = struct {
        fn wake(_: ?*anyopaque) void {}
        fn post(_: ?*anyopaque, _: Viewer.PaneOscEvent) void {}
    };
    pane.attachRenderer(&mutex, &ctx, callbacks.wake, &ctx, callbacks.post);
    defer pane.detachRenderer();
    mutex.lockUncancelable(testing.io);
    var locked = true;
    defer if (locked) mutex.unlock(testing.io);
    for ([_][]const u8{ "", "old prompt", "", "", snapshotTestState }) |reply|
        _ = viewer.next(.{ .tmux = blockEnd(reply) });
    try testing.expect(pane.pending_snapshot != null);
    try testing.expect(!pane.pause_recapture);
    const actions = viewer.next(.{ .tmux = .{ .pause = .{ .pane_id = 0 } } });
    try testing.expect(std.mem.indexOf(u8, firstCommandAction(actions).?, ":continue") != null);
    try testing.expect(pane.recapture_again);
    mutex.unlock(testing.io);
    locked = false;
    viewer.flushAllDeferredPanes(null, 0);
    try testing.expect(!pane.initialized);
    try testing.expect(pane.pending_snapshot == null);
    // The stale snapshot cannot be installed, and the replacement waits for
    // continue's acknowledgement (which skips tmux's discarded output).
    try testing.expect(viewer.command_queue.first().?.* == .continue_pane);
    const after_continue = viewer.next(.{ .tmux = blockEnd("") });
    try testing.expect(std.mem.indexOf(u8, firstCommandAction(after_continue).?, "capture-pane") != null);
    viewer.recordTrackedSend();
    try feedSnapshotTest(&viewer, "recovered discarded output", snapshotTestState);
    try testing.expect(pane.initialized);
    const visible = try pane.terminal.screens.active.dumpStringAlloc(testing.allocator, .{ .active = .{} });
    defer testing.allocator.free(visible);
    try testing.expectEqualStrings("recovered discarded output", visible);
}

test "output OSC title from active pane produces title action" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    defer {
        var it = viewer.panes.iterator();
        while (it.next()) |kv| kv.value_ptr.*.clearPendingAttach();
    }

    try testViewer(&viewer, &.{
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "refresh-client",
        },
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
        },
        // Complete capture-pane sequence: 4 captures, pane_state, then the
        // trailing title subscription command.
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = blockEnd("") },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expect(v.command_queue.empty());
                    try testing.expectEqual(@as(usize, 0), v.windows.items[0].active_pane_id);
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .{ .output = .{
                .pane_id = 0,
                .data = "\\033]0;codex spinner\\007",
            } } },
            .contains_tags = &.{.title},
            .check = (struct {
                fn check(_: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    var found = false;
                    for (actions) |action| {
                        if (action == .title) {
                            try testing.expectEqual(@as(usize, 0), action.title.window_id);
                            try testing.expectEqualStrings("codex spinner", action.title.name);
                            found = true;
                        }
                    }
                    try testing.expect(found);
                }
            }).check,
        },
    });
}

test "output decode drops raw CR and skips CR injected mid-escape" {
    // ROOTSHELL-TMUX (id=control-strip-trailing-cr): the SSH/PTY line driver can
    // inject a raw CR anywhere in a %output payload — between visible bytes, or
    // even inside a `\ooo` escape. tmux escapes every real control byte, so a raw
    // CR is always framing noise. We observe the decode through the OSC-0 title
    // path: `\033]0;<title>\007`. A raw CR mid-title must be dropped (title intact,
    // cursor not snapped to col 0); a CR splitting the leading `\033` escape must
    // be skipped so the ESC still decodes and the OSC is recognized.
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    defer {
        var it = viewer.panes.iterator();
        while (it.next()) |kv| kv.value_ptr.*.clearPendingAttach();
    }

    try testViewer(&viewer, &.{
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{ .id = 1, .name = "test" } } },
            .contains_command = "refresh-client",
        },
        .{ .input = .{ .tmux = blockEnd("") }, .contains_command = "display-message" },
        .{ .input = .{ .tmux = blockEnd("3.5a") }, .contains_command = "list-windows" },
        .{
            .input = .{ .tmux = blockEnd("$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash") },
            .contains_tags = &.{ .windows, .command },
        },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        // Raw CR injected between "ab" and "cd" inside the title: must be dropped,
        // yielding the title "abcd" (not "ab" truncated, not "ab\rcd").
        .{
            .input = .{ .tmux = .{ .output = .{
                .pane_id = 0,
                .data = "\\033]0;ab\rcd\\007",
            } } },
            .contains_tags = &.{.title},
            .check = (struct {
                fn check(_: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    var found = false;
                    for (actions) |action| {
                        if (action == .title) {
                            try testing.expectEqualStrings("abcd", action.title.name);
                            found = true;
                        }
                    }
                    try testing.expect(found);
                }
            }).check,
        },
        // CR splitting the leading `\033` escape ("\0" + CR + "33"): must be
        // skipped so ESC decodes and the OSC title "xy" is recognized.
        .{
            .input = .{ .tmux = .{ .output = .{
                .pane_id = 0,
                .data = "\\0\r33]0;xy\\007",
            } } },
            .contains_tags = &.{.title},
            .check = (struct {
                fn check(_: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    var found = false;
                    for (actions) |action| {
                        if (action == .title) {
                            try testing.expectEqualStrings("xy", action.title.name);
                            found = true;
                        }
                    }
                    try testing.expect(found);
                }
            }).check,
        },
    });
}

test "window_renamed produces title action" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Initial startup
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "refresh-client",
        },
        // Receive client_size response, which triggers version query
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        // Receive initial window layout with single pane
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
        },
        // Complete capture-pane sequence (4 captures + pane_state)
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        // Queue should now be empty
        .{
            .input = .{ .tmux = blockEnd("") },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expect(v.command_queue.empty());
                }
            }).check,
        },
        // Rename window — should produce .title action
        .{
            .input = .{ .tmux = .{ .window_renamed = .{
                .id = 0,
                .name = "vim",
            } } },
            .contains_tags = &.{.title},
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    var found = false;
                    for (actions) |action| {
                        if (action == .title) {
                            try testing.expectEqual(@as(usize, 0), action.title.window_id);
                            try testing.expectEqualStrings("vim", action.title.name);
                            found = true;
                        }
                    }
                    try testing.expect(found);
                    // Window name in viewer state should also be updated
                    try testing.expectEqualStrings("vim", v.windows.items[0].name);
                }
            }).check,
        },
    });
}

test "title dedupe: pane output and subscription emit one title per value" {
    // ROOTSHELL-TMUX (id=viewer-title-dedupe): one OSC title frame arrives via
    // the pane-output fingerprint AND the #T subscription. The second route
    // carries the same value and must not produce a second .title action.
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    defer {
        var it = viewer.panes.iterator();
        while (it.next()) |kv| kv.value_ptr.*.clearPendingAttach();
    }

    const countTitles = struct {
        fn count(actions: []const Viewer.Action) usize {
            var n: usize = 0;
            for (actions) |action| {
                if (action == .title) n += 1;
            }
            return n;
        }
    }.count;

    try testViewer(&viewer, &.{
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{ .id = 1, .name = "test" } } },
            .contains_command = "refresh-client",
        },
        .{ .input = .{ .tmux = blockEnd("") }, .contains_command = "display-message" },
        .{ .input = .{ .tmux = blockEnd("3.5a") }, .contains_command = "list-windows" },
        .{
            .input = .{ .tmux = blockEnd("$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash") },
            .contains_tags = &.{ .windows, .command },
        },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        // Pane output sets the title: one .title action.
        .{
            .input = .{ .tmux = .{ .output = .{
                .pane_id = 0,
                .data = "\\033]0;spin 1\\007",
            } } },
            .contains_tags = &.{.title},
            .check = (struct {
                fn check(_: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(@as(usize, 1), countTitles(actions));
                }
            }).check,
        },
        // The subscription reports the same value: no second action.
        .{
            .input = .{ .tmux = .{ .subscription_changed = .{
                .name = control.title_subscription_name,
                .window_id = 0,
                .value = "spin 1",
            } } },
            .check = (struct {
                fn check(_: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(@as(usize, 0), countTitles(actions));
                }
            }).check,
        },
        // A new value emits again.
        .{
            .input = .{ .tmux = .{ .subscription_changed = .{
                .name = control.title_subscription_name,
                .window_id = 0,
                .value = "spin 2",
            } } },
            .contains_tags = &.{.title},
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(@as(usize, 1), countTitles(actions));
                    try testing.expectEqualStrings("spin 2", actions[actions.len - 1].title.name);
                    // A forced re-push must reach the app even when unchanged.
                    v.flagAllPanesForReset();
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .{ .subscription_changed = .{
                .name = control.title_subscription_name,
                .window_id = 0,
                .value = "spin 2",
            } } },
            .contains_tags = &.{.title},
            .check = (struct {
                fn check(_: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(@as(usize, 1), countTitles(actions));
                }
            }).check,
        },
    });
}

test "session_renamed produces session_title action" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Initial startup
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "original",
            } } },
            .contains_command = "refresh-client",
        },
        // Receive client_size response, which triggers version query
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        // Receive initial window layout
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
        },
        // Complete capture-pane sequence
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        // Queue should now be empty
        .{
            .input = .{ .tmux = blockEnd("") },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expect(v.command_queue.empty());
                }
            }).check,
        },
        // Rename session — should produce .session_title action
        .{
            .input = .{ .tmux = .{ .session_renamed = .{
                .id = 1,
                .name = "renamed-session",
            } } },
            .contains_tags = &.{.session_title},
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    var found = false;
                    for (actions) |action| {
                        if (action == .session_title) {
                            try testing.expectEqualStrings("renamed-session", action.session_title.name);
                            found = true;
                        }
                    }
                    try testing.expect(found);
                    // Session name in viewer state should be updated
                    try testing.expectEqualStrings("renamed-session", v.session_name);
                }
            }).check,
        },
    });
}

test "list_windows stores window name" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "refresh-client",
        },
        // Receive client_size response, which triggers version query
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        // Receive list-windows with a named window
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 htop
            ) },
            .contains_tags = &.{ .windows, .command },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(1, v.windows.items.len);
                    try testing.expectEqualStrings("htop", v.windows.items[0].name);
                }
            }).check,
        },
    });
}

test "list_windows emits focus action for active window" {
    // Verifies that receivedListWindows emits a .focus action targeting
    // the active window and its current pane from the list-windows output.
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "refresh-client",
        },
        // Receive client_size response, which triggers version query
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .focus },
            .check = (struct {
                fn check(_: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    var found = false;
                    for (actions) |action| {
                        if (action == .focus) {
                            try testing.expectEqual(0, action.focus.window_id);
                            try testing.expectEqual(0, action.focus.pane_id);
                            found = true;
                        }
                    }
                    try testing.expect(found);
                }
            }).check,
        },
    });
}

test "list_windows emits focus for active window in multi-window session" {
    // With two windows, only @0 is active. The focus action should
    // target @0 and its current pane %0, not the inactive @1.
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "refresh-client",
        },
        // Receive client_size response, which triggers version query
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 80 24 b25d,80x24,0,0,0 b25d,80x24,0,0,0 bash
                \\$0 @1 0 1 0 %1 80 24 b25e,80x24,0,0,1 b25e,80x24,0,0,1 vim
            ) },
            .contains_tags = &.{ .windows, .focus },
            .check = (struct {
                fn check(_: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    var found = false;
                    for (actions) |action| {
                        if (action == .focus) {
                            // Active window is @0 with current pane %0
                            try testing.expectEqual(0, action.focus.window_id);
                            try testing.expectEqual(0, action.focus.pane_id);
                            found = true;
                        }
                    }
                    try testing.expect(found);
                }
            }).check,
        },
    });
}

test "pause notification triggers auto-continue and full pause cycle" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Standard startup
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "refresh-client",
        },
        // Receive client_size response, which triggers version query
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
        },
        // Complete capture-pane sequence (4 captures + pane_state) and the
        // trailing title subscription.
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        // Pause pane 0 — should set paused=true, emit pane_paused, auto-queue
        // a continue_pane command, AND (because the pane is initialized) queue
        // the recapture batch to recover the output tmux discarded on pause.
        .{
            .input = .{ .tmux = .{ .pause = .{ .pane_id = 0 } } },
            .contains_tags = &.{ .pane_paused, .command },
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    // Pane should be marked paused
                    const pane = v.panes.getEntry(0).?.value_ptr.*;
                    try testing.expect(pane.paused);
                    // Recapture branch engaged: the pane is parked
                    // uninitialized + capture_pending so live %output is
                    // suppressed during the history replay and a session-wide
                    // pane_state can't re-init other panes mid-recapture.
                    // ROOTSHELL-TMUX (id=pause-after-recover)
                    try testing.expect(!pane.initialized);
                    try testing.expect(pane.capture_pending);
                    // Queue holds the in-flight continue HEAD plus the 5-command
                    // recapture batch (history/visible primary+alt, pane_state):
                    // len is 6, NOT 5 — the in-flight head still counts.
                    try testing.expectEqual(@as(usize, 6), v.command_queue.len());
                    // Action should indicate paused=true
                    var found_paused = false;
                    var found_continue = false;
                    for (actions) |action| {
                        if (action == .pane_paused) {
                            try testing.expectEqual(@as(usize, 0), action.pane_paused.pane_id);
                            try testing.expect(action.pane_paused.paused);
                            found_paused = true;
                        }
                        if (action == .command) {
                            if (std.mem.startsWith(u8, action.command, "refresh-client -A")) {
                                found_continue = true;
                            }
                        }
                    }
                    try testing.expect(found_paused);
                    try testing.expect(found_continue);
                }
            }).check,
        },
        // Receive continue_pane response (no-op), then %continue
        // notification clears the paused state.
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .@"continue" = .{ .pane_id = 0 } } },
            .contains_tags = &.{.pane_paused},
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    // Pane should no longer be paused
                    const pane = v.panes.getEntry(0).?.value_ptr.*;
                    try testing.expect(!pane.paused);
                    // Action should indicate paused=false
                    var found = false;
                    for (actions) |action| {
                        if (action == .pane_paused) {
                            try testing.expectEqual(@as(usize, 0), action.pane_paused.pane_id);
                            try testing.expect(!action.pane_paused.paused);
                            found = true;
                        }
                    }
                    try testing.expect(found);
                }
            }).check,
        },
    });
}

test "pause for unknown pane is ignored" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Standard startup
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "refresh-client",
        },
        // Receive client_size response, which triggers version query
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
        },
        // Complete capture-pane sequence
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        // Pause for unknown pane 99 — should be silently ignored
        .{
            .input = .{ .tmux = .{ .pause = .{ .pane_id = 99 } } },
            .check = (struct {
                fn check(_: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    // No pane_paused action should be emitted
                    for (actions) |action| {
                        if (action == .pane_paused) {
                            return error.UnexpectedAction;
                        }
                    }
                }
            }).check,
        },
    });
}

test "two paused panes: one pane's pane_state does not re-initialize the other" {
    // Regression for the cross-pane re-init bug in pause recapture: when two
    // panes pause and each queues its own recapture batch, the FIRST pane's
    // session-wide pane_state (`list-panes -s`, covers every pane) must NOT
    // mark the OTHER still-recapturing pane initialized — that would let live
    // %output interleave before the second pane's history replay and corrupt
    // its screen. The `capture_pending` flag set at pause entry is the guard.
    // ROOTSHELL-TMUX (id=pause-after-recover)
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    const pane_state_content =
        \\%0;42;0;1;;;0;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;;;0;39;8,16,24,32,40,48,56,64,72,80,88,96,104,112,120,128,136,144,152,160
        \\%4;10;5;1;;;0;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;;;0;37;8,16,24,32,40,48,56,64,72,80,88,96,104,112,120,128,136,144,152,160
    ;

    try testViewer(&viewer, &.{
        // Standard startup with a 2-pane vertical split (panes %0 and %4).
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{ .id = 0, .name = "0" } } },
            .contains_command = "refresh-client",
        },
        .{ .input = .{ .tmux = blockEnd("") }, .contains_command = "display-message" },
        .{ .input = .{ .tmux = blockEnd("3.5a") }, .contains_command = "list-windows" },
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 165 79 ca97,165x79,0,0[165x40,0,0,0,165x38,0,41,4] ca97,165x79,0,0[165x40,0,0,0,165x38,0,41,4] bash
            ) },
            .contains_tags = &.{ .windows, .command },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(2, v.panes.count());
                    try testing.expect(v.panes.contains(0));
                    try testing.expect(v.panes.contains(4));
                }
            }).check,
        },
        // Drain the 8 capture responses (4 per pane), the trailing pane_state,
        // and the title subscription so both panes are initialized and the
        // command queue is empty before we pause.
        .{ .input = .{ .tmux = blockEnd("") } }, // ph %0 primary
        .{ .input = .{ .tmux = blockEnd("") } }, // pv %0 primary
        .{ .input = .{ .tmux = blockEnd("") } }, // ph %0 alternate
        .{ .input = .{ .tmux = blockEnd("") } }, // pv %0 alternate
        .{ .input = .{ .tmux = blockEnd("") } }, // ph %4 primary
        .{ .input = .{ .tmux = blockEnd("") } }, // pv %4 primary
        .{ .input = .{ .tmux = blockEnd("") } }, // ph %4 alternate
        .{ .input = .{ .tmux = blockEnd("") }, .contains_command = "list-panes -s -t $0" }, // pv %4 alternate -> pumps pane_state
        .{ .input = .{ .tmux = blockEnd(pane_state_content) } }, // pane_state -> pumps subscribe_titles
        .{
            .input = .{ .tmux = blockEnd("") }, // subscribe_titles ack (drains the queue)
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    // Both panes initialized, queue drained.
                    try testing.expect(v.panes.getEntry(0).?.value_ptr.*.initialized);
                    try testing.expect(v.panes.getEntry(4).?.value_ptr.*.initialized);
                    try testing.expectEqual(@as(usize, 0), v.command_queue.len());
                }
            }).check,
        },
        // Pause %0: parks %0 uninitialized + capture_pending, leaves %4 alone.
        .{
            .input = .{ .tmux = .{ .pause = .{ .pane_id = 0 } } },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    const p0 = v.panes.getEntry(0).?.value_ptr.*;
                    const p4 = v.panes.getEntry(4).?.value_ptr.*;
                    try testing.expect(!p0.initialized);
                    try testing.expect(p0.capture_pending);
                    try testing.expect(p4.initialized);
                    try testing.expect(!p4.capture_pending);
                }
            }).check,
        },
        // Pause %4: now both panes are parked + capture_pending.
        .{
            .input = .{ .tmux = .{ .pause = .{ .pane_id = 4 } } },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    const p4 = v.panes.getEntry(4).?.value_ptr.*;
                    try testing.expect(!p4.initialized);
                    try testing.expect(p4.capture_pending);
                }
            }).check,
        },
        // Drive %0's recapture to completion. Its trailing session-wide
        // pane_state covers BOTH %0 and %4 — but %4 is still capture_pending,
        // so it must stay uninitialized.
        .{ .input = .{ .tmux = blockEnd("") } }, // continue %0 ack
        .{ .input = .{ .tmux = blockEnd("") } }, // ph %0 primary
        .{ .input = .{ .tmux = blockEnd("") } }, // pv %0 primary
        .{ .input = .{ .tmux = blockEnd("") } }, // ph %0 alternate
        .{ .input = .{ .tmux = blockEnd("") } }, // pv %0 alternate
        .{
            .input = .{ .tmux = blockEnd(pane_state_content) }, // %0's pane_state
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    // %0 recaptured -> initialized; %4 still mid-recapture -> NOT.
                    try testing.expect(v.panes.getEntry(0).?.value_ptr.*.initialized);
                    try testing.expect(!v.panes.getEntry(4).?.value_ptr.*.initialized);
                }
            }).check,
        },
        // Drive %4's recapture; its own pane_state finally re-initializes it.
        .{ .input = .{ .tmux = blockEnd("") } }, // continue %4 ack
        .{ .input = .{ .tmux = blockEnd("") } }, // ph %4 primary
        .{ .input = .{ .tmux = blockEnd("") } }, // pv %4 primary
        .{ .input = .{ .tmux = blockEnd("") } }, // ph %4 alternate
        .{ .input = .{ .tmux = blockEnd("") } }, // pv %4 alternate
        .{
            .input = .{ .tmux = blockEnd(pane_state_content) }, // %4's pane_state
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expect(v.panes.getEntry(4).?.value_ptr.*.initialized);
                }
            }).check,
        },
    });
}

test "pane_mode_changed queues query and updates state on response" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Standard startup
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "refresh-client",
        },
        // Receive client_size response, which triggers version query
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
        },
        // Complete capture-pane sequence (4 captures + pane_state) and the
        // trailing title subscription.
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        // Pane mode changed notification — should queue display-message query
        .{
            .input = .{ .tmux = .{ .pane_mode_changed = .{ .pane_id = 0 } } },
            .contains_command = "display-message",
        },
        // Response with copy-mode — should update state and emit action
        .{
            .input = .{ .tmux = blockEnd("copy-mode") },
            .contains_tags = &.{.pane_mode_changed},
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    // Pane mode should be updated to copy
                    const pane = v.panes.getEntry(0).?.value_ptr.*;
                    try testing.expectEqual(Viewer.PaneMode.copy, pane.mode);
                    // Action should report the mode change
                    var found = false;
                    for (actions) |action| {
                        if (action == .pane_mode_changed) {
                            try testing.expectEqual(@as(usize, 0), action.pane_mode_changed.pane_id);
                            try testing.expectEqual(Viewer.PaneMode.copy, action.pane_mode_changed.mode);
                            found = true;
                        }
                    }
                    try testing.expect(found);
                }
            }).check,
        },
    });
}

test "pane_mode_changed for unknown pane is ignored" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Standard startup
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "refresh-client",
        },
        // Receive client_size response, which triggers version query
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
        },
        // Complete capture-pane sequence
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        // Pane mode changed for unknown pane 99 — should not queue a command
        .{
            .input = .{ .tmux = .{ .pane_mode_changed = .{ .pane_id = 99 } } },
            .check = (struct {
                fn check(_: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    // No command should be queued (no display-message)
                    for (actions) |action| {
                        if (action == .command) {
                            return error.UnexpectedCommand;
                        }
                    }
                }
            }).check,
        },
    });
}

test "pane_mode_changed empty response means normal mode" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Standard startup
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "refresh-client",
        },
        // Receive client_size response, which triggers version query
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
        },
        // Complete capture-pane sequence and the trailing title subscription.
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        // First, enter copy mode so we have a non-normal state
        .{
            .input = .{ .tmux = .{ .pane_mode_changed = .{ .pane_id = 0 } } },
            .contains_command = "display-message",
        },
        .{
            .input = .{ .tmux = blockEnd("copy-mode") },
            .contains_tags = &.{.pane_mode_changed},
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    const pane = v.panes.getEntry(0).?.value_ptr.*;
                    try testing.expectEqual(Viewer.PaneMode.copy, pane.mode);
                }
            }).check,
        },
        // Now exit copy mode — empty response means normal
        .{
            .input = .{ .tmux = .{ .pane_mode_changed = .{ .pane_id = 0 } } },
            .contains_command = "display-message",
        },
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_tags = &.{.pane_mode_changed},
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    // Pane mode should be back to normal
                    const pane = v.panes.getEntry(0).?.value_ptr.*;
                    try testing.expectEqual(Viewer.PaneMode.normal, pane.mode);
                    // Action should report normal mode
                    var found = false;
                    for (actions) |action| {
                        if (action == .pane_mode_changed) {
                            try testing.expectEqual(@as(usize, 0), action.pane_mode_changed.pane_id);
                            try testing.expectEqual(Viewer.PaneMode.normal, action.pane_mode_changed.mode);
                            found = true;
                        }
                    }
                    try testing.expect(found);
                }
            }).check,
        },
    });
}

test "layout_change mid-capture suppresses output for uninitialized pane" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Initial startup: single-pane layout
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "refresh-client",
        },
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        // Receive initial layout with one pane (%0)
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
        },
        // Complete capture sequence for pane 0: 4 capture-pane + 1 pane_state,
        // then the trailing title subscription.
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = blockEnd("") },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expect(v.command_queue.empty());
                    // Pane 0 should be initialized
                    const pane0 = v.panes.getEntry(0).?.value_ptr.*;
                    try testing.expect(pane0.initialized);
                }
            }).check,
        },
        // Layout change splits into two panes: %0 and %2.
        // This queues capture commands for the new pane %2.
        .{
            .input = .{ .tmux = .{ .layout_change = .{
                .window_id = 0,
                .layout = "e07b,83x44,0,0[83x22,0,0,0,83x21,0,23,2]",
                .visible_layout = "e07b,83x44,0,0[83x22,0,0,0,83x21,0,23,2]",
                .raw_flags = "*",
            } } },
            .contains_tags = &.{ .windows, .command },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(2, v.panes.count());
                    // New pane %2 should NOT be initialized yet
                    const pane2 = v.panes.getEntry(2).?.value_ptr.*;
                    try testing.expect(!pane2.initialized);
                    // Existing pane %0 should still be initialized
                    const pane0 = v.panes.getEntry(0).?.value_ptr.*;
                    try testing.expect(pane0.initialized);
                }
            }).check,
        },
        // Output arrives for pane %2 BEFORE its capture completes.
        // It should be suppressed (no actions emitted).
        .{
            .input = .{ .tmux = .{ .output = .{ .pane_id = 2, .data = "premature output" } } },
            .check = (struct {
                fn check(_: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(0, actions.len);
                }
            }).check,
        },
        // Output for pane %0 (already initialized) should still work.
        .{
            .input = .{ .tmux = .{ .output = .{ .pane_id = 0, .data = "valid output" } } },
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    // Viewer processes into its own terminal (no output
                    // action), but the data should be in the terminal.
                    try testing.expectEqual(0, actions.len);
                    const pane0: *Viewer.Pane = v.panes.getEntry(0).?.value_ptr.*;
                    const screen: *Screen = pane0.terminal.screens.active;
                    const str = try screen.dumpStringAlloc(
                        testing.allocator,
                        .{ .active = .{} },
                    );
                    defer testing.allocator.free(str);
                    try testing.expect(std.mem.containsAtLeast(u8, str, 1, "valid output"));
                }
            }).check,
        },
        // Complete the capture sequence for pane %2:
        // 4 capture-pane responses
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        // The discarded output requires an atomic repair for pane %2 only.
        .{ .input = .{ .tmux = blockEnd("") }, .contains_command = "capture-pane" },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("premature output") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = blockEnd("83 21 %2;0;1;1;;1;0;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;;0;0;20;8,16") },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    // Pane %2 should now be initialized
                    const pane2 = v.panes.getEntry(2).?.value_ptr.*;
                    try testing.expect(pane2.initialized);
                }
            }).check,
        },
        // Now output for pane %2 should be processed normally.
        .{
            .input = .{ .tmux = .{ .output = .{ .pane_id = 2, .data = "post-init output" } } },
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(0, actions.len);
                    const pane2: *Viewer.Pane = v.panes.getEntry(2).?.value_ptr.*;
                    const screen: *Screen = pane2.terminal.screens.active;
                    const str = try screen.dumpStringAlloc(
                        testing.allocator,
                        .{ .active = .{} },
                    );
                    defer testing.allocator.free(str);
                    try testing.expect(std.mem.containsAtLeast(u8, str, 1, "post-init output"));
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .exit },
            .contains_tags = &.{.exit},
        },
    });
}

test "pane state alternate_saved cursor applies to primary screen" {
    // When alternate_on=1, the alternate_saved_x/y values represent the
    // cursor position saved from the primary screen on entry to alternate
    // mode. They must be applied to the primary screen, not the alternate
    // screen (which would overwrite the active cursor).
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Standard startup sequence
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 0,
                .name = "0",
            } } },
            .contains_command = "refresh-client",
        },
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        // Single pane layout
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 80 24 b25d,80x24,0,0,0 b25d,80x24,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
        },
        // capture-pane pane 0 primary history (empty)
        .{ .input = .{ .tmux = blockEnd("") } },
        // capture-pane pane 0 primary visible (empty)
        .{ .input = .{ .tmux = blockEnd("") } },
        // capture-pane pane 0 alternate history (empty)
        .{ .input = .{ .tmux = blockEnd("") } },
        // capture-pane pane 0 alternate visible (empty)
        .{ .input = .{ .tmux = blockEnd("") } },
        // pane_state: alternate_on=1, cursor at (10,2) on alternate screen,
        // alternate_saved at (5,3) which should go to primary screen.
        //
        // Format: pane_id;cursor_x;cursor_y;cursor_flag;cursor_shape;
        //         cursor_blinking;alternate_on;alternate_saved_x;
        //         alternate_saved_y;insert_flag;wrap_flag;keypad_flag;
        //         keypad_cursor_flag;origin_flag;mouse_all_flag;
        //         mouse_any_flag;mouse_button_flag;mouse_standard_flag;
        //         mouse_utf8_flag;mouse_sgr_flag;pane_private_modes;
        //         bracketed_paste;scroll_region_upper;scroll_region_lower;
        //         pane_tabs
        .{
            .input = .{ .tmux = blockEnd(
                \\%0;10;2;1;;0;1;5;3;0;1;0;0;0;0;0;0;0;0;0;0;0;0;23;8,16,24,32,40,48,56,64,72,80
            ) },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    const pane: *Viewer.Pane = v.panes.getEntry(0).?.value_ptr.*;
                    const t: *Terminal = &pane.terminal;
                    // Terminal should be on alternate screen
                    try testing.expectEqual(ScreenSet.Key.alternate, t.screens.active_key);
                    // Active (alternate) cursor should be at (10, 2)
                    const alt_screen: *Screen = t.screens.get(.alternate).?;
                    try testing.expectEqual(10, alt_screen.cursor.x);
                    try testing.expectEqual(2, alt_screen.cursor.y);
                    // Saved cursor (primary screen) should be at (5, 3)
                    const pri_screen: *Screen = t.screens.get(.primary).?;
                    try testing.expectEqual(5, pri_screen.cursor.x);
                    try testing.expectEqual(3, pri_screen.cursor.y);
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .exit },
            .contains_tags = &.{.exit},
        },
    });
}

test "pane state alternate_on keeps the normal-screen scrollback on the primary" {
    // ROOTSHELL-TMUX (id=alt-screen-fix): a pane in its alternate screen has, in
    // tmux: ACTIVE grid = the alt-screen app (captured WITHOUT -a); SAVED grid =
    // the normal screen's last visible row(s) with ZERO history (captured WITH
    // -a). The normal screen's SCROLLBACK stays in the main grid, so the no-`-a`
    // `pane_history` (-S) carries it. The viewer must:
    //   * DISPLAY the alt app on the alternate screen, normal screen on primary;
    //   * keep the normal-screen scrollback on the PRIMARY (real-budget) screen so
    //     it survives the app exiting (`\x1b[?1049l` -> switchScreen(.primary)),
    //     AND the primary keeps a non-zero scrollback budget (no "rubber band").
    // The old code pointer-swapped the two Screen objects, which stranded the
    // scrollback on the 0-budget alternate screen AND made that 0-budget object
    // the live primary — both symptoms this test guards against.
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{ .id = 0, .name = "0" } } },
            .contains_command = "refresh-client",
        },
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 80 24 b25d,80x24,0,0,0 b25d,80x24,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
        },
        // capture-pane primary history (no -a) = the main grid's HISTORY = the
        // NORMAL screen's scrollback (tmux keeps history in the main grid even
        // while the alt app draws into its visible region).
        .{ .input = .{ .tmux = blockEnd("OLD-HISTORY-LINE") } },
        // capture-pane primary visible (no -a) = the main grid's VISIBLE = the
        // alt-screen app.
        .{ .input = .{ .tmux = blockEnd("VIM") } },
        // capture-pane alternate history (-a) = the saved grid = EMPTY (tmux
        // creates saved_grid with 0 history).
        .{ .input = .{ .tmux = blockEnd("") } },
        // capture-pane alternate visible (-a) = the saved grid's visible = the
        // normal screen's last visible row(s).
        .{ .input = .{ .tmux = blockEnd("SHELL") } },
        // pane_state: alternate_on=1 (this pane is in the alternate screen).
        .{
            .input = .{ .tmux = blockEnd(
                \\%0;10;2;1;;0;1;5;3;0;1;0;0;0;0;0;0;0;0;0;0;0;0;23;8,16,24,32,40,48,56,64,72,80
            ) },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    const pane: *Viewer.Pane = v.panes.getEntry(0).?.value_ptr.*;
                    const t: *Terminal = &pane.terminal;
                    // The active screen is the alternate, showing the alt app.
                    try testing.expectEqual(ScreenSet.Key.alternate, t.screens.active_key);
                    {
                        const str = try t.screens.active.dumpStringAlloc(
                            testing.allocator,
                            .{ .active = .{} },
                        );
                        defer testing.allocator.free(str);
                        try testing.expectEqualStrings("VIM", str);
                    }
                    const pri = t.screens.get(.primary).?;
                    // The normal/shell screen sits behind it on the primary.
                    {
                        const str = try pri.dumpStringAlloc(
                            testing.allocator,
                            .{ .active = .{} },
                        );
                        defer testing.allocator.free(str);
                        try testing.expectEqualStrings("SHELL", str);
                    }
                    // The normal-screen scrollback is on the PRIMARY (the old swap
                    // stranded it on the alternate, where it was lost on app exit).
                    {
                        const str = try pri.dumpStringAlloc(
                            testing.allocator,
                            .{ .history = .{} },
                        );
                        defer testing.allocator.free(str);
                        try testing.expectEqualStrings("OLD-HISTORY-LINE", str);
                    }
                    // Rubber-band guard: the live primary is the real
                    // scrollback-bearing screen (non-zero budget) and the alternate
                    // stays the 0-budget ephemeral screen. The old swap inverted
                    // these, so the primary could never accumulate scrollback.
                    try testing.expect(pri.pages.limits.bytes.explicit > 0);
                    try testing.expectEqual(
                        @as(usize, 0),
                        t.screens.get(.alternate).?.pages.limits.bytes.explicit,
                    );
                }
            }).check,
        },
        // The alt-screen app exits: tmux relays its `ESC [?1049l` as live output.
        // In the %output wire format tmux escapes the ESC control byte as the
        // backslash-octal `\033` (a raw 0x1b would be stripped as line-driver
        // noise by receivedOutput). This switches the pane back to the primary.
        .{
            .input = .{ .tmux = .{ .output = .{ .pane_id = 0, .data = "\\033[?1049l" } } },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    const pane: *Viewer.Pane = v.panes.getEntry(0).?.value_ptr.*;
                    const t: *Terminal = &pane.terminal;
                    // Back on the primary (normal) screen...
                    try testing.expectEqual(ScreenSet.Key.primary, t.screens.active_key);
                    // ...with the cursor restored to tmux's alternate_saved_x/y
                    // (5,3 from the pane_state line), NOT snapped to (0,0). The
                    // app's exit 1049l runs restoreCursor(), which reads the
                    // saved-cursor slot we seeded. ROOTSHELL-TMUX
                    // (id=alt-screen-cursor-restore)
                    try testing.expectEqual(5, t.screens.active.cursor.x);
                    try testing.expectEqual(3, t.screens.active.cursor.y);
                    // ...with the scrollback history STILL present (the bug lost it).
                    const str = try t.screens.active.dumpStringAlloc(
                        testing.allocator,
                        .{ .history = .{} },
                    );
                    defer testing.allocator.free(str);
                    try testing.expectEqualStrings("OLD-HISTORY-LINE", str);
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .exit },
            .contains_tags = &.{.exit},
        },
    });
}

fn testPaneStateMouseModes(
    pane_state: []const u8,
    expected_event: mouse.Event,
    expected_format: mouse.Format,
    expected_normal: bool,
    expected_button: bool,
    expected_any: bool,
) !void {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    defer {
        var it = viewer.panes.iterator();
        while (it.next()) |kv| kv.value_ptr.*.clearPendingAttach();
    }

    try testViewer(&viewer, &.{
        // Standard startup sequence
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 0,
                .name = "0",
            } } },
            .contains_command = "refresh-client",
        },
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "display-message",
        },
        .{
            .input = .{ .tmux = blockEnd("3.5a") },
            .contains_command = "list-windows",
        },
        .{
            .input = .{ .tmux = blockEnd(
                \\$0 @0 1 0 0 %0 80 24 b25d,80x24,0,0,0 b25d,80x24,0,0,0 bash
            ) },
            .contains_tags = &.{ .windows, .command },
        },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = blockEnd(pane_state) },
        },
    });

    const pane: *Viewer.Pane = viewer.panes.getEntry(0).?.value_ptr.*;
    const t: *Terminal = &pane.terminal;

    try testing.expect(!t.modes.get(.mouse_event_x10));
    try testing.expectEqual(expected_normal, t.modes.get(.mouse_event_normal));
    try testing.expectEqual(expected_button, t.modes.get(.mouse_event_button));
    try testing.expectEqual(expected_any, t.modes.get(.mouse_event_any));
    try testing.expect(t.modes.get(.mouse_format_sgr));
    try testing.expect(!t.modes.get(.mouse_format_utf8));
    try testing.expectEqual(expected_event, t.flags.mouse_event);
    try testing.expectEqual(expected_format, t.flags.mouse_format);

    try testViewer(&viewer, &.{
        .{
            .input = .{ .tmux = .exit },
            .contains_tags = &.{.exit},
        },
    });
}

test "pane state restores tmux mouse flags" {
    // tmux source defines mouse_any_flag as ALL_MOUSE_MODES, not DECSET
    // 1002. The concrete mutually exclusive modes are standard (1000),
    // button (1002), and all (1003).
    try testPaneStateMouseModes(
        "%0;0;0;1;;0;0;4294967295;4294967295;0;1;0;0;0;0;1;0;1;0;1;0;0;0;23;8,16,24,32,40,48,56,64,72,80",
        .normal,
        .sgr,
        true,
        false,
        false,
    );
    try testPaneStateMouseModes(
        "%0;0;0;1;;0;0;4294967295;4294967295;0;1;0;0;0;0;1;1;0;0;1;0;0;0;23;8,16,24,32,40,48,56,64,72,80",
        .button,
        .sgr,
        false,
        true,
        false,
    );
    try testPaneStateMouseModes(
        "%0;0;0;1;;0;0;4294967295;4294967295;0;1;0;0;0;1;1;0;0;0;1;0;0;0;23;8,16,24,32,40,48,56,64,72,80",
        .any,
        .sgr,
        false,
        false,
        true,
    );
}

// ROOTSHELL-TMUX (id=viewer-user-query): app-issued query command tests.

test "user_query appends missing trailing newline and formats verbatim" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    try viewer.queueUserQuery("list-sessions -F '#{session_id}'", 7);
    {
        var arena: ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const cmd = (try viewer.takePendingCommand(arena.allocator())).?;
        try testing.expectEqualStrings("list-sessions -F '#{session_id}'\n", cmd);
    }
    // Drain the response so the viewer ends the test idle.
    _ = viewer.next(.{ .tmux = blockEnd("") });
}

test "user_query success delivers command_response with tag and body" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    try viewer.queueUserQuery("list-sessions -F 'x'\n", 42);
    {
        var arena: ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        _ = (try viewer.takePendingCommand(arena.allocator())).?;
    }

    try testViewer(&viewer, &.{
        .{
            .input = .{ .tmux = blockEnd("$0 3 1 main\n$1 1 0 alpha") },
            .contains_tags = &.{.command_response},
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    _ = v;
                    for (actions) |a| {
                        if (a == .command_response) {
                            try testing.expectEqual(@as(u32, 42), a.command_response.tag);
                            try testing.expect(!a.command_response.is_err);
                            try testing.expectEqualStrings(
                                "$0 3 1 main\n$1 1 0 alpha",
                                a.command_response.body,
                            );
                            return;
                        }
                    }
                    return error.MissingCommandResponse;
                }
            }).check,
        },
    });
    try testing.expect(!viewer.command_in_flight);
    try testing.expect(viewer.command_queue.empty());
}

test "user_query %error delivers is_err response and the pump continues" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    // Two queries: the first goes in flight, the second waits behind it.
    try viewer.queueUserQuery("new-session -d -s dup\n", 1);
    try viewer.queueUserQuery("list-sessions\n", 2);
    {
        var arena: ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        _ = (try viewer.takePendingCommand(arena.allocator())).?;
    }

    try testViewer(&viewer, &.{
        // %error for the first query: is_err response with the error body,
        // and the pump emits the second queued query (FIFO intact).
        .{
            .input = .{ .tmux = .{ .block_err = testBlock("duplicate session: dup", 1) } },
            .contains_tags = &.{.command_response},
            .contains_command = "list-sessions",
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    _ = v;
                    for (actions) |a| {
                        if (a == .command_response) {
                            try testing.expectEqual(@as(u32, 1), a.command_response.tag);
                            try testing.expect(a.command_response.is_err);
                            try testing.expectEqualStrings(
                                "duplicate session: dup",
                                a.command_response.body,
                            );
                            return;
                        }
                    }
                    return error.MissingCommandResponse;
                }
            }).check,
        },
        // Success for the second query.
        .{
            .input = .{ .tmux = blockEnd("$0 main") },
            .contains_tags = &.{.command_response},
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    _ = v;
                    for (actions) |a| {
                        if (a == .command_response) {
                            try testing.expectEqual(@as(u32, 2), a.command_response.tag);
                            try testing.expect(!a.command_response.is_err);
                            return;
                        }
                    }
                    return error.MissingCommandResponse;
                }
            }).check,
        },
    });
    try testing.expect(!viewer.command_in_flight);
    try testing.expect(viewer.command_queue.empty());
}

test "pending user queries error back across %session-changed" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    // One query in flight (the attach-session itself), one waiting.
    try viewer.queueUserQuery("attach-session -t \"$2\"\n", 10);
    try viewer.queueUserQuery("list-sessions\n", 11);
    {
        var arena: ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        _ = (try viewer.takePendingCommand(arena.allocator())).?;
    }

    // tmux switched sessions BEFORE answering the queries (notification-first
    // ordering). Both pending tags must error back, the topology resets, and
    // the rebuild begins with list-windows + the new session identity.
    try testViewer(&viewer, &.{
        .{
            .input = .{ .tmux = .{ .session_changed = .{ .id = 2, .name = "alpha" } } },
            .contains_tags = &.{ .windows, .command_response, .session_info, .command },
            .contains_command = "list-windows",
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(@as(usize, 2), v.session_id);
                    try testing.expectEqualStrings("alpha", v.session_name);
                    var seen_10 = false;
                    var seen_11 = false;
                    for (actions) |a| switch (a) {
                        .command_response => |cr| {
                            try testing.expect(cr.is_err);
                            try testing.expectEqual(@as(usize, 0), cr.body.len);
                            if (cr.tag == 10) seen_10 = true;
                            if (cr.tag == 11) seen_11 = true;
                        },
                        .windows => |w| try testing.expectEqual(@as(usize, 0), w.len),
                        .session_info => |si| {
                            try testing.expectEqual(@as(usize, 2), si.id);
                            try testing.expectEqualStrings("alpha", si.name);
                        },
                        else => {},
                    };
                    try testing.expect(seen_10);
                    try testing.expect(seen_11);
                }
            }).check,
        },
    });
}

test "switch-client normal ordering: %end then %session-changed" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    try viewer.queueUserQuery("attach-session -t \"$2\"\n", 5);
    {
        var arena: ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        _ = (try viewer.takePendingCommand(arena.allocator())).?;
    }

    try testViewer(&viewer, &.{
        // The attach-session reply block arrives first: a clean success
        // response, nothing else.
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_tags = &.{.command_response},
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    _ = v;
                    for (actions) |a| {
                        if (a == .command_response) {
                            try testing.expectEqual(@as(u32, 5), a.command_response.tag);
                            try testing.expect(!a.command_response.is_err);
                            return;
                        }
                    }
                    return error.MissingCommandResponse;
                }
            }).check,
        },
        // Then %session-changed rebuilds with no pending queries to fail.
        .{
            .input = .{ .tmux = .{ .session_changed = .{ .id = 2, .name = "alpha" } } },
            .contains_tags = &.{ .windows, .session_info, .command },
            .contains_command = "list-windows",
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(@as(usize, 2), v.session_id);
                    for (actions) |a| {
                        if (a == .command_response) return error.UnexpectedResponse;
                    }
                }
            }).check,
        },
        // The new session's list-windows response builds the topology.
        .{
            .input = .{ .tmux = blockEnd("$2 @5 1 0 0 %9 83 44 b7dd,83x44,0,0,9 b7dd,83x44,0,0,9 zsh") },
            .contains_tags = &.{.windows},
        },
    });
}

test "post-switch straggler block self-heals via recover" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    // The attach query is in flight when the notification-first switch
    // arrives; the rebuild leaves list-windows in flight.
    try viewer.queueUserQuery("attach-session -t \"$2\"\n", 20);
    {
        var arena: ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        _ = (try viewer.takePendingCommand(arena.allocator())).?;
    }
    try testViewer(&viewer, &.{
        .{
            .input = .{ .tmux = .{ .session_changed = .{ .id = 2, .name = "alpha" } } },
            .contains_command = "list-windows",
        },
        // The straggler attach-session reply (empty body) is mis-consumed as
        // the list-windows response: zero windows (deliberately dropped by the
        // stream handler's empty guard), and the fresh viewer queues its
        // subscribe_titles follow-up. No defunct.
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_command = "refresh-client -B",
        },
        // The REAL list-windows reply is mis-consumed one slot later as the
        // subscribe_titles response (silently discarded). The FIFO is shifted,
        // not broken.
        .{ .input = .{ .tmux = blockEnd("$2 @5 1 0 0 %9 83 44 b7dd,83x44,0,0,9 b7dd,83x44,0,0,9 zsh") } },
        // The subscribe_titles ack then has no command in flight: the viewer
        // flags the desync and asks for a live recover (forceResync) instead
        // of going defunct. The recover rebuilds the topology.
        .{
            .input = .{ .tmux = blockEnd("") },
            .contains_tags = &.{.recover},
        },
    });
    try testing.expect(viewer.state == .command_queue);
}

// ROOTSHELL-TMUX (id=viewer-sessions-changed): dashboard refresh nudges.

test "sessions_changed and other-client churn emit sessions_changed action" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    try testViewer(&viewer, &.{
        .{
            .input = .{ .tmux = .sessions_changed },
            .contains_tags = &.{.sessions_changed},
        },
        .{
            .input = .{ .tmux = .{ .client_detached = .{ .client = "client-1" } } },
            .contains_tags = &.{.sessions_changed},
        },
        .{
            .input = .{ .tmux = .{ .client_session_changed = .{
                .client = "client-1",
                .session_id = 3,
                .name = "beta",
            } } },
            .contains_tags = &.{.sessions_changed},
        },
    });
}

// ROOTSHELL-TMUX (id=viewer-session-info): attached-session identity.

test "startup emits session_info with id and name" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{ .id = 7, .name = "main" } } },
            .contains_tags = &.{ .session_info, .command },
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    _ = v;
                    for (actions) |a| {
                        if (a == .session_info) {
                            try testing.expectEqual(@as(usize, 7), a.session_info.id);
                            try testing.expectEqualStrings("main", a.session_info.name);
                            return;
                        }
                    }
                    return error.MissingSessionInfo;
                }
            }).check,
        },
    });
}

test "session rename emits session_title and session_info" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    try testViewer(&viewer, &.{
        .{
            .input = .{ .tmux = .{ .session_renamed = .{ .id = 1, .name = "renamed" } } },
            .contains_tags = &.{ .session_title, .session_info, .sessions_changed },
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    try testing.expectEqualStrings("renamed", v.session_name);
                    for (actions) |a| {
                        if (a == .session_info) {
                            try testing.expectEqualStrings("renamed", a.session_info.name);
                        }
                    }
                }
            }).check,
        },
    });
}

// tmux broadcasts %session-renamed to EVERY control client, so a rename of
// another session on the same server must not relabel this gateway (it used
// to, which renamed the wrong session from a second gateway's tab menu).
// ROOTSHELL-TMUX (id=viewer-session-renamed-scope)
test "session rename of another session leaves our identity alone" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);
    try testing.expectEqual(@as(usize, 1), viewer.session_id);

    try testViewer(&viewer, &.{
        .{
            .input = .{ .tmux = .{ .session_renamed = .{ .id = 2, .name = "other" } } },
            .contains_tags = &.{.sessions_changed},
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    // Our own name and id are untouched...
                    try testing.expectEqualStrings("test", v.session_name);
                    try testing.expectEqual(@as(usize, 1), v.session_id);
                    // ...and no title/identity action reaches the app.
                    for (actions) |a| {
                        try testing.expect(a != .session_title);
                        try testing.expect(a != .session_info);
                    }
                }
            }).check,
        },
    });
}

test "forceResync yields pending user_query tags" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    try viewer.queueUserQuery("list-sessions\n", 30);
    try viewer.queueUserQuery("list-windows -a\n", 31);

    var tags: std.ArrayList(u32) = .empty;
    defer tags.deinit(testing.allocator);
    viewer.forEachPendingQueryTag(&tags, (struct {
        fn cb(list: *std.ArrayList(u32), tag: u32) void {
            list.append(testing.allocator, tag) catch {};
        }
    }).cb);
    try testing.expectEqualSlices(u32, &.{ 30, 31 }, tags.items);

    // forceResync clears the queue (the stream handler errors the tags back
    // to the app first, using the same iteration just exercised above).
    viewer.forceResync();
    try testing.expect(viewer.command_queue.empty());
    try testing.expect(viewer.isResyncing());
}

test "bounded pane lock: contended renderer spills output, flushes on next event" {
    // ROOTSHELL-TMUX (id=viewer-pane-bounded-lock): the control channel must
    // never block indefinitely on a pane renderer mutex. With the mutex held
    // (as a stuck pane renderer would), live %output spills to pending_vt
    // within the bounded budget; the next viewer event flushes it.
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    const pane = viewer.panes.get(0).?;
    var render_mutex: std.Io.Mutex = .init;
    var dummy_ctx: u8 = 0;
    const wake_fn = struct {
        fn wake(_: ?*anyopaque) void {}
    }.wake;
    const osc_post_fn = struct {
        fn post(_: ?*anyopaque, _: Viewer.PaneOscEvent) void {}
    }.post;
    pane.attachRenderer(&render_mutex, &dummy_ctx, wake_fn, &dummy_ctx, osc_post_fn);
    defer pane.detachRenderer();

    // Hold the renderer mutex like a wedged pane renderer.
    render_mutex.lockUncancelable(testing.io);
    _ = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 0, .data = "hello" } } });
    // The write spilled instead of deadlocking.
    try testing.expectEqualStrings("hello", pane.pending_vt.items);
    try testing.expect(!pane.pending_dropped);
    render_mutex.unlock(testing.io);

    // Any subsequent viewer event retries deferred work first, so the spill
    // lands before the new data.
    _ = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 0, .data = " world" } } });
    try testing.expectEqual(@as(usize, 0), pane.pending_vt.items.len);
    try testing.expect(!pane.pending_dropped);
}

test "bounded pane lock: spill overflow drops and queues a visible re-fetch" {
    // ROOTSHELL-TMUX (id=viewer-pane-bounded-lock): when the spill exceeds its
    // cap, the content is dropped and the next lock window re-fetches the
    // pane's visible content from tmux instead of replaying a hole.
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    const pane = viewer.panes.get(0).?;
    var render_mutex: std.Io.Mutex = .init;
    var dummy_ctx: u8 = 0;
    const wake_fn = struct {
        fn wake(_: ?*anyopaque) void {}
    }.wake;
    const osc_post_fn = struct {
        fn post(_: ?*anyopaque, _: Viewer.PaneOscEvent) void {}
    }.post;
    pane.attachRenderer(&render_mutex, &dummy_ctx, wake_fn, &dummy_ctx, osc_post_fn);
    defer pane.detachRenderer();

    const big = try testing.allocator.alloc(u8, 600 * 1024);
    defer testing.allocator.free(big);
    @memset(big, 'x');

    render_mutex.lockUncancelable(testing.io);
    _ = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 0, .data = big } } });
    try testing.expect(!pane.pending_dropped);
    _ = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 0, .data = big } } });
    // Second spill exceeded PANE_PENDING_VT_MAX: dropped, buffer cleared.
    try testing.expect(pane.pending_dropped);
    try testing.expectEqual(@as(usize, 0), pane.pending_vt.items.len);
    render_mutex.unlock(testing.io);

    // The next event's deferred flush queues the visible re-fetch.
    _ = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 0, .data = "y" } } });
    try testing.expect(!pane.pending_dropped);
    var found_visible = false;
    var it = viewer.command_queue.iterator(.forward);
    while (it.next()) |cmd| {
        if (cmd.* == .pane_snapshot) found_visible = true;
    }
    try testing.expect(found_visible);
}

// Inside a batch every %output only STAGES, so the pane renderer is locked and
// woken once for the chunk. ROOTSHELL-TMUX (id=viewer-output-batch)
test "output batch: staged across a chunk, applied once at the flush" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    const pane = viewer.panes.get(0).?;
    var render_mutex: std.Io.Mutex = .init;
    var wakes: usize = 0;
    var dummy_ctx: u8 = 0;
    const wake_fn = struct {
        fn wake(ctx: ?*anyopaque) void {
            const p: *usize = @ptrCast(@alignCast(ctx.?));
            p.* += 1;
        }
    }.wake;
    const osc_post_fn = struct {
        fn post(_: ?*anyopaque, _: Viewer.PaneOscEvent) void {}
    }.post;
    pane.attachRenderer(&render_mutex, &wakes, wake_fn, &dummy_ctx, osc_post_fn);
    defer pane.detachRenderer();

    viewer.beginBatch();
    _ = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 0, .data = "one " } } });
    _ = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 0, .data = "two " } } });
    _ = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 0, .data = "three" } } });

    // Nothing reached the terminal yet, and the renderer was never woken. Each
    // notification keeps its own journal entry; the batching win is the single
    // lock/wake, not fewer entries.
    try testing.expectEqualStrings("one two three", pane.pending_vt.items);
    try testing.expectEqual(@as(usize, 3), pane.staged.items.len);
    try testing.expectEqual(@as(usize, 4), pane.staged.items[0].output);
    try testing.expectEqual(@as(usize, 0), wakes);

    viewer.endBatch();
    var actions: std.ArrayList(Viewer.Action) = .empty;
    viewer.flushAllDeferredPanes(&actions, 0);

    // One apply, in order, and exactly one wake for the whole chunk.
    try testing.expectEqual(@as(usize, 0), pane.pending_vt.items.len);
    try testing.expectEqual(@as(usize, 0), pane.staged.items.len);
    try testing.expectEqual(@as(usize, 1), wakes);
    var buf: [16]u8 = undefined;
    const row = try pane.terminal.screens.active.selectionString(testing.allocator, .{
        .sel = pane.terminal.screens.active.selectAll().?,
        .trim = true,
    });
    defer testing.allocator.free(row);
    _ = &buf;
    try testing.expectEqualStrings("one two three", row);
}

// The title fingerprint moves from per-notification to per-flush, not away.
// ROOTSHELL-TMUX (id=viewer-output-batch)
test "output batch: title set mid-chunk emits one title action at the flush" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    viewer.beginBatch();
    // OSC 2 split across two %output records, exactly as tmux fragments them.
    _ = viewer.next(.{ .tmux = .{ .output = .{
        .pane_id = 0,
        .data = "\\033]2;batch",
    } } });
    _ = viewer.next(.{ .tmux = .{ .output = .{
        .pane_id = 0,
        .data = "-title\\007",
    } } });
    viewer.endBatch();

    var actions: std.ArrayList(Viewer.Action) = .empty;
    viewer.flushAllDeferredPanes(&actions, 0);

    var titles: usize = 0;
    for (actions.items) |a| {
        if (a != .title) continue;
        titles += 1;
        try testing.expectEqualStrings("batch-title", a.title.name);
    }
    try testing.expectEqual(@as(usize, 1), titles);
}

// Output that only sets the title is delivered but draws nothing, so the
// renderer stays asleep. ROOTSHELL (id=nonvisual-output)
test "output batch: title-only output emits the title without a wake" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    const pane = viewer.panes.get(0).?;
    var render_mutex: std.Io.Mutex = .init;
    var wakes: usize = 0;
    var retitles: usize = 0;
    const wake_fn = struct {
        fn wake(ctx: ?*anyopaque) void {
            const p: *usize = @ptrCast(@alignCast(ctx.?));
            p.* += 1;
        }
    }.wake;
    const osc_post_fn = struct {
        fn post(ctx: ?*anyopaque, event: Viewer.PaneOscEvent) void {
            if (event != .retitled) return;
            const p: *usize = @ptrCast(@alignCast(ctx.?));
            p.* += 1;
        }
    }.post;
    pane.attachRenderer(&render_mutex, &wakes, wake_fn, &retitles, osc_post_fn);
    defer pane.detachRenderer();

    // Visible output wakes, and the wake clears the pending flag.
    viewer.beginBatch();
    _ = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 0, .data = "hello" } } });
    viewer.endBatch();
    var visible_actions: std.ArrayList(Viewer.Action) = .empty;
    viewer.flushAllDeferredPanes(&visible_actions, 0);
    try testing.expectEqual(@as(usize, 1), wakes);
    try testing.expect(!pane.stream.handler.visual_output);

    // A new title: one title action and one content edge, no frame.
    viewer.beginBatch();
    _ = viewer.next(.{ .tmux = .{ .output = .{
        .pane_id = 0,
        .data = "\\033]2;spin\\007",
    } } });
    viewer.endBatch();
    var title_actions: std.ArrayList(Viewer.Action) = .empty;
    viewer.flushAllDeferredPanes(&title_actions, 0);

    try testing.expectEqual(@as(usize, 0), pane.staged.items.len);
    try testing.expectEqual(@as(usize, 1), wakes);
    try testing.expectEqual(@as(usize, 1), retitles);
    var titles: usize = 0;
    for (title_actions.items) |a| {
        if (a != .title) continue;
        titles += 1;
        try testing.expectEqualStrings("spin", a.title.name);
    }
    try testing.expectEqual(@as(usize, 1), titles);

    // The same title again changes nothing at all.
    viewer.beginBatch();
    _ = viewer.next(.{ .tmux = .{ .output = .{
        .pane_id = 0,
        .data = "\\033]2;spin\\007",
    } } });
    viewer.endBatch();
    var repeat_actions: std.ArrayList(Viewer.Action) = .empty;
    viewer.flushAllDeferredPanes(&repeat_actions, 0);
    try testing.expectEqual(@as(usize, 1), wakes);
    try testing.expectEqual(@as(usize, 1), retitles);

    // A title and visible output in one flush still wakes.
    viewer.beginBatch();
    _ = viewer.next(.{ .tmux = .{ .output = .{
        .pane_id = 0,
        .data = "\\033]2;spin2\\007 world",
    } } });
    viewer.endBatch();
    var mixed_actions: std.ArrayList(Viewer.Action) = .empty;
    viewer.flushAllDeferredPanes(&mixed_actions, 0);
    try testing.expectEqual(@as(usize, 2), wakes);
    try testing.expectEqual(@as(usize, 1), retitles);
}

// A reply path applies staged text and wakes the pane itself. That wake
// covers the text, so the next title-only flush must not wake again.
// ROOTSHELL (id=nonvisual-output)
test "output batch: a wake outside the flush clears the visual flag" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    const pane = viewer.panes.get(0).?;
    var render_mutex: std.Io.Mutex = .init;
    var wakes: usize = 0;
    var dummy_ctx: u8 = 0;
    const wake_fn = struct {
        fn wake(ctx: ?*anyopaque) void {
            const p: *usize = @ptrCast(@alignCast(ctx.?));
            p.* += 1;
        }
    }.wake;
    const osc_post_fn = struct {
        fn post(_: ?*anyopaque, _: Viewer.PaneOscEvent) void {}
    }.post;
    pane.attachRenderer(&render_mutex, &wakes, wake_fn, &dummy_ctx, osc_post_fn);
    defer pane.detachRenderer();

    // What `receivedPaneState` does: apply the journal, then wake.
    viewer.beginBatch();
    _ = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 0, .data = "hello" } } });
    viewer.endBatch();
    viewer.flushPaneDeferred(null, pane, 0);
    try testing.expect(pane.stream.handler.visual_output);
    Viewer.wakePane(pane);
    try testing.expectEqual(@as(usize, 1), wakes);
    try testing.expect(!pane.stream.handler.visual_output);

    viewer.beginBatch();
    _ = viewer.next(.{ .tmux = .{ .output = .{
        .pane_id = 0,
        .data = "\\033]2;spin\\007",
    } } });
    viewer.endBatch();
    var actions: std.ArrayList(Viewer.Action) = .empty;
    viewer.flushAllDeferredPanes(&actions, 0);
    try testing.expectEqual(@as(usize, 1), wakes);
}

// ROOTSHELL-TMUX (id=viewer-output-batch)
test "output batch: staged output survives an uninitialized pane's snapshot" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    const pane = viewer.panes.get(0).?;
    pane.initialized = false;

    viewer.beginBatch();
    // No snapshot in flight: output is suppressed and the pane is flagged for
    // an atomic recapture instead of replaying a partial screen.
    _ = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 0, .data = "dropped" } } });
    try testing.expect(pane.capture_dirty);
    try testing.expectEqual(@as(usize, 0), pane.pending_vt.items.len);
    viewer.endBatch();
}

// Output and resizes interleave, so the journal must keep BOTH boundaries:
// collapsing to "the latest size" replays A and B on the same grid when B was
// produced at an intermediate width. ROOTSHELL-TMUX (id=viewer-output-batch)
test "output batch: interleaved resizes keep their output boundaries" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    const pane = viewer.panes.get(0).?;
    const alloc = testing.allocator;

    // A, resize 100, B, resize 120 — all while the flush cannot run.
    viewer.beginBatch();
    _ = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 0, .data = "A" } } });
    Viewer.stageResize(alloc, pane, 0, 100, 30);
    _ = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 0, .data = "B" } } });
    Viewer.stageResize(alloc, pane, 0, 120, 40);
    viewer.endBatch();

    try testing.expectEqualStrings("AB", pane.pending_vt.items);
    try testing.expectEqual(@as(usize, 4), pane.staged.items.len);
    try testing.expectEqual(@as(usize, 1), pane.staged.items[0].output);
    try testing.expectEqual(@as(size.CellCountInt, 100), pane.staged.items[1].resize.cols);
    try testing.expectEqual(@as(usize, 1), pane.staged.items[2].output);
    try testing.expectEqual(@as(size.CellCountInt, 120), pane.staged.items[3].resize.cols);

    var actions: std.ArrayList(Viewer.Action) = .empty;
    viewer.flushAllDeferredPanes(&actions, 0);

    try testing.expectEqual(@as(usize, 0), pane.staged.items.len);
    try testing.expectEqual(@as(usize, 0), pane.pending_vt.items.len);
    try testing.expectEqual(@as(size.CellCountInt, 120), pane.terminal.cols);
    try testing.expectEqual(@as(size.CellCountInt, 40), pane.terminal.rows);
}

/// One step of a pane-op sequence for the batched-vs-sequential comparisons.
const BatchStep = union(enum) {
    out: []const u8,
    resize: struct { cols: size.CellCountInt, rows: size.CellCountInt },
};

/// Run `steps` against a fresh viewer's pane 0 and return its screen dump.
/// `batched` stages everything and flushes once; otherwise each step is applied
/// on its own, which is what the pre-batch code did.
fn runBatchSteps(steps: []const BatchStep, batched: bool) ![]const u8 {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);
    const pane = viewer.panes.get(0).?;
    pane.initialized = true;

    if (batched) viewer.beginBatch();
    for (steps) |step| {
        switch (step) {
            .out => |d| _ = viewer.next(.{ .tmux = .{ .output = .{
                .pane_id = 0,
                .data = d,
            } } }),
            .resize => |r| Viewer.stageResize(testing.allocator, pane, 0, r.cols, r.rows),
        }
        if (!batched) viewer.flushAllDeferredPanes(null, 0);
    }
    if (batched) {
        viewer.endBatch();
        viewer.flushAllDeferredPanes(null, 0);
    }

    return pane.terminal.screens.active.dumpStringAlloc(
        testing.allocator,
        .{ .active = .{} },
    );
}

fn expectBatchMatchesSequential(steps: []const BatchStep) !void {
    const got = try runBatchSteps(steps, true);
    defer testing.allocator.free(got);
    const want = try runBatchSteps(steps, false);
    defer testing.allocator.free(want);
    try testing.expectEqualStrings(want, got);
}

// Batching must be invisible: output written before a resize has to land on the
// grid it was written for, wrapping and all. Checking only the final dimensions
// would miss that. ROOTSHELL-TMUX (id=viewer-output-batch)
test "output batch: interleaved resizes match immediate sequential application" {
    try expectBatchMatchesSequential(&.{
        .{ .resize = .{ .cols = 20, .rows = 10 } },
        // 30 columns of text: wraps at 20, would not at 40.
        .{ .out = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" },
        .{ .resize = .{ .cols = 40, .rows = 10 } },
        .{ .out = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" },
        .{ .resize = .{ .cols = 15, .rows = 10 } },
        .{ .out = "cccccccccccccccccccc" },
    });
}

// Same, with absolute cursor positioning: a CUP addressed to the old grid must
// not be re-interpreted at the new width.
// ROOTSHELL-TMUX (id=viewer-output-batch)
test "output batch: cursor addressing respects the grid it was written for" {
    try expectBatchMatchesSequential(&.{
        .{ .resize = .{ .cols = 30, .rows = 8 } },
        .{ .out = "\\033[4;25Hedge" },
        .{ .resize = .{ .cols = 60, .rows = 8 } },
        .{ .out = "\\033[4;25Hwide" },
        .{ .resize = .{ .cols = 30, .rows = 8 } },
    });
}

// A wrapped `ESC Ptmux;` sequence is recovered by the pane handler and replayed
// separately, so it must drain before a later resize rather than after the whole
// journal. ROOTSHELL-TMUX (id=streamterm-tmux-passthrough, id=viewer-output-batch)
test "output batch: wrapped passthrough replays before a following resize" {
    try expectBatchMatchesSequential(&.{
        .{ .resize = .{ .cols = 30, .rows = 8 } },
        // ESC P tmux; ESC ESC [ 4 ; 25 H (doubled ESC per the tmux envelope),
        // then ESC \ to close, then text at that position.
        .{ .out = "\\033Ptmux;\\033\\033[4;25H\\033\\\\here" },
        .{ .resize = .{ .cols = 60, .rows = 8 } },
        .{ .out = "after" },
    });
}

// Adjacent `%output` records coalesce into one journal entry, which must not put
// a later record's text in front of the replay owed by an earlier one — no
// resize needed to expose it.
// ROOTSHELL-TMUX (id=streamterm-tmux-passthrough, id=viewer-output-batch)
test "output batch: passthrough in one record replays before the next record" {
    try expectBatchMatchesSequential(&.{
        .{ .resize = .{ .cols = 30, .rows = 8 } },
        .{ .out = "\\033Ptmux;\\033\\033[4;10H\\033\\134" },
        .{ .out = "text" },
    });
}

// tmux splits `%output` at arbitrary offsets, so the record that CLOSES an
// envelope (and thus produces the replay) can hold only the terminator. Sealing
// has to cover that record too, not just the one carrying the opener.
// ROOTSHELL-TMUX (id=streamterm-tmux-passthrough, id=viewer-output-batch)
test "output batch: a fragmented envelope still replays before later text" {
    try expectBatchMatchesSequential(&.{
        .{ .resize = .{ .cols = 30, .rows = 8 } },
        // Opener + body, envelope left OPEN.
        .{ .out = "\\033Ptmux;\\033\\033[4;10H" },
        // Terminator only: no `ESC P` anywhere in this record.
        .{ .out = "\\033\\134" },
        // Must not merge ahead of the replay the record above produced.
        .{ .out = "text" },
    });
}

// The opener itself can straddle two records, which no fixed two-byte match
// would see. ROOTSHELL-TMUX (id=streamterm-tmux-passthrough)
test "output batch: an envelope opener split across records still seals" {
    try expectBatchMatchesSequential(&.{
        .{ .resize = .{ .cols = 30, .rows = 8 } },
        .{ .out = "\\033" },
        .{ .out = "Ptmux;\\033\\033[4;10H\\033\\134" },
        .{ .out = "text" },
    });
}

// The TERMINATOR can straddle records too: the record completing it carries
// only a backslash, so no byte in it hints at an envelope boundary. This is why
// the journal keeps every notification boundary rather than sniffing bytes.
// ROOTSHELL-TMUX (id=streamterm-tmux-passthrough, id=viewer-output-batch)
test "output batch: an envelope terminator split across records still replays first" {
    try expectBatchMatchesSequential(&.{
        .{ .resize = .{ .cols = 30, .rows = 8 } },
        // Opener, body, and the ESC half of the terminator.
        .{ .out = "\\033Ptmux;\\033\\033[4;10H\\033" },
        // Just the '\' that completes it — no ESC, no 0x9C.
        .{ .out = "\\134" },
        .{ .out = "text" },
    });
}

/// A wrapped one-cell Kitty transmit-and-place that leaves the cursor alone,
/// as an octal-escaped `%output` payload. `id` is the image id.
fn wrappedImage(comptime id: []const u8) []const u8 {
    return "\\033Ptmux;\\033\\033_Ga=T,t=d,f=24,s=1,v=1,c=1,r=1,C=1,q=2,p=1,i=" ++
        id ++ ";////\\033\\033\\134\\033\\134";
}

/// Feed each record to pane 0 as one `%output`, all in one batch, then check
/// where each image sits (`null` = not placed) and what the screen reads.
fn expectWrappedImages(
    records: []const []const u8,
    images: []const struct { id: u32, at: ?struct { x: usize, y: usize } },
    screen: []const u8,
) !void {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);
    const pane = viewer.panes.get(0).?;
    pane.initialized = true;
    // Placements need a known cell size.
    pane.terminal.width_px = 800;
    pane.terminal.height_px = 480;

    viewer.beginBatch();
    _ = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 0, .data = "\\033[H\\033[2J" } } });
    for (records) |data| {
        _ = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 0, .data = data } } });
    }
    viewer.endBatch();
    viewer.flushAllDeferredPanes(null, 0);

    const active = pane.terminal.screens.active;
    for (images) |image| {
        const placement = active.kitty_images.placements.get(.{
            .image_id = image.id,
            .placement_id = .{ .tag = .external, .id = 1 },
        });
        const at = image.at orelse {
            try testing.expect(placement == null);
            continue;
        };
        const pin = (placement orelse return error.ImageNotPlaced).location.pin.*;
        const point = active.pages.pointFromPin(.active, pin).?.active;
        try testing.expectEqual(at.x, @as(usize, point.x));
        try testing.expectEqual(at.y, @as(usize, point.y));
    }

    const got = try active.dumpStringAlloc(testing.allocator, .{ .active = .{} });
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(screen, std.mem.trimEnd(u8, got, "\n"));
}

// OpenCode moves the cursor, places an image through an envelope, then moves on
// and draws text, all in one record. The image belongs where the cursor was when
// its envelope arrived, not where the record left it.
// ROOTSHELL-TMUX (id=streamterm-tmux-passthrough)
test "passthrough order: an image lands where the cursor was" {
    if (comptime !build_options.kitty_graphics) return error.SkipZigTest;
    try expectWrappedImages(
        &.{"\\033[3;5H" ++ (comptime wrappedImage("7")) ++ "\\033[1;1Htext"},
        &.{.{ .id = 7, .at = .{ .x = 4, .y = 2 } }},
        "text",
    );
}

test "passthrough order: an envelope split across records keeps its place" {
    if (comptime !build_options.kitty_graphics) return error.SkipZigTest;
    const image = comptime wrappedImage("7");
    // Every split outside an octal escape, which tmux never divides. The euro
    // sign before the envelope is split too.
    const all = "\\033[3;5H\xE2\x82\xAC" ++ image ++ "\\033[1;1Htext";
    var i: usize = 1;
    while (i < all.len) : (i += 1) {
        const from = i -| 3;
        if (std.mem.findScalar(u8, all[from..i], '\\') != null) continue;
        errdefer std.debug.print("split at {}\n", .{i});
        try expectWrappedImages(
            &.{ all[0..i], all[i..] },
            &.{.{ .id = 7, .at = .{ .x = 5, .y = 2 } }},
            "text\n\n    \xE2\x82\xAC",
        );
    }
}

test "passthrough order: two images in one record keep their own places" {
    if (comptime !build_options.kitty_graphics) return error.SkipZigTest;
    try expectWrappedImages(
        &.{"\\033[3;5H" ++ (comptime wrappedImage("7")) ++
            "\\033[6;9H" ++ (comptime wrappedImage("8")) ++ "\\033[1;1Htext"},
        &.{
            .{ .id = 7, .at = .{ .x = 4, .y = 2 } },
            .{ .id = 8, .at = .{ .x = 8, .y = 5 } },
        },
        "text",
    );
}

test "passthrough order: a delete then a new placement" {
    if (comptime !build_options.kitty_graphics) return error.SkipZigTest;
    try expectWrappedImages(
        &.{
            "\\033[3;5H" ++ (comptime wrappedImage("7")) ++ (comptime wrappedImage("8")),
            "\\033Ptmux;\\033\\033_Ga=d,d=i,i=7,q=2\\033\\033\\134\\033\\134" ++
                "\\033[6;9H" ++
                "\\033Ptmux;\\033\\033_Ga=p,i=8,p=1,c=1,r=1,C=1,q=2\\033\\033\\134\\033\\134" ++
                "\\033[1;1Htext",
        },
        &.{
            .{ .id = 7, .at = null },
            .{ .id = 8, .at = .{ .x = 8, .y = 5 } },
        },
        "text",
    );
}

// Include cuts between the envelopes and after just the second opener's ESC.
test "passthrough order: a sequence split over adjacent envelopes" {
    if (comptime !build_options.kitty_graphics) return error.SkipZigTest;
    const first = "\\033[3;5H" ++
        "\\033Ptmux;\\033\\033_Ga=T,t=d,f=24,s=1,v=1,c=1,r=1,C=1,q=2,p=1,\\033\\134";
    const all = first ++ "\\033Ptmux;i=7;////\\033\\033\\134\\033\\134" ++ "\\033[1;1Htext";
    var i: usize = 1;
    while (i <= all.len) : (i += 1) {
        if (std.mem.findScalar(u8, all[i -| 3..i], '\\') != null) continue;
        errdefer std.debug.print("split at {}\n", .{i});
        try expectWrappedImages(
            &.{ all[0..i], all[i..] },
            &.{.{ .id = 7, .at = .{ .x = 4, .y = 2 } }},
            "text",
        );
    }
}

test "passthrough order: a raw DCS query observes the preceding wrapped SGR" {
    const bold = "\x1bP1$r0;1m\x1b\\";
    const da = "\x1b[?62;22c";
    const normal = "\x1bP1$r0m\x1b\\";
    // Only 3.5a needs the raw DECRQSS replies. Every version needs both
    // wrapped replies, in order, and none needs a second raw DA reply.
    const cases = [_]struct { version: []const u8, replies: []const u8 }{
        .{ .version = "3.5a", .replies = bold ++ da ++ normal ++ normal },
        .{ .version = "3.6", .replies = da ++ normal },
        .{ .version = "next-3.8", .replies = da ++ normal },
    };
    for (cases) |case| {
        var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
        defer viewer.deinit();
        try driveStartupOneWindow(&viewer);
        try viewer.receivedTmuxVersion(case.version);

        // The first DECRQSS must see bold even though its ESC P immediately
        // follows the envelope. Follow it with raw and wrapped DA, then reset
        // the style and query again, both raw and wrapped.
        viewer.receivedOutput(0, "\\033Ptmux;\\033\\033[1m\\033\\134\\033P$qm\\033\\134" ++
            "\\033[c\\033Ptmux;\\033\\033[c\\033\\134" ++
            "\\033[0m\\033P$qm\\033\\134\\033Ptmux;\\033\\033P$qm\\033\\033\\134\\033\\134");
        viewer.flushAllDeferredPanes(null, 0);

        const expected = try Viewer.formatSendKeys(testing.allocator, 0, case.replies);
        defer testing.allocator.free(expected);
        var it = viewer.command_queue.iterator(.forward);
        const cmd = it.next() orelse return error.MissingReplies;
        try testing.expectEqualStrings(expected, cmd.user);
        try testing.expect(it.next() == null);
    }
}

test "passthrough order: raw DECRQSS with C1 ST still needs a reply on tmux 3.6+" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);
    try viewer.receivedTmuxVersion("next-3.8");

    // The response is encoded with ESC \ in both cases. Only the request
    // terminator distinguishes the query tmux handles from the one it misses.
    viewer.receivedOutput(0, "\\033P$qm\\033\\134\\033[1m\\033P$qm");
    // No ESC backslash follows. tmux will time out without dispatching.
    viewer.receivedOutput(0, "\x9c");
    viewer.flushAllDeferredPanes(null, 0);

    const expected = try Viewer.formatSendKeys(testing.allocator, 0, "\x1bP1$r0;1m\x1b\\");
    defer testing.allocator.free(expected);
    var it = viewer.command_queue.iterator(.forward);
    const cmd = it.next() orelse return error.MissingReplies;
    try testing.expectEqualStrings(expected, cmd.user);
    try testing.expect(it.next() == null);
}

test "passthrough order: trailing ST dispatches the original C1-terminated DECRQSS in tmux" {
    const bold = "\x1bP1$r0;1m\x1b\\";
    const normal = "\x1bP1$r0m\x1b\\";
    const cases = [_]struct { version: []const u8, expected: []const u8 }{
        .{ .version = "3.5a", .expected = bold ++ normal },
        .{ .version = "3.6", .expected = normal },
        .{ .version = "next-3.8", .expected = normal },
    };
    for (cases) |case| {
        var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
        defer viewer.deinit();
        try driveStartupOneWindow(&viewer);
        try viewer.receivedTmuxVersion(case.version);

        // tmux dispatches the original SGR query on ESC \, even though
        // its answer is failure. The second query is just payload to tmux.
        viewer.receivedOutput(0, "\\033[1m\\033P$qm\x9c");
        viewer.receivedOutput(0, "\\033[0m\\033P$qm\\033");
        viewer.receivedOutput(0, "\\134");
        viewer.flushAllDeferredPanes(null, 0);
        const expected = try Viewer.formatSendKeys(testing.allocator, 0, case.expected);
        defer testing.allocator.free(expected);
        var it = viewer.command_queue.iterator(.forward);
        const cmd = it.next() orelse return error.MissingReplies;
        try testing.expectEqualStrings(expected, cmd.user);
        try testing.expect(it.next() == null);
    }
}

test "passthrough order: no duplicate reply for C1 ST immediately followed by ESC backslash" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);
    try viewer.receivedTmuxVersion("next-3.8");
    viewer.receivedOutput(0, "\\033P$qm\x9c\\033\\134");
    viewer.flushAllDeferredPanes(null, 0);
    try testing.expect(viewer.command_queue.empty());
}

test "passthrough order: tmux misses queries until the first real ST after an early exit" {
    const query = "\\033P$qm\\033\\134";
    const reply = "\x1bP1$r0m\x1b\\";
    const da = "\x1b[?62;22c";
    const cases = [_]struct { end: []const u8, early: bool }{
        .{ .end = "\\030", .early = true }, // CAN
        .{ .end = "\\032", .early = true }, // SUB
        .{ .end = "\x9c", .early = true }, // C1 ST
        .{ .end = "\\033\\134", .early = false }, // normal ST
        .{ .end = "Ü\\033\\134", .early = false }, // 0x9C in UTF-8
    };
    for (cases) |case| {
        var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
        defer viewer.deinit();
        try driveStartupOneWindow(&viewer);
        try viewer.receivedTmuxVersion("3.6");
        const data = try std.mem.concat(testing.allocator, u8, &.{
            "\\033Ptmux;x", case.end, query, query,
        });
        defer testing.allocator.free(data);
        viewer.receivedOutput(0, data);
        viewer.flushAllDeferredPanes(null, 0);

        // Repeat across flushes. A DA has no ST, and doubled ESC followed by
        // backslash is payload to tmux. Only the first DECRQSS closes the DCS.
        viewer.receivedOutput(0, "\\033Ptmux;x");
        viewer.receivedOutput(0, case.end);
        viewer.flushAllDeferredPanes(null, 0);
        viewer.receivedOutput(0, "\\033\\033\\134\\033[c\\033P$qm\\033");
        viewer.flushAllDeferredPanes(null, 0);
        viewer.receivedOutput(0, "\\134" ++ query ++ "\\033[c");
        viewer.flushAllDeferredPanes(null, 0);

        var it = viewer.command_queue.iterator(.forward);
        if (case.early) {
            for ([_][]const u8{ reply, da, reply }) |payload| {
                const expected = try Viewer.formatSendKeys(testing.allocator, 0, payload);
                defer testing.allocator.free(expected);
                const cmd = it.next() orelse return error.MissingReplies;
                try testing.expectEqualStrings(expected, cmd.user);
            }
        }
        try testing.expect(it.next() == null);
    }
}

test "passthrough order: tmux ground timeout restores reply filtering" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);
    try viewer.receivedTmuxVersion("3.6");
    const pane = viewer.panes.get(0).?;

    viewer.receivedOutput(0, "\\033");
    viewer.receivedOutput(0, "Ptmux;x\\030");
    viewer.flushAllDeferredPanes(null, 0);
    try testing.expect(pane.stream.handler.tmux_dcs_open);
    try testing.expect(pane.tmux_dcs_deadline_ms > 0);
    // Simulate the server timing out before any real ST arrives.
    pane.tmux_dcs_deadline_ms = 0;
    viewer.receivedOutput(0, "\\033[c\\033P$qm\\033\\134");
    viewer.flushAllDeferredPanes(null, 0);
    try testing.expect(viewer.command_queue.empty());
    try testing.expect(!pane.stream.handler.tmux_dcs_open);
}

test "passthrough order: UTF-8 continuation 0x9C across envelopes" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);
    const pane = viewer.panes.get(0).?;
    // Split Ü, 远 and a four-byte character across envelopes. The final
    // 0x9C is a standalone C1 ST and must still release the raw stream.
    for ([_][]const u8{ "\xc3", "\x9c", "\xe8", "\xbf", "\x9c", "\xf0", "\x9f", "\x9c\x80" }) |part| {
        viewer.receivedOutput(0, "\\033Ptmux;");
        viewer.receivedOutput(0, part);
        viewer.receivedOutput(0, "\\033\\134");
        viewer.flushAllDeferredPanes(null, 0);
    }
    viewer.receivedOutput(0, "\\033Ptmux;!\x9c.");
    viewer.flushAllDeferredPanes(null, 0);
    try testing.expect(pane.stream.ground());
    const got = try pane.terminal.plainString(testing.allocator);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("Ü远\xf0\x9f\x9c\x80!.", got);
}

test "passthrough order: cancelled envelopes cannot change pending UTF-8" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);
    const pane = viewer.panes.get(0).?;

    // CAN discards the ASCII byte that would interrupt Ü. SUB discards a
    // lead byte that would turn the final standalone ST into a continuation.
    pane.stream.nextSlice("\x1bPtmux;\xc3\x1b\\\x1bPtmux;x\x18\x1bPtmux;\x9c\x1b\\");
    pane.stream.nextSlice("\x1bPtmux;\xc3\x1a\x1bPtmux;\x9cOK");
    try testing.expect(pane.stream.ground());
    const got = try pane.terminal.plainString(testing.allocator);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("ÜOK", got);
}

test "passthrough order: completed commands run while an inner sequence awaits another flush" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);
    const pane = viewer.panes.get(0).?;

    // A single payload can end between UTF-8 bytes. The raw pane stream
    // remains free to process the next envelope one byte at a time.
    viewer.receivedOutput(0, "\\033Ptmux;\\033\\033[3;5H\xE2\\033\\134");
    viewer.flushAllDeferredPanes(null, 0);
    try testing.expect(pane.stream.ground());
    try testing.expectEqual(4, pane.terminal.screens.active.cursor.x);
    try testing.expectEqual(2, pane.terminal.screens.active.cursor.y);
    for ([_][]const u8{ "\\033", "P", "tmux;", "\x82", "\xAC", "\\033", "\\134", "!" }) |data| {
        viewer.receivedOutput(0, data);
        viewer.flushAllDeferredPanes(null, 0);
    }
    const got = try pane.terminal.screens.active.dumpStringAlloc(testing.allocator, .{ .active = .{} });
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("\n\n    €!", std.mem.trimEnd(u8, got, "\n"));
}

test "passthrough order: nested envelopes run in place up to the nesting limit" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);
    const pane = viewer.panes.get(0).?;

    // At the last supported layer, a further envelope is dropped. Text on
    // both sides of it and at every outer layer must still run in order.
    const alloc = testing.allocator;
    var data = try alloc.dupe(u8, "a\x1bPtmux;drop\x1b\\b");
    defer alloc.free(data);
    for (0..pane.passthrough.len) |_| {
        const escaped = try std.mem.replaceOwned(u8, alloc, data, "\x1b", "\x1b\x1b");
        defer alloc.free(escaped);
        const outer = try std.fmt.allocPrint(alloc, "(\x1bPtmux;{s}\x1b\\)", .{escaped});
        alloc.free(data);
        data = outer;
    }
    pane.stream.nextSlice(data);
    const got = try pane.terminal.screens.active.dumpStringAlloc(alloc, .{ .active = .{} });
    defer alloc.free(got);
    try testing.expectEqualStrings("((((((((ab))))))))", std.mem.trimEnd(u8, got, "\n"));
}

// A snapshot that waits on the renderer sits in front of the journal, so it must
// restore the grid the journal STARTS from, not the size its later resizes end
// at. ROOTSHELL-TMUX (id=viewer-output-batch)
test "output batch: a deferred snapshot replays the journal from its base grid" {
    // The journal must START with output so the base grid actually matters: an
    // opening resize would carry both variants to the same width regardless.
    const steps = [_]BatchStep{
        // 30 columns: wraps at the pre-snapshot width of 20, not at 50.
        .{ .out = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" },
        .{ .resize = .{ .cols = 50, .rows = 10 } },
        .{ .out = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" },
    };

    const got = try runSnapshotThenSteps(&steps, true);
    defer testing.allocator.free(got);
    const want = try runSnapshotThenSteps(&steps, false);
    defer testing.allocator.free(want);
    try testing.expectEqualStrings(want, got);
}

/// Land a capture snapshot while the renderer is held, then run `steps`.
/// `deferred` keeps the lock so the snapshot and the journal apply together in
/// one window; otherwise each lands on its own.
fn runSnapshotThenSteps(steps: []const BatchStep, deferred: bool) ![]const u8 {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    const pane = viewer.panes.get(0).?;
    var mutex: std.Io.Mutex = .init;
    var ctx: u8 = 0;
    const callbacks = struct {
        fn wake(_: ?*anyopaque) void {}
        fn post(_: ?*anyopaque, _: Viewer.PaneOscEvent) void {}
    };
    pane.attachRenderer(&mutex, &ctx, callbacks.wake, &ctx, callbacks.post);
    defer pane.detachRenderer();

    // Settle the pane at a narrow grid first: this is the width the journal's
    // opening output is produced for, and what the snapshot must restore to.
    Viewer.stageResize(testing.allocator, pane, 0, 20, 10);
    viewer.flushAllDeferredPanes(null, 0);

    try viewer.queuePaneSnapshot(0);
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    _ = (try viewer.takePendingCommand(arena.allocator())).?;
    viewer.recordTrackedSend();

    if (deferred) mutex.lockUncancelable(testing.io);
    try feedSnapshotTest(&viewer, "snap\r\n", snapshotTestState);
    if (!deferred) viewer.flushAllDeferredPanes(null, 0);

    if (deferred) viewer.beginBatch();
    for (steps) |step| {
        switch (step) {
            .out => |d| _ = viewer.next(.{ .tmux = .{ .output = .{
                .pane_id = 0,
                .data = d,
            } } }),
            .resize => |r| Viewer.stageResize(testing.allocator, pane, 0, r.cols, r.rows),
        }
        if (!deferred) viewer.flushAllDeferredPanes(null, 0);
    }
    if (deferred) {
        viewer.endBatch();
        mutex.unlock(testing.io);
        viewer.flushAllDeferredPanes(null, 0);
    }

    return pane.terminal.screens.active.dumpStringAlloc(
        testing.allocator,
        .{ .active = .{} },
    );
}

// A capture snapshot discards the staged journal, so the pane's authoritative
// size has to survive separately or it stays at the old width forever.
// ROOTSHELL-TMUX (id=viewer-output-batch)
test "output batch: a snapshot recovery still reaches the staged size" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    const pane = viewer.panes.get(0).?;
    var mutex: std.Io.Mutex = .init;
    var ctx: u8 = 0;
    const callbacks = struct {
        fn wake(_: ?*anyopaque) void {}
        fn post(_: ?*anyopaque, _: Viewer.PaneOscEvent) void {}
    };
    pane.attachRenderer(&mutex, &ctx, callbacks.wake, &ctx, callbacks.post);
    defer pane.detachRenderer();

    // A resize tmux told us about, still unapplied.
    Viewer.stageResize(testing.allocator, pane, 0, 100, 50);
    try testing.expectEqual(@as(size.CellCountInt, 100), pane.grid_size.cols);

    // A snapshot lands and wipes the journal on its way in. Hold the renderer
    // so it stays staged until the explicit flush below.
    try viewer.queuePaneSnapshot(0);
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    _ = (try viewer.takePendingCommand(arena.allocator())).?;
    viewer.recordTrackedSend();
    mutex.lockUncancelable(testing.io);
    try feedSnapshotTest(&viewer, "hello\r\n", snapshotTestState);
    try testing.expect(pane.pending_snapshot != null);
    mutex.unlock(testing.io);
    viewer.flushAllDeferredPanes(null, 0);

    // The pane still reaches the size tmux reported, not the pre-resize one.
    try testing.expect(pane.initialized);
    try testing.expectEqual(@as(size.CellCountInt, 100), pane.terminal.cols);
    try testing.expectEqual(@as(size.CellCountInt, 50), pane.terminal.rows);
}

// A session switch destroys every pane, so effects staged earlier in the same
// chunk have to be delivered first. ROOTSHELL-TMUX (id=viewer-output-batch)
test "output batch: %session-changed rescues a staged clipboard write" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);
    viewer.panes.get(0).?.initialized = true;

    // OSC 52 stages behind the batch, then the session switches in the same
    // chunk before any flush could run.
    viewer.beginBatch();
    _ = viewer.next(.{ .tmux = .{ .output = .{
        .pane_id = 0,
        .data = "\\033]52;c;aGVsbG8=\\007",
    } } });
    try testing.expect(viewer.panes.get(0).?.staged.items.len > 0);

    const actions = viewer.next(.{ .tmux = .{ .session_changed = .{
        .id = 2,
        .name = "other",
    } } });

    var found = false;
    for (actions) |a| {
        if (a != .pane_clipboard_write) continue;
        found = true;
        try testing.expectEqual(@as(u8, 'c'), a.pane_clipboard_write.kind);
        try testing.expectEqualStrings("aGVsbG8=", a.pane_clipboard_write.data);
    }
    try testing.expect(found);

    // The replacement keeps staging so the rest of the chunk stays batched.
    try testing.expect(viewer.batching);
    viewer.endBatch();
}

// Back-to-back resizes with no output between them observe no intermediate
// grid, so they collapse. ROOTSHELL-TMUX (id=viewer-output-batch)
test "output batch: adjacent resizes coalesce" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupOneWindow(&viewer);

    const pane = viewer.panes.get(0).?;
    const alloc = testing.allocator;

    Viewer.stageResize(alloc, pane, 0, 100, 30);
    Viewer.stageResize(alloc, pane, 0, 110, 32);
    Viewer.stageResize(alloc, pane, 0, 120, 40);
    try testing.expectEqual(@as(usize, 1), pane.staged.items.len);
    try testing.expectEqual(@as(size.CellCountInt, 120), pane.staged.items[0].resize.cols);

    viewer.flushAllDeferredPanes(null, 0);
    try testing.expectEqual(@as(size.CellCountInt, 120), pane.terminal.cols);
}

// One deadline for the whole sweep, not one per pane: N contended panes must
// not stall the control channel N times as long.
// ROOTSHELL-TMUX (id=viewer-output-batch)
test "output batch: the flush budget is a total, not per pane" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    try driveStartupTwoWindows(&viewer);

    var mutexes: [2]std.Io.Mutex = .{ .init, .init };
    var dummy_ctx: u8 = 0;
    const wake_fn = struct {
        fn wake(_: ?*anyopaque) void {}
    }.wake;
    const osc_post_fn = struct {
        fn post(_: ?*anyopaque, _: Viewer.PaneOscEvent) void {}
    }.post;

    var staged: usize = 0;
    var it = viewer.panes.iterator();
    while (it.next()) |kv| : (staged += 1) {
        if (staged >= mutexes.len) break;
        const pane = kv.value_ptr.*;
        pane.attachRenderer(&mutexes[staged], &dummy_ctx, wake_fn, &dummy_ctx, osc_post_fn);
        mutexes[staged].lockUncancelable(testing.io);
        try pane.pending_vt.appendSlice(testing.allocator, "x");
        try pane.staged.append(testing.allocator, .{ .output = 1 });
    }
    defer {
        var dit = viewer.panes.iterator();
        var i: usize = 0;
        while (dit.next()) |kv| : (i += 1) {
            if (i >= mutexes.len) break;
            mutexes[i].unlock(testing.io);
            kv.value_ptr.*.detachRenderer();
        }
    }
    try testing.expectEqual(@as(usize, 2), staged);

    const budget = 20 * std.time.ns_per_ms;
    const started: std.Io.Timestamp = .now(testing.io, .awake);
    viewer.flushAllDeferredPanes(null, budget);
    const spent = started.durationTo(.now(testing.io, .awake)).nanoseconds;

    // Both panes are wedged, so the sweep spends the budget once, not twice.
    // Generous slack for scheduling; the bug this pins is a 2x overrun.
    try testing.expect(spent < 2 * @as(i128, budget));
}

// The graveyard frees the pane while holding its lock, so it must not read the
// pane's io to unlock. The page allocator unmaps on free, so a late read faults.
// ROOTSHELL-TMUX (id=viewer-orphan-graveyard)
test "orphaned pane: freeing it does not touch it again" {
    const alloc = std.heap.page_allocator;

    // The last hold is released after the viewer is gone.
    {
        var viewer = try Viewer.init(testing.io, alloc, 80, 24);
        var viewer_alive = true;
        defer if (viewer_alive) viewer.deinit();
        try driveStartupOneWindow(&viewer);

        const pane = viewer.panes.get(0).?;
        pane.clearPendingAttach();
        pane.acquireSnapshotRef();
        viewer.deinit();
        viewer_alive = false;
        try testing.expectEqual(pane, orphan_head.?);
        pane.releaseSnapshotRef();
        try testing.expectEqual(null, orphan_head);
    }

    // The last hold goes away just before the pane is orphaned.
    {
        var viewer = try Viewer.init(testing.io, alloc, 80, 24);
        defer viewer.deinit();
        try driveStartupOneWindow(&viewer);

        const pane = viewer.panes.get(0).?;
        pane.clearPendingAttach();
        try testing.expect(viewer.panes.swapRemove(0));
        orphanPane(pane, alloc);
        try testing.expectEqual(null, orphan_head);
    }
}

test "setColors owns a copy of the palette" {
    // ROOTSHELL-TMUX (id=viewer-pane-palette-owner): Terminal.deinit frees an
    // owned palette, so the viewer must never share one with the gateway
    // terminal or across setColors calls. The testing allocator catches a
    // double free or leak.
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    var themed = color.default;
    themed[1] = .{ .r = 0x12, .g = 0x34, .b = 0x56 };

    var gateway: Terminal.Colors = .default;
    gateway.palette = try .init(testing.allocator, themed);
    defer gateway.palette.deinit(testing.allocator);
    gateway.palette.set(2, .{ .r = 1, .g = 2, .b = 3 });

    try viewer.setColors(gateway);
    try testing.expect(viewer.colors.palette.original != gateway.palette.original);
    try testing.expectEqual(themed[1], viewer.colors.palette.original[1]);
    try testing.expectEqual(gateway.palette.current[2], viewer.colors.palette.current[2]);

    // Replacing the colors frees the previous copy exactly once.
    try viewer.setColors(gateway);
    viewer.updateColors(null, null, null, color.default);
    try testing.expectEqual(color.default[1], viewer.colors.palette.original[1]);
}

// ROOTSHELL (id=config-osc-color-report-background)
test "reported background prefers override, then report color, then default" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();

    const default: color.RGB = .{ .r = 0x10, .g = 0x20, .b = 0x30 };
    const report: color.RGB = .{ .r = 0x40, .g = 0x50, .b = 0x60 };
    const override: color.RGB = .{ .r = 0x70, .g = 0x80, .b = 0x90 };
    viewer.colors.background.default = default;
    try testing.expectEqual(default, viewer.reportedBackground().?);
    viewer.report_background = report;
    try testing.expectEqual(report, viewer.reportedBackground().?);
    viewer.colors.background.set(override);
    try testing.expectEqual(override, viewer.reportedBackground().?);
}

// ROOTSHELL-TMUX (id=tmux-floating-panes)
test "subscribe_layouts command formats refresh-client -B" {
    const cmd: Command = .subscribe_layouts;
    var builder: std.Io.Writer.Allocating = .init(testing.allocator);
    defer builder.deinit();
    try cmd.formatCommand(&builder.writer);
    try testing.expectEqualStrings(
        "refresh-client -B 'ghostty_layout:@*:#{window_layout} #{window_visible_layout} #{window_raw_flags} " ++
            "#{P:#{?@rootshell-minimized,#{pane_id} ,}}'\n",
        builder.writer.buffered(),
    );
}

// ROOTSHELL-TMUX (id=tmux-floating-panes): verbatim tmux 3.8 output for a
// window zoomed on %5 with %8 created by `new-pane -A` and focused.
test "zoom target and above-zoom floats come from the visible layout" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var viewer: Viewer = undefined;
    viewer.alloc = testing.allocator;
    viewer.minimized_panes = .empty;

    var window: Viewer.Window = .{
        .id = 3,
        .width = 100,
        .height = 30,
        .zoomed = true,
        .active_pane_id = 8,
        .layout = try Layout.parseServer(alloc,
            \\{"V":2,"L":{"t":"h","w":100,"h":30,"x":0,"y":0,"c":[{"t":"p","w":50,"h":30,"x":0,"y":0,"l":0,"i":0,"I":"%5"},{"t":"p","w":49,"h":30,"x":51,"y":0,"i":1,"I":"%6"},{"t":"p","w":28,"h":6,"x":51,"y":16,"a":true,"i":3,"z":0,"I":"%8"},{"t":"p","w":28,"h":6,"x":3,"y":3,"i":2,"z":1,"I":"%7"}]}}
        ),
    };
    try viewer.applyFloatState(alloc, &window,
        \\{"V":2,"L":{"t":"v","w":100,"h":30,"x":0,"y":0,"c":[{"t":"p","w":100,"h":30,"x":0,"y":0,"l":0,"i":0,"I":"%5"},{"t":"p","w":40,"h":9,"x":20,"y":2,"a":true,"i":3,"z":0,"I":"%8"}]}}
    );
    try testing.expectEqual(@as(?usize, 5), window.zoomed_pane_id);
    for (window.layout.floating) |f| {
        try testing.expectEqual(f.pane == 8, f.above_zoom);
    }
    // Moved and resized above the zoom: the visible geometry wins.
    const above = window.layout.floating[window.layout.floating.len - 1];
    try testing.expectEqual(@as(usize, 8), above.pane);
    try testing.expectEqual(@as(isize, 20), above.x);
    try testing.expectEqual(@as(usize, 40), above.width);
    try testing.expectEqual(@as(usize, 9), above.height);

    // Unzoomed: no zoom target, whatever the visible layout says.
    window.zoomed = false;
    try viewer.applyFloatState(alloc, &window, "{}");
    try testing.expectEqual(@as(?usize, null), window.zoomed_pane_id);
}

test "layout hash tells a subscribed layout already applied" {
    const a = Viewer.layoutHash("{\"V\":2}", "{\"V\":2}", false);
    try testing.expectEqual(a, Viewer.layoutHash("{\"V\":2}", "{\"V\":2}", false));
    try testing.expect(a != Viewer.layoutHash("{\"V\":2}", "{\"V\":2}", true));
}

// ROOTSHELL-TMUX (id=tmux-floating-panes)
test "minimized panes come from the layout subscription and mark floats" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var viewer: Viewer = undefined;
    viewer.alloc = testing.allocator;
    viewer.minimized_panes = .empty;
    defer {
        var it = viewer.minimized_panes.iterator();
        while (it.next()) |kv| testing.allocator.free(kv.value_ptr.*);
        viewer.minimized_panes.deinit(testing.allocator);
    }

    try testing.expect(!try viewer.setMinimizedPanes(3, ""));
    try testing.expect(try viewer.setMinimizedPanes(3, "%7 %12 "));
    try testing.expect(!try viewer.setMinimizedPanes(3, "%7 %12 "));
    try testing.expect(viewer.isMinimized(3, 7));
    try testing.expect(viewer.isMinimized(3, 12));
    try testing.expect(!viewer.isMinimized(3, 1));
    try testing.expect(!viewer.isMinimized(4, 7));

    var window: Viewer.Window = .{
        .id = 3,
        .width = 100,
        .height = 30,
        .active_pane_id = 5,
        .layout = try Layout.parseServer(alloc,
            \\{"V":2,"L":{"t":"h","w":100,"h":30,"x":0,"y":0,"c":[{"t":"p","w":100,"h":30,"x":0,"y":0,"a":true,"i":0,"I":"%5"},{"t":"p","w":28,"h":6,"x":51,"y":16,"i":2,"z":0,"I":"%8"},{"t":"p","w":28,"h":6,"x":3,"y":3,"i":1,"z":1,"I":"%7"}]}}
        ),
    };
    try viewer.applyFloatState(alloc, &window, "");
    for (window.layout.floating) |f| try testing.expectEqual(f.pane == 7, f.minimized);

    // Shown again: the window's value empties.
    try testing.expect(try viewer.setMinimizedPanes(3, ""));
    try viewer.applyFloatState(alloc, &window, "");
    for (window.layout.floating) |f| try testing.expect(!f.minimized);
}

// ROOTSHELL-TMUX (id=tmux-floating-panes): a minimize changes no layout, so
// only the subscription's minimized panes re-send the windows.
test "layout subscription re-sends windows when only minimized panes change" {
    var viewer = try Viewer.init(testing.io, testing.allocator, 80, 24);
    defer viewer.deinit();
    defer {
        var it = viewer.panes.iterator();
        while (it.next()) |kv| kv.value_ptr.*.clearPendingAttach();
    }

    const json =
        \\{"V":2,"L":{"t":"h","w":83,"h":44,"x":0,"y":0,"c":[{"t":"p","w":83,"h":44,"x":0,"y":0,"a":true,"i":0,"I":"%0"},{"t":"p","w":20,"h":5,"x":3,"y":3,"i":1,"z":0,"I":"%1"}]}}
    ;
    const Check = struct {
        fn floatMinimized(actions: []const Viewer.Action) ?bool {
            for (actions) |action| switch (action) {
                .windows => |windows| return windows[0].layout.floating[0].minimized,
                else => {},
            };
            return null;
        }
    };

    try testViewer(&viewer, &.{
        .{ .input = .{ .tmux = blockEnd("") } },
        .{
            .input = .{ .tmux = .{ .session_changed = .{ .id = 1, .name = "test" } } },
            .contains_command = "refresh-client",
        },
        .{ .input = .{ .tmux = blockEnd("") }, .contains_command = "display-message" },
        .{ .input = .{ .tmux = blockEnd("3.8") }, .contains_command = "list-windows" },
        .{
            .input = .{ .tmux = blockEnd("$0 @0 1 0 0 %0 83 44 " ++ json ++ " " ++ json ++ " bash") },
            .contains_tags = &.{ .windows, .command },
        },
        .{
            .input = .{ .tmux = .{ .subscription_changed = .{
                .name = control.layout_subscription_name,
                .window_id = 0,
                .value = json ++ " " ++ json ++ " * %1 ",
            } } },
            .contains_tags = &.{.windows},
            .check = (struct {
                fn check(_: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(@as(?bool, true), Check.floatMinimized(actions));
                }
            }).check,
        },
        // Unchanged: nothing re-sent.
        .{
            .input = .{ .tmux = .{ .subscription_changed = .{
                .name = control.layout_subscription_name,
                .window_id = 0,
                .value = json ++ " " ++ json ++ " * %1 ",
            } } },
            .check = (struct {
                fn check(_: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(@as(?bool, null), Check.floatMinimized(actions));
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .{ .subscription_changed = .{
                .name = control.layout_subscription_name,
                .window_id = 0,
                .value = json ++ " " ++ json ++ " * ",
            } } },
            .contains_tags = &.{.windows},
            .check = (struct {
                fn check(_: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(@as(?bool, false), Check.floatMinimized(actions));
                }
            }).check,
        },
    });
}
