const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const assert = @import("../../quirks.zig").inlineAssert;
const SplitTree = @import("../../datastruct/split_tree.zig").SplitTree;

const log = std.log.scoped(.terminal_tmux);

/// A tmux layout.
///
/// This is a tree structure so by definition it pretty much needs to be
/// allocated. We leave allocation up to the user of this struct, but
/// a general recommendation is to use an arena allocator for simplicity
/// in freeing the entire layout at once.
pub const Layout = struct {
    /// Width, height of the node. 0 on a JSON root whose window's only pane
    /// floats: tmux reports that pane there, not the window. ROOTSHELL-TMUX
    /// (id=tmux-floating-panes)
    width: usize,
    height: usize,

    /// X and Y offset from the top-left corner of the window.
    x: usize,
    y: usize,

    /// The content of this node, either a pane (leaf) or more nodes
    /// (split) horizontally or vertically.
    content: Content,

    /// Panes floating over the window, back to front. Only the root of a
    /// tmux 3.8+ layout has any. ROOTSHELL-TMUX (id=tmux-floating-panes)
    floating: []const Floating = &.{},

    /// 2 for tmux 3.8's JSON layout, which reports floating panes; 1 for
    /// the legacy string, which leaves them out. ROOTSHELL-TMUX
    /// (id=tmux-floating-panes)
    format: u8 = 1,

    pub const Content = union(enum) {
        pane: usize,
        horizontal: []const Layout,
        vertical: []const Layout,
        /// No tiled pane: every pane of the window floats. Root only.
        /// ROOTSHELL-TMUX (id=tmux-floating-panes)
        empty,
    };

    /// A floating pane's content area in window cells. `x`/`y` may be
    /// negative: tmux lets a floating pane hang off the window's edge.
    pub const Floating = struct {
        pane: usize,
        x: isize,
        y: isize,
        width: usize,
        height: usize,
        /// 0 is the front.
        z: usize,
        /// Still shown while the window is zoomed (`new-pane -A`).
        above_zoom: bool = false,
        /// Minimized by a client (`control.minimized_option`): not in the
        /// layout tmux sends, so the viewer marks it.
        minimized: bool = false,

        /// For `std.mem.sort`: the back (highest z) first.
        pub fn backToFront(_: void, a: Floating, b: Floating) bool {
            return a.z > b.z;
        }
    };

    pub const ParseError = Allocator.Error || error{SyntaxError};

    /// Parse a layout as tmux sends it: the JSON form when the control
    /// client set `new-layouts` (tmux 3.8+), else the checksummed string.
    /// ROOTSHELL-TMUX (id=tmux-floating-panes)
    pub fn parseServer(
        alloc: Allocator,
        str: []const u8,
    ) (ParseError || error{ChecksumMismatch})!Layout {
        if (str.len > 0 and str[0] == '{') return try parseJson(alloc, str);
        return try parseWithChecksum(alloc, str);
    }

    /// Largest JSON layout accepted; the node and depth caps bound the tree,
    /// this bounds the parse itself. A real 1024-pane layout is ~100 KiB.
    const max_json_len = 256 * 1024;

    /// Parse tmux 3.8's JSON layout (`{"V":2,"L":{...}}`). Floating panes
    /// (leaves with a `z`) are lifted out of the tree into `floating`; a
    /// split left with one tiled child collapses into it, and a window with
    /// no tiled pane gets `.empty` content.
    pub fn parseJson(alloc: Allocator, str: []const u8) ParseError!Layout {
        if (str.len > max_json_len) return error.SyntaxError;
        const value = std.json.parseFromSliceLeaky(std.json.Value, alloc, str, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.SyntaxError,
        };
        if (value != .object) return error.SyntaxError;
        if ((jsonInt(value.object, "V") orelse return error.SyntaxError) != 2) return error.SyntaxError;
        const root = value.object.get("L") orelse return error.SyntaxError;

        var floating: std.ArrayList(Floating) = .empty;
        var node_count: usize = 0;
        const tiled = try jsonNode(alloc, root, 0, &node_count, &floating);
        std.mem.sort(Floating, floating.items, {}, Floating.backToFront);

        var layout: Layout = tiled orelse .{ .width = 0, .height = 0, .x = 0, .y = 0, .content = .empty };
        // A collapsed root takes the window's size, not its one child's. When
        // the window's only pane floats, the root IS that pane (its signed
        // place and size, not the window's), so the size stays unknown (0).
        if (tiled != null or root.object.get("z") == null) {
            const box = try jsonBox(root.object);
            layout.width = box.width;
            layout.height = box.height;
        }
        layout.floating = try floating.toOwnedSlice(alloc);
        layout.format = 2;
        return layout;
    }

    const JsonBox = struct { width: usize, height: usize, x: isize, y: isize };

    fn jsonInt(object: std.json.ObjectMap, key: []const u8) ?i64 {
        return switch (object.get(key) orelse return null) {
            .integer => |i| i,
            else => null,
        };
    }

    fn jsonBox(object: std.json.ObjectMap) ParseError!JsonBox {
        const width = jsonInt(object, "w") orelse return error.SyntaxError;
        const height = jsonInt(object, "h") orelse return error.SyntaxError;
        const x = jsonInt(object, "x") orelse return error.SyntaxError;
        const y = jsonInt(object, "y") orelse return error.SyntaxError;
        if (width < 1 or height < 1) return error.SyntaxError;
        return .{
            .width = std.math.cast(usize, width) orelse return error.SyntaxError,
            .height = std.math.cast(usize, height) orelse return error.SyntaxError,
            .x = std.math.cast(isize, x) orelse return error.SyntaxError,
            .y = std.math.cast(isize, y) orelse return error.SyntaxError,
        };
    }

    /// The tiled part of one JSON node, or null when all of it floats.
    fn jsonNode(
        alloc: Allocator,
        value: std.json.Value,
        depth: usize,
        node_count: *usize,
        floating: *std.ArrayList(Floating),
    ) ParseError!?Layout {
        if (depth > max_parse_depth) return error.SyntaxError;
        node_count.* += 1;
        if (node_count.* > max_parse_nodes) return error.SyntaxError;
        if (value != .object) return error.SyntaxError;
        const object = value.object;
        const kind = switch (object.get("t") orelse return error.SyntaxError) {
            .string => |s| s,
            else => return error.SyntaxError,
        };
        const box = try jsonBox(object);

        if (std.mem.eql(u8, kind, "p")) {
            // "I" is the pane id ("%7"); "i" is only its index in the window.
            const id_str = switch (object.get("I") orelse return error.SyntaxError) {
                .string => |s| s,
                else => return error.SyntaxError,
            };
            if (id_str.len < 2 or id_str[0] != '%') return error.SyntaxError;
            const pane = std.fmt.parseInt(usize, id_str[1..], 10) catch return error.SyntaxError;
            if (object.get("z") != null) {
                const z = jsonInt(object, "z") orelse return error.SyntaxError;
                try floating.append(alloc, .{
                    .pane = pane,
                    .x = box.x,
                    .y = box.y,
                    .width = box.width,
                    .height = box.height,
                    .z = std.math.cast(usize, z) orelse return error.SyntaxError,
                });
                return null;
            }
            return .{
                .width = box.width,
                .height = box.height,
                .x = std.math.cast(usize, box.x) orelse return error.SyntaxError,
                .y = std.math.cast(usize, box.y) orelse return error.SyntaxError,
                .content = .{ .pane = pane },
            };
        }

        const horizontal = std.mem.eql(u8, kind, "h");
        if (!horizontal and !std.mem.eql(u8, kind, "v")) return error.SyntaxError;
        const children = switch (object.get("c") orelse return error.SyntaxError) {
            .array => |a| a.items,
            else => return error.SyntaxError,
        };
        var tiled: std.ArrayList(Layout) = .empty;
        for (children) |child| {
            if (try jsonNode(alloc, child, depth + 1, node_count, floating)) |l| try tiled.append(alloc, l);
        }
        switch (tiled.items.len) {
            0 => return null,
            1 => return tiled.items[0],
            else => {},
        }
        const nodes = try tiled.toOwnedSlice(alloc);
        return .{
            .width = box.width,
            .height = box.height,
            .x = std.math.cast(usize, box.x) orelse return error.SyntaxError,
            .y = std.math.cast(usize, box.y) orelse return error.SyntaxError,
            .content = if (horizontal) .{ .horizontal = nodes } else .{ .vertical = nodes },
        };
    }

    /// Whether `pane_id` is in this layout, tiled or floating.
    pub fn containsPane(self: Layout, pane_id: usize) bool {
        for (self.floating) |f| if (f.pane == pane_id) return true;
        return switch (self.content) {
            .pane => |id| id == pane_id,
            .empty => false,
            .horizontal, .vertical => |children| {
                for (children) |child| if (child.containsPane(pane_id)) return true;
                return false;
            },
        };
    }

    /// Every pane id, tiled in layout order, then floating back to front.
    pub fn collectPaneIds(self: Layout, ids: []usize, idx: *usize) void {
        switch (self.content) {
            .pane => |id| {
                ids[idx.*] = id;
                idx.* += 1;
            },
            .empty => {},
            .horizontal, .vertical => |children| for (children) |child| child.collectPaneIds(ids, idx),
        }
        for (self.floating) |f| {
            ids[idx.*] = f.pane;
            idx.* += 1;
        }
    }

    /// Parse a layout string that includes a 4-character checksum prefix.
    ///
    /// The expected format is: `XXXX,layout_string` where XXXX is the
    /// 4-character hexadecimal checksum and the layout string follows
    /// after the comma. For example: `f8f9,80x24,0,0{40x24,0,0,1,40x24,40,0,2}`.
    ///
    /// Returns `ChecksumMismatch` if the checksum doesn't match the layout.
    /// Returns `SyntaxError` if the format is invalid.
    pub fn parseWithChecksum(
        alloc: Allocator,
        str: []const u8,
    ) (ParseError || error{ChecksumMismatch})!Layout {
        // If the string is less than 5 characters, it can't possibly
        // be correct. 4-char checksum + comma. In practice it should
        // be even longer, but that'll fail parse later.
        if (str.len < 5) return error.SyntaxError;
        if (str[4] != ',') return error.SyntaxError;

        // The layout string should start with a 4-character checksum.
        const checksum: Checksum = .calculate(str[5..]);
        if (!std.mem.startsWith(
            u8,
            str,
            &checksum.asString(),
        )) return error.ChecksumMismatch;

        // Checksum matches, parse the rest.
        return try parse(alloc, str[5..]);
    }

    /// Parse a layout string into a Layout structure. The given allocator
    /// will be used for all allocations within the layout. Note that
    /// individual nodes can't be freed so this allocator must be some
    /// kind of arena allocator.
    ///
    /// The layout string must be fully provided as a single string.
    /// Layouts are generally small so this should not be a problem.
    ///
    /// Tmux layout strings have the following format:
    ///
    /// - WxH,X,Y,ID Leaf pane: width×height, x-offset, y-offset, pane ID
    /// - WxH,X,Y{...} Horizontal split (left-right), children comma-separated
    /// - WxH,X,Y[...] Vertical split (top-bottom), children comma-separated
    pub fn parse(alloc: Allocator, str: []const u8) ParseError!Layout {
        var offset: usize = 0;
        var node_count: usize = 0;
        const root = try parseNext(
            alloc,
            str,
            &offset,
            0,
            &node_count,
        );
        if (offset != str.len) return error.SyntaxError;
        return root;
    }

    /// Maximum nesting depth for a tmux layout string. A `%layout-change` is
    /// server-controlled (its layout field is accumulated up to the 64 MiB
    /// notification cap), so a crafted or buggy server could otherwise send
    /// `1x1,0,0{1x1,0,0{...` and overflow the thread stack with `parseNext`
    /// recursion. tmux's own layouts never approach this. ROOTSHELL-TMUX
    /// (id=layout-parse-depth-cap)
    const max_parse_depth = 64;

    /// Maximum total node count for a tmux layout string. The depth cap alone
    /// doesn't bound a WIDE flat layout (`{1x1,0,0,1,1x1,0,0,2,...}` up to the
    /// 64 MiB notification cap ≈ millions of leaves), and every leaf becomes a
    /// full Terminal grid + pane + view downstream — a one-shot remote OOM /
    /// watchdog-kill on attach. No real tmux window approaches 1024 nodes.
    /// ROOTSHELL-TMUX (id=layout-parse-node-cap)
    pub const max_parse_nodes = 1024;

    fn parseNext(
        alloc: Allocator,
        str: []const u8,
        offset: *usize,
        depth: usize,
        node_count: *usize,
    ) ParseError!Layout {
        // Reject pathologically nested layouts before recursing further.
        if (depth > max_parse_depth) return error.SyntaxError;

        // Reject pathologically wide layouts before allocating further.
        // ROOTSHELL-TMUX (id=layout-parse-node-cap)
        node_count.* += 1;
        if (node_count.* > max_parse_nodes) return error.SyntaxError;

        // Find the first `x` to grab the width.
        const width: usize = if (std.mem.indexOfScalar(
            u8,
            str[offset.*..],
            'x',
        )) |idx| width: {
            defer offset.* += idx + 1; // Consume `x`
            break :width std.fmt.parseInt(
                usize,
                str[offset.* .. offset.* + idx],
                10,
            ) catch return error.SyntaxError;
        } else return error.SyntaxError;

        // Find the height, up to a comma.
        const height: usize = if (std.mem.indexOfScalar(
            u8,
            str[offset.*..],
            ',',
        )) |idx| height: {
            defer offset.* += idx + 1; // Consume `,`
            break :height std.fmt.parseInt(
                usize,
                str[offset.* .. offset.* + idx],
                10,
            ) catch return error.SyntaxError;
        } else return error.SyntaxError;

        // Find X
        const x: usize = if (std.mem.indexOfScalar(
            u8,
            str[offset.*..],
            ',',
        )) |idx| x: {
            defer offset.* += idx + 1; // Consume `,`
            break :x std.fmt.parseInt(
                usize,
                str[offset.* .. offset.* + idx],
                10,
            ) catch return error.SyntaxError;
        } else return error.SyntaxError;

        // Find Y, which can end in any of `,{,[`
        const y: usize = if (std.mem.indexOfAny(
            u8,
            str[offset.*..],
            ",{[",
        )) |idx| y: {
            defer offset.* += idx; // Don't consume the delimiter!
            break :y std.fmt.parseInt(
                usize,
                str[offset.* .. offset.* + idx],
                10,
            ) catch return error.SyntaxError;
        } else return error.SyntaxError;

        // Determine our child node.
        const content: Layout.Content = switch (str[offset.*]) {
            ',' => content: {
                // Consume the delimiter
                offset.* += 1;

                // Leaf pane. Read up to `,}]` because we may be in
                // a set of nodes. If none exist, end of string is fine.
                const idx = std.mem.indexOfAny(
                    u8,
                    str[offset.*..],
                    ",}]",
                ) orelse str.len - offset.*;

                defer offset.* += idx; // Consume the pane ID, not the delimiter
                const pane_id = std.fmt.parseInt(
                    usize,
                    str[offset.* .. offset.* + idx],
                    10,
                ) catch return error.SyntaxError;

                break :content .{ .pane = pane_id };
            },

            '{', '[' => |opening| content: {
                var nodes: std.ArrayList(Layout) = .empty;
                defer nodes.deinit(alloc);

                // Move beyond our opening
                offset.* += 1;

                while (true) {
                    try nodes.append(alloc, try parseNext(
                        alloc,
                        str,
                        offset,
                        depth + 1,
                        node_count,
                    ));

                    // We should not reach the end of string here because
                    // we expect a closing bracket.
                    if (offset.* >= str.len) return error.SyntaxError;

                    // If it is a comma, we expect another node.
                    if (str[offset.*] == ',') {
                        offset.* += 1; // Consume
                        continue;
                    }

                    // We expect a closing bracket now.
                    switch (opening) {
                        '{' => if (str[offset.*] != '}') return error.SyntaxError,
                        '[' => if (str[offset.*] != ']') return error.SyntaxError,
                        else => return error.SyntaxError,
                    }

                    // Successfully parsed all children.
                    offset.* += 1; // Consume closing bracket
                    break :content switch (opening) {
                        '{' => .{ .horizontal = try nodes.toOwnedSlice(alloc) },
                        '[' => .{ .vertical = try nodes.toOwnedSlice(alloc) },
                        else => unreachable,
                    };
                }
            },

            // indexOfAny above guarantees we have only the above
            else => unreachable,
        };

        return .{
            .width = width,
            .height = height,
            .x = x,
            .y = y,
            .content = content,
        };
    }

    /// Build a `SplitTree(V)` from this tmux layout tree. Converts
    /// N-ary tmux splits into right-nested binary splits with ratios
    /// derived from the tmux geometry.
    ///
    /// The `Resolver` type must provide a `resolve` method:
    ///
    ///   fn resolve(*const Resolver, pane_id: usize) ?*V
    ///
    /// This is called for each leaf pane to obtain the view pointer.
    /// If any pane cannot be resolved, returns `SplitTree(V).empty`.
    ///
    /// The returned tree holds refs on the views; the caller must
    /// call `deinit()` to release them.
    pub fn buildSplitTree(
        self: Layout,
        comptime V: type,
        gpa: Allocator,
        resolver: anytype,
    ) Allocator.Error!SplitTree(V) {
        const Tree = SplitTree(V);
        const node_count = countTreeNodes(self);
        if (node_count == 0) return Tree.empty;

        // fillChildrenNodes recurses once per sibling, so cap the total node count
        // to keep the stack bounded on a crafted wide layout. No real tmux layout
        // approaches this, and production never reaches buildSplitTree
        // (viewer.zig:initLayout iterates) — the cap just hardens it for any future
        // untrusted use. ROOTSHELL-TMUX (id=layout-buildtree-cap)
        if (node_count > 4096) return Tree.empty;

        var arena: ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const alloc = arena.allocator();

        const nodes = try alloc.alloc(Tree.Node, node_count);

        const next = fillLayoutNode(V, self, nodes, 0, resolver) orelse {
            // A leaf pane was not found in the resolver. This is a
            // normal condition (pane not yet created), not an error.
            // Deinit the arena explicitly since errdefer won't fire.
            // Logged so a layout that NEVER resolves (lost panes, not a
            // transient ordering gap) is visible in the trace.
            log.debug("buildSplitTree: unresolved leaf pane, returning empty tree ({} nodes)", .{node_count});
            arena.deinit();
            return Tree.empty;
        };
        assert(next == node_count);

        // Ref all leaf views. SplitTree owns refs and will unref
        // on deinit. Handle both 1-param and 2-param ref functions.
        for (nodes) |*node| {
            switch (node.*) {
                .leaf => |view| {
                    const func = @typeInfo(@TypeOf(V.ref)).@"fn";
                    const reffed = switch (func.param_types.len) {
                        1 => view.ref(),
                        2 => try view.ref(gpa),
                        else => @compileError("invalid view ref function"),
                    };
                    node.* = .{ .leaf = reffed };
                },
                .split => {},
            }
        }

        return .{
            .arena = arena,
            .nodes = nodes,
            .zoomed = null,
        };
    }

    /// Count the leaf panes in this layout. Used to enforce the viewer's
    /// total-pane cap (each pane materializes a Terminal grid here and a
    /// Metal-backed view in the app). Nesting recursion is bounded by the
    /// parse-time depth cap; siblings are iterated. ROOTSHELL-TMUX
    /// (id=viewer-topology-caps)
    pub fn countPanes(self: Layout) usize {
        return self.floating.len + switch (self.content) {
            .pane => 1,
            .empty => 0,
            .horizontal, .vertical => |children| total: {
                var total: usize = 0;
                for (children) |child| total += child.countPanes();
                break :total total;
            },
        };
    }

    /// Count the total number of SplitTree nodes needed to represent
    /// a layout as a binary tree. Each leaf pane = 1 node. Each
    /// N-ary split = (N-1) split nodes + sum of child subtrees.
    fn countTreeNodes(layout: Layout) usize {
        return switch (layout.content) {
            .pane => 1,
            .empty => 0,
            .horizontal, .vertical => |children| countChildrenNodes(children),
        };
    }

    fn countChildrenNodes(children: []const Layout) usize {
        if (children.len == 0) return 0;
        if (children.len == 1) return countTreeNodes(children[0]);

        // Iterate the siblings rather than recursing on `children[1..]` so a very
        // wide split can't overflow the stack while merely COUNTING. N children
        // become N-1 binary split nodes plus the sum of each child's subtree.
        // (Nesting is still recursive via countTreeNodes, but that is bounded by
        // the parse-time depth cap.) ROOTSHELL-TMUX (id=layout-count-iterative)
        var total: usize = children.len - 1;
        for (children) |child| total += countTreeNodes(child);
        return total;
    }

    /// Recursively fill nodes array for a layout. Returns the
    /// next free index, or null if a required pane view is missing.
    fn fillLayoutNode(
        comptime V: type,
        layout: Layout,
        nodes: []SplitTree(V).Node,
        idx: usize,
        resolver: anytype,
    ) ?usize {
        return switch (layout.content) {
            .pane => |pane_id| {
                const view = resolver.resolve(pane_id) orelse {
                    log.warn("buildSplitTree: layout references unknown pane {}", .{pane_id});
                    return null;
                };
                nodes[idx] = .{ .leaf = view };
                return idx + 1;
            },
            .empty => idx,
            .horizontal => |children| fillChildrenNodes(V, .horizontal, children, nodes, idx, resolver),
            .vertical => |children| fillChildrenNodes(V, .vertical, children, nodes, idx, resolver),
        };
    }

    /// Fill nodes for an N-ary split, converting to right-nested
    /// binary splits. The split ratio at each level is computed from
    /// the tmux geometry (width for horizontal, height for vertical).
    fn fillChildrenNodes(
        comptime V: type,
        direction: SplitTree(V).Split.Layout,
        children: []const Layout,
        nodes: []SplitTree(V).Node,
        idx: usize,
        resolver: anytype,
    ) ?usize {
        if (children.len == 0) return idx;
        if (children.len == 1) return fillLayoutNode(V, children[0], nodes, idx, resolver);

        // Binary split: left = children[0], right = rest.
        // Place split node at idx, left subtree at idx+1, right
        // subtree immediately after left.
        const left_start = idx + 1;
        const right_start = fillLayoutNode(V, children[0], nodes, left_start, resolver) orelse
            return null;
        const next = fillChildrenNodes(V, direction, children[1..], nodes, right_start, resolver) orelse
            return null;

        // Compute ratio from tmux geometry. For horizontal splits,
        // use width; for vertical, use height.
        const ratio: f16 = computeSplitRatio(direction == .horizontal, children);

        nodes[idx] = .{ .split = .{
            .layout = direction,
            .ratio = ratio,
            .left = @fromBackingInt(@intCast(left_start)),
            .right = @fromBackingInt(@intCast(right_start)),
        } };

        return next;
    }

    /// Compute the ratio of the first child relative to the total
    /// dimension of all children in the slice. Returns 0.5 as a
    /// fallback if the total is zero.
    fn computeSplitRatio(
        use_width: bool,
        children: []const Layout,
    ) f16 {
        if (children.len < 2) return 0.5;

        var total: usize = 0;
        for (children) |child| {
            // Saturating add: a crafted/buggy layout can carry near-maxInt
            // dimensions (parse only rejects values that don't fit usize), and an
            // unchecked sum would overflow — a panic in safe builds, a silent wrap
            // to a wrong ratio in ReleaseFast. ROOTSHELL-TMUX
            // (id=layout-split-ratio-overflow)
            total +|= if (use_width) child.width else child.height;
        }

        if (total == 0) return 0.5;

        const first_dim: usize = if (use_width) children[0].width else children[0].height;

        return @floatCast(@as(f64, @floatFromInt(first_dim)) / @as(f64, @floatFromInt(total)));
    }

    /// Deep-copy a layout tree onto a new allocator. All child slices
    /// are duplicated so the returned tree is fully independent of the
    /// original's backing memory.
    pub fn clone(self: Layout, alloc: Allocator) Allocator.Error!Layout {
        return .{
            .width = self.width,
            .height = self.height,
            .x = self.x,
            .y = self.y,
            .floating = try alloc.dupe(Floating, self.floating),
            .format = self.format,
            .content = switch (self.content) {
                .pane => |id| .{ .pane = id },
                .empty => .empty,
                inline .horizontal, .vertical => |children, tag| content: {
                    const cloned = try alloc.alloc(Layout, children.len);
                    for (children, 0..) |child, i| {
                        cloned[i] = try child.clone(alloc);
                    }
                    break :content @unionInit(Content, @tagName(tag), cloned);
                },
            },
        };
    }
};

