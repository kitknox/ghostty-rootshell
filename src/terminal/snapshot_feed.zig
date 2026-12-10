//! ROOTSHELL: decode a binary terminal snapshot that arrives in pieces.
//!
//! `snapshot.Decoder` pulls from a reader, and a call that runs out of bytes
//! partway fails for good. A transport hands over whatever the network
//! delivered, so the pieces end anywhere: inside a record, or right after a
//! history page whose following header the decoder reads ahead. `Feeder`
//! takes the pieces as they come and only lets the decoder run when a whole
//! step is there.
//!
//! It knows the record framing (a fixed header naming a tag and a payload
//! length) and the READY and FINISH tags, nothing else. Whether a step is
//! complete is found by trying it: the step first runs on a copy of the
//! decoder, against a terminal nothing can apply to, with a reader that
//! notes any attempt to read past the buffered bytes. Only a trial that
//! never ran short is repeated for real. So new kinds of records, and
//! changes to how far the decoder reads ahead, need no change here.
//!
//! ```zig
//! var feeder: Feeder = .init(alloc, io, .{ .max_continuation_bytes = max });
//! defer feeder.deinit();
//!
//! try feeder.feed(chunk);
//! if (try feeder.ready()) {
//!     var t = feeder.takeTerminal();
//!     // ... install `t`, replay `feeder.continuation()` ...
//! }
//! while (try feeder.step(&t)) |progress| _ = progress;
//! if (feeder.phase == .finished) {
//!     // `feeder.trailing()` belongs to the transport.
//! }
//! ```
const Feeder = @This();

const std = @import("std");
const assert = @import("../quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const snapshot = @import("snapshot/main.zig");
const Terminal = @import("Terminal.zig");
const size = @import("size.zig");

const record = snapshot.record;
const envelope = snapshot.envelope;
const Decoder = snapshot.Decoder;

const log = std.log.scoped(.snapshot_feed);

/// The most bytes held while waiting for the rest of one step. A record can
/// declare up to 4 GiB; nothing a terminal holds comes near this.
pub const max_pending_bytes = 512 * 1024 * 1024;

pub const Phase = enum {
    /// Before READY: the renderable state is still arriving.
    prefix,

    /// READY decoded. The terminal waits in the feeder for `takeTerminal`,
    /// or for `discard`.
    ready,

    /// The terminal was taken: history and image pixels arrive through
    /// `step`.
    history,

    /// Nothing is restored: `step` only finds the end of the snapshot.
    discard,

    /// The snapshot could not be decoded, or not all of it. What was restored
    /// stays, and `skip` finds the end of the snapshot by its framing alone,
    /// so the transport's bytes after it can still be read.
    skip,

    /// FINISH validated. `trailing` holds what came after it.
    finished,

    /// The bytes are not framed as a snapshot: the position in the stream
    /// is lost.
    failed,
};

pub const Error = Allocator.Error || error{
    /// The bytes are not framed as a snapshot.
    InvalidSnapshot,

    /// One step needs more than `max_pending_bytes`.
    SnapshotTooLarge,
};

alloc: Allocator,
io: std.Io,
options: snapshot.DecodeOptions,
phase: Phase = .prefix,

/// Bytes fed and not yet behind both `head` and `frame`.
buf: std.ArrayList(u8) = .empty,

/// The decoder has consumed `buf` up to here. After reading a header ahead
/// this is inside a record.
head: usize = 0,

/// A record boundary: every record before it is whole in `buf` or already
/// consumed. Runs ahead of `head` over whole records, and stays behind it
/// while the decoder holds the header of a record still arriving.
frame: usize = 0,

/// No step can complete before `buf` holds this many bytes.
wait: usize = 0,

decoder: Decoder = undefined,
decoded: ?snapshot.Decoded = null,

/// A terminal no page or image of the snapshot applies to: its width
/// differs, and it has none of the images.
trial: ?Terminal = null,

/// A step the trial found whole and `step` has not run yet.
pending: ?Pending = null,

const Pending = struct {
    /// The decoder as the trial left it.
    decoder: Decoder,
    consumed: usize,
    progress: ?Decoder.Progress,
};

pub fn init(alloc: Allocator, io: std.Io, options: snapshot.DecodeOptions) Feeder {
    return .{ .alloc = alloc, .io = io, .options = options };
}

pub fn deinit(self: *Feeder) void {
    if (self.decoded) |*d| d.deinit(self.alloc);
    if (self.trial) |*t| t.deinit(self.alloc);
    self.buf.deinit(self.alloc);
    self.* = undefined;
}

/// Take the next bytes of the stream. Bytes after FINISH are kept for
/// `trailing`.
pub fn feed(self: *Feeder, bytes: []const u8) Error!void {
    if (self.phase == .failed) return error.InvalidSnapshot;
    self.compact();
    if (self.buf.items.len - self.head + bytes.len > max_pending_bytes and
        self.phase != .finished)
    {
        self.phase = .failed;
        return error.SnapshotTooLarge;
    }
    self.buf.appendSlice(self.alloc, bytes) catch |err| {
        // The transport has counted these bytes. Going on without them
        // would decode across the gap.
        self.phase = .failed;
        return err;
    };
}

/// Decode through READY once all of it is there. True from then on, until
/// the terminal is taken or discarded.
pub fn ready(self: *Feeder) Error!bool {
    switch (self.phase) {
        .prefix => {},
        .ready => return true,
        .history, .discard, .skip, .finished => return false,
        .failed => return error.InvalidSnapshot,
    }
    errdefer self.phase = .failed;

    const end = switch (try self.readyEnd()) {
        .more => return false,
        .ready => |end| end,
        .no_ready => {
            // Framed to its end, but READY never came (a damaged tag, a
            // format that marks it another way). `frame` is at FINISH.
            log.warn("snapshot has no READY, skipping it", .{});
            self.startSkip(self.frame);
            return false;
        },
    };
    var reader: std.Io.Reader = .fixed(self.buf.items[0..end]);
    self.decoder = .init(&reader);
    var decoded = self.decoder.ready(self.alloc, self.io, self.options) catch |err| {
        // Framed like a snapshot, but not one this build reads, such as a
        // later format. Nothing is shown; the stream goes on after it.
        log.warn("snapshot not decoded, skipping it err={}", .{err});
        self.decoder.source = undefined;
        self.startSkip(end);
        return false;
    };
    errdefer decoded.deinit(self.alloc);
    self.decoder.source = undefined;
    if (reader.seek != end) return error.InvalidSnapshot;

    // A width no page of this snapshot has, so the trial drops them all.
    const cols = decoded.terminal.?.cols;
    self.trial = Terminal.init(self.io, self.alloc, .{
        .cols = if (cols < std.math.maxInt(size.CellCountInt)) cols + 1 else cols - 1,
        .rows = 1,
        .max_scrollback_bytes = 0,
    }) catch return error.OutOfMemory;

    self.decoded = decoded;
    self.head = end;
    self.frame = end;
    self.wait = end;
    self.phase = .ready;
    return true;
}

/// The decoded result while the feeder still holds it: the terminal until
/// `takeTerminal`, then the continuation and the history extents.
pub fn result(self: *Feeder) ?*snapshot.Decoded {
    return if (self.decoded) |*d| d else null;
}

/// Move the terminal out. History then goes into it through `step`,
/// wherever the caller keeps it.
pub fn takeTerminal(self: *Feeder) Terminal {
    assert(self.phase == .ready);
    self.phase = .history;
    return self.decoded.?.toOwned();
}

/// The bytes that bring a parser at ground to where the snapshot's was.
/// Valid until `releaseResult`.
pub fn continuation(self: *const Feeder) []const u8 {
    const d = self.decoded orelse return "";
    return switch (d.continuation) {
        .ground => "",
        .bytes => |bytes| bytes,
    };
}

/// Free what `ready` decoded and the caller has not taken.
pub fn releaseResult(self: *Feeder) void {
    if (self.decoded) |*d| d.deinit(self.alloc);
    self.decoded = null;
}

/// Restore nothing from here on: `step` skips to the end of the snapshot.
pub fn discard(self: *Feeder) void {
    switch (self.phase) {
        .ready, .history => {
            self.releaseResult();
            self.phase = .discard;
        },
        .prefix, .discard, .skip, .finished, .failed => {},
    }
}

/// Whether a whole step is buffered. It is found by running the step where
/// it changes nothing, so this touches no terminal and needs no lock.
pub fn stepReady(self: *Feeder) Error!bool {
    switch (self.phase) {
        .history, .discard => {},
        .prefix, .ready, .skip, .finished => return false,
        .failed => return error.InvalidSnapshot,
    }
    if (self.pending != null) return true;
    if (self.buf.items.len < self.wait) return false;
    errdefer self.phase = .failed;

    var probe = self.decoder;
    var reader: StarvingReader = .init(self.buf.items[self.head..]);
    probe.source = &reader.interface;
    const progress = probe.next(self.alloc, &self.trial.?) catch |err| {
        if (reader.starved) {
            try self.waitForMore();
            return false;
        }
        // A damaged record. What is restored stays; the rest is skipped.
        log.warn("snapshot history not decoded, skipping the rest err={}", .{err});
        self.startSkip(self.frame);
        return false;
    };
    if (reader.starved) {
        // It reported a page and then ran short reading ahead. Run for
        // real, the page would be applied and the next call would fail.
        try self.waitForMore();
        return false;
    }
    probe.source = undefined;
    self.pending = .{
        .decoder = probe,
        .consumed = reader.interface.seek,
        .progress = progress,
    };
    return true;
}

/// Decode one history page or one image's pixels into `t`, which must be
/// the terminal from `takeTerminal`. Null means nothing more can be done
/// now: more bytes are needed, or `phase` says the snapshot finished.
///
/// The terminal may be drawn, resized and written to between calls. The
/// caller serializes it against this call, which never waits for bytes.
pub fn step(self: *Feeder, t: ?*Terminal) Error!?Decoder.Progress {
    if (!try self.stepReady()) return null;
    const pending = self.pending.?;
    self.pending = null;
    errdefer self.phase = .failed;

    const progress: ?Decoder.Progress = switch (self.phase) {
        // The trial was the step.
        .discard => progress: {
            self.decoder = pending.decoder;
            break :progress pending.progress;
        },
        .history => progress: {
            var reader: StarvingReader = .init(self.buf.items[self.head..]);
            self.decoder.source = &reader.interface;
            defer self.decoder.source = undefined;
            const real = self.decoder.next(self.alloc, t.?) catch |err| {
                log.warn("snapshot history failed to apply, skipping the rest err={}", .{err});
                self.startSkip(self.frame);
                return null;
            };
            // The same bytes decode the same way whether or not they apply.
            if (reader.starved or reader.interface.seek != pending.consumed) {
                log.warn("snapshot history decoded differently when applied, skipping the rest", .{});
                self.startSkip(self.frame);
                return null;
            }
            break :progress real;
        },
        .prefix, .ready, .skip, .finished, .failed => unreachable,
    };

    self.head += pending.consumed;
    self.advanceFrame();
    if (progress == null) self.phase = .finished;
    return progress;
}

/// What followed FINISH. It belongs to the transport.
pub fn trailing(self: *const Feeder) []const u8 {
    assert(self.phase == .finished);
    return self.buf.items[self.head..];
}

/// Give up decoding from the record boundary `at` on.
fn startSkip(self: *Feeder, at: usize) void {
    self.releaseResult();
    self.pending = null;
    self.frame = at;
    self.head = at;
    self.wait = 0;
    self.phase = .skip;
}

/// While skipping: walk record headers to FINISH. Every record names its
/// own length, so this needs nothing a decoder knows. Returns whether the
/// end was found.
pub fn skip(self: *Feeder) Error!bool {
    if (self.phase != .skip) return self.phase == .finished;
    errdefer self.phase = .failed;
    while (true) {
        const bytes = self.buf.items;
        const header = headerAt(bytes, self.frame) orelse return false;
        const end = self.frame + record.Header.len + header.payload_len;
        if (end - self.frame > max_pending_bytes) return error.SnapshotTooLarge;
        if (bytes.len < end) return false;
        self.frame = end;
        self.head = end;
        if (header.tag == .finish) {
            self.phase = .finished;
            return true;
        }
    }
}

/// Move `frame` over the records the decoder is done with, so their bytes
/// can go. It stops at the record `head` is inside, if any.
fn advanceFrame(self: *Feeder) void {
    while (self.frame < self.head) {
        const header = headerAt(self.buf.items, self.frame) orelse return;
        const end = self.frame + record.Header.len + header.payload_len;
        if (end > self.head) return;
        self.frame = end;
    }
}

const Prefix = union(enum) {
    /// Records before READY are still arriving.
    more,

    /// The offset just past READY: everything up to it is buffered.
    ready: usize,

    /// FINISH came first, and `frame` is left at it.
    no_ready,
};

/// Walk the records before READY as they arrive.
fn readyEnd(self: *Feeder) Error!Prefix {
    const bytes = self.buf.items;
    if (self.frame == 0) {
        const have = @min(bytes.len, envelope.magic.len);
        if (!std.mem.eql(u8, bytes[0..have], envelope.magic[0..have])) {
            return error.InvalidSnapshot;
        }
        if (bytes.len < envelope.encoded_len) return .more;
        self.frame = envelope.encoded_len;
    }
    while (true) {
        const header = headerAt(bytes, self.frame) orelse return .more;
        const end = self.frame + record.Header.len + header.payload_len;
        if (bytes.len < end) return .more;
        switch (header.tag) {
            .ready => return .{ .ready = end },
            .finish => return .no_ready,
            else => {},
        }
        self.frame = end;
    }
}

/// A trial ran short. Work out the least `buf` must hold before another
/// can do better, so a large record arriving in small pieces is tried
/// once, not once per piece.
fn waitForMore(self: *Feeder) Error!void {
    const bytes = self.buf.items;
    const first_incomplete: usize = while (true) {
        const header = headerAt(bytes, self.frame) orelse
            break self.frame + record.Header.len;
        const end = self.frame + record.Header.len + header.payload_len;
        // The trial had this header and still ran short, so it needs the
        // record whole.
        if (bytes.len < end) break end;
        self.frame = end;
    };
    if (first_incomplete - @min(self.head, self.frame) > max_pending_bytes) {
        return error.SnapshotTooLarge;
    }
    self.wait = @max(first_incomplete, bytes.len + 1);
}

fn headerAt(bytes: []const u8, offset: usize) ?record.Header {
    if (bytes.len < offset + record.Header.len) return null;
    var reader: std.Io.Reader = .fixed(bytes[offset..][0..record.Header.len]);
    return record.Header.decode(&reader) catch unreachable;
}

/// Drop the bytes nothing will read again.
fn compact(self: *Feeder) void {
    if (self.phase == .prefix or self.phase == .failed) return;
    const floor = if (self.phase == .finished) self.head else @min(self.head, self.frame);
    if (floor == 0) return;
    if (floor < self.buf.items.len and floor < 64 * 1024) return;
    const rest = self.buf.items.len - floor;
    std.mem.copyForwards(u8, self.buf.items[0..rest], self.buf.items[floor..]);
    self.buf.shrinkRetainingCapacity(rest);
    self.head -= floor;
    self.frame -|= floor;
    self.wait -|= floor;
}

/// A reader over bytes already in memory that notes any attempt to read
/// past them.
const StarvingReader = struct {
    interface: std.Io.Reader,
    starved: bool = false,

    fn init(bytes: []const u8) StarvingReader {
        return .{
            .interface = .{
                .vtable = &.{
                    .stream = stream,
                    .discard = discardFn,
                    .readVec = readVec,
                    .rebase = rebase,
                },
                // Never written: every refill reports the end instead.
                .buffer = @constCast(bytes),
                .end = bytes.len,
                .seek = 0,
            },
        };
    }

    fn starve(r: *std.Io.Reader) void {
        const self: *StarvingReader = @fieldParentPtr("interface", r);
        self.starved = true;
    }

    fn stream(r: *std.Io.Reader, _: *std.Io.Writer, _: std.Io.Limit) std.Io.Reader.StreamError!usize {
        starve(r);
        return error.EndOfStream;
    }

    fn discardFn(r: *std.Io.Reader, _: std.Io.Limit) std.Io.Reader.Error!usize {
        starve(r);
        return error.EndOfStream;
    }

    fn readVec(r: *std.Io.Reader, _: [][]u8) std.Io.Reader.Error!usize {
        starve(r);
        return error.EndOfStream;
    }

    fn rebase(r: *std.Io.Reader, _: usize) std.Io.Reader.RebaseError!void {
        starve(r);
        return error.EndOfStream;
    }
};

const testing = std.testing;
const formatter = @import("formatter.zig");

/// Both screens with their scrollback, styles, links and cursor.
fn testDump(alloc: Allocator, t: *const Terminal) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    try aw.writer.print("active={t}\n", .{t.screens.active_key});
    inline for (.{ .primary, .alternate }) |key| {
        if (t.screens.get(key)) |screen| {
            try aw.writer.print("[{t}]\n", .{@as(@TypeOf(t.screens.active_key), key)});
            var fmt: formatter.ScreenFormatter = .init(screen, .{
                .emit = .vt,
                .unwrap = false,
                .trim = false,
                .palette = &t.colors.palette.current,
            });
            fmt.extra = .all;
            try fmt.format(&aw.writer);
            try aw.writer.writeAll("\n");
        }
    }
    return try aw.toOwnedSlice();
}