pub const Checksum = enum(u16) {
    _,

    /// Calculate the checksum of a tmux layout string.
    /// The algorithm rotates the checksum right by 1 bit (with wraparound)
    /// and adds the ASCII value of each character.
    pub fn calculate(str: []const u8) Checksum {
        var result: u16 = 0;
        for (str) |c| {
            // Rotate right by 1: (result >> 1) + ((result & 1) << 15)
            result = (result >> 1) | ((result & 1) << 15);
            result +%= c;
        }

        return @fromBackingInt(result);
    }

    /// Convert the checksum to a 4-character hexadecimal string. This
    /// is always zero-padded to match the tmux implementation
    /// (in layout-custom.c).
    pub fn asString(self: Checksum) [4]u8 {
        const value = @backingInt(self);
        const charset = "0123456789abcdef";
        return .{
            charset[(value >> 12) & 0xf],
            charset[(value >> 8) & 0xf],
            charset[(value >> 4) & 0xf],
            charset[value & 0xf],
        };
    }
};

test "simple single pane" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const layout: Layout = try .parse(arena.allocator(), "80x24,0,0,42");
    try testing.expectEqual(80, layout.width);
    try testing.expectEqual(24, layout.height);
    try testing.expectEqual(0, layout.x);
    try testing.expectEqual(0, layout.y);
    try testing.expectEqual(42, layout.content.pane);
}