/// Feed `stream` in pieces of the sizes `next_len` returns and check the
/// result against a one-shot decode of the same bytes.
fn testFeed(
    stream: []const u8,
    snapshot_len: usize,
    ctx: anytype,
    comptime next_len: fn (@TypeOf(ctx)) usize,
) !void {
    const alloc = testing.allocator;
    const options: snapshot.DecodeOptions = .{ .max_continuation_bytes = 1024 * 1024 };

    var whole_reader: std.Io.Reader = .fixed(stream);
    var whole = try snapshot.decode(alloc, testing.io, &whole_reader, options);
    defer whole.deinit(alloc);
    try testing.expectEqual(snapshot_len, whole_reader.seek);
    const expected = try testDump(alloc, &whole.terminal.?);
    defer alloc.free(expected);

    var feeder: Feeder = .init(alloc, testing.io, options);
    defer feeder.deinit();
    var restored: ?Terminal = null;
    defer if (restored) |*t| t.deinit(alloc);

    var offset: usize = 0;
    var rows: usize = 0;
    var images: usize = 0;
    while (feeder.phase != .finished) {
        try testing.expect(offset < stream.len);
        const n = @max(1, @min(next_len(ctx), stream.len - offset));
        try feeder.feed(stream[offset..][0..n]);
        offset += n;

        if (try feeder.ready()) {
            switch (whole.continuation) {
                .ground => try testing.expectEqual(0, feeder.continuation().len),
                .bytes => |bytes| try testing.expectEqualSlices(u8, bytes, feeder.continuation()),
            }
            restored = feeder.takeTerminal();
            feeder.releaseResult();
        }
        if (restored) |*t| while (try feeder.step(t)) |progress| switch (progress) {
            .page => |p| rows += p.rows,
            .image => images += 1,
        };
    }

    // Everything after FINISH comes back, however the pieces fell.
    const tail = stream[snapshot_len..];
    const got_tail = try std.mem.concat(alloc, u8, &.{ feeder.trailing(), stream[offset..] });
    defer alloc.free(got_tail);
    try testing.expectEqualSlices(u8, tail, got_tail);

    const actual = try testDump(alloc, &restored.?);
    defer alloc.free(actual);
    try testing.expectEqualStrings(expected, actual);
    try testing.expectEqual(
        whole.terminal.?.screens.get(.primary).?.pages.total_rows,
        restored.?.screens.get(.primary).?.pages.total_rows,
    );
    if (comptime @import("terminal_options").kitty_graphics) {
        const a = &whole.terminal.?.screens.get(.primary).?.kitty_images;
        const b = &restored.?.screens.get(.primary).?.kitty_images;
        try testing.expectEqual(a.images.count(), b.images.count());
        try testing.expectEqual(a.placements.count(), b.placements.count());
        var it = a.images.iterator();
        while (it.next()) |entry| {
            const image = b.imageById(entry.key_ptr.*).?;
            try testing.expectEqual(entry.value_ptr.renderData().isPending(), image.renderData().isPending());
        }
    }
}

const TestSizes = struct {
    fn one(_: void) usize {
        return 1;
    }

    fn all(_: void) usize {
        return std.math.maxInt(usize);
    }

    fn fixed(n: usize) usize {
        return n;
    }

    fn random(prng: *std.Random.DefaultPrng) usize {
        const r = prng.random();
        // Mostly small pieces, now and then one that spans records.
        return if (r.uintLessThan(u8, 8) == 0)
            r.uintLessThan(usize, 9000) + 1
        else
            r.uintLessThan(usize, 48) + 1;
    }
};

/// Every way of cutting the stream that matters: whole, byte by byte, at
/// a few fixed sizes, and at random.
fn testFeedAllSplits(stream: []const u8, snapshot_len: usize) !void {
    try testFeed(stream, snapshot_len, {}, TestSizes.all);
    try testFeed(stream, snapshot_len, {}, TestSizes.one);
    for ([_]usize{ 2, 7, 10, 11, 64, 4096 }) |n| {
        try testFeed(stream, snapshot_len, n, TestSizes.fixed);
    }
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    for (0..24) |_| try testFeed(stream, snapshot_len, &prng, TestSizes.random);
}

fn testEncode(alloc: Allocator, t: *Terminal, cont: snapshot.Continuation, tail: []const u8) !struct { []u8, usize } {
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    errdefer encoded.deinit();
    try snapshot.encode(alloc, &encoded.writer, t, .{ .continuation = cont });
    const len = encoded.written().len;
    try encoded.writer.writeAll(tail);
    return .{ try encoded.toOwnedSlice(), len };
}