test "single pane with offset" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const layout: Layout = try .parse(arena.allocator(), "40x12,10,5,7");
    try testing.expectEqual(40, layout.width);
    try testing.expectEqual(12, layout.height);
    try testing.expectEqual(10, layout.x);
    try testing.expectEqual(5, layout.y);
    try testing.expectEqual(7, layout.content.pane);
}

test "single pane large values" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const layout: Layout = try .parse(arena.allocator(), "1920x1080,100,200,999");
    try testing.expectEqual(1920, layout.width);
    try testing.expectEqual(1080, layout.height);
    try testing.expectEqual(100, layout.x);
    try testing.expectEqual(200, layout.y);
    try testing.expectEqual(999, layout.content.pane);
}

test "horizontal split two panes" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const layout: Layout = try .parse(arena.allocator(), "80x24,0,0{40x24,0,0,1,40x24,40,0,2}");
    try testing.expectEqual(80, layout.width);
    try testing.expectEqual(24, layout.height);
    try testing.expectEqual(0, layout.x);
    try testing.expectEqual(0, layout.y);

    const children = layout.content.horizontal;
    try testing.expectEqual(2, children.len);

    try testing.expectEqual(40, children[0].width);
    try testing.expectEqual(24, children[0].height);
    try testing.expectEqual(0, children[0].x);
    try testing.expectEqual(0, children[0].y);
    try testing.expectEqual(1, children[0].content.pane);

    try testing.expectEqual(40, children[1].width);
    try testing.expectEqual(24, children[1].height);
    try testing.expectEqual(40, children[1].x);
    try testing.expectEqual(0, children[1].y);
    try testing.expectEqual(2, children[1].content.pane);
}