test "snapshot feed: history arriving in pieces" {
    const alloc = testing.allocator;
    var t = try Terminal.init(testing.io, alloc, .{ .cols = 40, .rows = 8, .max_scrollback_bytes = 4 * 1024 * 1024 });
    defer t.deinit(alloc);
    var s = t.vtStream();
    defer s.deinit();
    for (0..3000) |i| {
        var line_buf: [96]u8 = undefined;
        s.nextSlice(try std.mem.print(&line_buf, "\x1b[3{d}mline {d}\x1b[0m \x1b]8;;https://e.test/{d}\x1b\\link\x1b]8;;\x1b\\\r\n", .{ i % 8, i, i }));
    }
    s.nextSlice("\x1b[?1049h\x1b[2Jalternate\x1b[5;3H");

    const stream, const len = try testEncode(alloc, &t, .{ .bytes = "\x1b]2;half a ti" }, "\x1b_rex1;1;{}\x1b\\live output");
    defer alloc.free(stream);
    try testFeedAllSplits(stream, len);
}

test "snapshot feed: images on screen and in history" {
    if (comptime !@import("terminal_options").kitty_graphics) return error.SkipZigTest;

    const alloc = testing.allocator;
    var t = try Terminal.init(testing.io, alloc, .{ .cols = 20, .rows = 6, .max_scrollback_bytes = 4 * 1024 * 1024 });
    defer t.deinit(alloc);
    t.width_px = 200;
    t.height_px = 120;
    var s = t.vtStream();
    defer s.deinit();
    // An image that scrolls into history, text, then one that stays on screen.
    s.nextSlice("\x1b_Ga=T,f=24,s=2,v=2,i=1,c=4,r=2;/wAA/wAAAP8AAP8A\x1b\\\r\n");
    for (0..600) |i| {
        var line_buf: [32]u8 = undefined;
        s.nextSlice(try std.mem.print(&line_buf, "row {d}\r\n", .{i}));
    }
    s.nextSlice("\x1b_Ga=T,f=24,s=1,v=1,i=2,c=1,r=1;AAD/\x1b\\");

    const stream, const len = try testEncode(alloc, &t, .ground, "tail");
    defer alloc.free(stream);
    try testFeedAllSplits(stream, len);
}