test "vertical split two panes" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const layout: Layout = try .parse(arena.allocator(), "80x24,0,0[80x12,0,0,1,80x12,0,12,2]");
    try testing.expectEqual(80, layout.width);
    try testing.expectEqual(24, layout.height);
    try testing.expectEqual(0, layout.x);
    try testing.expectEqual(0, layout.y);

    const children = layout.content.vertical;
    try testing.expectEqual(2, children.len);

    try testing.expectEqual(80, children[0].width);
    try testing.expectEqual(12, children[0].height);
    try testing.expectEqual(0, children[0].x);
    try testing.expectEqual(0, children[0].y);
    try testing.expectEqual(1, children[0].content.pane);

    try testing.expectEqual(80, children[1].width);
    try testing.expectEqual(12, children[1].height);
    try testing.expectEqual(0, children[1].x);
    try testing.expectEqual(12, children[1].y);
    try testing.expectEqual(2, children[1].content.pane);
}

test "horizontal split three panes" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const layout: Layout = try .parse(arena.allocator(), "120x24,0,0{40x24,0,0,1,40x24,40,0,2,40x24,80,0,3}");
    try testing.expectEqual(120, layout.width);
    try testing.expectEqual(24, layout.height);

    const children = layout.content.horizontal;
    try testing.expectEqual(3, children.len);
    try testing.expectEqual(1, children[0].content.pane);
    try testing.expectEqual(2, children[1].content.pane);
    try testing.expectEqual(3, children[2].content.pane);
}

test "nested horizontal in vertical" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    // Vertical split with top pane and bottom horizontal split
    const layout: Layout = try .parse(arena.allocator(), "80x24,0,0[80x12,0,0,1,80x12,0,12{40x12,0,12,2,40x12,40,12,3}]");
    try testing.expectEqual(80, layout.width);
    try testing.expectEqual(24, layout.height);

    const vert_children = layout.content.vertical;
    try testing.expectEqual(2, vert_children.len);

    // First child is a simple pane
    try testing.expectEqual(1, vert_children[0].content.pane);

    // Second child is a horizontal split
    const horiz_children = vert_children[1].content.horizontal;
    try testing.expectEqual(2, horiz_children.len);
    try testing.expectEqual(2, horiz_children[0].content.pane);
    try testing.expectEqual(3, horiz_children[1].content.pane);
}

test "nested vertical in horizontal" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    // Horizontal split with left pane and right vertical split
    const layout: Layout = try .parse(arena.allocator(), "80x24,0,0{40x24,0,0,1,40x24,40,0[40x12,40,0,2,40x12,40,12,3]}");
    try testing.expectEqual(80, layout.width);
    try testing.expectEqual(24, layout.height);

    const horiz_children = layout.content.horizontal;
    try testing.expectEqual(2, horiz_children.len);

    // First child is a simple pane
    try testing.expectEqual(1, horiz_children[0].content.pane);

    // Second child is a vertical split
    const vert_children = horiz_children[1].content.vertical;
    try testing.expectEqual(2, vert_children.len);
    try testing.expectEqual(2, vert_children[0].content.pane);
    try testing.expectEqual(3, vert_children[1].content.pane);
}

test "deeply nested layout" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    // Three levels deep
    const layout: Layout = try .parse(arena.allocator(), "80x24,0,0{40x24,0,0[40x12,0,0,1,40x12,0,12,2],40x24,40,0,3}");

    const horiz = layout.content.horizontal;
    try testing.expectEqual(2, horiz.len);

    const vert = horiz[0].content.vertical;
    try testing.expectEqual(2, vert.len);
    try testing.expectEqual(1, vert[0].content.pane);
    try testing.expectEqual(2, vert[1].content.pane);

    try testing.expectEqual(3, horiz[1].content.pane);
}

test "syntax error empty string" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectError(error.SyntaxError, Layout.parse(arena.allocator(), ""));
}

test "syntax error pathologically nested layout (depth cap)" {
    // A crafted/buggy server could send arbitrarily nested splits; the depth
    // cap must reject them with SyntaxError instead of overflowing the stack.
    // ROOTSHELL-TMUX (id=layout-parse-depth-cap)
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    // `1x1,0,0{1x1,0,0{...` far deeper than max_parse_depth.
    const depth = Layout.max_parse_depth + 50;
    for (0..depth) |_| try buf.appendSlice(alloc, "1x1,0,0{");
    try buf.appendSlice(alloc, "1x1,0,0,1");
    for (0..depth) |_| try buf.append(alloc, '}');

    try testing.expectError(error.SyntaxError, Layout.parse(alloc, buf.items));
}

test "syntax error pathologically wide layout (node cap)" {
    // A wide flat split (millions of siblings, bounded only by the 64 MiB
    // notification cap) must be rejected instead of materializing a Terminal
    // grid per leaf. ROOTSHELL-TMUX (id=layout-parse-node-cap)
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    try buf.appendSlice(alloc, "9x9,0,0{");
    const leaves = Layout.max_parse_nodes + 50;
    for (0..leaves) |i| {
        if (i > 0) try buf.append(alloc, ',');
        try buf.appendSlice(alloc, "1x1,0,0,1");
    }
    try buf.append(alloc, '}');

    try testing.expectError(error.SyntaxError, Layout.parse(alloc, buf.items));
}

test "node cap allows realistic layouts" {
    // A 32-pane flat split is well under the cap and must keep parsing.
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    try buf.appendSlice(alloc, "9x9,0,0{");
    for (0..32) |i| {
        if (i > 0) try buf.append(alloc, ',');
        try buf.appendSlice(alloc, "1x1,0,0,1");
    }
    try buf.append(alloc, '}');

    const layout = try Layout.parse(alloc, buf.items);
    try testing.expectEqual(@as(usize, 32), layout.countPanes());
}

test "countPanes counts leaves of nested layout" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const layout: Layout = try .parse(
        arena.allocator(),
        "80x24,0,0[80x12,0,0{40x12,0,0,1,40x12,40,0,2},80x12,0,12,3]",
    );
    try testing.expectEqual(@as(usize, 3), layout.countPanes());
}

test "syntax error missing width" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectError(error.SyntaxError, Layout.parse(arena.allocator(), "x24,0,0,1"));
}

test "syntax error missing height" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectError(error.SyntaxError, Layout.parse(arena.allocator(), "80x,0,0,1"));
}

test "syntax error missing x" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectError(error.SyntaxError, Layout.parse(arena.allocator(), "80x24,,0,1"));
}

test "syntax error missing y" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectError(error.SyntaxError, Layout.parse(arena.allocator(), "80x24,0,,1"));
}

test "syntax error missing pane id" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectError(error.SyntaxError, Layout.parse(arena.allocator(), "80x24,0,0,"));
}

test "syntax error non-numeric width" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectError(error.SyntaxError, Layout.parse(arena.allocator(), "abcx24,0,0,1"));
}

test "syntax error non-numeric pane id" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectError(error.SyntaxError, Layout.parse(arena.allocator(), "80x24,0,0,abc"));
}

test "syntax error unclosed horizontal bracket" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectError(error.SyntaxError, Layout.parse(arena.allocator(), "80x24,0,0{40x24,0,0,1"));
}

test "syntax error unclosed vertical bracket" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectError(error.SyntaxError, Layout.parse(arena.allocator(), "80x24,0,0[40x24,0,0,1"));
}

test "syntax error mismatched brackets" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectError(error.SyntaxError, Layout.parse(arena.allocator(), "80x24,0,0{40x24,0,0,1]"));
    try testing.expectError(error.SyntaxError, Layout.parse(arena.allocator(), "80x24,0,0[40x24,0,0,1}"));
}

test "syntax error trailing data" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectError(error.SyntaxError, Layout.parse(arena.allocator(), "80x24,0,0,1extra"));
}

test "syntax error no x separator" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectError(error.SyntaxError, Layout.parse(arena.allocator(), "8024,0,0,1"));
}

test "syntax error no content delimiter" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectError(error.SyntaxError, Layout.parse(arena.allocator(), "80x24,0,0"));
}

// parseWithChecksum tests

test "parseWithChecksum valid" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const layout: Layout = try .parseWithChecksum(arena.allocator(), "f8f9,80x24,0,0{40x24,0,0,1,40x24,40,0,2}");
    try testing.expectEqual(80, layout.width);
    try testing.expectEqual(24, layout.height);
}

test "parseWithChecksum mismatch" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectError(error.ChecksumMismatch, Layout.parseWithChecksum(arena.allocator(), "0000,80x24,0,0{40x24,0,0,1,40x24,40,0,2}"));
}

test "parseWithChecksum too short" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectError(error.SyntaxError, Layout.parseWithChecksum(arena.allocator(), "bb62"));
    try testing.expectError(error.SyntaxError, Layout.parseWithChecksum(arena.allocator(), ""));
}

test "parseWithChecksum missing comma" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectError(error.SyntaxError, Layout.parseWithChecksum(arena.allocator(), "bb62x159x48,0,0"));
}

// Checksum tests

test "checksum empty string" {
    const checksum = Checksum.calculate("");
    try testing.expectEqual(@as(u16, 0), @backingInt(checksum));
    try testing.expectEqualStrings("0000", &checksum.asString());
}

test "checksum single character" {
    // 'A' = 65, first iteration: csum = 0 >> 1 | 0 = 0, then 0 + 65 = 65
    const checksum = Checksum.calculate("A");
    try testing.expectEqual(@as(u16, 65), @backingInt(checksum));
    try testing.expectEqualStrings("0041", &checksum.asString());
}