test "snapshot feed: images are decoded within the given limit" {
    if (comptime !@import("terminal_options").kitty_graphics) return error.SkipZigTest;

    const alloc = testing.allocator;
    var t = try Terminal.init(testing.io, alloc, .{ .cols = 20, .rows = 6 });
    defer t.deinit(alloc);
    t.width_px = 200;
    t.height_px = 120;
    var s = t.vtStream();
    defer s.deinit();
    // 16 bytes of pixels, then 64.
    s.nextSlice("\x1b_Ga=T,f=32,s=2,v=2,i=1,c=1,r=1;AAAAAAAAAAAAAAAAAAAAAA==\x1b\\");
    s.nextSlice("\x1b_Ga=T,f=32,s=4,v=4,i=2,c=1,r=1;AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA==\x1b\\");

    const stream, _ = try testEncode(alloc, &t, .ground, "");
    defer alloc.free(stream);

    // A budget of 32 has room for the first and not the second, which is
    // passed over. Trimming to 32 after decoding both would lose both.
    var feeder: Feeder = .init(alloc, testing.io, .{
        .max_continuation_bytes = 0,
        .kitty_image_storage_limit = 32,
    });
    defer feeder.deinit();
    try feeder.feed(stream);
    try testing.expect(try feeder.ready());
    var restored = feeder.takeTerminal();
    defer restored.deinit(alloc);
    while (try feeder.step(&restored)) |_| {}
    try testing.expectEqual(Phase.finished, feeder.phase);

    const images = &restored.screens.active.kitty_images;
    try testing.expect(images.imageById(1) != null);
    try testing.expect(images.imageById(2) == null);
}