test "checksum two characters" {
    // 'A' (65): csum = 0, rotate = 0, add 65 => 65
    // 'B' (66): csum = 65, rotate => (65 >> 1) | ((65 & 1) << 15) = 32 | 32768 = 32800
    //           add 66 => 32800 + 66 = 32866
    const checksum = Checksum.calculate("AB");
    try testing.expectEqual(@as(u16, 32866), @backingInt(checksum));
    try testing.expectEqualStrings("8062", &checksum.asString());
}

test "checksum simple layout" {
    const checksum = Checksum.calculate("80x24,0,0,42");
    try testing.expectEqualStrings("d962", &checksum.asString());
}

test "checksum horizontal split layout" {
    const checksum = Checksum.calculate("80x24,0,0{40x24,0,0,1,40x24,40,0,2}");
    try testing.expectEqualStrings("f8f9", &checksum.asString());
}

test "checksum asString zero padding" {
    // Value 0x000f should produce "000f"
    const checksum: Checksum = @fromBackingInt(0x000f);
    try testing.expectEqualStrings("000f", &checksum.asString());
}

test "checksum asString all digits" {
    // Value 0x1234 should produce "1234"
    const checksum: Checksum = @fromBackingInt(0x1234);
    try testing.expectEqualStrings("1234", &checksum.asString());
}

test "checksum asString with letters" {
    // Value 0xabcd should produce "abcd"
    const checksum: Checksum = @fromBackingInt(0xabcd);
    try testing.expectEqualStrings("abcd", &checksum.asString());
}

test "checksum asString max value" {
    // Value 0xffff should produce "ffff"
    const checksum: Checksum = @fromBackingInt(0xffff);
    try testing.expectEqualStrings("ffff", &checksum.asString());
}

test "checksum wraparound" {
    const checksum = Checksum.calculate("\xff\xff\xff\xff\xff\xff\xff\xff");
    try testing.expectEqualStrings("03fc", &checksum.asString());
}

test "checksum deterministic" {
    // Same input should always produce same output
    const str = "159x48,0,0{79x48,0,0,79x48,80,0}";
    const checksum1 = Checksum.calculate(str);
    const checksum2 = Checksum.calculate(str);
    try testing.expectEqual(checksum1, checksum2);
}

test "checksum different inputs different outputs" {
    const checksum1 = Checksum.calculate("80x24,0,0,1");
    const checksum2 = Checksum.calculate("80x24,0,0,2");
    try testing.expect(@backingInt(checksum1) != @backingInt(checksum2));
}

test "checksum known tmux layout bb62" {
    // From tmux documentation: "bb62,159x48,0,0{79x48,0,0,79x48,80,0}"
    // The checksum "bb62" corresponds to the layout "159x48,0,0{79x48,0,0,79x48,80,0}"
    const checksum = Checksum.calculate("159x48,0,0{79x48,0,0,79x48,80,0}");
    try testing.expectEqualStrings("bb62", &checksum.asString());
}

test "clone preserves leaf" {
    var src_arena: ArenaAllocator = .init(testing.allocator);
    defer src_arena.deinit();
    const original: Layout = try .parse(src_arena.allocator(), "80x24,0,0,42");

    var dst_arena: ArenaAllocator = .init(testing.allocator);
    defer dst_arena.deinit();
    const cloned = try original.clone(dst_arena.allocator());

    try testing.expectEqual(original.width, cloned.width);
    try testing.expectEqual(original.height, cloned.height);
    try testing.expectEqual(original.x, cloned.x);
    try testing.expectEqual(original.y, cloned.y);
    try testing.expectEqual(original.content.pane, cloned.content.pane);
}

test "clone deep copies split tree" {
    var src_arena: ArenaAllocator = .init(testing.allocator);
    defer src_arena.deinit();

    // Nested layout: vertical split containing a horizontal split
    const original: Layout = try .parse(
        src_arena.allocator(),
        "80x24,0,0[80x12,0,0{40x12,0,0,1,40x12,40,0,2},80x12,0,12,3]",
    );

    var dst_arena: ArenaAllocator = .init(testing.allocator);
    defer dst_arena.deinit();
    const cloned = try original.clone(dst_arena.allocator());

    // Verify structure
    const children = cloned.content.vertical;
    try testing.expectEqual(2, children.len);

    // First child is a horizontal split
    const horiz = children[0].content.horizontal;
    try testing.expectEqual(2, horiz.len);
    try testing.expectEqual(1, horiz[0].content.pane);
    try testing.expectEqual(2, horiz[1].content.pane);

    // Second child is a leaf
    try testing.expectEqual(3, children[1].content.pane);

    // Verify cloned children are on a different allocation (not aliased)
    try testing.expect(cloned.content.vertical.ptr != original.content.vertical.ptr);
}

/// Minimal view type for testing buildSplitTree. Implements the
/// ref/unref/eql contract required by SplitTree.
const TestView = struct {
    id: usize,
    ref_count: usize = 1,

    pub fn ref(self: *TestView) *TestView {
        self.ref_count += 1;
        return self;
    }

    pub fn unref(self: *TestView) void {
        self.ref_count -= 1;
    }

    pub fn eql(a: *const TestView, b: *const TestView) bool {
        return a.id == b.id;
    }
};

test "buildSplitTree single pane" {
    var layout_arena: ArenaAllocator = .init(testing.allocator);
    defer layout_arena.deinit();
    const layout: Layout = try .parse(layout_arena.allocator(), "80x24,0,0,1");

    var view: TestView = .{ .id = 1 };
    const resolver: struct {
        view: *TestView,

        pub fn resolve(self: *const @This(), pane_id: usize) ?*TestView {
            return if (pane_id == self.view.id) self.view else null;
        }
    } = .{ .view = &view };

    var tree = try layout.buildSplitTree(TestView, testing.allocator, &resolver);
    defer tree.deinit();

    try testing.expectEqual(1, tree.nodes.len);
    try testing.expectEqual(&view, tree.nodes[0].leaf);
    // buildSplitTree refs the view; deinit will unref.
    try testing.expectEqual(2, view.ref_count);
}

test "buildSplitTree horizontal split" {
    var layout_arena: ArenaAllocator = .init(testing.allocator);
    defer layout_arena.deinit();
    const layout: Layout = try .parse(
        layout_arena.allocator(),
        "80x24,0,0{40x24,0,0,1,40x24,40,0,2}",
    );

    var views = [_]TestView{
        .{ .id = 1 },
        .{ .id = 2 },
    };
    const resolver: struct {
        views: []TestView,

        pub fn resolve(self: *const @This(), pane_id: usize) ?*TestView {
            for (self.views) |*v| {
                if (v.id == pane_id) return v;
            }
            return null;
        }
    } = .{ .views = &views };

    var tree = try layout.buildSplitTree(TestView, testing.allocator, &resolver);
    defer tree.deinit();

    // 1 split + 2 leaves = 3 nodes
    try testing.expectEqual(3, tree.nodes.len);

    // Root is a split
    const root = tree.nodes[0].split;
    try testing.expectEqual(.horizontal, root.layout);

    // Left leaf is pane 1, right leaf is pane 2
    try testing.expectEqual(&views[0], tree.nodes[root.left.idx()].leaf);
    try testing.expectEqual(&views[1], tree.nodes[root.right.idx()].leaf);

    // Ratio should be ~0.5 (40/80)
    try testing.expect(root.ratio > 0.4 and root.ratio < 0.6);
}