test "snapshot feed: nothing after FINISH" {
    const alloc = testing.allocator;
    var t = try Terminal.init(testing.io, alloc, .{ .cols = 10, .rows = 3 });
    defer t.deinit(alloc);
    var s = t.vtStream();
    defer s.deinit();
    s.nextSlice("hello");

    const stream, const len = try testEncode(alloc, &t, .ground, "");
    defer alloc.free(stream);
    try testFeedAllSplits(stream, len);
}

test "snapshot feed: discard finds the end without a terminal" {
    const alloc = testing.allocator;
    var t = try Terminal.init(testing.io, alloc, .{ .cols = 30, .rows = 5, .max_scrollback_bytes = 32 * 1024 * 1024 });
    defer t.deinit(alloc);
    var s = t.vtStream();
    defer s.deinit();
    for (0..8000) |i| {
        var line_buf: [32]u8 = undefined;
        s.nextSlice(try std.mem.print(&line_buf, "row {d}\r\n", .{i}));
    }
    const stream, _ = try testEncode(alloc, &t, .ground, "after");
    defer alloc.free(stream);

    // Discarded at READY, and discarded partway through history.
    for ([_]usize{ 0, 1 }) |pages_first| {
        var feeder: Feeder = .init(alloc, testing.io, .{ .max_continuation_bytes = 0 });
        defer feeder.deinit();
        var restored: ?Terminal = null;
        defer if (restored) |*r| r.deinit(alloc);

        var offset: usize = 0;
        var pages: usize = 0;
        while (feeder.phase != .finished) {
            const n = @min(13, stream.len - offset);
            try feeder.feed(stream[offset..][0..n]);
            offset += n;
            if (try feeder.ready()) {
                if (pages_first == 0) {
                    feeder.discard();
                } else {
                    restored = feeder.takeTerminal();
                    feeder.releaseResult();
                }
            }
            while (try feeder.step(if (restored) |*r| r else null)) |_| {
                pages += 1;
                if (feeder.phase == .history and pages == pages_first) feeder.discard();
            }
        }
        const got = try std.mem.concat(alloc, u8, &.{ feeder.trailing(), stream[offset..] });
        defer alloc.free(got);
        try testing.expectEqualStrings("after", got);
        try testing.expect(pages > pages_first);
    }
}