test "buildSplitTree missing pane returns empty" {
    var layout_arena: ArenaAllocator = .init(testing.allocator);
    defer layout_arena.deinit();
    const layout: Layout = try .parse(layout_arena.allocator(), "80x24,0,0,99");

    // Resolver that resolves nothing
    const resolver: struct {
        pub fn resolve(_: *const @This(), _: usize) ?*TestView {
            return null;
        }
    } = .{};

    var tree = try layout.buildSplitTree(TestView, testing.allocator, &resolver);
    defer tree.deinit();

    try testing.expectEqual(0, tree.nodes.len);
}

test "buildSplitTree nested vertical+horizontal" {
    var layout_arena: ArenaAllocator = .init(testing.allocator);
    defer layout_arena.deinit();
    // Vertical split containing a horizontal split and a leaf
    const layout: Layout = try .parse(
        layout_arena.allocator(),
        "80x24,0,0[80x12,0,0{40x12,0,0,1,40x12,40,0,2},80x12,0,12,3]",
    );

    var views = [_]TestView{
        .{ .id = 1 },
        .{ .id = 2 },
        .{ .id = 3 },
    };
    const resolver: struct {
        views: []TestView,

        pub fn resolve(self: *const @This(), pane_id: usize) ?*TestView {
            for (self.views) |*v| {
                if (v.id == pane_id) return v;
            }
            return null;
        }
    } = .{ .views = &views };

    var tree = try layout.buildSplitTree(TestView, testing.allocator, &resolver);
    defer tree.deinit();

    // Structure: vertical_split(horizontal_split(pane1, pane2), pane3)
    // = 2 splits + 3 leaves = 5 nodes
    try testing.expectEqual(5, tree.nodes.len);

    // Root is vertical
    const root = tree.nodes[0].split;
    try testing.expectEqual(.vertical, root.layout);

    // Left child of root is a horizontal split
    const left_split = tree.nodes[root.left.idx()].split;
    try testing.expectEqual(.horizontal, left_split.layout);

    // Right child of root is pane 3
    try testing.expectEqual(&views[2], tree.nodes[root.right.idx()].leaf);
}

test "countTreeNodes: single pane" {
    const layout: Layout = .{
        .width = 80,
        .height = 24,
        .x = 0,
        .y = 0,
        .content = .{ .pane = 1 },
    };
    try testing.expectEqual(@as(usize, 1), Layout.countTreeNodes(layout));
}

test "countTreeNodes: horizontal split two panes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    // 80x24,0,0{40x24,0,0,1,40x24,40,0,2}
    const layout: Layout = try .parse(arena.allocator(), "80x24,0,0{40x24,0,0,1,40x24,40,0,2}");
    // Binary: split(leaf, leaf) = 1 split + 2 leaves = 3 nodes
    try testing.expectEqual(@as(usize, 3), Layout.countTreeNodes(layout));
}

test "countTreeNodes: vertical split two panes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const layout: Layout = try .parse(arena.allocator(), "80x24,0,0[80x12,0,0,1,80x12,0,12,2]");
    try testing.expectEqual(@as(usize, 3), Layout.countTreeNodes(layout));
}

test "countTreeNodes: three-way horizontal split" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    // 80x24,0,0{27x24,0,0,1,26x24,28,0,2,26x24,55,0,3}
    const layout: Layout = try .parse(
        arena.allocator(),
        "80x24,0,0{27x24,0,0,1,26x24,28,0,2,26x24,55,0,3}",
    );
    // N-ary with 3 children → 2 split nodes + 3 leaves = 5
    try testing.expectEqual(@as(usize, 5), Layout.countTreeNodes(layout));
}

test "countTreeNodes: nested layout" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    // 80x24,0,0{40x24,0,0,1,40x24,40,0[40x12,40,0,2,40x12,40,12,3]}
    const layout: Layout = try .parse(
        arena.allocator(),
        "80x24,0,0{40x24,0,0,1,40x24,40,0[40x12,40,0,2,40x12,40,12,3]}",
    );
    // Outer horizontal: split(leaf=1, vertical_split(leaf=2, leaf=3))
    // = 1 outer split + 1 leaf + 1 inner split + 2 leaves = 5
    try testing.expectEqual(@as(usize, 5), Layout.countTreeNodes(layout));
}

test "countChildrenNodes: empty children" {
    const empty: []const Layout = &.{};
    try testing.expectEqual(@as(usize, 0), Layout.countChildrenNodes(empty));
}

test "countChildrenNodes: single child pane" {
    const children: []const Layout = &.{
        .{ .width = 80, .height = 24, .x = 0, .y = 0, .content = .{ .pane = 1 } },
    };
    try testing.expectEqual(@as(usize, 1), Layout.countChildrenNodes(children));
}

test "computeSplitRatio: equal horizontal split" {
    const children: []const Layout = &.{
        .{ .width = 40, .height = 24, .x = 0, .y = 0, .content = .{ .pane = 1 } },
        .{ .width = 40, .height = 24, .x = 40, .y = 0, .content = .{ .pane = 2 } },
    };
    const ratio = Layout.computeSplitRatio(true, children);
    try testing.expectEqual(@as(f16, 0.5), ratio);
}

test "computeSplitRatio: unequal horizontal split" {
    const children: []const Layout = &.{
        .{ .width = 60, .height = 24, .x = 0, .y = 0, .content = .{ .pane = 1 } },
        .{ .width = 20, .height = 24, .x = 60, .y = 0, .content = .{ .pane = 2 } },
    };
    const ratio = Layout.computeSplitRatio(true, children);
    try testing.expectEqual(@as(f16, 0.75), ratio);
}

test "computeSplitRatio: equal vertical split" {
    const children: []const Layout = &.{
        .{ .width = 80, .height = 12, .x = 0, .y = 0, .content = .{ .pane = 1 } },
        .{ .width = 80, .height = 12, .x = 0, .y = 12, .content = .{ .pane = 2 } },
    };
    const ratio = Layout.computeSplitRatio(false, children);
    try testing.expectEqual(@as(f16, 0.5), ratio);
}

test "computeSplitRatio: three-way split uses first child ratio" {
    // With three children [27, 26, 26], first ratio = 27/79
    const children: []const Layout = &.{
        .{ .width = 27, .height = 24, .x = 0, .y = 0, .content = .{ .pane = 1 } },
        .{ .width = 26, .height = 24, .x = 28, .y = 0, .content = .{ .pane = 2 } },
        .{ .width = 26, .height = 24, .x = 55, .y = 0, .content = .{ .pane = 3 } },
    };
    const ratio = Layout.computeSplitRatio(true, children);
    const expected: f16 = @floatCast(@as(f64, 27.0) / @as(f64, 79.0));
    try testing.expectEqual(expected, ratio);
}

test "computeSplitRatio: single child returns 0.5" {
    const children: []const Layout = &.{
        .{ .width = 80, .height = 24, .x = 0, .y = 0, .content = .{ .pane = 1 } },
    };
    const ratio = Layout.computeSplitRatio(true, children);
    try testing.expectEqual(@as(f16, 0.5), ratio);
}

test "computeSplitRatio: empty children returns 0.5" {
    const empty: []const Layout = &.{};
    const ratio = Layout.computeSplitRatio(true, empty);
    try testing.expectEqual(@as(f16, 0.5), ratio);
}

test "computeSplitRatio: zero dimension returns 0.5" {
    const children: []const Layout = &.{
        .{ .width = 0, .height = 24, .x = 0, .y = 0, .content = .{ .pane = 1 } },
        .{ .width = 0, .height = 24, .x = 0, .y = 0, .content = .{ .pane = 2 } },
    };
    const ratio = Layout.computeSplitRatio(true, children);
    try testing.expectEqual(@as(f16, 0.5), ratio);
}