test "snapshot feed: a damaged snapshot is skipped, and the stream goes on" {
    const alloc = testing.allocator;
    var t = try Terminal.init(testing.io, alloc, .{ .cols = 30, .rows = 5, .max_scrollback_bytes = 32 * 1024 * 1024 });
    defer t.deinit(alloc);
    var s = t.vtStream();
    defer s.deinit();
    for (0..8000) |i| {
        var line_buf: [32]u8 = undefined;
        s.nextSlice(try std.mem.print(&line_buf, "row {d}\r\n", .{i}));
    }
    const tail = "after the snapshot";
    const stream, const len = try testEncode(alloc, &t, .ground, tail);
    defer alloc.free(stream);

    // A flipped bit in the renderable state shows nothing; one in the last
    // history page keeps the screen and the pages before it.
    for ([_]struct { at: usize, shown: bool }{
        .{ .at = 40, .shown = false },
        .{ .at = len - 40, .shown = true },
    }) |case| {
        const damaged = try alloc.dupe(u8, stream);
        defer alloc.free(damaged);
        damaged[case.at] ^= 0x10;

        var feeder: Feeder = .init(alloc, testing.io, .{ .max_continuation_bytes = 0 });
        defer feeder.deinit();
        var restored: ?Terminal = null;
        defer if (restored) |*r| r.deinit(alloc);

        var offset: usize = 0;
        var rows: usize = 0;
        while (feeder.phase != .finished) {
            try testing.expect(offset < damaged.len);
            const n = @min(1000, damaged.len - offset);
            try feeder.feed(damaged[offset..][0..n]);
            offset += n;
            if (try feeder.ready()) {
                restored = feeder.takeTerminal();
                feeder.releaseResult();
            }
            if (restored) |*r| while (try feeder.step(r)) |progress| switch (progress) {
                .page => |p| rows += p.rows,
                .image => {},
            };
            _ = try feeder.skip();
        }
        try testing.expectEqual(case.shown, restored != null);
        if (case.shown) try testing.expect(rows > 0);

        const got = try std.mem.concat(alloc, u8, &.{ feeder.trailing(), damaged[offset..] });
        defer alloc.free(got);
        try testing.expectEqualStrings(tail, got);
    }
}

test "snapshot feed: a snapshot with no READY is skipped by its framing" {
    // The envelope, a record of a kind no build knows, FINISH, then output.
    const stream = envelope.magic ++ "\x01\x00" ++
        "\x00\x40\x03\x00\x00\x00\xAA\xBB\xCC\xDDabc" ++
        "\x06\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
        "after";
    for ([_]usize{ 1, 9, stream.len }) |piece| {
        var feeder: Feeder = .init(testing.allocator, testing.io, .{ .max_continuation_bytes = 0 });
        defer feeder.deinit();
        var offset: usize = 0;
        while (feeder.phase != .finished) {
            try testing.expect(offset < stream.len);
            const n = @min(piece, stream.len - offset);
            try feeder.feed(stream[offset..][0..n]);
            offset += n;
            try testing.expect(!try feeder.ready());
            _ = try feeder.skip();
        }
        const got = try std.mem.concat(testing.allocator, u8, &.{ feeder.trailing(), stream[offset..] });
        defer testing.allocator.free(got);
        try testing.expectEqualStrings("after", got);
    }
}

test "snapshot feed: bytes that are no snapshot are refused at once" {
    var feeder: Feeder = .init(testing.allocator, testing.io, .{ .max_continuation_bytes = 0 });
    defer feeder.deinit();
    try feeder.feed("\x1b[2Jplain output");
    try testing.expectError(error.InvalidSnapshot, feeder.ready());
    try testing.expectEqual(.failed, feeder.phase);
    try testing.expectError(error.InvalidSnapshot, feeder.feed("more"));
}

test "snapshot feed: a stream captured from a Rex server" {
    // A block's data stream as Rex 1.0.1 sent it: the snapshot of an 80x24
    // terminal with scrollback and two Kitty images, then the server's first
    // message. Regenerate it if upstream changes the format (the envelope
    // version) and this stops decoding.
    const stream = @embedFile("testdata/rex-terminal-stream-v1.bin");
    const tail_at = std.mem.indexOf(u8, stream, "\x1b_rex1;").?;
    try testFeedAllSplits(stream, tail_at);

    var feeder: Feeder = .init(testing.allocator, testing.io, .{ .max_continuation_bytes = 0 });
    defer feeder.deinit();
    try feeder.feed(stream);
    try testing.expect(try feeder.ready());
    var t = feeder.takeTerminal();
    defer t.deinit(testing.allocator);
    try testing.expectEqual(80, t.cols);
    try testing.expectEqual(24, t.rows);
    var pages: usize = 0;
    var images: usize = 0;
    while (try feeder.step(&t)) |progress| switch (progress) {
        .page => pages += 1,
        .image => images += 1,
    };
    try testing.expectEqual(.finished, feeder.phase);
    try testing.expect(pages > 0);
    try testing.expectEqual(2, images);
    try testing.expect(std.mem.startsWith(u8, feeder.trailing(), "\x1b_rex1;"));
}