// ROOTSHELL-TMUX (id=tmux-floating-panes): layouts below are verbatim tmux 3.8
// output for a control client that set `new-layouts`.

test "json layout: floating panes lift out, back to front" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const layout = try Layout.parseServer(arena.allocator(),
        \\{"V":2,"L":{"t":"h","w":120,"h":40,"x":0,"y":0,"c":[{"t":"p","w":60,"h":40,"x":0,"y":0,"l":2,"i":0,"I":"%0"},{"t":"p","w":59,"h":40,"x":61,"y":0,"l":1,"i":1,"I":"%1"},{"t":"p","w":38,"h":8,"x":6,"y":4,"l":0,"i":2,"z":1,"I":"%2"},{"t":"p","w":60,"h":10,"x":4,"y":2,"a":true,"i":3,"z":0,"I":"%3"}]}}
    );
    try testing.expectEqual(2, layout.format);
    try testing.expectEqual(120, layout.width);
    const tiled = layout.content.horizontal;
    try testing.expectEqual(2, tiled.len);
    try testing.expectEqual(0, tiled[0].content.pane);
    try testing.expectEqual(1, tiled[1].content.pane);
    try testing.expectEqual(61, tiled[1].x);
    try testing.expectEqual(2, layout.floating.len);
    try testing.expectEqual(2, layout.floating[0].pane);
    try testing.expectEqual(3, layout.floating[1].pane);
    try testing.expectEqual(@as(isize, 6), layout.floating[0].x);
    try testing.expectEqual(38, layout.floating[0].width);
    try testing.expectEqual(4, layout.countPanes());
    try testing.expect(layout.containsPane(3));
    try testing.expect(!layout.containsPane(9));

    var ids: [4]usize = undefined;
    var n: usize = 0;
    layout.collectPaneIds(&ids, &n);
    try testing.expectEqualSlices(usize, &.{ 0, 1, 2, 3 }, ids[0..n]);

    const cloned = try layout.clone(arena.allocator());
    try testing.expectEqual(2, cloned.floating.len);
    try testing.expectEqual(2, cloned.format);
}

test "json layout: a split left with one tiled child collapses" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const layout = try Layout.parseServer(arena.allocator(),
        \\{"V":2,"L":{"t":"v","w":100,"h":30,"x":0,"y":0,"c":[{"t":"p","w":100,"h":30,"x":0,"y":0,"l":0,"i":0,"I":"%4"},{"t":"p","w":50,"h":7,"x":4,"y":2,"a":true,"i":1,"z":0,"I":"%5"}]}}
    );
    try testing.expectEqual(4, layout.content.pane);
    try testing.expectEqual(100, layout.width);
    try testing.expectEqual(1, layout.floating.len);
    try testing.expectEqual(5, layout.floating[0].pane);
}

test "json layout: every pane floating leaves an empty tiled root" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const layout = try Layout.parseServer(arena.allocator(),
        \\{"V":2,"L":{"t":"v","w":100,"h":30,"x":0,"y":0,"c":[{"t":"p","w":50,"h":7,"x":8,"y":4,"l":0,"i":0,"z":1,"I":"%4"},{"t":"p","w":50,"h":7,"x":4,"y":2,"a":true,"i":1,"z":0,"I":"%6"}]}}
    );
    try testing.expect(layout.content == .empty);
    try testing.expectEqual(100, layout.width);
    try testing.expectEqual(30, layout.height);
    try testing.expectEqual(2, layout.countPanes());
    try testing.expectEqual(0, Layout.countTreeNodes(layout));

    // A lone floating pane is the whole layout.
    const single = try Layout.parseServer(arena.allocator(),
        \\{"V":2,"L":{"t":"p","w":50,"h":7,"x":8,"y":4,"a":true,"i":0,"z":0,"I":"%4"}}
    );
    try testing.expect(single.content == .empty);
    try testing.expectEqual(1, single.floating.len);
    try testing.expectEqual(0, single.width);

    // ...including one hanging off the window's top-left edge.
    const off = try Layout.parseServer(arena.allocator(),
        \\{"V":2,"L":{"t":"p","w":50,"h":7,"x":-4,"y":-2,"a":true,"i":0,"z":0,"I":"%4"}}
    );
    try testing.expect(off.content == .empty);
    try testing.expectEqual(@as(isize, -4), off.floating[0].x);
    try testing.expectEqual(0, off.x);
}

test "json layout: negative offsets only for floating panes" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const layout = try Layout.parseServer(arena.allocator(),
        \\{"V":2,"L":{"t":"h","w":80,"h":24,"x":0,"y":0,"c":[{"t":"p","w":80,"h":24,"x":0,"y":0,"a":true,"i":0,"I":"%1"},{"t":"p","w":20,"h":5,"x":-3,"y":-1,"i":1,"z":0,"I":"%2"}]}}
    );
    try testing.expectEqual(@as(isize, -3), layout.floating[0].x);
    try testing.expectError(error.SyntaxError, Layout.parseServer(arena.allocator(),
        \\{"V":2,"L":{"t":"p","w":80,"h":24,"x":-1,"y":0,"a":true,"i":0,"I":"%1"}}
    ));
}

test "json layout: malformed input is rejected" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const bad = [_][]const u8{
        "{",
        "{\"V\":3,\"L\":{\"t\":\"p\",\"w\":80,\"h\":24,\"x\":0,\"y\":0,\"i\":0,\"I\":\"%1\"}}",
        "{\"V\":2}",
        "{\"V\":2,\"L\":{\"t\":\"q\",\"w\":80,\"h\":24,\"x\":0,\"y\":0}}",
        "{\"V\":2,\"L\":{\"t\":\"p\",\"w\":0,\"h\":24,\"x\":0,\"y\":0,\"i\":0,\"I\":\"%1\"}}",
        "{\"V\":2,\"L\":{\"t\":\"p\",\"w\":80,\"h\":24,\"x\":0,\"y\":0,\"i\":0}}",
        "{\"V\":2,\"L\":{\"t\":\"p\",\"w\":80,\"h\":24,\"x\":0,\"y\":0,\"i\":0,\"I\":\"1\"}}",
        "{\"V\":2,\"L\":{\"t\":\"h\",\"w\":80,\"h\":24,\"x\":0,\"y\":0,\"c\":{}}}",
    };
    for (bad) |s| try testing.expectError(error.SyntaxError, Layout.parseServer(alloc, s));

    // Legacy strings still go through the checksum.
    try testing.expectError(error.ChecksumMismatch, Layout.parseServer(alloc, "0000,80x24,0,0,1"));
    const legacy = try Layout.parseServer(alloc, "7ac5,120x40,0,0{59x40,0,0,0,29x40,60,0,1,30x40,90,0,3}");
    try testing.expectEqual(1, legacy.format);
    try testing.expectEqual(0, legacy.floating.len);
}

test "json layout: depth cap" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(alloc, "{\"V\":2,\"L\":");
    const levels = Layout.max_parse_depth + 2;
    for (0..levels) |_| try buf.appendSlice(alloc, "{\"t\":\"h\",\"w\":80,\"h\":24,\"x\":0,\"y\":0,\"c\":[");
    try buf.appendSlice(alloc, "{\"t\":\"p\",\"w\":80,\"h\":24,\"x\":0,\"y\":0,\"i\":0,\"I\":\"%1\"}");
    for (0..levels) |_| try buf.appendSlice(alloc, "]}");
    try buf.appendSlice(alloc, "}");
    try testing.expectError(error.SyntaxError, Layout.parseServer(alloc, buf.items));
}
