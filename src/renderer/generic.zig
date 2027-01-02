const std = @import("std");
const builtin = @import("builtin");
const global = @import("../global.zig");
const xev = global.xev;
const wuffs = @import("wuffs");
const apprt = @import("../apprt.zig");
const configpkg = @import("../config.zig");
const font = @import("../font/main.zig");
const inputpkg = @import("../input.zig");
const os = @import("../os/main.zig");
const terminal = @import("../terminal/main.zig");
const renderer = @import("../renderer.zig");
const math = @import("../math.zig");
const Surface = @import("../Surface.zig");
const link = @import("link.zig");
const redactpkg = @import("redact.zig");
const perfpkg = @import("perf.zig");
const local_cursor = @import("cursor_local.zig");
const damagepkg = @import("damage.zig");
const contrast = @import("contrast.zig");
const cursor_shape = @import("cursor_shape.zig");
const cellpkg = @import("cell.zig");
const noMinContrast = cellpkg.noMinContrast;
const constraintWidth = cellpkg.constraintWidth;
const isCovering = cellpkg.isCovering;
const rowNeverExtendBg = @import("row.zig").neverExtendBg;
const Overlay = @import("Overlay.zig");
const imagepkg = @import("image.zig");
const ImageState = imagepkg.State;
const shadertoy = @import("shadertoy.zig");
const assert = @import("../quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const Terminal = terminal.Terminal;
const Health = renderer.Health;
const compat_file = @import("../lib/compat/file.zig");

const getConstraint = @import("../font/nerd_font_attributes.zig").getConstraint;

const FileType = @import("../file_type.zig").FileType;

const macos = switch (builtin.target.os.tag) {
    .macos => @import("macos"),
    else => void,
};

const IOSDisplayLink = @import("metal/IOSDisplayLink.zig").IOSDisplayLink;

/// ROOTSHELL: the iOS-family targets pace drawing with a CADisplayLink.
const ios_family = switch (builtin.target.os.tag) {
    .ios, .maccatalyst, .visionos => true,
    else => false,
};

/// The display link used to pace drawing to the display's refresh
/// rate. macOS has upstream's CVDisplayLink and the iOS-family targets
/// the fork's CADisplayLink, which differ in how they start and stop.
/// Everywhere else this is void and the display link code paths compile
/// away.
const DisplayLink = switch (builtin.target.os.tag) {
    .macos => @import("DisplayLink.zig"),
    .ios, .maccatalyst, .visionos => IOSDisplayLink,
    else => void,
};

const log = std.log.scoped(.generic_renderer);

fn customShaderAnimationActive(
    has_custom_shaders: bool,
    has_continuous_shader: bool,
    cursor_animation_active: bool,
    animation_mode: configpkg.CustomShaderAnimation,
    focused: bool,
) bool {
    if (!has_custom_shaders) return false;
    if (!has_continuous_shader and !cursor_animation_active) return false;

    return switch (animation_mode) {
        .false => false,
        .always => true,
        .true => focused or cursor_animation_active,
    };
}

const CustomShaderWakeMode = enum {
    none,
    draw,
    watchdog,
};

/// Metal and OpenGL can return just the base pipelines after a post shader
/// fails to compile. Only activate a chain that can write the final target.
fn activeShaders(loaded: []const shadertoy.LoadedShader, pipeline_count: usize) ![]const shadertoy.LoadedShader {
    if (pipeline_count == loaded.len) return loaded;
    if (loaded.len == 1 and loaded[0].metadata.cursor_local != null) return error.CursorFetchUnavailable;
    return &.{};
}

/// A blink temporarily removes the glyph, but the terminal cursor still
/// exists. DECTCEM reset (e.g. Helix's software cursor) ends its lifetime.
fn cursorEffectScreen(state: *const terminal.RenderState, preedit: bool) ?terminal.ScreenSet.Key {
    if (preedit or state.cursor.viewport == null) return null;
    if (!state.cursor.visible and !state.cursor.password_input) return null;
    return state.screen;
}

fn cursorEffectNeedsPass(effect: shadertoy.CursorEffect, suppressed: bool, animating: bool) bool {
    return switch (effect) {
        .none => true, // Unmarked shaders and chains always run.
        .trail => !suppressed and animating,
        .overlay => !suppressed,
    };
}

fn cursorAnimationMayStart(mode: configpkg.CustomShaderAnimation, focused: bool) bool {
    return switch (mode) {
        .false => false,
        .true => focused,
        .always => true,
    };
}

fn cursorAnimationPendingAfterFrame(pending: bool, duration: ?f32, elapsed: f32, submitted: bool) bool {
    if (!submitted) return pending;
    return pending and if (duration) |limit| elapsed < limit else false;
}

fn customShaderWakeMode(
    animation_active: bool,
    vsync_ticking: bool,
    needs_vsync_watchdog: bool,
) CustomShaderWakeMode {
    if (!animation_active) return .none;
    if (!vsync_ticking) return .draw;
    return if (needs_vsync_watchdog) .watchdog else .none;
}

/// Create a renderer type with the provided graphics API wrapper.
///
/// The graphics API wrapper must provide the interface outlined below.
/// Specific details for the interfaces are documented on the existing
/// implementations (`Metal` and `OpenGL`).
///
/// Hierarchy of graphics abstractions:
///
/// [ GraphicsAPI ] - Responsible for configuring the runtime surface
///    |     |        and providing render `Target`s that draw to it,
///    |     |        as well as `Frame`s and `Pipeline`s.
///    |     V
///    | [ Target ] - Represents an abstract target for rendering, which
///    |              could be a surface directly but is also used as an
///    |              abstraction for off-screen frame buffers.
///    V
/// [ Frame ] - Represents the context for drawing a given frame,
///    |        provides `RenderPass`es for issuing draw commands
///    |        to, and reports the frame health when complete.
///    V
/// [ RenderPass ] - Represents a render pass in a frame, consisting of
///   :              one or more `Step`s applied to the same target(s),
/// [ Step ] - - - - each describing the input buffers and textures and
///   :              the vertex/fragment functions and geometry to use.
///   :_ _ _ _ _ _ _ _ _ _/
///   v
/// [ Pipeline ] - Describes a vertex and fragment function to be used
///                for a `Step`; the `GraphicsAPI` is responsible for
///                these and they should be constructed and cached
///                ahead of time.
///
/// [ Buffer ] - An abstraction over a GPU buffer.
///
/// [ Texture ] - An abstraction over a GPU texture.
///
/// [ ExportedFrame ] - A finished frame ready to be consumed by the apprt
///                     in case that the frame needs to be composited with
///                     UI elements by the graphical toolkit manually.
///
pub fn Renderer(comptime GraphicsAPI: type) type {
    return struct {
        const Self = @This();

        pub const API = GraphicsAPI;

        pub const ExportedFrame = if (@hasDecl(GraphicsAPI, "ExportedFrame")) GraphicsAPI.ExportedFrame else void;

        /// Whether +Y is down in the coordinate space of exported
        /// frames. Apprts use this to orient frames when presenting.
        pub const custom_shader_y_is_down = GraphicsAPI.custom_shader_y_is_down;

        const Target = GraphicsAPI.Target;
        const Buffer = GraphicsAPI.Buffer;
        const Sampler = GraphicsAPI.Sampler;
        const Texture = GraphicsAPI.Texture;
        const RenderPass = GraphicsAPI.RenderPass;

        const shaderpkg = GraphicsAPI.shaders;
        const Shaders = shaderpkg.Shaders;

        /// Allocator that can be used
        alloc: std.mem.Allocator,

        /// This mutex must be held whenever any state used in `drawFrame` is
        /// being modified, and also when it's being accessed in `drawFrame`.
        draw_mutex: std.Io.Mutex = .init,

        /// ROOTSHELL-PERF: counters for the render bench.
        perf: perfpkg.Counters = .{},

        /// The configuration we need derived from the main config.
        config: DerivedConfig,

        /// The mailbox for communicating with the window.
        surface_mailbox: apprt.surface.Mailbox,

        /// The latest exported frame ready to be consumed by an apprt
        /// who needs to manually composite the frame with UI elements.
        /// Previously exported frames are released when a new frame is
        /// exported and pushed onto the queue.
        ///
        /// Unused if the renderer does not need to export frames to
        /// present its rendered frame.
        latest_frame: LatestFrame = .{},

        /// Current font metrics defining our grid.
        grid_metrics: font.Metrics,

        /// The size of everything.
        size: renderer.Size,

        /// True if the window is focused
        focused: bool,

        /// Current cursor blink alpha for animated blink modes.
        cursor_blink_alpha: f64 = 1.0,

        /// ROOTSHELL: grid rows above the viewport (top inset) in the cells
        /// drawFrame reads. Set with them under draw_mutex.
        grid_row_shift: u32 = 0,

        /// True if the window is visible.
        visible: bool,

        /// Flag to indicate that our focus state changed for custom
        /// shaders to update their state.
        custom_shader_focused_changed: bool = false,

        /// The most recent scrollbar state. We use this as a cache to
        /// determine if we need to notify the apprt that there was a
        /// scrollbar change.
        scrollbar: terminal.Scrollbar,
        scrollbar_dirty: bool,

        /// Tracks the last bottom-right pin of the screen to detect new output.
        /// When the final line changes (node or y differs), new content was added.
        /// Used for scroll-to-bottom on output feature.
        last_bottom_node: ?usize,
        last_bottom_y: terminal.size.CellCountInt,

        /// The most recent viewport matches so that we can render search
        /// matches in the visible frame. This is provided asynchronously
        /// from the search thread so we have the dirty flag to also note
        /// if we need to rebuild our cells to include search highlights.
        ///
        /// Note that the selections MAY BE INVALID (point to PageList nodes
        /// that do not exist anymore). These must be validated prior to use.
        search_matches: ?renderer.Message.SearchMatches,
        search_selected_match: ?renderer.Message.SearchMatch,
        search_matches_dirty: bool,

        /// ROOTSHELL-REDACT: the active redaction needle set, or null
        /// when redaction is disabled (the default; the only writer is
        /// the set_redact mailbox handler on this same thread). Null
        /// means the redaction passes in updateFrame cost exactly one
        /// branch each.
        redact: ?redactpkg.Set = null,

        /// The current set of cells to render. This is rebuilt on every frame
        /// but we keep this around so that we don't reallocate. Each set of
        /// cells goes into a separate shader.
        cells: cellpkg.Contents,
        contrast_cache: contrast.Cache = .{},

        /// Set to true after rebuildCells is called. This can be used
        /// to determine if any possible changes have been made to the
        /// cells for the draw call.
        cells_rebuilt: bool = false,

        /// ROOTSHELL-DAMAGE: fingerprints of the rows last built into `cells`
        /// (indexed like its rows) and of the cursor, the rows that changed
        /// since the last committed frame, and that frame's uniforms and
        /// target config. All under draw_mutex.
        row_prints: []damagepkg.Fingerprint = &.{},
        row_prints_valid: bool = false,
        cursor_print: CursorPrint = .{},
        damage: damagepkg.Rows = .{},
        drawn_uniforms: ?shaderpkg.Uniforms = null,
        drawn_target_config: usize = 0,

        /// ROOTSHELL-DAMAGE: set from any thread when the screen may not
        /// show the last committed frame (dropped or failed frame, refresh).
        damage_invalid: std.atomic.Value(bool) = .init(false),

        /// ROOTSHELL-PERF: spare frame resources for the bench's verify
        /// mode. Null unless that mode has run. Under draw_mutex.
        verify_state: ?FrameState = null,

        /// Set to true after the Kitty image placements are rebuilt. Like
        /// `cells_rebuilt`, this means the next frame must be drawn. This
        /// matters when the images change but no cell does, for example
        /// when a program places an image.
        images_rebuilt: bool = false,

        /// The current GPU uniform values.
        uniforms: shaderpkg.Uniforms,

        /// Custom shader uniform values.
        custom_shader_uniforms: shadertoy.Uniforms,

        /// Timestamp we rendered out first frame.
        ///
        /// This is used when updating custom shader uniforms.
        first_frame_time: ?std.Io.Timestamp = null,

        /// Timestamp when we rendered out more recent frame.
        ///
        /// This is used when updating custom shader uniforms.
        last_frame_time: ?std.Io.Timestamp = null,

        /// The font structures.
        font_grid: *font.SharedGrid,
        font_shaper: font.Shaper,
        font_shaper_cache: font.ShaperCache,

        /// The images that we may render.
        images: ImageState = .empty,

        /// Background image, if we have one.
        bg_image: ?imagepkg.Image = null,
        /// Set whenever the background image changes, signalling
        /// that the new background image needs to be uploaded to
        /// the GPU.
        ///
        /// This is initialized as true so that we load the image
        /// on renderer initialization, not just on config change.
        bg_image_changed: bool = true,
        /// Background image vertex buffer.
        bg_image_buffer: shaderpkg.BgImage,
        /// This value is used to force-update the swap chain copy
        /// of the background image buffer whenever we change it.
        bg_image_buffer_modified: usize = 0,

        /// Graphics API state.
        api: GraphicsAPI,

        /// The display link that paces drawing to the display's refresh
        /// rate. It is created lazily on the render thread the first
        /// time `syncDisplayLink` runs, and stays null if vsync is
        /// disabled or creation failed. This is void on platforms
        /// without a display link.
        ///
        /// The link is only ever started and stopped on the main thread.
        /// See `renderer/DisplayLink.zig` for why that matters.
        display_link: if (DisplayLink != void) ?*DisplayLink else void =
            if (DisplayLink != void) null else {},

        /// Timestamp of the most recent damage-driven render-thread draw.
        /// iOS/visionOS display-link idle-pause bookkeeping (see
        /// reconcileLinkIdleLocked); unused elsewhere. Protected by
        /// draw_mutex. null until the first damage frame.
        last_damage: ?std.Io.Timestamp = null,

        /// ROOTSHELL: awake-clock nanoseconds of the latest app scroll input
        /// (0 = none). Written on the app thread, read on the render thread.
        scroll_input_ns: std.atomic.Value(i64) = .init(0),

        /// ROOTSHELL-COALESCE: awake-clock nanoseconds of the latest user
        /// input (0 = none). Written on the app thread.
        user_input_ns: std.atomic.Value(i64) = .init(0),

        /// ROOTSHELL-DAMAGE: awake-clock nanoseconds of the latest frames
        /// with damage, newest at `damage_times_next - 1`. Their rate
        /// decides whether the display link is worth running. Render
        /// thread only, under draw_mutex.
        damage_times: [link_fast_frames]i64 = @splat(0),
        damage_times_next: usize = 0,

        /// ROOTSHELL: awake-clock nanoseconds since which each swap chain
        /// surface has been seen in use without a break (0 = free), and
        /// whether the last draw ran out the surface-guard wait. Render
        /// thread only, under draw_mutex.
        surface_busy_since_ns: [GraphicsAPI.swap_chain_count]i64 = @splat(0),
        surface_guard_waited_out: bool = false,

        /// Health of the most recently completed frame.
        health: std.atomic.Value(Health) = .{ .raw = .healthy },

        /// Health of how well the apprt can present our frames.
        ///
        /// This is separate from `health` because a renderer
        /// can produce healthy frames that the apprt can't present.
        presentation_health: std.atomic.Value(Health) = .{ .raw = .healthy },

        /// True when we have a graphics context that can create GPU
        /// resources. Creating any GPU resource while this is false is invalid.
        display_realized: bool = true,

        /// Our swap chain (multiple buffering). Null when it has
        /// been released, either because the surface is hidden
        /// (`releaseGpuResources`) or because the display is
        /// unrealized. Rebuilt on the next `drawFrame`.
        swap_chain: ?SwapChain,

        /// This value is used to force-update swap chain targets in the
        /// event of a config change that requires it (such as blending mode).
        target_config_modified: usize = 0,

        /// If something happened that requires us to reinitialize our shaders,
        /// this is set to true so that we can do that whenever possible.
        reinitialize_shaders: bool = false,

        /// Whether or not we have custom shaders.
        has_custom_shaders: bool = false,

        /// Includes cursor effects in a chain with other custom shaders.
        has_cursor_shader: bool = false,
        cursor_effect_screen: ?terminal.ScreenSet.Key = null,

        /// Only a standalone cursor effect may bypass post-processing.
        cursor_effect: shadertoy.CursorEffect = .none,
        cursor_local: ?local_cursor.Kind = null,

        /// Maximum cursor animation duration across all loaded shaders (seconds).
        /// null means continuous animation is required (no finite duration).
        cursor_animation_duration: ?f32 = null,

        /// True if any shader requires continuous animation (uses iTime for effects).
        has_continuous_shader: bool = false,

        /// A finite cursor effect still needs frames, including its final frame.
        /// Cleared only after that frame has been submitted, not during preparation.
        cursor_animation_active: bool = false,

        /// True while the iOS-family display link is being kept alive by a
        /// custom shader animation. This lets the final animation frame park
        /// the link immediately without weakening the ordinary terminal
        /// damage burst/idle heuristics.
        link_shader_animation_active: bool = false,

        /// Our shader pipelines.
        shaders: Shaders,

        /// The render state we update per loop.
        terminal_state: terminal.RenderState = .empty,

        /// The number of frames since the last terminal state reset.
        /// We reset the terminal state after ~100,000 frames (about 10 to
        /// 15 minutes at 120Hz) to prevent wasted memory buildup from
        /// a large screen.
        terminal_state_frame_count: usize = 0,

        /// Our overlay state, if any.
        overlay: ?Overlay = null,

        /// The base timestamp for the Kitty graphics animation clock.
        /// Animation frame timing is expressed as milliseconds since
        /// this instant. Set on the first frame update that observes
        /// Kitty images.
        kitty_animation_clock: ?std.Io.Timestamp = null,

        /// When the next Kitty animation frame is due, in
        /// milliseconds on the animation clock, from the most recent
        /// frame update. Null when no running animation needs a
        /// wakeup.
        kitty_animation_next_ms: ?u64 = null,

        /// ROOTSHELL-PREDICT (id=generic-prediction-field): when typing
        /// prediction next needs a frame without new output (`.awake` ns),
        /// from the most recent frame update.
        prediction_next_ns: ?u64 = null,

        const HighlightTag = enum(u8) {
            search_match,
            search_match_selected,
        };

        /// ROOTSHELL-DAMAGE: the cursor as last built: a hash of its cells
        /// and uniforms, and the rows it touches.
        const CursorPrint = struct {
            hash: u64 = 0,
            rows: ?damagepkg.Span = null,
        };
        /// Swap chain which maintains multiple copies of the state needed to
        /// render a frame, so that we can start building the next frame while
        /// the previous frame is still being processed on the GPU.
        const SwapChain = struct {
            // The count of buffers we use for double/triple buffering.
            // If this is one then we don't do any double+ buffering at all.
            // This is comptime because there isn't a good reason to change
            // this at runtime and there is a lot of complexity to support it.
            const buf_count = GraphicsAPI.swap_chain_count;

            /// `buf_count` structs that can hold the
            /// data needed by the GPU to draw a frame.
            frames: [buf_count]FrameState,
            /// Index of the most recently used frame state struct.
            frame_index: std.math.IntFittingRange(0, buf_count) = 0,
            /// Semaphore that we wait on to make sure we have an available
            /// frame state struct so we can start working on a new frame.
            frame_sema: std.Io.Semaphore = .{ .permits = buf_count },

            pub fn init(api: GraphicsAPI, custom_shaders: bool) !SwapChain {
                var result: SwapChain = .{ .frames = undefined };

                // Initialize all of our frame state.
                for (&result.frames) |*frame| {
                    frame.* = try FrameState.init(api, custom_shaders);
                }

                return result;
            }

            pub fn deinit(self: *SwapChain) void {
                // Wait for all of our inflight draws to complete
                // so that we can cleanly deinit our GPU state.
                for (0..buf_count) |_| self.frame_sema.waitUncancelable(
                    global.io(),
                );
                for (&self.frames) |*frame| frame.deinit();
            }

            /// Get the next frame state to draw to. This will wait on the
            /// semaphore to ensure that the frame is available. This must
            /// always be paired with a call to releaseFrame.
            pub fn nextFrame(self: *SwapChain) *FrameState {
                self.frame_sema.waitUncancelable(global.io());
                self.frame_index = (self.frame_index + 1) % buf_count;
                return &self.frames[self.frame_index];
            }

            /// This should be called when the frame has completed drawing.
            pub fn releaseFrame(self: *SwapChain) void {
                self.frame_sema.post(global.io());
            }
        };

        /// State we need duplicated for every frame. Any state that could be
        /// in a data race between the GPU and CPU while a frame is being drawn
        /// should be in this struct.
        ///
        /// While a draw is in-process, we "lock" the state (via a semaphore)
        /// and prevent the CPU from updating the state until our graphics API
        /// reports that the frame is complete.
        ///
        /// This is used to implement double/triple buffering.
        const FrameState = struct {
            uniforms: UniformBuffer,
            cells: CellTextBuffer,
            cells_bg: CellBgBuffer,

            grayscale: Texture,
            grayscale_modified: usize = 0,
            color: Texture,
            color_modified: usize = 0,

            target: Target,
            /// See property of same name on Renderer for explanation.
            target_config_modified: usize = 0,

            /// Buffer with the vertex data for our background image.
            ///
            /// TODO: Make this an optional and only create it
            ///       if we actually have a background image.
            bg_image_buffer: BgImageBuffer,
            /// See property of same name on Renderer for explanation.
            bg_image_buffer_modified: usize = 0,

            /// Custom shader state, this is null if we have no custom shaders.
            custom_shader_state: ?CustomShaderState = null,
            // Framebuffer fetch needs only the uniforms, no scratch textures.
            cursor_uniforms: ?CustomShaderState.UniformBuffer = null,

            /// ROOTSHELL-DAMAGE: rows changed since `target` was last drawn,
            /// and the uniforms it was drawn with. A new target needs it all.
            damage: damagepkg.Rows = .{},
            drawn_uniforms: ?shaderpkg.Uniforms = null,

            const UniformBuffer = Buffer(shaderpkg.Uniforms);
            const CellBgBuffer = Buffer(shaderpkg.CellBg);
            const CellTextBuffer = Buffer(shaderpkg.CellText);
            const BgImageBuffer = Buffer(shaderpkg.BgImage);

            pub fn init(api: GraphicsAPI, custom_shaders: bool) !FrameState {
                // Uniform buffer contains exactly 1 uniform struct. The
                // uniform data will be undefined so this must be set before
                // a frame is drawn.
                var uniforms = try UniformBuffer.init(api.uniformBufferOptions(), 1);
                errdefer uniforms.deinit();

                // Create GPU buffers for our cells.
                //
                // We start them off with a size of 1, which will of course be
                // too small, but they will be resized as needed. This is a bit
                // wasteful but since it's a one-time thing it's not really a
                // huge concern.
                var cells = try CellTextBuffer.init(api.fgBufferOptions(), 1);
                errdefer cells.deinit();
                var cells_bg = try CellBgBuffer.init(api.bgBufferOptions(), 1);
                errdefer cells_bg.deinit();

                // Create a GPU buffer for our background image info.
                var bg_image_buffer = try BgImageBuffer.init(
                    api.bgImageBufferOptions(),
                    1,
                );
                errdefer bg_image_buffer.deinit();

                // Initialize our textures for our font atlas.
                //
                // As with the buffers above, we start these off as small
                // as possible since they'll inevitably be resized anyway.
                const grayscale = try api.initAtlasTexture(&.{
                    .data = undefined,
                    .size = 1,
                    .format = .grayscale,
                });
                errdefer grayscale.deinit();
                const color = try api.initAtlasTexture(&.{
                    .data = undefined,
                    .size = 1,
                    .format = .bgra,
                });
                errdefer color.deinit();

                var custom_shader_state =
                    if (custom_shaders)
                        try CustomShaderState.init(api)
                    else
                        null;
                errdefer if (custom_shader_state) |*state| state.deinit();

                // Initialize the target. Just as with the other resources,
                // start it off as small as we can since it'll be resized.
                const target = try api.initTarget(1, 1);

                return .{
                    .uniforms = uniforms,
                    .cells = cells,
                    .cells_bg = cells_bg,
                    .bg_image_buffer = bg_image_buffer,
                    .grayscale = grayscale,
                    .color = color,
                    .target = target,
                    .custom_shader_state = custom_shader_state,
                };
            }

            pub fn deinit(self: *FrameState) void {
                self.target.deinit();
                self.uniforms.deinit();
                self.cells.deinit();
                self.cells_bg.deinit();
                self.grayscale.deinit();
                self.color.deinit();
                self.bg_image_buffer.deinit();
                if (self.custom_shader_state) |*state| state.deinit();
                if (self.cursor_uniforms) |*buf| buf.deinit();
            }

            pub fn resize(
                self: *FrameState,
                api: GraphicsAPI,
                width: usize,
                height: usize,
            ) !void {
                if (self.custom_shader_state) |*state| {
                    try state.resize(api, width, height);
                }
                const target = try api.initTarget(width, height);
                self.target.deinit();
                self.target = target;
                self.damage.markFull();
            }
        };

        /// State relevant to our custom shaders if we have any.
        const CustomShaderState = struct {
            /// When we have a custom shader state, we maintain a front
            /// and back texture which we use as a swap chain to render
            /// between when multiple custom shaders are defined.
            front_texture: Texture,
            back_texture: Texture,

            /// Shadertoy uses a sampler for accessing the various channel
            /// textures. In Metal, we need to explicitly create these since
            /// the glslang-to-msl compiler doesn't do it for us (as we
            /// normally would in hand-written MSL). To keep it clean and
            /// consistent, we just force all rendering APIs to provide an
            /// explicit sampler.
            ///
            /// Samplers are immutable and describe sampling properties so
            /// we can share the sampler across front/back textures (although
            /// we only need it for the source texture at a time, we don't
            /// need to "swap" it).
            sampler: Sampler,

            uniforms: UniformBuffer,

            const UniformBuffer = Buffer(shadertoy.Uniforms);

            /// Swap the front and back textures.
            pub fn swap(self: *CustomShaderState) void {
                std.mem.swap(Texture, &self.front_texture, &self.back_texture);
            }

            pub fn init(api: GraphicsAPI) !CustomShaderState {
                // Create a GPU buffer to hold our uniforms.
                var uniforms = try UniformBuffer.init(api.uniformBufferOptions(), 1);
                errdefer uniforms.deinit();

                // Initialize the front and back textures at 1x1 px, this
                // is slightly wasteful but it's only done once so whatever.
                const front_texture = try Texture.init(
                    api.textureOptions(),
                    1,
                    1,
                    null,
                );
                errdefer front_texture.deinit();
                const back_texture = try Texture.init(
                    api.textureOptions(),
                    1,
                    1,
                    null,
                );
                errdefer back_texture.deinit();

                const sampler = try Sampler.init(api.samplerOptions());
                errdefer sampler.deinit();

                return .{
                    .front_texture = front_texture,
                    .back_texture = back_texture,
                    .sampler = sampler,
                    .uniforms = uniforms,
                };
            }

            pub fn deinit(self: *CustomShaderState) void {
                self.front_texture.deinit();
                self.back_texture.deinit();
                self.sampler.deinit();
                self.uniforms.deinit();
            }

            pub fn resize(
                self: *CustomShaderState,
                api: GraphicsAPI,
                width: usize,
                height: usize,
            ) !void {
                const front_texture = try Texture.init(
                    api.textureOptions(),
                    @intCast(width),
                    @intCast(height),
                    null,
                );
                errdefer front_texture.deinit();
                const back_texture = try Texture.init(
                    api.textureOptions(),
                    @intCast(width),
                    @intCast(height),
                    null,
                );
                errdefer back_texture.deinit();

                self.front_texture.deinit();
                self.back_texture.deinit();

                self.front_texture = front_texture;
                self.back_texture = back_texture;
            }
        };

        /// The configuration for this renderer that is derived from the main
        /// configuration. This must be exported so that we don't need to
        /// pass around Config pointers which makes memory management a pain.
        pub const DerivedConfig = struct {
            arena: ArenaAllocator,

            font_thicken: bool,
            font_thicken_strength: u8,
            font_features: std.ArrayList([:0]const u8),
            font_styles: font.CodepointResolver.StyleStatus,
            font_shaping_break: configpkg.FontShapingBreak,
            cursor_color: ?configpkg.Config.TerminalColor,
            cursor_opacity: f64,
            cursor_text: ?configpkg.Config.TerminalColor,
            cursor_blink_mode: configpkg.CursorBlinkMode,
            // ROOTSHELL-CURSOR
            cursor_style: terminal.CursorStyle,
            cursor_style_lock: bool,
            cursor_style_unfocused: configpkg.CursorStyleUnfocused,
            cursor_corner_radius: f64,
            cursor_thickness_adjust: ?font.Metrics.Modifier,
            cursor_shadow: bool,
            cursor_line: bool,
            cursor_auto_contrast: bool,
            background: terminal.color.RGB,
            background_opacity: f64,
            background_opacity_cells: bool,
            foreground: terminal.color.RGB,
            selection_background: ?configpkg.Config.TerminalColor,
            selection_foreground: ?configpkg.Config.TerminalColor,
            search_background: configpkg.Config.TerminalColor,
            search_foreground: configpkg.Config.TerminalColor,
            search_selected_background: configpkg.Config.TerminalColor,
            search_selected_foreground: configpkg.Config.TerminalColor,
            bold_color: ?terminal.Style.BoldColor,
            faint_opacity: u8,
            min_contrast: f32,
            improve_text_contrast: bool,
            padding_color: configpkg.WindowPaddingColor,
            custom_shaders: configpkg.RepeatablePath,
            bg_image: ?configpkg.Path,
            bg_image_opacity: f32,
            bg_image_position: configpkg.BackgroundImagePosition,
            bg_image_fit: configpkg.BackgroundImageFit,
            bg_image_repeat: bool,
            links: link.Set,
            vsync: bool,
            colorspace: configpkg.Config.WindowColorspace,
            blending: configpkg.Config.AlphaBlending,
            background_blur: configpkg.Config.BackgroundBlur,
            scroll_to_bottom_on_output: bool,
            custom_shader_animation: configpkg.CustomShaderAnimation,

            pub fn init(
                alloc_gpa: Allocator,
                config: *const configpkg.Config,
            ) !DerivedConfig {
                var arena = ArenaAllocator.init(alloc_gpa);
                errdefer arena.deinit();
                const alloc = arena.allocator();

                // Copy our shaders
                const custom_shaders = try config.@"custom-shader".clone(alloc);

                // Copy our background image
                const bg_image =
                    if (config.@"background-image") |bg|
                        try bg.clone(alloc)
                    else
                        null;

                // Copy our font features
                const font_features = try config.@"font-feature".clone(alloc);

                // Get our font styles
                var font_styles = font.CodepointResolver.StyleStatus.initFill(true);
                font_styles.set(.bold, config.@"font-style-bold" != .false);
                font_styles.set(.italic, config.@"font-style-italic" != .false);
                font_styles.set(.bold_italic, config.@"font-style-bold-italic" != .false);

                // Our link configs
                var links = try link.Set.fromConfig(
                    alloc,
                    config.link.links.items,
                );
                links.link_osc8 = config.@"link-osc8";

                return .{
                    .background_opacity = @max(0, @min(1, config.@"background-opacity")),
                    .background_opacity_cells = config.@"background-opacity-cells",
                    .font_thicken = config.@"font-thicken",
                    .font_thicken_strength = config.@"font-thicken-strength",
                    .font_features = font_features.list,
                    .font_styles = font_styles,
                    .font_shaping_break = config.@"font-shaping-break",

                    .cursor_color = config.@"cursor-color",
                    .cursor_text = config.@"cursor-text",
                    .cursor_opacity = @max(0, @min(1, config.@"cursor-opacity")),
                    .cursor_blink_mode = config.@"cursor-blink-mode",
                    .cursor_style = config.@"cursor-style",
                    .cursor_style_lock = config.@"cursor-style-lock",
                    .cursor_style_unfocused = config.@"cursor-style-unfocused",
                    .cursor_corner_radius = @max(0, @min(1, config.@"cursor-corner-radius")),
                    .cursor_thickness_adjust = config.@"adjust-cursor-thickness",
                    .cursor_shadow = config.@"cursor-shadow",
                    .cursor_line = config.@"cursor-line",
                    .cursor_auto_contrast = config.@"cursor-auto-contrast",

                    .background = config.background.toTerminalRGB(),
                    .foreground = config.foreground.toTerminalRGB(),
                    .bold_color = if (config.@"bold-color") |b| b.toTerminal() else null,
                    .faint_opacity = @intFromFloat(@ceil(config.@"faint-opacity" * 255)),

                    .min_contrast = @floatCast(config.@"minimum-contrast"),
                    .improve_text_contrast = config.@"improve-text-contrast",
                    .padding_color = config.@"window-padding-color",

                    .selection_background = config.@"selection-background",
                    .selection_foreground = config.@"selection-foreground",
                    .search_background = config.@"search-background",
                    .search_foreground = config.@"search-foreground",
                    .search_selected_background = config.@"search-selected-background",
                    .search_selected_foreground = config.@"search-selected-foreground",

                    .custom_shaders = custom_shaders,
                    .bg_image = bg_image,
                    .bg_image_opacity = config.@"background-image-opacity",
                    .bg_image_position = config.@"background-image-position",
                    .bg_image_fit = config.@"background-image-fit",
                    .bg_image_repeat = config.@"background-image-repeat",
                    .links = links,
                    .vsync = config.@"window-vsync",
                    .colorspace = config.@"window-colorspace",
                    .blending = config.@"alpha-blending",
                    .background_blur = config.@"background-blur",
                    .scroll_to_bottom_on_output = config.@"scroll-to-bottom".output,
                    .custom_shader_animation = config.@"custom-shader-animation",
                    .arena = arena,
                };
            }

            pub fn deinit(self: *DerivedConfig) void {
                const alloc = self.arena.allocator();
                self.links.deinit(alloc);
                self.arena.deinit();
            }
        };

        pub fn init(alloc: Allocator, options: renderer.Options) !Self {
            // Initialize our graphics API wrapper, this will prepare the
            // surface provided by the apprt and set up any API- and surface-
            // specific GPU resources.
            var api = try GraphicsAPI.init(
                alloc,
                options.device,
                options,
            );
            errdefer api.deinit();

            const has_custom_shaders = options.config.custom_shaders.value.items.len > 0;

            // Create the font shaper.
            var font_shaper = try font.Shaper.init(alloc, .{
                .features = options.config.font_features.items,
            });
            errdefer font_shaper.deinit();

            // Initialize all the data that requires a critical font section.
            const font_critical: struct {
                metrics: font.Metrics,
            } = font_critical: {
                const grid: *font.SharedGrid = options.font_grid;
                grid.lock.lockSharedUncancelable(global.io());
                defer grid.lock.unlockShared(global.io());
                break :font_critical .{
                    .metrics = grid.metrics,
                };
            };

            // macOS creates its CVDisplayLink lazily in syncDisplayLink, which
            // needs the draw_now async it can only get from setMacOSDisplayID.
            // CADisplayLink takes no such callback and iOS never calls that
            // entry point, so the iOS/visionOS link is still created eagerly
            // here. ROOTSHELL: iOS display link.
            const display_link: @FieldType(Self, "display_link") = switch (builtin.target.os.tag) {
                .ios, .maccatalyst, .visionos => if (options.config.vsync)
                    try IOSDisplayLink.init()
                else
                    null,
                .macos => null,
                else => {},
            };
            errdefer if (comptime ios_family) {
                if (display_link) |v| v.release();
            };

            var result: Self = .{
                .alloc = alloc,
                .config = options.config,
                .contrast_cache = .{ .target = @max(4.5, options.config.min_contrast) },
                .surface_mailbox = options.surface_mailbox,
                .grid_metrics = font_critical.metrics,
                .size = options.size,
                .focused = true,
                .visible = options.initially_visible,
                .scrollbar = .zero,
                .scrollbar_dirty = false,
                .last_bottom_node = null,
                .last_bottom_y = 0,
                .search_matches = null,
                .search_selected_match = null,
                .search_matches_dirty = false,

                // Render state
                .cells = .{},
                .uniforms = .{
                    .projection_matrix = undefined,
                    .cell_size = undefined,
                    .smooth_scroll_offset = 0,
                    .grid_size = undefined,
                    .grid_padding = undefined,
                    .screen_size = undefined,
                    .padding_extend = .{},
                    .min_contrast = if (options.config.improve_text_contrast) 1 else options.config.min_contrast,
                    .cursor_pos = .{ std.math.maxInt(u16), std.math.maxInt(u16) },
                    // Defined from the start: frames are compared by value.
                    .cursor_color = @splat(0),
                    .bg_color = .{
                        options.config.background.r,
                        options.config.background.g,
                        options.config.background.b,
                        // Note that if we're on macOS with glass effects
                        // we'll disable background opacity but we handle
                        // that in updateFrame.
                        @intFromFloat(@round(options.config.background_opacity * 255.0)),
                    },
                    .bools = .{
                        .cursor_wide = false,
                        .use_display_p3 = options.config.colorspace == .@"display-p3",
                        // Born SDR: the target starts 8-bit and honors the user's
                        // configured blending exactly, so the non-boosted path
                        // matches a build without the HDR feature. The blending is
                        // re-forced to linear only while the EDR target is actually
                        // engaged (see `reconcileHDRBoost` / `changeConfig`).
                        .use_linear_blending = options.config.blending.isLinear(),
                        .use_linear_correction = options.config.blending == .@"linear-corrected",
                    },
                },
                .custom_shader_uniforms = .{
                    .resolution = .{ 0, 0, 1 },
                    .time = 0,
                    .time_delta = 0,
                    .frame_rate = 60, // not currently updated
                    .frame = 0,
                    .channel_time = @splat(@splat(0)), // not currently updated
                    .channel_resolution = @splat(@splat(0)),
                    .mouse = @splat(0), // not currently updated
                    .date = @splat(0), // not currently updated
                    .sample_rate = 0, // N/A, we don't have any audio
                    .current_cursor = @splat(0),
                    .previous_cursor = @splat(0),
                    .current_cursor_color = @splat(0),
                    .previous_cursor_color = @splat(0),
                    .current_cursor_style = 0,
                    .previous_cursor_style = 0,
                    .cursor_visible = 0,
                    .cursor_change_time = 0,
                    .time_focus = 0,
                    .focus = 1, // assume focused initially
                    .cursor_radius = 0,
                    .palette = @splat(@splat(0)),
                    .background_color = @splat(0),
                    .foreground_color = @splat(0),
                    .cursor_color = @splat(0),
                    .cursor_text = @splat(0),
                    .selection_background_color = @splat(0),
                    .selection_foreground_color = @splat(0),
                },
                .bg_image_buffer = undefined,

                // Fonts
                .font_grid = options.font_grid,
                .font_shaper = font_shaper,
                .font_shaper_cache = font.ShaperCache.init(),

                // Graphics API stuff
                .api = api,
                // CADisplayLink is created eagerly above. Retain it on the
                // renderer so loopEnter can wire/start it and teardown can
                // invalidate it. Leaving the default null silently falls back
                // to unpaced output-driven presentation on iOS-family targets.
                .display_link = display_link,
                .swap_chain = null,
                .has_custom_shaders = has_custom_shaders,
                .reinitialize_shaders = true,
                // Shaders are initialized lazily on the render thread.
                .shaders = .uninit,
            };

            // Ensure our undefined values above are correctly initialized.
            result.updateFontGridUniforms();
            result.updateScreenSizeUniforms();
            result.updateBgImageBuffer();
            try result.prepBackgroundImage();
            result.syncOutputSpaceUniforms();

            return result;
        }

        /// Pre-thread-deinit hook. Called from `Surface.deinit` AFTER the
        /// renderer thread has joined but BEFORE `renderer_thread.deinit()`
        /// destroys shared resources, in particular the wakeup mach port
        /// that the iOS CADisplayLink callback notifies via a raw pointer.
        ///
        /// On iOS/visionOS this synchronously invalidates the CADisplayLink
        /// so no more ticks can fire, closing the use-after-free race window
        /// where a queued main-thread tick would call `notify()` on a port
        /// the renderer thread has already destroyed (recycled by libdispatch
        /// → `EXC_GUARD INVALID_OPTIONS`). On other platforms it's a no-op.
        /// Catalyst uses the same CADisplayLink (Zig 0.16 split `.maccatalyst`
        /// out of `.ios`), so it needs the same guard.
        pub fn preThreadDeinit(self: *Self) void {
            if (comptime !ios_family) return;
            const display_link = self.display_link orelse return;
            display_link.invalidateSync();
        }

        pub fn deinit(self: *Self) void {
            // This only deinitializes and frees CPU-side state
            // and does not free GPU resources like the swap chain and
            // shaders. Those are freed with `releaseGpuResources`.

            if (self.overlay) |*overlay| overlay.deinit(self.alloc);
            self.terminal_state.deinit(self.alloc);
            if (self.search_selected_match) |*m| m.arena.deinit();
            if (self.search_matches) |*m| m.arena.deinit();
            if (self.redact) |*r| r.deinit();
            self.alloc.free(self.row_prints);

            self.latest_frame.deinit(global.io());

            // Stop and release the display link. Surfaces are destroyed
            // on the main thread, where `close` stops the link before
            // returning. After this the display link callback is never
            // invoked again, so `renderer.Thread` can free the `draw_now`
            // handle the callback points at.
            //
            // ROOTSHELL: the iOS-family link was already invalidated in
            // preThreadDeinit; its release invalidates again and frees it.
            if (DisplayLink != void) {
                if (self.display_link) |display_link| {
                    if (comptime ios_family) {
                        display_link.stop() catch {};
                        display_link.release();
                    } else {
                        display_link.close();
                    }
                    self.display_link = null;
                }
            }

            self.cells.deinit(self.alloc);

            self.font_shaper.deinit();
            self.font_shaper_cache.deinit(self.alloc);

            self.config.deinit();
            self.api.deinit();

            self.* = undefined;
        }

        fn initShaders(self: *Self) !void {
            const fetch = @hasDecl(GraphicsAPI, "supportsCursorFetch") and self.api.supportsCursorFetch();
            self.loadShaders(fetch) catch |err| {
                if (!fetch) return err;
                log.warn("cursor framebuffer fetch unavailable, retrying with texture err={}", .{err});
                try self.loadShaders(false);
            };
        }

        fn loadShaders(self: *Self, allow_fetch: bool) !void {
            var arena = ArenaAllocator.init(self.alloc);
            defer arena.deinit();
            const arena_alloc = arena.allocator();

            // Load our custom shaders with metadata
            const loaded_shaders: []const shadertoy.LoadedShader = shadertoy.loadFromFilesWithMetadata(
                arena_alloc,
                self.config.custom_shaders,
                GraphicsAPI.custom_shader_target,
                allow_fetch,
            ) catch |err| err: {
                if (allow_fetch) return err;
                log.warn("error loading custom shaders err={}", .{err});
                break :err &.{};
            };

            // Extract just the shader sources for pipeline initialization
            var shader_sources = try arena_alloc.alloc([:0]const u8, loaded_shaders.len);
            for (loaded_shaders, 0..) |shader, i| {
                shader_sources[i] = shader.source;
            }

            var shaders = try self.api.initShaders(
                self.alloc,
                shader_sources,
            );
            errdefer shaders.deinit(self.alloc);

            const active = try activeShaders(loaded_shaders, shaders.post_pipelines.len);
            const has_custom_shaders = active.len > 0;
            const single = if (active.len == 1) active[0].metadata else null;

            // Compute aggregate animation properties from shader metadata
            var max_duration: ?f32 = null;
            var has_continuous = false;

            var has_cursor_shader = false;
            for (active) |shader| {
                if (shader.metadata.cursor_effect != .none) has_cursor_shader = true;
                if (shader.metadata.is_continuous) {
                    has_continuous = true;
                }
                if (shader.metadata.cursor_animation_duration) |dur| {
                    if (max_duration) |existing| {
                        max_duration = @max(existing, dur);
                    } else {
                        max_duration = dur;
                    }
                }
            }

            self.shaders = shaders;
            self.cursor_local = if (single) |meta| meta.cursor_local else null;
            self.has_custom_shaders = has_custom_shaders;
            self.has_cursor_shader = has_cursor_shader;
            self.cursor_effect = if (single) |meta| meta.cursor_effect else .none;
            self.cursor_animation_duration = max_duration;
            self.has_continuous_shader = has_continuous;
            self.cursor_animation_active = false;
            self.resetCursorTrail();

            // Log animation configuration
            if (has_custom_shaders) {
                log.info("custom shaders loaded: continuous={} max_duration={?}", .{
                    has_continuous,
                    max_duration,
                });
            }
        }

        /// Callback called by renderer.Thread when it begins.
        pub fn threadEnter(self: *Self, surface: *apprt.Surface) !void {
            // If our API has to do things on thread enter, let it.
            if (@hasDecl(GraphicsAPI, "threadEnter")) {
                try self.api.threadEnter(surface);
            }
        }

        /// Callback called by renderer.Thread when it exits. Called on the
        /// render thread. Releases all GPU resources before the API tears down
        /// its context, since after this the GL context will be gone.
        pub fn threadExit(self: *Self) void {
            {
                self.draw_mutex.lockUncancelable(global.io());
                defer self.draw_mutex.unlock(global.io());

                // Release swap chain and shaders. Shaders are only freed
                // while unrealized and not every apprt unrealizes before
                // destroying a surface (macOS never does), so mark it
                // unrealized. This also stops any later draw.
                self.display_realized = false;
                self.releaseGpuResources();

                // We don't release images in `releaseGpuResources`
                // since it can be called whenever the terminal is
                // occluded or unrealized, and we don't want to
                // reupload images every time that happens.
                self.images.deinit(self.alloc);
                self.images = .empty;

                if (self.bg_image) |img| {
                    img.deinit(self.alloc);
                    self.bg_image = null;
                }
            }

            // If our API has to do things on thread exit, let it.
            if (@hasDecl(GraphicsAPI, "threadExit")) {
                self.api.threadExit();
            }
        }

        /// Called by renderer.Thread when it starts the main loop.
        pub fn loopEnter(self: *Self, thr: *renderer.Thread) !void {
            // If our API has to do things on loop enter, let it.
            if (@hasDecl(GraphicsAPI, "loopEnter")) {
                self.api.loopEnter();
            }

            // If we don't support a display link we have no work to do.
            if (comptime DisplayLink == void) return;

            self.syncDisplayLink(null, &thr.draw_now);
        }

        /// Called by renderer.Thread when it exits the main loop.
        pub fn loopExit(self: *Self) void {
            // If our API has to do things on loop exit, let it.
            if (@hasDecl(GraphicsAPI, "loopExit")) {
                self.api.loopExit();
            }

            // If we don't support a display link we have no work to do.
            if (comptime DisplayLink == void) return;

            // Ask the display link to stop. The stop itself happens on
            // the main thread shortly after. `deinit` later stops the
            // link for certain before anything the display link callback
            // references is freed.
            const display_link = self.display_link orelse return;
            if (comptime ios_family) {
                display_link.stop() catch {};
            } else {
                display_link.setRunning(false);
            }
        }

        /// This is called by the GTK apprt after the surface is
        /// reinitialized (e.g. after the widget is re-realized following
        /// a display change or reparenting).
        pub fn displayRealized(self: *Self) !void {
            // If our API has to do things on realize, let it.
            if (@hasDecl(GraphicsAPI, "displayRealized")) {
                self.api.displayRealized();
            }

            // Lock the draw mutex so that we can safely update state.
            self.draw_mutex.lockUncancelable(global.io());
            defer self.draw_mutex.unlock(global.io());

            // Mark the display as realized. The render thread will lazily
            // rebuild the swap chain and shaders on the next `drawFrame`,
            // which is the right place for GL resource creation (it
            // guarantees a current context on the render thread).
            self.display_realized = true;
            self.reinitialize_shaders = true;
            self.target_config_modified = 1;
        }

        /// This is called when the surface is being unrealized.
        /// This can happen because the surface is being closed but
        /// also when moving the window between displays or splitting.
        ///
        /// This runs on the main thread and only updates CPU-side state
        /// here; resource cleanup happens on the render thread via
        /// `releaseGpuResources`.
        pub fn displayUnrealized(self: *Self) void {
            // Lock the draw mutex so that we can safely update state.
            self.draw_mutex.lockUncancelable(global.io());
            defer self.draw_mutex.unlock(global.io());

            // Clearing `display_realized` ensures drawFrame doesn't attempt
            // to rebuild the swap chain or make any graphics API calls.
            // The actual GPU resource release is done by the render thread.
            self.display_realized = false;
        }

        /// A thread-safe, single-slot "latest wins" queue. The render thread
        /// calls `push` with the latest frame; the apprt calls `take` in its
        /// snapshot handler to grab the most recent frame. Old frames are
        /// dropped and released. For a terminal this is correct — we never
        /// want to queue up frames behind a slow compositor.
        const LatestFrame = struct {
            const Self = @This();
            mutex: std.Io.Mutex = .init,
            latest: ?ExportedFrame = null,

            pub fn push(self: *LatestFrame, io: std.Io, value: ExportedFrame) void {
                if (comptime ExportedFrame == void) return;

                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                if (self.latest) |*old| old.deinit();
                self.latest = value;
            }

            pub fn take(self: *LatestFrame, io: std.Io) ?ExportedFrame {
                if (comptime ExportedFrame == void) return null;

                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                const result = self.latest orelse return null;
                self.latest = null;
                return result;
            }

            pub fn deinit(self: *LatestFrame, io: std.Io) void {
                if (comptime ExportedFrame == void) return;

                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                if (self.latest) |*v| v.deinit();
                self.latest = null;
            }
        };

        /// Push the latest completed frame, replacing if one previously
        /// existed. Called on the render thread.
        ///
        /// Has no effect for renderers that do not export frames
        /// (i.e. `ExportedFrame == void`).
        pub fn pushFrame(self: *Self, frame: ExportedFrame) void {
            return self.latest_frame.push(global.io(), frame);
        }

        /// Take the latest completed frame for the apprt to composite.
        /// Returns null if no frame is available. The caller takes
        /// ownership of the returned frame. Called on the main thread.
        ///
        /// Has no effect for renderers that do not export frames
        /// (i.e. `ExportedFrame == void`).
        pub fn takeFrame(self: *Self) ?ExportedFrame {
            return self.latest_frame.take(global.io());
        }

        /// The display link output callback. CoreVideo invokes this on
        /// its own thread once per display refresh while the link is
        /// running. All it does is wake the render thread, which then
        /// draws a frame.
        fn displayLinkCallback(
            _: if (ios_family) *IOSDisplayLink else *macos.video.DisplayLink,
            ud: ?*xev.Async,
        ) void {
            const draw_now = ud orelse return;
            draw_now.notify() catch |err| {
                log.err("error notifying draw_now err={}", .{err});
            };
        }

        /// Mark the full screen as dirty so that we redraw everything.
        pub inline fn markDirty(self: *Self) void {
            self.terminal_state.dirty = .full;
        }

        /// Called when the window moves to a different display, with
        /// the CGDirectDisplayID of the new one. The display link is
        /// bound to that display so that it follows its refresh rate.
        /// This is only relevant on macOS: on iOS, CADisplayLink
        /// auto-tracks the display.
        ///
        /// Must be called on the render thread.
        pub fn setMacOSDisplayID(
            self: *Self,
            id: u32,
            draw_now: *xev.Async,
        ) !void {
            if (comptime builtin.target.os.tag != .macos) return;
            if (comptime DisplayLink == void) return;
            self.syncDisplayLink(id, draw_now);
        }

        /// The cadence of continuous (draw-only) animation wakes,
        /// i.e. 120fps, and the floor for any animation wake delay.
        pub const draw_interval_ms: u64 = 8;

        /// A point in the future when the renderer needs to be driven
        /// again to keep animating, and what kind of drive it needs.
        pub const AnimationWake = struct {
            /// Delay in milliseconds until the wake is due.
            delay_ms: u64,
            kind: Kind,

            pub const Kind = enum {
                /// A redraw alone suffices, no updateFrame. Much cheaper
                /// than `update`.
                draw,

                /// Check display-link liveness without driving an extra frame
                /// while vsync is healthy.
                watchdog,

                /// Frame data must be updated first: updateFrame, then draw.
                update,
            };
        };

        /// Whether custom shaders need a freshly rendered frame right now.
        /// This is intentionally independent of animationWake: on Apple a
        /// healthy display link supplies the cadence, while drawFrame still
        /// needs to know that each display-link tick must run the shaders.
        fn shaderAnimationActive(self: *const Self) bool {
            return customShaderAnimationActive(
                self.has_custom_shaders,
                self.has_continuous_shader,
                self.cursor_animation_active,
                self.config.custom_shader_animation,
                self.focused,
            );
        }

        /// The soonest animation wake this renderer needs, if any. Custom
        /// shaders use the 8ms draw-only timer only when a healthy display
        /// link is unavailable. A low-frequency watchdog remains armed for
        /// iOS-family display links so a later wedge can be detected without
        /// unrelated terminal activity. Kitty graphics keeps its independent
        /// update wake.
        ///
        /// Must be called on the render thread.
        pub fn animationWake(self: *const Self) ?AnimationWake {
            // A display link already supplies shader cadence. Avoid a second
            // frame-driving wake stream while it is healthy, but retain a
            // cheap liveness watchdog on CADisplayLink platforms. The
            // watchdog callback performs no draw unless the link is stale.
            const shader_wake: ?AnimationWake = shader: {
                const needs_vsync_watchdog = comptime builtin.target.os.tag == .ios or
                    builtin.target.os.tag == .maccatalyst or
                    builtin.target.os.tag == .visionos;
                break :shader switch (customShaderWakeMode(
                    self.shaderAnimationActive(),
                    self.vsyncTicking(),
                    needs_vsync_watchdog,
                )) {
                    .none => null,
                    .draw => .{ .delay_ms = draw_interval_ms, .kind = .draw },
                    .watchdog => .{
                        .delay_ms = shader_watchdog_interval_ms,
                        .kind = .watchdog,
                    },
                };
            };

            // Kitty animations tick during updateFrame; between
            // updates the deadline is absolute on the animation
            // clock, so a stream of draw wakes recomputing this
            // cannot starve it into the future.
            const kitty_frame_delay: ?u64 = kitty: {
                const next = self.kitty_animation_next_ms orelse break :kitty null;
                const base = self.kitty_animation_clock orelse break :kitty null;
                const now: std.Io.Timestamp = .now(global.io(), .awake);
                const now_ms: u64 = @intCast(@divTrunc(
                    base.durationTo(now).nanoseconds,
                    std.time.ns_per_ms,
                ));
                // Never wake faster than the draw interval; an
                // overdue frame is picked up on the next wake.
                break :kitty @max(next -| now_ms, draw_interval_ms);
            };

            // ROOTSHELL-PREDICT (id=generic-prediction-wake): typing
            // prediction judges pending input on a deadline, which needs
            // a frame update even when no output arrives.
            const predict_delay: ?u64 = predict: {
                const next = self.prediction_next_ns orelse break :predict null;
                const now: std.Io.Timestamp = .now(global.io(), .awake);
                const now_ns: u64 = @intCast(@max(0, now.nanoseconds));
                const delay_ns = next -| now_ns;
                break :predict @max(
                    (delay_ns + std.time.ns_per_ms - 1) / std.time.ns_per_ms,
                    1,
                );
            };
            const kitty_delay: ?u64 = if (kitty_frame_delay) |k|
                (if (predict_delay) |p| @min(k, p) else k)
            else
                predict_delay;

            // An update wake includes a draw, so it wins ties.
            if (kitty_delay) |k| {
                if (shader_wake == null or k <= shader_wake.?.delay_ms) {
                    return .{ .delay_ms = k, .kind = .update };
                }
            }

            if (shader_wake) |wake| return wake;

            return null;
        }

        /// Returns true if the display link is running, meaning frames
        /// are paced by display refresh. In that case the render thread
        /// must only draw when the display link wakes it through
        /// `draw_now`, and not on its own.
        ///
        /// This reflects the link's actual state. Right after
        /// `syncDisplayLink` asks the link to start, this is still false
        /// until the main thread starts it, and the render thread draws
        /// immediately in the meantime.
        pub fn hasVsync(self: *const Self) bool {
            if (comptime DisplayLink == void) return false;
            const display_link = self.display_link orelse return false;
            return display_link.isRunning();
        }

        /// iOS/visionOS wedge self-heal threshold: a CADisplayLink that reports
        /// `running` but hasn't delivered a tick in this long is treated as
        /// dead. Generous vs the 8–16ms healthy cadence so brief hitches (or a
        /// busy main thread mid tab-switch) don't trip it.
        const vsync_stale_ms: i64 = 100;

        /// A healthy CADisplayLink owns frame cadence, but the render thread
        /// must still wake occasionally to notice if it stops ticking. This is
        /// deliberately much slower than frame cadence; finite cursor effects
        /// usually incur only one or two watchdog checks.
        pub const shader_watchdog_interval_ms: u64 = 250;

        /// True if vsync is not just "running" but actually delivering ticks.
        /// On macOS (CVDisplayLink) there is no CADisplayLink wedge, so this is
        /// equivalent to hasVsync(); on iOS/visionOS it additionally requires a
        /// recent tick, letting the render thread detect and stop trusting a
        /// wedged link (which would otherwise freeze the surface forever).
        pub fn vsyncTicking(self: *const Self) bool {
            if (comptime DisplayLink == void) return false;
            const display_link = self.display_link orelse return false;
            return switch (builtin.target.os.tag) {
                .ios, .maccatalyst, .visionos => display_link.isTicking(vsync_stale_ms),
                else => display_link.isRunning(),
            };
        }

        /// ROOTSHELL-COALESCE: true while display link ticks will keep
        /// coming: the link is ticking and nothing has asked it to stop.
        pub fn vsyncPacing(self: *const Self) bool {
            if (comptime DisplayLink == void) return false;
            const display_link = self.display_link orelse return false;
            if (comptime ios_family) {
                return display_link.desiredRunning() and
                    display_link.isTicking(vsync_stale_ms);
            }
            return display_link.isRunning();
        }

        /// Force a wedged display link to resume ticking. iOS/visionOS only
        /// (the wedge is a CADisplayLink phenomenon); no-op elsewhere. The link
        /// rate-limits the actual re-kick internally.
        pub fn requestVsyncKick(self: *Self) void {
            if (comptime DisplayLink == void) return;
            if (comptime builtin.target.os.tag != .ios and builtin.target.os.tag != .maccatalyst and builtin.target.os.tag != .visionos) return;
            const display_link = self.display_link orelse return;
            display_link.requestKick();
        }

        /// Set the preferred frame-rate range on the display link.
        /// iOS/visionOS only (CADisplayLink); no-op on macOS, whose
        /// CVDisplayLink always follows the display. Values arrive
        /// pre-normalized from the apprt.
        pub fn setFrameRateRange(self: *Self, range: renderer.Message.FrameRateRange) void {
            if (comptime DisplayLink == void) return;
            if (comptime builtin.target.os.tag != .ios and builtin.target.os.tag != .maccatalyst and builtin.target.os.tag != .visionos) return;
            const display_link = self.display_link orelse return;
            display_link.setFrameRateRange(range.min, range.max, range.preferred);
        }

        /// ROOTSHELL: a surface in use this long, while another has been
        /// freed, is held by something other than the display.
        const surface_held_ms: i64 = 100;

        /// ROOTSHELL: scroll mode lasts this long after the latest scroll input.
        const scroll_mode_ms: i64 = 150;

        /// ROOTSHELL: the app moved the viewport (smooth scroll, rubber band).
        pub fn noteScrollInput(self: *Self) void {
            const now: std.Io.Timestamp = .now(global.io(), .awake);
            self.scroll_input_ns.store(@intCast(now.nanoseconds), .monotonic);
        }

        /// ROOTSHELL-COALESCE: how long after input its echo is drawn the
        /// moment it arrives. Covers a slow round trip to a remote host.
        const input_active_ms: i64 = 300;

        /// ROOTSHELL-COALESCE: the user typed, clicked or pasted. Any thread.
        pub fn noteUserInput(self: *Self) void {
            const now: std.Io.Timestamp = .now(global.io(), .awake);
            self.user_input_ns.store(@intCast(now.nanoseconds), .monotonic);
        }

        /// ROOTSHELL-COALESCE: true while output is likely an echo of input.
        pub fn inputActive(self: *const Self) bool {
            const last = self.user_input_ns.load(.monotonic);
            if (last == 0) return false;
            const now: std.Io.Timestamp = .now(global.io(), .awake);
            const elapsed: i64 = @as(i64, @intCast(now.nanoseconds)) - last;
            return elapsed < input_active_ms * std.time.ns_per_ms;
        }

        /// ROOTSHELL: true while the app's scroll view drives the viewport.
        /// Each scroll update then draws directly and the iOS-family link stays
        /// parked: a running link drops UIKit's deceleration to 60 Hz and below,
        /// which reads as a stuttering coast.
        pub fn scrollActive(self: *const Self) bool {
            if (comptime builtin.target.os.tag != .ios and builtin.target.os.tag != .maccatalyst and builtin.target.os.tag != .visionos) return false;
            const last = self.scroll_input_ns.load(.monotonic);
            if (last == 0) return false;
            const now: std.Io.Timestamp = .now(global.io(), .awake);
            const elapsed: i64 = @as(i64, @intCast(now.nanoseconds)) - last;
            return elapsed < scroll_mode_ms * std.time.ns_per_ms;
        }

        /// ROOTSHELL-COALESCE: a scroll step this recent means another is
        /// about to follow. Much shorter than scroll mode, whose grace period
        /// outlasts the scrolling.
        const scroll_step_ms: i64 = 20;

        /// ROOTSHELL-COALESCE: true while scroll steps arrive at frame rate.
        pub fn scrollStepping(self: *const Self) bool {
            const last = self.scroll_input_ns.load(.monotonic);
            if (last == 0) return false;
            const now: std.Io.Timestamp = .now(global.io(), .awake);
            const elapsed: i64 = @as(i64, @intCast(now.nanoseconds)) - last;
            return elapsed < scroll_step_ms * std.time.ns_per_ms;
        }

        /// No render-thread damage for this long pauses the display link.
        /// Kept below the 600ms cursor-blink interval so an idle prompt with
        /// a blinking cursor fully parks the link — each blink toggle becomes
        /// a single direct draw instead of sustaining a 60-120Hz tick stream.
        const link_idle_pause_ms: u64 = 500;

        /// Two damage frames within this window restart a paused link:
        /// sustained output/scrolling is smoother on vsync pacing, while
        /// isolated damage (keystrokes at typing speed, blink toggles) stays
        /// on cheap direct draws.
        const link_restart_burst_ms: u64 = 100;

        /// ROOTSHELL-DAMAGE: frames that change only a few rows (a spinner,
        /// a clock, an echo) are cheap to draw directly, and a running link
        /// holds the display at a high refresh rate between them. They
        /// start the link only once this many arrive within this window,
        /// which is about 40 a second.
        const link_fast_frames = 8;
        const link_fast_window_ms: i64 = 200;

        /// ROOTSHELL-DAMAGE: at most this share of the grid's rows counts
        /// as a few rows.
        const link_small_damage_divisor = 4;

        /// Display-link idle-pause bookkeeping, called from every
        /// render-thread drawFrame on iOS/visionOS (caller holds draw_mutex).
        /// Damage frames stamp activity and may restart a paused link;
        /// damage-free re-presents (only reachable from link ticks) pause a
        /// link that has gone idle past the threshold.
        ///
        /// Safety: rendering never DEPENDS on the restart firing — while the
        /// link is paused, hasVsync() is false and every renderer wakeup
        /// falls through to a direct draw (Thread.drawFrame), so a missed
        /// restart costs pacing, not frames. The wedge self-heal cannot
        /// fight the pause: requestVsyncKick is only reached when hasVsync()
        /// is true, and requestKick itself refuses while desired_running is
        /// false. setVisible(true) still starts the link unconditionally,
        /// which also resets any idle pause.
        fn reconcileLinkIdleLocked(
            self: *Self,
            any_damage: bool,
            small_damage: bool,
            shader_animation_active: bool,
            scrolling: bool,
        ) void {
            const display_link = self.display_link orelse return;
            const now: std.Io.Timestamp = .now(global.io(), .awake);

            // ROOTSHELL-DAMAGE: small damage counts toward the link only
            // when it keeps coming fast. Otherwise it is drawn directly and
            // the link idles out below as if nothing had happened.
            const damaged = damaged: {
                if (!any_damage) break :damaged false;
                const now_ns: i64 = @intCast(now.nanoseconds);
                const oldest = self.damage_times[self.damage_times_next];
                self.damage_times[self.damage_times_next] = now_ns;
                self.damage_times_next = (self.damage_times_next + 1) % link_fast_frames;
                if (!small_damage or perfpkg.flags().legacy_link) break :damaged true;
                break :damaged oldest != 0 and
                    now_ns - oldest <= link_fast_window_ms * std.time.ns_per_ms;
            };

            // Cursor effects are short, high-fidelity bursts. Start the link
            // immediately for them (rather than waiting for a second damage
            // frame), and park it on the first tick after the final frame.
            // Continuous shaders also use this path but remain active until
            // their focus/configuration policy changes.
            if (shader_animation_active) {
                self.link_shader_animation_active = true;
                self.last_damage = now;
                if (!display_link.desiredRunning())
                    display_link.start() catch {};
                return;
            }

            if (self.link_shader_animation_active) {
                self.link_shader_animation_active = false;
                if (display_link.desiredRunning())
                    display_link.stop() catch {};
                return;
            }

            // Scroll mode keeps the link parked; idle rules resume after it.
            if (scrolling) {
                if (damaged) self.last_damage = now;
                if (display_link.desiredRunning())
                    display_link.stop() catch {};
                return;
            }

            if (damaged) {
                defer self.last_damage = now;
                if (display_link.desiredRunning()) return;
                const last = self.last_damage orelse return;
                if (@divFloor(last.durationTo(now).nanoseconds, std.time.ns_per_ms) <= link_restart_burst_ms)
                    display_link.start() catch {};
                return;
            }

            if (!display_link.desiredRunning()) return;
            const last = self.last_damage orelse {
                // No damage observed through this path yet (fresh link):
                // start the idle countdown from the first idle tick.
                self.last_damage = now;
                return;
            };
            if (@divFloor(last.durationTo(now).nanoseconds, std.time.ns_per_ms) > link_idle_pause_ms)
                display_link.stop() catch {};
        }

        /// Diagnostics: is the display link's `running` flag set?
        pub fn displayLinkRunning(self: *const Self) bool {
            if (comptime DisplayLink == void) return false;
            const display_link = self.display_link orelse return false;
            return display_link.isRunning();
        }

        /// Diagnostics: ms since the last display-link tick, or -1 if
        /// unavailable. iOS/visionOS only (macOS CVDisplayLink doesn't track
        /// per-tick time); returns -1 elsewhere.
        pub fn displayLinkLastTickAgeMs(self: *const Self) i64 {
            if (comptime DisplayLink == void) return -1;
            const display_link = self.display_link orelse return -1;
            return switch (builtin.target.os.tag) {
                .ios, .maccatalyst, .visionos => display_link.lastTickAgeMs(),
                else => -1,
            };
        }

        /// ROOTSHELL-PERF: counters for the render bench. Any thread.
        pub fn perfSnapshot(self: *const Self) perfpkg.Snapshot {
            var result = self.perf.snapshot();
            if (comptime ios_family) {
                if (self.display_link) |display_link| {
                    result.link_ticks = display_link.tick_count.load(.monotonic);
                    result.link_starts = display_link.start_count.load(.monotonic);
                }
            }
            return result;
        }

        /// Callback when the focus changes for the terminal this is rendering.
        ///
        /// Must be called on the render thread.
        pub fn setFocus(self: *Self, focus: bool) !void {
            assert(self.focused != focus);

            self.focused = focus;

            // Flag that we need to update our custom shaders
            self.custom_shader_focused_changed = true;

            // macOS (CVDisplayLink): the link runs only while focused, to move
            // to change-driven updates when unfocused. iOS/visionOS deliberately
            // do NOT gate the link on focus — visibility owns it (see setVisible)
            // — because iOS focus delivery is gated/droppable and a focus change
            // must never strand a still-visible surface with a stopped link (the
            // permanent render-freeze). So this is macOS-only.
            if (comptime builtin.target.os.tag != .ios and
                builtin.target.os.tag != .maccatalyst and
                builtin.target.os.tag != .visionos)
            {
                self.syncDisplayLink(null, null);
            }
        }

        /// Called when the apprt reports a change in how well
        /// frames can be presented.
        pub fn setPresentationHealth(self: *Self, health: Health) void {
            self.presentation_health.store(health, .seq_cst);

            // ROOTSHELL-DAMAGE: the apprt could not show a frame, or can
            // again. Either way the next one must be drawn and handed over.
            self.invalidateDamage();
        }

        /// Returns how well frames can be presented.
        pub fn presentationHealth(self: *Self) Health {
            return self.presentation_health.load(.seq_cst);
        }

        /// Callback when the window is visible or occluded.
        ///
        /// Must be called on the render thread.
        pub fn setVisible(self: *Self, visible: bool) void {
            // drawFrame reads this from app-thread callers under draw_mutex.
            {
                self.draw_mutex.lockUncancelable(global.io());
                defer self.draw_mutex.unlock(global.io());
                self.visible = visible;
            }

            // ROOTSHELL-DAMAGE: the app asserts visibility to recover a
            // surface, so the frame that follows must really present.
            if (visible) self.invalidateDamage();
            // iOS/visionOS: occlusion is the reliable, non-droppable signal;
            // focus delivery is gated and droppable. A visible surface keeps its
            // link running REGARDLESS of focus — else a dropped/raced focus(true)
            // leaves it stopped-while-visible, the permanent freeze. Only one tab
            // is normally on-screen so an unfocused-but-visible link is cheap, and
            // split panes render smoothly. macOS uses upstream's rule in
            // syncDisplayLink.
            if (comptime builtin.target.os.tag == .ios or
                builtin.target.os.tag == .maccatalyst or
                builtin.target.os.tag == .visionos)
            link: {
                const display_link = self.display_link orelse break :link;
                if (visible) {
                    display_link.start() catch {};
                } else {
                    display_link.stop() catch {};
                }
            } else {
                self.syncDisplayLink(null, null);
            }

            // When we're hidden, release our GPU resources.
            if (!visible) {
                self.draw_mutex.lockUncancelable(global.io());
                defer self.draw_mutex.unlock(global.io());
                self.releaseGpuResources();
            }
        }

        /// Release the GPU resources we hold while the surface is not
        /// visible. Today this is the swap chain (render targets, font
        /// atlas texture copies, cell buffers, custom shader textures),
        /// which makes up nearly all of a surface's GPU memory usage.
        /// The swap chain is rebuilt on the next `drawFrame`.
        ///
        /// Note that images are NOT released here since we don't want
        /// to reupload images every time the terminal is brought back
        /// from being occluded or unrealized.
        ///
        /// Caller must lock the draw mutex before calling this function.
        /// Resources that are already released are skipped.
        pub fn releaseGpuResources(self: *Self) void {
            if (self.swap_chain) |*sc| {
                // Waits for any in-flight frames to complete, then
                // frees all GPU resources.
                sc.deinit();
                self.swap_chain = null;
            }
            if (self.verify_state) |*v| {
                v.deinit();
                self.verify_state = null;
            }

            // Release the shaders as well if we're unrealized.
            if (!self.display_realized) {
                self.shaders.deinit(self.alloc);
            }
        }

        /// Create the display link if needed, then ask it to match the
        /// current surface state: bound to `display_id` if one is given,
        /// and running only while the surface is visible and has
        /// something to draw (rebuilt cells or a running animation).
        ///
        /// `draw_now` is required the first time this is called, since
        /// creating the link needs the handle its callback will notify.
        /// Later calls can pass null.
        ///
        /// Must be called on the render thread. This never blocks. The
        /// display link applies the requested state on the main thread
        /// shortly after, because starting and stopping a CVDisplayLink
        /// anywhere else can deadlock against CoreVideo's own display
        /// reconfiguration handling. See `renderer/DisplayLink.zig`
        /// for the full explanation.
        fn syncDisplayLink(
            self: *Self,
            display_id: ?u32,
            draw_now: ?*xev.Async,
        ) void {
            if (comptime DisplayLink == void) return;

            // ROOTSHELL: the iOS-family CADisplayLink is created eagerly in
            // init (it needs no draw_now to exist) and is owned by setVisible
            // and reconcileLinkIdleLocked, so none of the macOS rules below
            // apply to it.
            if (comptime ios_family) {
                const display_link = self.display_link orelse return;

                // Wire the renderer wake callback before start() queues ticks
                // on the main run loop, while the renderer thread's async is
                // stable.
                const callback = draw_now orelse return;
                display_link.setOutputCallback(
                    xev.Async,
                    &displayLinkCallback,
                    callback,
                ) catch |err| {
                    log.warn("error configuring display link err={}", .{err});
                    return;
                };

                // Upstream's rule reads isRunning(), which lags the async
                // main-queue start/stop here: a start is skipped while a stop
                // is queued, stranding the frame. Only loopEnter (draw_now
                // set) syncs, with the fork's visible && focused rule.
                if (self.visible and self.focused) {
                    display_link.start() catch {};
                } else {
                    display_link.stop() catch {};
                }
                return;
            }

            const display_link = self.display_link orelse display_link: {
                if (!self.config.vsync) return;
                const callback = draw_now orelse return;
                const result = DisplayLink.create(
                    self.alloc,
                    xev.Async,
                    &displayLinkCallback,
                    callback,
                ) catch |err| {
                    // A locked macOS session can temporarily have no active
                    // displays. Rendering continues without vsync and the
                    // next call to this function tries again.
                    log.warn("error creating display link; using fallback rendering err={}", .{err});
                    return;
                };

                self.display_link = result;
                log.info("created display link", .{});
                break :display_link result;
            };

            if (display_id) |id| display_link.setDisplay(id);

            const should_run =
                // Non-visible windows never vsync
                self.visible and
                // Only vsync if we have cell or image changes or animation
                (self.cells_rebuilt or
                    self.images_rebuilt or
                    self.animationWake() != null);

            display_link.setRunning(should_run);
        }

        /// Set the new font grid.
        ///
        /// Must be called on the render thread.
        pub fn setFontGrid(self: *Self, grid: *font.SharedGrid) void {
            self.draw_mutex.lockUncancelable(global.io());
            defer self.draw_mutex.unlock(global.io());

            // Update our grid
            self.font_grid = grid;

            // Update all our textures so that they sync on the next frame.
            // We can modify this without a lock because the GPU does not
            // touch this data. A released swap chain is rebuilt with
            // fresh frames that sync all textures on first use.
            if (self.swap_chain) |*sc| for (&sc.frames) |*frame| {
                frame.grayscale_modified = 0;
                frame.color_modified = 0;
            };
            if (self.verify_state) |*frame| {
                frame.grayscale_modified = 0;
                frame.color_modified = 0;
            }

            // Get our metrics from the grid. This doesn't require a lock because
            // the metrics are never recalculated.
            const metrics = grid.metrics;
            self.grid_metrics = metrics;

            // Reset our shaper cache. If our font changed (not just the size) then
            // the data in the shaper cache may be invalid and cannot be used, so we
            // always clear the cache just in case.
            const font_shaper_cache = font.ShaperCache.init();
            self.font_shaper_cache.deinit(self.alloc);
            self.font_shaper_cache = font_shaper_cache;

            // Update cell size.
            self.size.cell = .{
                .width = metrics.cell_width,
                .height = metrics.cell_height,
            };

            // Update relevant uniforms
            self.updateFontGridUniforms();

            // Force a full rebuild, because cached rows may still reference
            // an outdated atlas from the old grid and this can cause garbage
            // to be rendered.
            self.markDirty();
        }

        /// Update uniforms that are based on the font grid.
        ///
        /// Caller must hold the draw mutex.
        fn updateFontGridUniforms(self: *Self) void {
            self.uniforms.cell_size = .{
                @floatFromInt(self.grid_metrics.cell_width),
                @floatFromInt(self.grid_metrics.cell_height),
            };
        }

        /// Update the frame data.
        pub fn updateFrame(
            self: *Self,
            state: *renderer.State,
            cursor_blink_visible: bool,
            cursor_blink_alpha: f64,
        ) Allocator.Error!void {
            // CoreText shaping accumulates objects for deferred release over
            // the course of a frame. Always flush those objects, including
            // when rebuilding the frame fails due to memory pressure.
            defer self.font_shaper.endFrame();

            // We fully deinit and reset the terminal state every so often
            // so that a particularly large terminal state doesn't cause
            // the renderer to hold on to retained memory.
            //
            // Frame count is ~12 minutes at 120Hz.
            const max_terminal_state_frame_count = 100_000;
            if (self.terminal_state_frame_count >= max_terminal_state_frame_count) {
                self.terminal_state.deinit(self.alloc);
                self.terminal_state = .empty;
                self.terminal_state_frame_count = 0;
            }
            self.terminal_state_frame_count += 1;

            // Create an arena for all our temporary allocations while rebuilding
            var arena = ArenaAllocator.init(self.alloc);
            defer arena.deinit();
            const arena_alloc = arena.allocator();

            // Data we extract out of the critical area.
            const Critical = struct {
                links: terminal.RenderState.CellSet,
                mouse: renderer.State.Mouse,
                preedit: ?renderer.State.Preedit,
                prediction: ?renderer.predict.Overlay,
                scrollbar: terminal.Scrollbar,
                overlay_features: []const Overlay.Feature,
                smooth_scroll_y_px: f64,
                rubber_band_y_px: f64,
            };

            // Update all our data as tightly as possible within the mutex.
            var critical: Critical = critical: {
                // NOTE: This code needs be updated to 0.16.0 before you
                // un-comment it ;)
                //
                // const start = try std.time.Instant.now();
                // const start_micro = std.time.microTimestamp();
                // defer {
                //     const end = std.time.Instant.now() catch unreachable;
                //     std.log.err("[updateFrame critical time] start={}\tduration={} us", .{ start_micro, end.since(start) / std.time.ns_per_us });
                // }

                state.lockDemand(global.io());
                defer state.unlockDemand(global.io());

                // If we're in a synchronized output state, we pause all rendering.
                if (state.terminal.modes.get(.synchronized_output)) {
                    log.debug("synchronized output started, skipping render", .{});
                    // ROOTSHELL-PREDICT (id=generic-prediction-sync): no
                    // deadline wakes while paused; the resuming update
                    // recomputes it.
                    self.prediction_next_ns = null;
                    return;
                }

                // If scroll-to-bottom on output is enabled, check if the final line
                // changed by comparing the bottom-right pin. If the node pointer or
                // y offset changed, new content was added to the screen.
                // Update this BEFORE we update our render state so we can
                // draw the new scrolled data immediately.
                if (self.config.scroll_to_bottom_on_output) scroll: {
                    const br = state.terminal.screens.active.pages.getBottomRight(.screen) orelse break :scroll;

                    // If the pin hasn't changed, then don't scroll.
                    if (self.last_bottom_node == @intFromPtr(br.node) and
                        self.last_bottom_y == br.y) break :scroll;

                    // Update tracked pin state for next frame
                    self.last_bottom_node = @intFromPtr(br.node);
                    self.last_bottom_y = br.y;

                    // Scroll
                    state.terminal.scrollViewport(.bottom);
                    state.smooth_scroll_y_px = 0;
                    state.smooth_scroll_active = false;
                }

                // ROOTSHELL-PREDICT (id=generic-prediction-frame): judge
                // typing predictions against the terminal and build this
                // frame's overlay. Rows the old or new overlay touch are
                // re-copied after beginUpdate below.
                const prediction: renderer.predict.Frame = prediction: {
                    const engine = state.prediction orelse {
                        self.prediction_next_ns = null;
                        break :prediction .{ .overlay = null, .refresh_rows = &.{}, .next_deadline_ns = null };
                    };
                    const now: std.Io.Timestamp = .now(global.io(), .awake);
                    const f = engine.frame(
                        arena_alloc,
                        state.terminal,
                        @intCast(@max(0, now.nanoseconds)),
                    );
                    self.prediction_next_ns = f.next_deadline_ns;
                    break :prediction f;
                };

                // Advance any running Kitty graphics animations to the
                // frame due now, and remember when the next frame is
                // due (as an absolute deadline, see animationWake) so
                // the renderer thread can schedule a wakeup for it.
                //
                // This runs before the render state update. Advancing
                // a frame gives the image a new generation, so the
                // update then reports placements with the new frame,
                // and the frame is uploaded and drawn right away.
                self.kitty_animation_next_ms = next: {
                    // Likely case: we have no kitty images, so do nothing.
                    const storage = &state.terminal.screens.active.kitty_images;
                    if (storage.images.count() == 0) break :next null;

                    const now: std.Io.Timestamp = .now(global.io(), .awake);
                    const base = self.kitty_animation_clock orelse base: {
                        self.kitty_animation_clock = now;
                        break :base now;
                    };
                    const now_ms: u64 = @intCast(@divTrunc(
                        base.durationTo(now).nanoseconds,
                        std.time.ns_per_ms,
                    ));
                    const delay = storage.animationTick(
                        global.io(),
                        now_ms,
                    ) orelse break :next null;
                    break :next now_ms + delay;
                };

                const smooth_scroll_y_px = @max(0, state.smooth_scroll_y_px);
                const smooth_scroll_active = state.smooth_scroll_active;
                const rubber_band_y_px = state.rubber_band_y_px;

                // Get our scrollbar out of the terminal. We synchronize
                // the scrollbar read with frame data updates because this
                // naturally limits the number of calls to this method (it
                // can be expensive) and also makes it so we don't need another
                // cross-thread mailbox message within the IO path.
                const scrollbar = state.terminal.screens.active.pages.scrollbar();

                // Update our terminal state. If a render-only smooth scroll
                // offset is active, include extra rows after the viewport.
                //
                // The physical viewport can be taller than the integer
                // terminal grid by almost one cell. When that bottom slack is
                // combined with a near-full smooth offset, the visible bottom
                // edge can expose part of the second row past the integer
                // viewport. Keep two rows so the bottom edge clips smoothly
                // instead of snapping at font-size-dependent thresholds.
                // Number of bottom overscan rows to render while scrolled off
                // the bottom. Two is enough for the sub-cell remainder and smooth
                // clipping on platforms with no reserved bottom strip. When a
                // bottom inset is set (the iOS safe-area strip) we must cover the
                // WHOLE blank region below the last grid row, not just the inset:
                // that region is base window padding + inset + the sub-cell
                // remainder, and the remainder changes with the surface height
                // (e.g. hiding the tab bar in fullscreen makes the surface taller
                // and shifts the remainder), so keying off the inset alone leaves
                // the bottom row clipping mid-cell. Measure the region directly
                // and add slack for the sub-cell smooth-scroll slide; extra rows
                // past the drawable just clip, so over-provisioning is harmless.
                const extra_rows: terminal.size.CellCountInt = rows: {
                    if (!smooth_scroll_active) break :rows 0;
                    const cell_h = self.size.cell.height;
                    if (state.bottom_inset_px == 0 or cell_h == 0) break :rows 2;
                    const grid_rows: u32 = self.size.grid().rows;
                    const used = self.size.padding.top + grid_rows * cell_h;
                    const bottom_region = self.size.screen.height -| used;
                    const need: u32 = (bottom_region + cell_h - 1) / cell_h + 2;
                    break :rows @intCast(@min(@max(need, 2), 255));
                };
                // ROOTSHELL: with a top inset (e.g. a display's rounded
                // corner) the grid starts below it, and the scrollback above
                // the viewport fills the whole region above the first row,
                // at rest and while scrolling.
                const above_rows: terminal.size.CellCountInt = rows: {
                    const cell_h = self.size.cell.height;
                    if (state.top_inset_px == 0 or cell_h == 0) break :rows 0;
                    const need: u32 = (self.size.padding.top + cell_h - 1) / cell_h;
                    break :rows @intCast(@min(need, 255));
                };
                // Begin the update of our terminal state. Work that
                // doesn't require terminal access (e.g. style
                // denormalization) is deferred to the endUpdate call
                // outside of this critical section, keeping our lock
                // hold time as short as possible.
                try self.terminal_state.beginUpdateExtraRows(
                    self.alloc,
                    state.terminal,
                    above_rows,
                    extra_rows,
                );

                // ROOTSHELL-PREDICT (id=generic-prediction-refresh): restore
                // rows the overlay changed from page memory. Overlay rows are
                // active coordinates, valid only while the viewport is at the
                // bottom; otherwise the viewport moved and was fully re-copied.
                if (prediction.refresh_rows.len > 0 and
                    state.terminal.screens.active.viewportIsBottom())
                {
                    const vp_start = self.terminal_state.viewportStart();
                    const dirties = self.terminal_state.row_data.items(.dirty);
                    for (prediction.refresh_rows) |y| {
                        const idx = vp_start + y;
                        if (idx >= dirties.len or dirties[idx]) continue;
                        try self.terminal_state.rebuildViewportRow(self.alloc, idx);
                    }
                }

                // ROOTSHELL-REDACT: refresh the non-dirty rows of any
                // partially-dirty soft-wrap chain from page memory so
                // the redaction scan below sees a consistent logical
                // line (a stale row could still hold masked content).
                // Must happen here: it needs the terminal lock (row
                // pins) and appends pending style runs consumed by the
                // endUpdate call after this critical section. Fails
                // closed internally (masks wholesale on error).
                if (self.redact) |*r| redactpkg.extendWrapDirty(
                    r,
                    &self.terminal_state,
                    self.alloc,
                );

                // If our terminal state is dirty at all we need to redo
                // the viewport search.
                if (self.terminal_state.dirty != .false) {
                    state.terminal.flags.search_viewport_dirty = true;
                }

                // Get our preedit state
                const preedit: ?renderer.State.Preedit = preedit: {
                    const p = state.preedit orelse break :preedit null;
                    break :preedit try p.clone(arena_alloc);
                };

                // Rebuild our Kitty image placements when the placements
                // or the images changed. The render state update above
                // has already positioned every placement, so this is
                // cheap. Most frames that only change text skip it.
                if (self.images.kittyRequiresUpdate(
                    state.terminal,
                    &self.terminal_state,
                )) {
                    // We need to grab the draw mutex since this updates
                    // our image state that drawFrame uses.
                    self.draw_mutex.lockUncancelable(global.io());
                    defer self.draw_mutex.unlock(global.io());
                    self.images.kittyUpdate(
                        self.alloc,
                        state.terminal,
                        &self.terminal_state,
                    );
                    self.images_rebuilt = true;
                }

                // Get our OSC8 links we're hovering if we have a mouse.
                // This requires terminal state because of URLs.
                const links: terminal.RenderState.CellSet = osc8: {
                    if (!self.config.links.link_osc8) break :osc8 .empty;
                    // If our mouse isn't hovering, we have no links.
                    const vp = state.mouse.point orelse break :osc8 .empty;

                    // If the right mods aren't pressed, then we can't match.
                    if (!state.mouse.mods.equal(inputpkg.ctrlOrSuper(.{})))
                        break :osc8 .empty;

                    break :osc8 self.terminal_state.linkCells(
                        arena_alloc,
                        vp,
                    ) catch |err| {
                        log.warn("error searching for OSC8 links err={}", .{err});
                        break :osc8 .empty;
                    };
                };

                const overlay_features: []const Overlay.Feature = overlay: {
                    const insp = state.inspector orelse break :overlay &.{};
                    const renderer_info = insp.rendererInfo();
                    break :overlay renderer_info.overlayFeatures(
                        arena_alloc,
                    ) catch &.{};
                };

                break :critical .{
                    .links = links,
                    .mouse = state.mouse,
                    .preedit = preedit,
                    .prediction = prediction.overlay,
                    .scrollbar = scrollbar,
                    .overlay_features = overlay_features,
                    .smooth_scroll_y_px = smooth_scroll_y_px,
                    .rubber_band_y_px = rubber_band_y_px,
                };
            };

            // Outside the critical area, complete the update we began
            // within it. This must be done before anything reads the
            // render state (e.g. rebuildCells).
            self.terminal_state.endUpdate();

            // ROOTSHELL-PREDICT (id=generic-prediction-apply): draw typing
            // predictions into the row copies. Before redaction so predicted
            // text is masked like real text.
            if (critical.prediction) |*p| p.apply(&self.terminal_state);

            // ROOTSHELL-REDACT: mask sensitive strings in the freshly
            // copied rows. This runs before the regex link pass below on
            // purpose: links must match the masked text so a redacted
            // email/URL is never highlighted as a link.
            if (self.redact) |*r| r.apply(&self.terminal_state, arena_alloc);

            // Outside the critical area we can update our links to contain
            // our regex results.
            self.config.links.renderCellMap(
                arena_alloc,
                &critical.links,
                &self.terminal_state,
                state.mouse.point,
                state.mouse.mods,
            ) catch |err| {
                log.warn("error searching for regex links err={}", .{err});
            };

            // Clear our highlight state and update.
            if (self.search_matches_dirty or self.terminal_state.dirty != .false) {
                self.search_matches_dirty = false;

                // Clear the prior highlights
                const row_data = self.terminal_state.row_data.slice();
                var any_dirty: bool = false;
                for (
                    row_data.items(.highlights),
                    row_data.items(.dirty),
                ) |*highlights, *dirty| {
                    if (highlights.items.len > 0) {
                        highlights.clearRetainingCapacity();
                        dirty.* = true;
                        any_dirty = true;
                    }
                }
                if (any_dirty and self.terminal_state.dirty == .false) {
                    self.terminal_state.dirty = .partial;
                }

                // NOTE: The order below matters. Highlights added earlier
                // will take priority.

                if (self.search_selected_match) |m| {
                    self.terminal_state.updateHighlightsFlattened(
                        self.alloc,
                        @backingInt(HighlightTag.search_match_selected),
                        &.{m.match},
                    ) catch |err| {
                        // Not a critical error, we just won't show highlights.
                        log.warn("error updating search selected highlight err={}", .{err});
                    };
                }

                if (self.search_matches) |m| {
                    self.terminal_state.updateHighlightsFlattened(
                        self.alloc,
                        @backingInt(HighlightTag.search_match),
                        m.matches,
                    ) catch |err| {
                        // Not a critical error, we just won't show highlights.
                        log.warn("error updating search highlights err={}", .{err});
                    };
                }
            }

            // From this point forward no more errors.
            errdefer comptime unreachable;

            // Reset our dirty state after updating.
            defer self.terminal_state.dirty = .false;

            // Rebuild the overlay image if we have one. We can do this
            // outside of any critical areas.
            self.rebuildOverlay(
                critical.overlay_features,
            ) catch |err| {
                log.warn(
                    "error rebuilding overlay surface err={}",
                    .{err},
                );
            };

            // Acquire the draw mutex for all remaining state updates.
            {
                self.draw_mutex.lockUncancelable(global.io());
                defer self.draw_mutex.unlock(global.io());

                // Store blink alpha for use in addCursor
                self.cursor_blink_alpha = cursor_blink_alpha;

                // ROOTSHELL: placements are viewport-relative; keep them on
                // the viewport rows below any top inset overscan.
                self.grid_row_shift = @intCast(self.terminal_state.viewportStart());
                self.images.grid_row_shift = self.grid_row_shift;

                // Snap the smooth-scroll offset to a whole device pixel. The cell
                // text shader samples the glyph atlas with nearest-neighbor
                // filtering, so a fractional offset makes glyph-edge rows shimmer
                // ("sparkle") as the value slides between texels frame to frame.
                // Rounding keeps every frame pixel-aligned the way native platform
                // scrolling renders, while staying smooth: one device pixel is well
                // under a point at @2x/@3x. All three offset consumers (text, bg,
                // image) read this single uniform, so they stay aligned.
                //
                // ROOTSHELL: rows above the viewport (top inset) occupy the top of
                // the cell grid, so the offset also lifts them above the padding.
                // Set with the cells so a draw never pairs it with the old grid.
                const above_px: f64 = @floatFromInt(self.grid_row_shift *
                    self.grid_metrics.cell_height);
                const visual_y_px = critical.smooth_scroll_y_px - critical.rubber_band_y_px + above_px;
                self.uniforms.smooth_scroll_offset = @round(@as(f32, @floatCast(visual_y_px)));

                // Build our GPU cells
                var cursor_style = renderer.cursorStyle(&self.terminal_state, .{
                    .preedit = critical.preedit != null,
                    .focused = self.focused,
                    .blink_visible = cursor_blink_visible,
                    .unfocused = self.config.cursor_style_unfocused,
                    .locked = if (self.config.cursor_style_lock) self.config.cursor_style else null,
                });

                // Rootshell blink mode overrides cursor shape to # symbol,
                // but not an inactive cursor with a shape of its own.
                const keeps_shape = self.focused or self.config.cursor_style_unfocused == .faded;
                if (cursor_style != null and keeps_shape and
                    self.config.cursor_blink_mode == .rootshell)
                {
                    cursor_style = .rootshell;
                }

                self.rebuildCells(
                    critical.preedit,
                    cursor_style,
                    &critical.links,
                ) catch |err| {
                    // This means we weren't able to allocate our buffer
                    // to update the cells. In this case, we continue with
                    // our old buffer (frozen contents) and log it.
                    comptime assert(@TypeOf(err) == error{OutOfMemory});
                    log.warn("error rebuilding GPU cells err={}", .{err});
                };

                // The scrollbar is only emitted during draws so we also
                // check the scrollbar cache here and update if needed.
                // This is pretty fast.
                if (!self.scrollbar.eql(critical.scrollbar)) {
                    self.scrollbar = critical.scrollbar;
                    self.scrollbar_dirty = true;
                }

                // Update our background color
                self.uniforms.bg_color = .{
                    self.terminal_state.colors.background.r,
                    self.terminal_state.colors.background.g,
                    self.terminal_state.colors.background.b,
                    @intFromFloat(@round(self.config.background_opacity * 255.0)),
                };

                // If we're on macOS and have glass styles, we remove
                // the background opacity because the glass effect handles
                // it.
                if (comptime builtin.target.os.tag == .macos) switch (self.config.background_blur) {
                    .@"macos-glass-regular",
                    .@"macos-glass-clear",
                    => self.uniforms.bg_color[3] = 0,

                    else => {},
                };

                // Prepare our overlay image for upload (or unload). This
                // has to use our general allocator since it modifies
                // state that survives frames.
                self.images.overlayUpdate(
                    self.alloc,
                    self.overlay,
                ) catch |err| {
                    log.warn("error updating overlay images err={}", .{err});
                };

                // Snapshot cursor visibility with the cells under draw_mutex.
                // A mode-only update can hide the cursor without dirtying a row.
                const screen = cursorEffectScreen(&self.terminal_state, critical.preedit != null);
                if (self.has_cursor_shader and self.cursor_effect_screen != screen) {
                    // Never draw a trail across terminal screens or a hidden interval.
                    self.custom_shader_uniforms.current_cursor = @splat(0);
                    self.resetCursorTrail();
                }
                self.cursor_effect_screen = screen;
                self.updateCustomShaderUniformsFromState();
            }

            // Start the display link now that the rebuilt frame is ready.
            self.syncDisplayLink(null, null);
        }

        /// Draw the frame to the screen.
        ///
        /// If `sync` is true, this will synchronously block until
        /// the frame is finished drawing and has been presented.
        pub fn drawFrame(
            self: *Self,
            sync: bool,
        ) !void {
            // Everything that touches draw state happens under the draw
            // mutex. The display link is synced after the mutex is
            // released. It doesn't need the lock, and this keeps the
            // critical section to just drawing.
            const sync_display_link = locked: {
                self.draw_mutex.lockUncancelable(global.io());
                defer self.draw_mutex.unlock(global.io());
                break :locked try self.drawFrameLocked(sync);
            };

            if (sync_display_link) self.syncDisplayLink(null, null);
        }

        /// The body of `drawFrame`. Must be called with `draw_mutex` held.
        ///
        /// Returns true if the display link should be resynced once the
        /// draw mutex is released. This is only ever true on the no-redraw
        /// path, which a sync draw never takes. Sync draws come from the
        /// main thread, so this keeps `syncDisplayLink` on the render
        /// thread as its contract requires.
        fn drawFrameLocked(
            self: *Self,
            sync: bool,
        ) !bool {
            // After the graphics API is complete (so we defer) we want to
            // update our scrollbar state.
            defer if (self.scrollbar_dirty) {
                // Fail instantly if the surface mailbox if full, we'll just
                // get it on the next frame.
                if (self.surface_mailbox.push(.{
                    .scrollbar = self.scrollbar,
                }, .instant) > 0) self.scrollbar_dirty = false;
            };

            // Let our graphics API do any bookkeeping, etc.
            // that it needs to do before / after `drawFrame`.
            self.api.drawFrameStart();
            defer self.api.drawFrameEnd();

            // Retrieve the most up-to-date surface size from the Graphics API
            const surface_size = try self.api.surfaceSize();

            // If either of our surface dimensions is zero
            // then drawing is absurd, so we just return.
            if (surface_size.width == 0 or surface_size.height == 0) return false;

            // If we have no graphics context we can't draw. This is
            // only the case while unrealized (GTK) or after the render
            // thread exits; displayRealized rebuilds the swap chain.
            if (!self.display_realized) return false;

            // Hidden surfaces must never draw or rebuild the released swap
            // chain. The app-thread display callback (layer bounds change)
            // and ghostty_surface_draw bypass Thread.drawFrame's gate.
            if (!self.visible) return false;
            perfpkg.Counters.add(&self.perf.draws, 1);

            // ROOTSHELL-PRESENT: a backgrounded iOS app must never submit GPU
            // work. The lease passes to frameCompleted once the frame commits.
            if (!renderer.presentation.beginSubmit()) return false;
            var presentation_lease_handed_off = false;
            defer if (!presentation_lease_handed_off) renderer.presentation.endSubmit();

            // Get our swap chain, rebuilding it if it was released
            // while we were hidden. Rebuilding is deferred to draw
            // time because resource creation must happen somewhere
            // our graphics API allows it (OpenGL requires a current
            // context, which drawFrame guarantees).
            const swap_chain: *SwapChain, const swap_chain_rebuilt: bool =
                if (self.swap_chain) |*sc| .{ sc, false } else rebuild: {
                    self.swap_chain = try SwapChain.init(
                        self.api,
                        self.has_custom_shaders,
                    );
                    break :rebuild .{ &self.swap_chain.?, true };
                };

            const size_changed =
                self.size.screen.width != surface_size.width or
                self.size.screen.height != surface_size.height;

            // Conditions under which we need to draw the frame, otherwise we
            // don't need to since the previous frame should be identical.
            //
            // While any animation is in progress (a pending animation wake)
            // every draw must actually render.
            //
            // Note: sync is deliberately NOT included, unlike upstream. It only
            // affects presentation timing, not whether content changed, and on
            // Mac Catalyst Core Animation calls display() often enough that
            // including it means constant redundant redraws.
            const shader_animation_active = self.shaderAnimationActive();
            // UIKit drives scroll frames. Keep a pending final redraw, but
            // don't start the display link for a trail we're about to erase.
            const scrolling = self.scrollActive();

            // ROOTSHELL-DAMAGE: the screen may not show the last frame.
            if (self.damage_invalid.swap(false, .monotonic)) self.damage.markFull();

            // ROOTSHELL-DAMAGE: rebuilt cells that came out the same as the
            // last committed frame need no new frame.
            const cells_changed = self.cells_rebuilt and !self.frameUnchanged();
            const skipped = self.cells_rebuilt and !cells_changed;
            if (skipped) {
                self.cells_rebuilt = false;
                perfpkg.Counters.add(&self.perf.frames_skipped, 1);
            }

            const needs_redraw =
                size_changed or
                swap_chain_rebuilt or
                cells_changed or
                self.images_rebuilt or
                shader_animation_active or
                self.kitty_animation_next_ms != null;

            // Display-link idle-pause. Only render-thread draws participate:
            // sync == true means an app-thread caller (resize or explicit draw)
            // drove this draw, and those must not toggle the link.
            if (comptime builtin.target.os.tag == .ios or
                builtin.target.os.tag == .maccatalyst or
                builtin.target.os.tag == .visionos)
            {
                if (!sync) self.reconcileLinkIdleLocked(
                    needs_redraw,
                    self.damageIsSmall(size_changed or swap_chain_rebuilt),
                    shader_animation_active and !(scrolling and self.cursor_effect != .none),
                    scrolling,
                );
            }

            if (!needs_redraw) {
                // ROOTSHELL-PERF: a skipped frame claims the screen is current.
                if (skipped and perfpkg.flags().verify) {
                    self.verifyAgainstFullRedraw(&swap_chain.frames[swap_chain.frame_index].target, null);
                }

                // Ask our caller to resync the display link once the draw
                // mutex is released, because we can probably pause the
                // display link at this point.
                return true;
            }
            // ROOTSHELL-DAMAGE: an image change can touch any row.
            if (self.images_rebuilt) self.damage.markFull();

            self.cells_rebuilt = false;
            self.images_rebuilt = false;

            // Wait for a frame to be available.
            const frame = swap_chain.nextFrame();
            errdefer swap_chain.releaseFrame();
            // ROOTSHELL-DAMAGE: a frame that failed part way is not trusted.
            errdefer self.invalidateDamage();
            // log.debug("drawing frame index={}", .{swap_chain.frame_index});

            // ROOTSHELL: frame_sema only tracks the GPU; Core Animation can
            // still be showing this surface when draws outpace the display.
            // Drawing into it then tears. Bounded so a held surface can't wedge.
            if (comptime @hasField(Target, "surface")) {
                // ROOTSHELL: note how long each surface has been in use. The
                // display lets go of a surface once newer frames are shown, so
                // one that stays busy while another has been freed is held by
                // something else. macOS does this: it keeps the source of the
                // latest view snapshot in use until the next snapshot is
                // taken, long after the snapshot itself is gone.
                const now_ns: i64 = now: {
                    const now: std.Io.Timestamp = .now(global.io(), .awake);
                    break :now @intCast(now.nanoseconds);
                };
                const target_index: usize = swap_chain.frame_index;
                var another_is_free = false;
                for (&swap_chain.frames, 0..) |*other, i| {
                    if (other.target.surface.isInUse()) {
                        if (self.surface_busy_since_ns[i] == 0) self.surface_busy_since_ns[i] = now_ns;
                    } else {
                        self.surface_busy_since_ns[i] = 0;
                        if (i != target_index) another_is_free = true;
                    }
                }

                // Held that way it never comes back, so replace it rather than
                // wait for it on every lap of the swap chain.
                const busy_since = self.surface_busy_since_ns[target_index];
                var retire = busy_since != 0 and
                    now_ns - busy_since > surface_held_ms * std.time.ns_per_ms and
                    another_is_free;

                if (!retire) {
                    var waited_us: u32 = 0;
                    while (frame.target.surface.isInUse() and waited_us < 50_000) : (waited_us += 500) {
                        std.Io.sleep(global.io(), .fromMicroseconds(500), .awake) catch break;
                    }

                    // Freed during the wait: its next time in use is a new spell.
                    if (!frame.target.surface.isInUse()) self.surface_busy_since_ns[target_index] = 0;

                    // Backstop for a surface held too recently to tell above.
                    // Not when the draw before also ran out the wait: then
                    // nothing is being released (display asleep) and a new
                    // surface would be held as well.
                    const waited_out = waited_us >= 50_000 and frame.target.surface.isInUse();
                    retire = waited_out and !self.surface_guard_waited_out;
                    self.surface_guard_waited_out = waited_out;
                } else {
                    self.surface_guard_waited_out = false;
                }

                if (retire) {
                    const fresh = try self.api.initTarget(frame.target.width, frame.target.height);
                    // Whatever holds the old surface may still read its pixels.
                    frame.target.deinitStillInUse();
                    frame.target = fresh;
                    frame.damage.markFull();
                    self.surface_busy_since_ns[target_index] = 0;
                }
            }

            // If we need to reinitialize our shaders, do so.
            if (self.reinitialize_shaders) {
                self.reinitialize_shaders = false;
                self.shaders.deinit(self.alloc);
                try self.initShaders();
            }

            // Our shaders should not be defunct at this point.
            assert(!self.shaders.defunct);

            // If we have custom shaders, make sure we have the
            // custom shader state in our frame state, otherwise
            // if we have a state but don't need it we remove it.
            if (self.cursor_local == null) {
                if (frame.cursor_uniforms) |*buf| buf.deinit();
                frame.cursor_uniforms = null;
            }
            if (self.has_custom_shaders and self.cursor_local == null) {
                if (frame.custom_shader_state == null) {
                    frame.custom_shader_state = try .init(self.api);
                    try frame.custom_shader_state.?.resize(
                        self.api,
                        surface_size.width,
                        surface_size.height,
                    );
                }
            } else if (frame.custom_shader_state) |*state| {
                state.deinit();
                frame.custom_shader_state = null;
            }

            // If our stored size doesn't match the
            // surface size we need to update it.
            if (size_changed) {
                self.size.screen = .{
                    .width = surface_size.width,
                    .height = surface_size.height,
                };
                self.updateScreenSizeUniforms();
            }

            // If this frame's target isn't the correct size, or the target
            // config has changed (such as when the blending mode changes),
            // remove it and replace it with a new one with the right values.
            if (frame.target.width != self.size.screen.width or
                frame.target.height != self.size.screen.height or
                frame.target_config_modified != self.target_config_modified)
            {
                try frame.resize(
                    self.api,
                    self.size.screen.width,
                    self.size.screen.height,
                );
                frame.target_config_modified = self.target_config_modified;
            }

            // Upload images to the GPU as necessary.
            _ = self.images.upload(self.alloc, &self.api);

            // Upload the background image to the GPU as necessary.
            try self.uploadBackgroundImage();

            // Update per-frame custom shader uniforms.
            try self.updateCustomShaderUniformsForFrame(scrolling);

            // Keep the scratch textures for the next move, but draw straight
            // into the target whenever the effect has nothing to contribute.
            const needs_shader = self.has_custom_shaders and
                cursorEffectNeedsPass(
                    self.cursor_effect,
                    scrolling or self.cursor_effect_screen == null or self.inactiveCursorHidden(),
                    self.cursor_animation_active,
                );
            const shader_state: ?*CustomShaderState = if (needs_shader and self.cursor_local == null)
                &frame.custom_shader_state.?
            else
                null;
            const cursor_bounds: ?local_cursor.Bounds = bounds: {
                const kind = self.cursor_local orelse break :bounds null;
                if (!needs_shader or self.shaders.post_pipelines.len != 1) break :bounds null;
                const u = &self.custom_shader_uniforms;
                // The final cleanup frame is still pending at expiry, but
                // the arc has already faded to the stationary cursor tint.
                const animating = self.cursor_animation_active and
                    u.time - u.cursor_change_time < (self.cursor_animation_duration orelse 0);
                const clip = kind.bounds(u.current_cursor, u.previous_cursor, surface_size.width, surface_size.height, animating) orelse break :bounds null;
                if (frame.cursor_uniforms == null)
                    frame.cursor_uniforms = try .init(self.api.uniformBufferOptions(), 1);
                try frame.cursor_uniforms.?.sync(&.{u.*});
                break :bounds clip;
            };

            // Setup our frame data
            const fg_count = try self.syncFrameData(frame);

            // ROOTSHELL-DAMAGE: fold what changed since the last frame into
            // every surface, then redraw only what this one is missing. A
            // frame with images, a background image, an overlay or general
            // post-processing always redraws in full, and so does the frame after.
            //
            // Checked again here: a frame can fail while this one waited for
            // its surface, and that surface may be the one it left undefined.
            if (self.damage_invalid.swap(false, .monotonic)) self.damage.markFull();
            for (&swap_chain.frames) |*f| f.damage.merge(&self.damage);
            // Redraw the rows under this trail before compositing. Also keep
            // its footprint on this swap-chain target until the target is
            // reused, even if the next frame has no effect or a different one.
            const layered = if (self.cursor_local != null) self.hasOtherLayers() else self.hasLayeredContent();
            if (cursor_bounds) |clip| self.markCursorBounds(&frame.damage, clip);
            var span_buf: [damagepkg.max_spans]damagepkg.Span = undefined;
            const strips: ?[]const damagepkg.Span = strips: {
                if (comptime !has_strips) break :strips null;
                if (perfpkg.flags().no_partial) break :strips null;
                if (layered) break :strips null;
                const drawn = frame.drawn_uniforms orelse break :strips null;
                if (!uniformsMatchExceptCursor(drawn, self.uniforms)) break :strips null;
                break :strips frame.damage.spans(&span_buf);
            };
            frame.damage.clear();
            if (cursor_bounds) |clip| self.markCursorBounds(&frame.damage, clip);
            frame.drawn_uniforms = self.uniforms;
            self.drawn_uniforms = self.uniforms;
            self.drawn_target_config = self.target_config_modified;
            if (layered) self.damage.markFull() else self.damage.clear();

            // Get a frame context from the graphics API.
            var frame_ctx = try self.api.beginFrame(self, &frame.target);
            // Keep pending cursor work on any preparation/encoding failure.
            // Retire it only after complete has submitted the successful frame.
            var frame_encoded = false;
            // ROOTSHELL-PERF: what this frame covers, counted once committed.
            var drawn: DrawnStats = .{
                .rows = self.cells.size.rows,
                .pixels = @as(u64, self.size.screen.width) * self.size.screen.height,
            };
            defer {
                // Every committed frame reaches frameCompleted, which ends the lease.
                presentation_lease_handed_off = true;
                // ROOTSHELL-PRESENT: a revoked frame is dropped uncommitted.
                const completed = frame_ctx.complete(sync);
                const committed = if (@TypeOf(completed) == bool) completed else true;
                if (committed and frame_encoded) {
                    perfpkg.Counters.add(&self.perf.frames, 1);
                    perfpkg.Counters.add(&self.perf.frames_partial, @intFromBool(drawn.partial));
                    perfpkg.Counters.add(&self.perf.rows_drawn, drawn.rows);
                    perfpkg.Counters.add(&self.perf.pixels_drawn, drawn.pixels);
                    if (cursor_bounds != null) {
                        perfpkg.Counters.add(&self.perf.cursor_fetch_passes, 1);
                    } else if (shader_state != null and self.cursor_effect != .none) {
                        perfpkg.Counters.add(&self.perf.cursor_texture_passes, 1);
                    }

                    // ROOTSHELL-PERF: the reference frame queues behind this one.
                    if (perfpkg.flags().verify) self.verifyAgainstFullRedraw(&frame.target, if (cursor_bounds != null) frame else null);
                }
                self.cursor_animation_active = cursorAnimationPendingAfterFrame(
                    self.cursor_animation_active,
                    self.cursor_animation_duration,
                    self.custom_shader_uniforms.time - self.custom_shader_uniforms.cursor_change_time,
                    frame_encoded,
                );
            }

            const drew_strips = if (comptime has_strips) drew: {
                const spans = strips orelse break :drew false;
                // ROOTSHELL-DAMAGE: keep the target's pixels and redraw the
                // damaged rows only.
                var pass = frame_ctx.renderPass(&.{.{
                    .target = .{ .target = frame.target },
                }});
                defer pass.complete();
                drawn = self.drawStrips(&pass, frame, spans);
                if (cursor_bounds) |clip| self.drawLocalCursor(&pass, frame, clip);
                break :drew true;
            } else false;

            if (!drew_strips) {
                var pass = frame_ctx.renderPass(&.{.{
                    .target = if (shader_state) |state|
                        .{ .texture = state.back_texture }
                    else
                        .{ .target = frame.target },
                    .clear_color = .{ 0.0, 0.0, 0.0, 0.0 },
                }});
                defer pass.complete();

                self.drawFullPass(&pass, frame, fg_count);
                if (comptime has_strips) {
                    if (cursor_bounds) |clip| self.drawLocalCursor(&pass, frame, clip);
                }
            }

            // If we have custom shaders, then we render them.
            if (shader_state) |state| {
                // Sync our uniforms.
                try state.uniforms.sync(&.{self.custom_shader_uniforms});

                for (self.shaders.post_pipelines, 0..) |pipeline, i| {
                    defer state.swap();

                    const is_last = i == self.shaders.post_pipelines.len - 1;

                    var pass = frame_ctx.renderPass(&.{.{
                        .target = if (!is_last)
                            .{ .texture = state.front_texture }
                        else
                            .{ .target = frame.target },
                        .clear_color = .{ 0.0, 0.0, 0.0, 0.0 },
                    }});
                    defer pass.complete();

                    pass.step(.{
                        .pipeline = pipeline,
                        .uniforms = state.uniforms.buffer,
                        .textures = &.{state.back_texture},
                        .samplers = &.{state.sampler},
                        .draw = .{
                            .type = .triangle,
                            .vertex_count = 3,
                        },
                    });
                }
            }
            frame_encoded = true;

            return false;
        }

        fn markCursorBounds(self: *const Self, dirty: *damagepkg.Rows, clip: local_cursor.Bounds) void {
            const top = @as(i64, self.size.padding.top) - @as(i64, @intFromFloat(self.uniforms.smooth_scroll_offset));
            clip.mark(dirty, self.cells.size.rows, self.grid_metrics.cell_height, top);
        }

        /// Last step in the terminal pass. Read the pixel already in tile
        /// memory, with the scissor replacing any previous strip scissor.
        fn drawLocalCursor(self: *const Self, pass: *RenderPass, frame: *const FrameState, clip: local_cursor.Bounds) void {
            pass.setScissor(clip.x, clip.y, clip.width, clip.height);
            pass.step(.{
                .pipeline = self.shaders.post_pipelines[0],
                .uniforms = frame.cursor_uniforms.?.buffer,
                .draw = .{ .type = .triangle, .vertex_count = 3 },
            });
        }

        /// Copy the current cells, uniforms and font atlases into a frame's
        /// GPU resources. Returns the number of text cells.
        fn syncFrameData(self: *Self, frame: *FrameState) !usize {
            // Setup our frame data
            try frame.uniforms.sync(&.{self.uniforms});
            try frame.cells_bg.sync(self.cells.bg_cells);
            const fg_count = try frame.cells.syncFromArrayLists(self.cells.fg_rows);

            // If our background image buffer has changed, sync it.
            if (frame.bg_image_buffer_modified != self.bg_image_buffer_modified) {
                try frame.bg_image_buffer.sync(&.{self.bg_image_buffer});

                frame.bg_image_buffer_modified = self.bg_image_buffer_modified;
            }

            // If our font atlas changed, sync the texture data
            texture: {
                const modified = self.font_grid.atlas_grayscale.modified.load(.monotonic);
                if (modified <= frame.grayscale_modified) break :texture;
                self.font_grid.lock.lockSharedUncancelable(global.io());
                defer self.font_grid.lock.unlockShared(global.io());
                frame.grayscale_modified = self.font_grid.atlas_grayscale.modified.load(.monotonic);
                try self.syncAtlasTexture(&self.font_grid.atlas_grayscale, &frame.grayscale);
            }
            texture: {
                const modified = self.font_grid.atlas_color.modified.load(.monotonic);
                if (modified <= frame.color_modified) break :texture;
                self.font_grid.lock.lockSharedUncancelable(global.io());
                defer self.font_grid.lock.unlockShared(global.io());
                frame.color_modified = self.font_grid.atlas_color.modified.load(.monotonic);
                try self.syncAtlasTexture(&self.font_grid.atlas_color, &frame.color);
            }

            return fg_count;
        }

        /// The steps of a full redraw of the cell grid and everything
        /// layered with it, into a cleared pass.
        fn drawFullPass(
            self: *Self,
            pass: *RenderPass,
            frame: *const FrameState,
            fg_count: usize,
        ) void {
            // First we draw our background image, if we have one.
            // The bg image shader also draws the main bg color.
            //
            // Otherwise, if we don't have a background image, we
            // draw the background color by itself in its own step.
            //
            // NOTE: We don't use the clear_color for this because that
            //       would require us to do color space conversion on the
            //       CPU-side. In the future when we have utilities for
            //       that we should remove this step and use clear_color.

            if (self.bg_image) |img| switch (img) {
                .ready => |texture| pass.step(.{
                    .pipeline = self.shaders.pipelines.bg_image,
                    .uniforms = frame.uniforms.buffer,
                    .buffers = &.{frame.bg_image_buffer.buffer},
                    .textures = &.{texture},
                    .draw = .{ .type = .triangle, .vertex_count = 3 },
                }),
                else => {},
            } else {
                pass.step(.{
                    .pipeline = self.shaders.pipelines.bg_color,
                    .uniforms = frame.uniforms.buffer,
                    .buffers = &.{ null, frame.cells_bg.buffer },
                    .draw = .{ .type = .triangle, .vertex_count = 3 },
                });
            }

            // Then we draw any kitty images that need
            // to be behind text AND cell backgrounds.
            self.images.draw(
                &self.api,
                self.shaders.pipelines.image,
                pass,
                .kitty_below_bg,
            );

            // Then we draw any opaque cell backgrounds.
            pass.step(.{
                .pipeline = self.shaders.pipelines.cell_bg,
                .uniforms = frame.uniforms.buffer,
                .buffers = &.{ null, frame.cells_bg.buffer },
                .draw = .{ .type = .triangle, .vertex_count = 3 },
            });

            // Kitty images between cell backgrounds and text.
            self.images.draw(
                &self.api,
                self.shaders.pipelines.image,
                pass,
                .kitty_below_text,
            );

            // Text.
            pass.step(.{
                .pipeline = self.shaders.pipelines.cell_text,
                .uniforms = frame.uniforms.buffer,
                .buffers = &.{
                    frame.cells.buffer,
                    frame.cells_bg.buffer,
                },
                .textures = &.{
                    frame.grayscale,
                    frame.color,
                },
                .draw = .{
                    .type = .triangle_strip,
                    .vertex_count = 4,
                    .instance_count = fg_count,
                },
            });

            // Kitty images in front of text.
            self.images.draw(
                &self.api,
                self.shaders.pipelines.image,
                pass,
                .kitty_above_text,
            );

            // Debug overlay. We do this before any custom shader state
            // because our debug overlay is aligned with the grid.
            if (self.overlay != null) self.images.draw(
                &self.api,
                self.shaders.pipelines.image,
                pass,
                .overlay,
            );
        }

        /// ROOTSHELL-PERF: the rows and target pixels one frame covers.
        const DrawnStats = struct {
            partial: bool = false,
            rows: u64,
            pixels: u64,
        };

        /// ROOTSHELL-DAMAGE: whether the graphics API can clip a pass and
        /// draw a range of instances, which drawing in strips needs.
        const has_strips = @hasDecl(RenderPass, "setScissor");

        /// ROOTSHELL-DAMAGE: redraw strips of rows into a pass that kept
        /// the target's pixels. Each strip gets the steps of a full frame in
        /// the same order, clipped to the strip, so its pixels come out the
        /// same as a full redraw. bg_color does not blend, so it also
        /// erases what was there.
        ///
        /// Only frames without layered content are drawn this way.
        fn drawStrips(
            self: *Self,
            pass: *RenderPass,
            frame: *const FrameState,
            spans: []const damagepkg.Span,
        ) DrawnStats {
            const rows: usize = self.cells.size.rows;
            const lists = self.cells.fg_rows;

            // Text cells are drawn in list order: the cursor's first list,
            // each row, the cursor's last list. A strip only needs the rows
            // whose glyphs can reach it, which is the strip's own rows plus
            // the furthest any row overflows.
            var max_below: usize = 0;
            var max_above: usize = 0;
            const prints_valid = self.row_prints_valid and
                self.row_prints.len == rows and
                lists.len == rows + 2;
            if (prints_valid) for (self.row_prints) |print| {
                max_below = @max(max_below, print.below);
                max_above = @max(max_above, print.above);
            };

            var rows_drawn: u64 = 0;
            var pixels_drawn: u64 = 0;
            for (spans) |span| {
                const strip = damagepkg.stripPixels(
                    span,
                    rows,
                    self.grid_metrics.cell_height,
                    @intFromFloat(self.uniforms.grid_padding[0]),
                    self.size.padding.top,
                    @intFromFloat(self.uniforms.smooth_scroll_offset),
                    self.size.screen.height,
                ) orelse continue;
                pass.setScissor(0, strip.y, self.size.screen.width, strip.height);
                rows_drawn += span.hi - span.lo + 1;
                pixels_drawn += @as(u64, self.size.screen.width) * strip.height;

                pass.step(.{
                    .pipeline = self.shaders.pipelines.bg_color,
                    .uniforms = frame.uniforms.buffer,
                    .buffers = &.{ null, frame.cells_bg.buffer },
                    .draw = .{ .type = .triangle, .vertex_count = 3 },
                });
                pass.step(.{
                    .pipeline = self.shaders.pipelines.cell_bg,
                    .uniforms = frame.uniforms.buffer,
                    .buffers = &.{ null, frame.cells_bg.buffer },
                    .draw = .{ .type = .triangle, .vertex_count = 3 },
                });

                // The lists to draw, as ranges of the frame's cell buffer.
                const first_row: usize = if (prints_valid) @as(usize, span.lo) -| max_below else 0;
                const last_row: usize = if (prints_valid) @min(span.hi + max_above, rows - 1) else rows - 1;
                var ranges: [3]struct { start: usize, len: usize } = @splat(.{ .start = 0, .len = 0 });
                var offset: usize = 0;
                for (lists, 0..) |list, i| {
                    const len = list.items.len;
                    defer offset += len;
                    const range = if (i == 0)
                        &ranges[0]
                    else if (i == rows + 1)
                        &ranges[2]
                    else if (i - 1 >= first_row and i - 1 <= last_row)
                        &ranges[1]
                    else
                        continue;
                    if (range.len == 0) range.start = offset;
                    range.len += len;
                }
                for (ranges) |range| pass.step(.{
                    .pipeline = self.shaders.pipelines.cell_text,
                    .uniforms = frame.uniforms.buffer,
                    .buffers = &.{
                        frame.cells.buffer,
                        frame.cells_bg.buffer,
                    },
                    .textures = &.{
                        frame.grayscale,
                        frame.color,
                    },
                    .draw = .{
                        .type = .triangle_strip,
                        .vertex_count = 4,
                        .instance_count = range.len,
                        .base_instance = range.start,
                    },
                });
            }

            return .{ .partial = true, .rows = rows_drawn, .pixels = pixels_drawn };
        }

        /// ROOTSHELL-PERF: bench check. Draw the current state in full into
        /// a spare target and compare it, byte for byte, with `shown`: the
        /// target just drawn in strips, or the one on screen when a frame
        /// was skipped. Caller holds draw_mutex and a presentation lease.
        fn verifyAgainstFullRedraw(self: *Self, shown: *const Target, cursor_frame: ?*const FrameState) void {
            if (comptime !@hasDecl(GraphicsAPI, "beginOffscreenFrame")) return;
            // Reuse the submitted cursor uniforms (including time). General
            // post-processing chains still require separate scratch textures.
            if (self.has_custom_shaders and self.cursor_local == null) return;

            const state: *FrameState = if (self.verify_state) |*v| v else state: {
                self.verify_state = FrameState.init(self.api, false) catch return;
                break :state &self.verify_state.?;
            };
            if (state.target.width != shown.width or
                state.target.height != shown.height or
                state.target_config_modified != self.target_config_modified)
            {
                state.resize(self.api, shown.width, shown.height) catch return;
                state.target_config_modified = self.target_config_modified;
            }
            const fg_count = self.syncFrameData(state) catch return;

            var offscreen = self.api.beginOffscreenFrame();
            {
                var pass = offscreen.renderPass(&.{.{
                    .target = .{ .target = state.target },
                    .clear_color = .{ 0.0, 0.0, 0.0, 0.0 },
                }});
                defer pass.complete();
                self.drawFullPass(&pass, state, fg_count);
                if (cursor_frame) |frame| self.drawLocalCursor(&pass, frame, .{
                    .x = 0,
                    .y = 0,
                    .width = @intCast(shown.width),
                    .height = @intCast(shown.height),
                });
            }
            if (!offscreen.finish()) return;

            // Counted only once both targets were drawn and read back.
            const difference = state.target.firstDifference(shown) catch return;
            perfpkg.Counters.add(&self.perf.verify_frames, 1);
            if (difference) |diff| {
                perfpkg.Counters.add(&self.perf.verify_mismatches, 1);
                self.perf.verify_bad_x.store(diff.x, .monotonic);
                self.perf.verify_bad_y.store(diff.y, .monotonic);
                self.perf.verify_bad_rows.store(diff.rows, .monotonic);
                log.err("render verify: target differs from a full redraw first=({},{}) rows={} want={x} got={x}", .{
                    diff.x, diff.y, diff.rows, diff.want, diff.got,
                });
            }
        }

        /// ROOTSHELL-DAMAGE: true when the cells just rebuilt would draw
        /// the same pixels as the last committed frame.
        fn frameUnchanged(self: *const Self) bool {
            if (perfpkg.flags().no_damage_skip) return false;
            if (!self.damage.isEmpty()) return false;
            if (self.hasLayeredContent()) return false;
            if (self.reinitialize_shaders) return false;
            if (self.drawn_target_config != self.target_config_modified) return false;
            const drawn = self.drawn_uniforms orelse return false;
            return std.meta.eql(drawn, self.uniforms);
        }

        /// ROOTSHELL-DAMAGE: true when the frame about to be drawn changes
        /// only a few rows of the last one.
        fn damageIsSmall(self: *const Self, target_changed: bool) bool {
            if (target_changed or self.images_rebuilt) return false;
            if (self.kitty_animation_next_ms != null) return false;
            if (self.damage.full or self.hasLayeredContent()) return false;
            const drawn = self.drawn_uniforms orelse return false;
            if (!uniformsMatchExceptCursor(drawn, self.uniforms)) return false;
            const rows: usize = self.cells.size.rows;
            return self.damage.count() <= @max(2, rows / link_small_damage_divisor);
        }

        /// ROOTSHELL-DAMAGE: content drawn outside the cell grid's own
        /// steps. Frames with any of it always redraw in full.
        fn hasLayeredContent(self: *const Self) bool {
            // Conservatively count overlays as layered even during scroll,
            // so the first frame afterwards restores the whole overlay.
            return (self.has_custom_shaders and cursorEffectNeedsPass(self.cursor_effect, false, self.cursor_animation_active)) or
                self.hasOtherLayers();
        }

        fn hasOtherLayers(self: *const Self) bool {
            return self.overlay != null or
                self.bg_image != null or
                self.images.kitty_placements.items.len > 0 or
                self.images.overlay_placements.items.len > 0;
        }

        /// ROOTSHELL-DAMAGE: the cursor uniforms only affect the cursor's
        /// rows, which noteDamage tracks. Any other difference is global.
        fn uniformsMatchExceptCursor(a: shaderpkg.Uniforms, b: shaderpkg.Uniforms) bool {
            var x = a;
            var y = b;
            inline for (.{ &x, &y }) |u| {
                u.cursor_pos = .{ 0, 0 };
                u.cursor_color = .{ 0, 0, 0, 0 };
                u.bools.cursor_wide = false;
                if (comptime has_drawn_cursor) {
                    u.cursor_rect = @splat(0);
                    u.cursor_radius = 0;
                    u.cursor_thickness = 0;
                    u.cursor_shadow = 0;
                    u.cursor_shape = 0;
                    u.cursor_line_row = 0;
                    u.cursor_line_color = @splat(0);
                }
            }
            return std.meta.eql(x, y);
        }

        /// ROOTSHELL-DAMAGE: the next frame redraws in full. Any thread.
        pub fn invalidateDamage(self: *Self) void {
            self.damage_invalid.store(true, .monotonic);
        }

        // Callback from the graphics API when a frame is completed.
        pub fn frameCompleted(
            self: *Self,
            health: Health,
        ) void {
            // If our health value hasn't changed, then we do nothing. We don't
            // do a cmpxchg here because strict atomicity isn't important.
            if (self.health.load(.seq_cst) != health) {
                self.health.store(health, .seq_cst);

                // Our health value changed, so we notify the surface so that it
                // can do something about it.
                _ = self.surface_mailbox.push(.{
                    .renderer_health = health,
                }, .{ .forever = {} });
            }

            // ROOTSHELL-DAMAGE: a failed frame left its target undefined.
            // Before the release below: teardown waits on that semaphore,
            // and may free the renderer as soon as it is posted.
            if (health != .healthy) self.invalidateDamage();

            // Always release our semaphore. The swap chain is
            // guaranteed to exist here: it is only torn down after
            // waiting for all in-flight frames to complete, and this
            // callback is what signals that completion.
            self.swap_chain.?.releaseFrame();

            // ROOTSHELL-PRESENT: after the present above, so a revocation that
            // waited on this frame returns only once it is fully done.
            renderer.presentation.endSubmit();
        }

        /// ROOTSHELL-PRESENT: the graphics API dropped an encoded frame
        /// uncommitted because presentation was revoked. Health is unchanged.
        pub fn frameCancelled(self: *Self) void {
            // ROOTSHELL-DAMAGE: the target was never drawn.
            self.invalidateDamage();
            self.swap_chain.?.releaseFrame();
            renderer.presentation.endSubmit();
        }

        /// Call this any time the background image path changes.
        ///
        /// Caller must hold the draw mutex.
        fn prepBackgroundImage(self: *Self) !void {
            // Then we try to load the background image if we have a path.
            if (self.config.bg_image) |p| load_background: {
                const path = switch (p) {
                    .required, .optional => |slice| slice,
                };

                // Open the file
                var file = std.Io.Dir.openFileAbsolute(
                    global.io(),
                    path,
                    .{},
                ) catch |err| {
                    log.warn(
                        "error opening background image file \"{s}\": {}",
                        .{ path, err },
                    );
                    break :load_background;
                };
                defer file.close(global.io());

                // Read it
                const contents = compat_file.readToEndAlloc(
                    file,
                    self.alloc,
                    std.math.maxInt(u32), // Max size of 4 GiB, for now.
                ) catch |err| {
                    log.warn(
                        "error reading background image file \"{s}\": {}",
                        .{ path, err },
                    );
                    break :load_background;
                };
                defer self.alloc.free(contents);

                // Figure out what type it probably is.
                const file_type = switch (FileType.detect(contents)) {
                    .unknown => FileType.guessFromExtension(
                        std.fs.path.extension(path),
                    ),
                    else => |t| t,
                };

                // Decode it if we know how.
                const image_data = switch (file_type) {
                    .png => try wuffs.png.decode(self.alloc, contents),
                    .jpeg => try wuffs.jpeg.decode(self.alloc, contents),
                    .unknown => {
                        log.warn(
                            "Cannot determine file type for background image file \"{s}\"!",
                            .{path},
                        );
                        break :load_background;
                    },
                    else => |f| {
                        log.warn(
                            "Unsupported file type {} for background image file \"{s}\"!",
                            .{ f, path },
                        );
                        break :load_background;
                    },
                };

                const image: imagepkg.Image = .{
                    .pending = .{
                        .width = image_data.width,
                        .height = image_data.height,
                        .pixel_format = .rgba,
                        .data = image_data.data.ptr,
                    },
                };

                // If we have an existing background image, replace it.
                // Otherwise, set this as our background image directly.
                if (self.bg_image) |*img| {
                    img.markForReplace(self.alloc, image);
                } else {
                    self.bg_image = image;
                }
            } else {
                // If we don't have a background image path, mark our
                // background image for unload if we currently have one.
                if (self.bg_image) |*img| img.markForUnload();
            }
        }

        fn uploadBackgroundImage(self: *Self) !void {
            // Make sure our bg image is uploaded if it needs to be.
            if (self.bg_image) |*bg| {
                if (bg.isUnloading()) {
                    bg.deinit(self.alloc);
                    self.bg_image = null;
                    return;
                }
                if (bg.isPending()) try bg.upload(self.alloc, &self.api);
            }
        }

        /// Update the configuration.
        pub fn changeConfig(self: *Self, config: *DerivedConfig) !void {
            self.draw_mutex.lockUncancelable(global.io());
            defer self.draw_mutex.unlock(global.io());

            // We always redo the font shaper in case font features changed. We
            // could check to see if there was an actual config change but this is
            // easier and rare enough to not cause performance issues.
            {
                var font_shaper = try font.Shaper.init(self.alloc, .{
                    .features = config.font_features.items,
                });
                errdefer font_shaper.deinit();
                self.font_shaper.deinit();
                self.font_shaper = font_shaper;
            }

            // We also need to reset the shaper cache so shaper info
            // from the previous font isn't reused for the new font.
            const font_shaper_cache = font.ShaperCache.init();
            self.font_shaper_cache.deinit(self.alloc);
            self.font_shaper_cache = font_shaper_cache;

            // The row builder replaces the binary shader fallback when enabled.
            self.uniforms.min_contrast = if (config.improve_text_contrast) 1 else config.min_contrast;
            self.contrast_cache = .{ .target = @max(4.5, config.min_contrast) };

            // Set our new color space and blending
            self.uniforms.bools.use_display_p3 = config.colorspace == .@"display-p3";
            self.uniforms.bools.use_linear_blending = config.blending.isLinear();
            self.uniforms.bools.use_linear_correction = config.blending == .@"linear-corrected";

            // While the EDR target is actually active we always render linear
            // light into the extended-linear surface, regardless of the
            // configured blending — so re-force linear output here in case the
            // config change reset it above. Key off the *applied* state
            // (`api.hdr_boost`), not the desired gain: an occluded surface may
            // have a >1.0 gain stashed but still be on the SDR target until it's
            // reconciled on becoming visible. (Metal-only; guarded so other
            // backends still compile.)
            if (comptime @hasDecl(GraphicsAPI, "setHDRBoost")) {
                if (self.api.hdr_boost) {
                    self.uniforms.bools.use_linear_blending = true;
                    self.uniforms.bools.use_linear_correction = config.blending != .linear;
                }
            }

            const bg_image_config_changed =
                self.config.bg_image_fit != config.bg_image_fit or
                self.config.bg_image_position != config.bg_image_position or
                self.config.bg_image_repeat != config.bg_image_repeat or
                self.config.bg_image_opacity != config.bg_image_opacity;

            const bg_image_changed =
                if (self.config.bg_image) |old|
                    if (config.bg_image) |new|
                        !old.equal(new)
                    else
                        true
                else
                    config.bg_image != null;

            const old_blending = self.config.blending;
            const custom_shaders_changed = !self.config.custom_shaders.equal(config.custom_shaders);

            self.config.deinit();
            self.config = config.*;

            // If our background image path changed, prepare the new bg image.
            if (bg_image_changed) try self.prepBackgroundImage();

            // If our background image config changed, update the vertex buffer.
            if (bg_image_config_changed) self.updateBgImageBuffer();

            // Reset our viewport to force a rebuild, in case of a font change.
            self.markDirty();

            const blending_changed = old_blending != config.blending;

            if (blending_changed) {
                // We update our API's blending mode.
                self.api.blending = config.blending;
                // And indicate that we need to reinitialize our shaders.
                self.reinitialize_shaders = true;
                // And indicate that our swap chain targets need to
                // be re-created to account for the new blending mode.
                self.target_config_modified +%= 1;
            }

            // ROOTSHELL: the target's colorspace tag follows the config too.
            if (comptime @hasDecl(GraphicsAPI, "outputsSRGB")) {
                if (self.api.colorspace != config.colorspace) {
                    self.api.colorspace = config.colorspace;
                    self.target_config_modified +%= 1;
                }
            }
            self.syncOutputSpaceUniforms();

            if (custom_shaders_changed) {
                self.reinitialize_shaders = true;
            }
        }

        /// Set the HDR brightness-boost gain. 1.0 is neutral; values above 1.0
        /// drive fragment output past SDR white on the half-float EDR target.
        ///
        /// At gain 1.0 the render target stays 8-bit SDR with native blending, so
        /// the non-boosted path is identical to a build without this feature.
        /// Only when the gain crosses above 1.0 does the target/format/blending
        /// switch to the half-float extended-linear EDR path. That content/target
        /// swap happens inside a layer that is EDR-*capable* from birth
        /// (`Metal.init`), so it never performs the window-corrupting mid-life EDR
        /// *capability* transition.
        ///
        /// The swap can only run on a VISIBLE surface (an occluded surface's
        /// render thread is parked and cannot rebuild); for an occluded surface we
        /// just stash the gain and defer the swap to `reconcileBrightness` on the
        /// next visibility regain.
        ///
        /// EDR-only; guarded so non-Metal backends still compile (and no-op).
        pub fn setBrightness(self: *Self, gain: f32, visible: bool) void {
            if (comptime @hasDecl(GraphicsAPI, "setHDRBoost")) {
                self.draw_mutex.lockUncancelable(global.io());
                defer self.draw_mutex.unlock(global.io());

                self.uniforms.brightness_gain = std.math.clamp(gain, 1.0, 16.0);
                if (visible) self.reconcileHDRBoostLocked();
                self.markDirty();
            }
        }

        /// Apply an EDR target transition that the current gain requires but that
        /// was deferred while the surface was occluded. Called from the render
        /// thread's visibility handler on visibility regain.
        pub fn reconcileBrightness(self: *Self) void {
            if (comptime @hasDecl(GraphicsAPI, "setHDRBoost")) {
                self.draw_mutex.lockUncancelable(global.io());
                defer self.draw_mutex.unlock(global.io());
                self.reconcileHDRBoostLocked();
            }
        }

        /// ROOTSHELL: uniforms that depend on the applied target, not just the
        /// config. Colors skip the sRGB to P3 conversion on an sRGB target.
        fn syncOutputSpaceUniforms(self: *Self) void {
            if (comptime @hasDecl(GraphicsAPI, "outputsSRGB")) {
                self.uniforms.bools.use_display_p3 =
                    self.config.colorspace == .@"display-p3" or self.api.outputsSRGB();
                self.uniforms.bools.use_gamma_alpha =
                    self.api.blending.isLinear() and !self.api.hdr_boost;
            }
        }

        /// Engage/disengage the half-float EDR target to match the current gain
        /// (>1.0 = boosted). No-op when already in the right state. Caller must
        /// hold `draw_mutex` and must only call this for a VISIBLE surface,
        /// because it triggers a target/shader rebuild. EDR-only.
        fn reconcileHDRBoostLocked(self: *Self) void {
            if (comptime @hasDecl(GraphicsAPI, "setHDRBoost")) {
                const want = self.uniforms.brightness_gain > 1.0;
                if (self.api.hdr_boost == want) return;

                // Flip the format selector (8-bit SDR <-> half-float
                // extended-linear EDR). The layer's EDR capability is constant.
                self.api.setHDRBoost(want);

                // The extended-linear float target has no hardware sRGB
                // write-encode. Keep raw linear blending when requested and
                // use weight correction for Native and Linear Corrected.
                // Restore the exact SDR mode when the boost ends.
                if (want) {
                    self.uniforms.bools.use_linear_blending = true;
                    self.uniforms.bools.use_linear_correction = self.config.blending != .linear;
                } else {
                    self.uniforms.bools.use_linear_blending = self.config.blending.isLinear();
                    self.uniforms.bools.use_linear_correction = self.config.blending == .@"linear-corrected";
                }
                self.syncOutputSpaceUniforms();

                // Crossing 1.0 changes pixel format + colorspace: rebuild the
                // shaders and recreate each swap-chain frame's target.
                self.reinitialize_shaders = true;
                self.target_config_modified +%= 1;
            }
        }

        /// Resize the screen.
        pub fn setScreenSize(
            self: *Self,
            size: renderer.Size,
        ) void {
            self.draw_mutex.lockUncancelable(global.io());
            defer self.draw_mutex.unlock(global.io());

            self.size = size;
            self.updateScreenSizeUniforms();

            // Some graphics APIs need to manually update their viewport,
            // like OpenGL. Do so here.
            if (@hasDecl(GraphicsAPI, "setViewport")) {
                self.api.setViewport(self.size.screen.width, self.size.screen.height);
            }

            log.debug("screen size size={}", .{size});
        }

        /// Update uniforms that are based on the screen size.
        ///
        /// Caller must hold the draw mutex.
        fn updateScreenSizeUniforms(self: *Self) void {
            const terminal_size = self.size.terminal();

            // Blank space around the grid.
            const blank: renderer.Padding = self.size.screen.blankPadding(
                self.size.padding,
                .{
                    .columns = self.cells.size.columns,
                    .rows = self.cells.size.rows,
                },
                .{
                    .width = self.grid_metrics.cell_width,
                    .height = self.grid_metrics.cell_height,
                },
            ).add(self.size.padding);

            // Setup our uniforms
            self.uniforms.projection_matrix = @bitCast(math.ortho2d(
                -1 * @as(f32, @floatFromInt(self.size.padding.left)),
                @floatFromInt(terminal_size.width + self.size.padding.right),
                @floatFromInt(terminal_size.height + self.size.padding.bottom),
                -1 * @as(f32, @floatFromInt(self.size.padding.top)),
            ));
            self.uniforms.grid_padding = .{
                @floatFromInt(blank.top),
                @floatFromInt(blank.right),
                @floatFromInt(blank.bottom),
                @floatFromInt(blank.left),
            };
            self.uniforms.screen_size = .{
                @floatFromInt(self.size.screen.width),
                @floatFromInt(self.size.screen.height),
            };
        }

        /// Update the background image vertex buffer (CPU-side).
        ///
        /// This should be called if and when configs change that
        /// could affect the background image.
        ///
        /// Caller must hold the draw mutex.
        fn updateBgImageBuffer(self: *Self) void {
            self.bg_image_buffer = .{
                .opacity = self.config.bg_image_opacity,
                .info = .{
                    .position = switch (self.config.bg_image_position) {
                        .@"top-left" => .tl,
                        .@"top-center" => .tc,
                        .@"top-right" => .tr,
                        .@"center-left" => .ml,
                        .@"center-center", .center => .mc,
                        .@"center-right" => .mr,
                        .@"bottom-left" => .bl,
                        .@"bottom-center" => .bc,
                        .@"bottom-right" => .br,
                    },
                    .fit = switch (self.config.bg_image_fit) {
                        .contain => .contain,
                        .cover => .cover,
                        .stretch => .stretch,
                        .none => .none,
                    },
                    .repeat = self.config.bg_image_repeat,
                },
            };
            // Signal that the buffer was modified.
            self.bg_image_buffer_modified +%= 1;
        }

        /// Update custom shader uniforms that depend on terminal state.
        ///
        /// This should be called in `updateFrame` when terminal state changes.
        fn updateCustomShaderUniformsFromState(self: *Self) void {
            // We only need to do this if we have custom shaders.
            if (!self.has_custom_shaders) return;

            // Only update when terminal state is dirty.
            if (self.terminal_state.dirty == .false) return;

            const uniforms: *shadertoy.Uniforms = &self.custom_shader_uniforms;
            const colors: *const terminal.RenderState.Colors = &self.terminal_state.colors;

            // 256-color palette
            for (colors.palette, 0..) |color, i| {
                uniforms.palette[i] = .{
                    @as(f32, @floatFromInt(color.r)) / 255.0,
                    @as(f32, @floatFromInt(color.g)) / 255.0,
                    @as(f32, @floatFromInt(color.b)) / 255.0,
                    1.0,
                };
            }

            // Background color
            uniforms.background_color = .{
                @as(f32, @floatFromInt(colors.background.r)) / 255.0,
                @as(f32, @floatFromInt(colors.background.g)) / 255.0,
                @as(f32, @floatFromInt(colors.background.b)) / 255.0,
                1.0,
            };

            // Foreground color
            uniforms.foreground_color = .{
                @as(f32, @floatFromInt(colors.foreground.r)) / 255.0,
                @as(f32, @floatFromInt(colors.foreground.g)) / 255.0,
                @as(f32, @floatFromInt(colors.foreground.b)) / 255.0,
                1.0,
            };

            // Cursor color. Always set, or it would keep the last one when the
            // cursor starts to follow the text.
            uniforms.cursor_color = shaderColor(
                if (colors.cursor) |c|
                    .{ .color = .{ .r = c.r, .g = c.g, .b = c.b } }
                else
                    self.config.cursor_color orelse .@"cell-foreground",
                colors.foreground,
                colors.background,
            );

            // NOTE: the following could be optimized to follow a change in
            // config for a slight optimization however this is only 12 bytes
            // each being updated and likely isn't a cause for concern

            // Cursor text color
            if (self.config.cursor_text) |cursor_text| {
                uniforms.cursor_text = shaderColor(cursor_text, colors.foreground, colors.background);
            }

            // Selection background color
            if (self.config.selection_background) |selection_bg| {
                uniforms.selection_background_color = shaderColor(selection_bg, colors.foreground, colors.background);
            }

            // Selection foreground color
            if (self.config.selection_foreground) |selection_fg| {
                uniforms.selection_foreground_color = shaderColor(selection_fg, colors.foreground, colors.background);
            }

            // Cursor visibility
            uniforms.cursor_visible = @intFromBool(self.terminal_state.cursor.visible);

            // Cursor style
            const cursor_style: renderer.CursorStyle = .fromTerminal(
                if (self.config.cursor_style_lock)
                    self.config.cursor_style
                else
                    self.terminal_state.cursor.visual_style,
            );
            uniforms.previous_cursor_style = uniforms.current_cursor_style;
            uniforms.current_cursor_style = @as(i32, @backingInt(cursor_style));
        }

        /// ROOTSHELL-CURSOR: whether the inactive style leaves no cursor to
        /// draw. A password lock still shows.
        fn inactiveCursorHidden(self: *Self) bool {
            return !self.focused and
                self.config.cursor_style_unfocused == .hidden and
                self.cells.getCursorGlyph() == null;
        }

        /// ROOTSHELL-CURSOR: a configured color for custom shaders, which have
        /// no cell to follow. The colors that follow one get the defaults.
        fn shaderColor(
            color: configpkg.Config.TerminalColor,
            foreground: terminal.color.RGB,
            background: terminal.color.RGB,
        ) [4]f32 {
            const rgb = switch (color) {
                .color => |c| c.toTerminalRGB(),
                .@"cell-foreground" => foreground,
                .@"cell-background" => background,
            };
            return .{
                @as(f32, @floatFromInt(rgb.r)) / 255.0,
                @as(f32, @floatFromInt(rgb.g)) / 255.0,
                @as(f32, @floatFromInt(rgb.b)) / 255.0,
                1.0,
            };
        }

        /// Rebase without scheduling a trail. A pending animation still
        /// needs this clean frame to be submitted before it can retire.
        fn resetCursorTrail(self: *Self) void {
            const uniforms = &self.custom_shader_uniforms;
            uniforms.previous_cursor = uniforms.current_cursor;
            uniforms.previous_cursor_color = uniforms.current_cursor_color;
            if (self.cursor_animation_duration) |duration| {
                uniforms.cursor_change_time = uniforms.time - duration - 0.001;
            }
        }

        /// Update per-frame custom shader uniforms.
        ///
        /// This should be called exactly once per frame, inside `drawFrame`.
        fn updateCustomShaderUniformsForFrame(self: *Self, scrolling: bool) !void {
            // We only need to do this if we have custom shaders.
            if (!self.has_custom_shaders) return;

            const uniforms: *shadertoy.Uniforms = &self.custom_shader_uniforms;

            const now: std.Io.Timestamp = .now(global.io(), .awake);
            defer self.last_frame_time = now;
            const first_frame_time = self.first_frame_time orelse t: {
                self.first_frame_time = now;
                break :t now;
            };
            const last_frame_time = self.last_frame_time orelse now;

            const since_ns: f32 = @floatFromInt(first_frame_time.durationTo(now).nanoseconds);
            uniforms.time = since_ns / std.time.ns_per_s;

            const delta_ns: f32 = @floatFromInt(last_frame_time.durationTo(now).nanoseconds);
            uniforms.time_delta = delta_ns / std.time.ns_per_s;

            uniforms.frame += 1;

            const screen = self.size.screen;
            const padding = self.size.padding;
            const cell = self.size.cell;

            uniforms.resolution = .{
                @floatFromInt(screen.width),
                @floatFromInt(screen.height),
                1,
            };
            uniforms.channel_resolution[0] = .{
                @floatFromInt(screen.width),
                @floatFromInt(screen.height),
                1,
                0,
            };

            // ROOTSHELL-CURSOR: effects must not outlive a cursor that the
            // inactive style hides, nor trail from where it was afterwards.
            const cursor_hidden = self.inactiveCursorHidden() or
                (self.has_cursor_shader and self.cursor_effect_screen == null);
            const suppress_trail = cursor_hidden or (scrolling and self.cursor_effect != .none);
            if (self.cells.getCursorGlyph()) |cursor| {
                const cursor_width: f32 = @floatFromInt(cursor.glyph_size[0]);
                const cursor_height: f32 = @floatFromInt(cursor.glyph_size[1]);

                // Left edge of the cell the cursor is in.
                var pixel_x: f32 = @floatFromInt(
                    cursor.grid_pos[0] * cell.width + padding.left,
                );
                // Top edge, relative to the top of the
                // screen, of the cell the cursor is in. Grid rows above the
                // viewport (top inset) don't count.
                var pixel_y: f32 = @floatFromInt(
                    (cursor.grid_pos[1] -| self.grid_row_shift) * cell.height + padding.top,
                );

                // If +Y is up in our shaders, we need to flip the coordinate
                // so that it's instead the top edge of the cell relative to
                // the *bottom* of the screen.
                if (!GraphicsAPI.custom_shader_y_is_down) {
                    pixel_y = @as(f32, @floatFromInt(screen.height)) - pixel_y;
                }

                // Add the X bearing to get the -X (left) edge of the cursor.
                pixel_x += @floatFromInt(cursor.bearings[0]);

                // How we deal with the Y bearing depends on which direction
                // is "up", since we want our final `pixel_y` value to be the
                // +Y edge of the cursor.
                if (GraphicsAPI.custom_shader_y_is_down) {
                    // As a reminder, the Y bearing is the distance from the
                    // bottom of the cell to the top of the glyph, so to get
                    // the +Y edge we need to add the cell height, subtract
                    // the Y bearing, and add the glyph height to get the +Y
                    // (bottom) edge of the cursor.
                    pixel_y += @floatFromInt(cell.height);
                    pixel_y -= @floatFromInt(cursor.bearings[1]);
                    pixel_y += @floatFromInt(cursor.glyph_size[1]);
                } else {
                    // If the Y direction is reversed though, we instead want
                    // the *top* edge of the cursor, which means we just need
                    // to subtract the cell height and add the Y bearing.
                    pixel_y -= @floatFromInt(cell.height);
                    pixel_y += @floatFromInt(cursor.bearings[1]);
                }

                const new_cursor: [4]f32 = .{
                    pixel_x,
                    pixel_y,
                    cursor_width,
                    cursor_height,
                };
                const cursor_color: [4]f32 = .{
                    @as(f32, @floatFromInt(cursor.color[0])) / 255.0,
                    @as(f32, @floatFromInt(cursor.color[1])) / 255.0,
                    @as(f32, @floatFromInt(cursor.color[2])) / 255.0,
                    @as(f32, @floatFromInt(cursor.color[3])) / 255.0,
                };

                // With the rect, which outlives the glyph while it blinks off.
                if (comptime has_drawn_cursor) uniforms.cursor_radius = self.uniforms.cursor_radius;

                const moved = !std.meta.eql(new_cursor, uniforms.current_cursor);
                const color_changed = !std.meta.eql(cursor_color, uniforms.current_cursor_color);
                if (moved or color_changed) {
                    uniforms.previous_cursor_color = uniforms.current_cursor_color;
                    uniforms.current_cursor_color = cursor_color;
                }

                // Blinking changes the glyph alpha, but doesn't move a trail.
                if (moved or (self.cursor_effect == .none and color_changed)) {
                    uniforms.previous_cursor = uniforms.current_cursor;
                    uniforms.current_cursor = new_cursor;
                    const has_origin = uniforms.previous_cursor[3] > 0;
                    const visible_move = if (self.cursor_local) |kind| kind.animates(new_cursor, uniforms.previous_cursor) else true;
                    if (!suppress_trail and has_origin and visible_move and
                        cursorAnimationMayStart(self.config.custom_shader_animation, self.focused))
                    {
                        uniforms.cursor_change_time = uniforms.time;
                        self.cursor_animation_active = self.cursor_animation_duration != null;
                    } else if (!suppress_trail) {
                        self.resetCursorTrail();
                    }
                }
            } else if (suppress_trail) {
                // A cursor that left the viewport has no valid trail origin.
                uniforms.current_cursor = @splat(0);
            }

            // Rebase even if the glyph didn't change (e.g. rubber banding).
            if (suppress_trail) self.resetCursorTrail();

            // Completion of a finite effect is recorded after frame submission.
            // Updating uniforms alone must never consume its final redraw.

            // Update focus uniforms
            uniforms.focus = @intFromBool(self.focused);

            // If we need to update the time our focus state changed
            // then update it to our current frame time. This may not be
            // exactly correct since it is frame time, not exact focus
            // time, but focus time on its own isn't exactly correct anyways
            // since it comes async from a message.
            if (self.custom_shader_focused_changed and self.focused) {
                uniforms.time_focus = uniforms.time;
                self.custom_shader_focused_changed = false;
            }
        }

        /// Build the overlay as configured. Returns null if there is no
        /// overlay currently configured.
        fn rebuildOverlay(
            self: *Self,
            features: []const Overlay.Feature,
        ) Overlay.InitError!void {
            const alloc = self.alloc;

            // If we have no features enabled, don't build an overlay.
            // If we had a previous overlay, deallocate it.
            if (features.len == 0) {
                if (self.overlay) |*old| {
                    old.deinit(alloc);
                    self.overlay = null;
                }

                return;
            }

            // If we had a previous overlay, clear it. Otherwise, init.
            const overlay: *Overlay = overlay: {
                if (self.overlay) |*v| existing: {
                    // Verify that our overlay size matches our screen
                    // size as we know it now. If not, deinit and reinit.
                    // Note: these intCasts are always safe because z2d
                    // stores as i32 but we always init with a u32.
                    const width: u32 = @intCast(v.surface.getWidth());
                    const height: u32 = @intCast(v.surface.getHeight());
                    const term_size = self.size.terminal();
                    if (width != term_size.width or
                        height != term_size.height) break :existing;

                    // We also depend on cell size.
                    if (v.cell_size.width != self.size.cell.width or
                        v.cell_size.height != self.size.cell.height) break :existing;

                    // Everything matches, so we can just reset the surface
                    // and redraw.
                    v.reset();
                    break :overlay v;
                }

                // If we reached this point we want to reset our overlay.
                if (self.overlay) |*v| {
                    v.deinit(alloc);
                    self.overlay = null;
                }

                assert(self.overlay == null);
                const new: Overlay = try .init(alloc, self.size);
                self.overlay = new;
                break :overlay &self.overlay.?;
            };
            overlay.applyFeatures(
                alloc,
                &self.terminal_state,
                features,
            );
        }

        const PreeditRange = struct {
            y: terminal.size.CellCountInt,
            x: [2]terminal.size.CellCountInt,
            cp_offset: usize,
        };

        /// Convert the terminal state to GPU cells stored in CPU memory. These
        /// are then synced to the GPU in the next frame. This only updates CPU
        /// memory and doesn't touch the GPU.
        ///
        /// This requires the draw mutex.
        ///
        /// Dirty state on terminal state won't be reset by this.
        fn rebuildCells(
            self: *Self,
            preedit: ?renderer.State.Preedit,
            cursor_style_: ?renderer.CursorStyle,
            links: *const terminal.RenderState.CellSet,
        ) Allocator.Error!void {
            const state: *terminal.RenderState = &self.terminal_state;

            // ROOTSHELL: smooth scrolling draws the overscan rows below the
            // viewport too, so the cell grid covers all of them.
            const render_rows: terminal.size.CellCountInt = @intCast(state.renderRows());

            const grid_size_diff =
                self.cells.size.rows != render_rows or
                self.cells.size.columns != state.cols;

            if (grid_size_diff) {
                var new_size = self.cells.size;
                new_size.rows = render_rows;
                new_size.columns = state.cols;
                try self.cells.resize(self.alloc, new_size);

                // ROOTSHELL-DAMAGE: one fingerprint per row. The grid has
                // already changed size, so a failure here must not abort:
                // noteDamage reads a wrong length as full damage.
                self.row_prints_valid = false;
                if (self.alloc.realloc(self.row_prints, new_size.rows)) |prints| {
                    self.row_prints = prints;
                } else |_| {}

                // Update our uniforms accordingly, otherwise
                // our background cells will be out of place.
                self.uniforms.grid_size = .{ new_size.columns, new_size.rows };
            }

            const rebuild = state.dirty == .full or grid_size_diff;
            if (rebuild) {
                // If we are doing a full rebuild, then we clear the entire cell buffer.
                self.cells.reset();

                // We also reset our padding extension depending on the screen type
                switch (self.config.padding_color) {
                    .background => {},

                    // For extension, assume we are extending in all directions.
                    // For "extend" this may be disabled due to heuristics below.
                    .extend, .@"extend-always" => {
                        self.uniforms.padding_extend = .{
                            .up = true,
                            .down = true,
                            .left = true,
                            .right = true,
                        };
                    },
                }
            }

            // From this point on we never fail. We produce some kind of
            // working terminal state, even if incorrect.
            errdefer comptime unreachable;

            // ROOTSHELL-DAMAGE: the rows rebuilt below, to compare afterwards.
            var touched: TouchedRows = .empty;

            // Get our row data from our state
            const row_data = state.row_data.slice();
            const row_raws = row_data.items(.raw);
            const row_cells = row_data.items(.cells);
            const row_dirty = row_data.items(.dirty);
            const row_selection = row_data.items(.selection);
            const row_highlights = row_data.items(.highlights);

            // If our cell contents buffer is shorter than the screen viewport,
            // we render the rows that fit, starting from the bottom. If instead
            // the viewport is shorter than the cell contents buffer, we align
            // the top of the viewport with the top of the contents buffer.
            const row_len: usize = @min(
                render_rows,
                self.cells.size.rows,
            );

            // ROOTSHELL: grid rows are row_data indices. Rows above the
            // viewport (top inset) come first; uncaptured ones stay blank.
            const vp_start: terminal.size.CellCountInt = @intCast(state.viewportStart());
            const row_start: usize = @min(state.rowDataRange().start, row_len);

            // Determine our x/y range for preedit. We don't want to render anything
            // here because we will render the preedit separately.
            const preedit_range: ?PreeditRange = if (preedit) |preedit_v| preedit: {
                // We base the preedit on the position of the cursor in the
                // viewport. If the cursor isn't visible in the viewport we
                // don't show it.
                const cursor_vp = state.cursor.viewport orelse
                    break :preedit null;

                // If our preedit row isn't dirty then we don't need the
                // preedit range. This also avoids an issue later where we
                // unconditionally add preedit cells when this is set.
                if (!rebuild and !row_dirty[vp_start + cursor_vp.y]) break :preedit null;

                const range = preedit_v.range(
                    cursor_vp.x,
                    state.cols - 1,
                );
                break :preedit .{
                    .y = vp_start + @as(terminal.size.CellCountInt, @intCast(cursor_vp.y)),
                    .x = .{ range.start, range.end },
                    .cp_offset = range.cp_offset,
                };
            } else null;

            for (
                row_start..,
                row_raws[row_start..row_len],
                row_cells[row_start..row_len],
                row_dirty[row_start..row_len],
                row_selection[row_start..row_len],
                row_highlights[row_start..row_len],
            ) |y_usize, row, *cells, *dirty, selection, *highlights| {
                const y: terminal.size.CellCountInt = @intCast(y_usize);

                if (!rebuild) {
                    // Only rebuild if we are doing a full rebuild or this row is dirty.
                    if (!dirty.*) continue;

                    // Clear the cells if the row is dirty
                    self.cells.clear(y);
                    if (y < damagepkg.max_rows) touched.set(y);
                }

                // Unmark the dirty state in our render state.
                dirty.* = false;

                self.rebuildRow(
                    y,
                    row,
                    cells,
                    preedit_range,
                    selection,
                    highlights,
                    links,
                ) catch |err| {
                    // This should never happen except under exceptional
                    // scenarios. In this case, we don't want to corrupt
                    // our render state so just clear this row and keep
                    // trying to finish it out.
                    log.warn("error building row y={} err={}", .{ y, err });
                    self.cells.clear(y);
                };
            }

            self.updateCursorLine();

            // Setup our cursor rendering information.
            cursor: {
                // Clear our cursor by default.
                self.cells.setCursor(null, null, null);
                self.resetDrawnCursor();
                self.uniforms.cursor_pos = .{
                    std.math.maxInt(u16),
                    std.math.maxInt(u16),
                };

                // If the cursor isn't visible on the viewport, don't show
                // a cursor. Otherwise, get our cursor cell, because we may
                // need it for styling.
                const cursor_vp = state.cursor.viewport orelse break :cursor;
                const cursor_style: terminal.Style = cursor_style: {
                    const cells = state.row_data.items(.cells);
                    const cell = cells[vp_start + cursor_vp.y].get(cursor_vp.x);
                    break :cursor_style if (cell.raw.hasStyling())
                        cell.style
                    else
                        .{};
                };

                // If we have preedit text, we don't setup a cursor
                if (preedit != null) break :cursor;

                // If there isn't a cursor visual style requested then
                // we don't render a cursor.
                const style = cursor_style_ orelse break :cursor;

                // Determine the cursor color.
                const wanted_color = cursor_color: {
                    // If an explicit cursor color was set by OSC 12, use that.
                    if (state.colors.cursor) |v| break :cursor_color v;

                    // Use our configured color if specified
                    if (self.config.cursor_color) |v| switch (v) {
                        .color => |color| break :cursor_color color.toTerminalRGB(),

                        inline .@"cell-foreground",
                        .@"cell-background",
                        => |_, tag| {
                            const fg_style = cursor_style.fg(.{
                                .default = state.colors.foreground,
                                .palette = &state.colors.palette,
                                .bold = self.config.bold_color,
                            });
                            const bg_style = cursor_style.bg(
                                &state.cursor.cell,
                                &state.colors.palette,
                            ) orelse state.colors.background;

                            break :cursor_color switch (tag) {
                                .color => unreachable,
                                .@"cell-foreground" => if (cursor_style.flags.inverse)
                                    bg_style
                                else
                                    fg_style,
                                .@"cell-background" => if (cursor_style.flags.inverse)
                                    fg_style
                                else
                                    bg_style,
                            };
                        },
                    };

                    break :cursor_color state.colors.foreground;
                };

                // ROOTSHELL-CURSOR: one that would vanish takes the color of
                // the text instead, and the text the color of the cell.
                const visible: ?VisibleCursor = if (self.config.cursor_auto_contrast)
                    self.visibleCursor(wanted_color, cursor_style, vp_start + cursor_vp.y, cursor_vp.x)
                else
                    null;
                const cursor_color = if (visible) |v| v.cursor else wanted_color;

                self.addCursor(
                    &state.cursor,
                    style,
                    cursor_color,
                );

                // If the cursor is visible then we set our uniforms.
                // ROOTSHELL-CURSOR: a faded one is too faint to read inverted
                // text on.
                if (style == .block and self.focused) {
                    const wide = state.cursor.cell.wide;

                    self.uniforms.cursor_pos = .{
                        // If we are a spacer tail of a wide cell, our cursor needs
                        // to move back one cell. The saturate is to ensure we don't
                        // overflow but this shouldn't happen with well-formed input.
                        switch (wide) {
                            .narrow, .spacer_head, .wide => cursor_vp.x,
                            .spacer_tail => cursor_vp.x -| 1,
                        },
                        @intCast(vp_start + cursor_vp.y),
                    };

                    self.uniforms.bools.cursor_wide = switch (wide) {
                        .narrow, .spacer_head => false,
                        .wide, .spacer_tail => true,
                    };

                    const uniform_color = if (visible) |v| v.text else if (self.config.cursor_text) |txt| blk: {
                        // If cursor-text is set, then compute the correct color.
                        // Otherwise, use the background color.
                        if (txt == .color) {
                            // Use the color set by cursor-text, if any.
                            break :blk txt.color.toTerminalRGB();
                        }

                        const fg_style = cursor_style.fg(.{
                            .default = state.colors.foreground,
                            .palette = &state.colors.palette,
                            .bold = self.config.bold_color,
                        });
                        const bg_style = cursor_style.bg(
                            &state.cursor.cell,
                            &state.colors.palette,
                        ) orelse state.colors.background;

                        break :blk switch (txt) {
                            // If the cell is reversed, use the opposite cell color instead.
                            .@"cell-foreground" => if (cursor_style.flags.inverse)
                                bg_style
                            else
                                fg_style,
                            .@"cell-background" => if (cursor_style.flags.inverse)
                                fg_style
                            else
                                bg_style,
                            else => unreachable,
                        };
                    } else state.colors.background;

                    self.uniforms.cursor_color = .{
                        uniform_color.r,
                        uniform_color.g,
                        uniform_color.b,
                        255,
                    };
                }
            }

            // Setup our preedit text.
            if (preedit) |preedit_v| preedit: {
                const range = preedit_range orelse break :preedit;
                var x = range.x[0];
                for (preedit_v.codepoints[range.cp_offset..]) |cp| {
                    self.addPreeditCell(
                        cp,
                        .{ .x = x, .y = range.y },
                        state.colors.foreground,
                    ) catch |err| {
                        log.warn("error building preedit cell, will be invalid x={} y={}, err={}", .{
                            x,
                            range.y,
                            err,
                        });
                    };

                    x += if (cp.wide) 2 else 1;
                }
            }

            // ROOTSHELL-DAMAGE: after the cursor and preedit, which add cells.
            self.noteDamage(rebuild, &touched);

            // Update that our cells rebuilt
            self.cells_rebuilt = true;
            perfpkg.Counters.add(&self.perf.updates, 1);

            // Log some things
            // log.debug("rebuildCells complete cached_runs={}", .{
            //     self.font_shaper_cache.count(),
            // });
        }

        const TouchedRows = std.StaticBitSet(damagepkg.max_rows);

        /// ROOTSHELL-DAMAGE: compare the rows just rebuilt, and the cursor,
        /// with what was built before, and record what really changed. A
        /// row rewritten with the same content is not damage.
        fn noteDamage(self: *Self, rebuild: bool, touched: *const TouchedRows) void {
            const rows: usize = self.cells.size.rows;
            if (rows != self.row_prints.len or
                rows + 2 != self.cells.fg_rows.len or
                rows > damagepkg.max_rows or
                perfpkg.flags().no_tracking)
            {
                // Rows drawn from here on are not fingerprinted.
                self.row_prints_valid = false;
                self.damage.markFull();
                return;
            }

            if (rebuild or !self.row_prints_valid) {
                self.row_prints_valid = true;
                for (self.row_prints, 0..) |*print, y| print.* = self.rowPrint(y);
                self.cursor_print = self.cursorPrint();
                self.damage.markFull();
                return;
            }

            var it = touched.iterator(.{});
            while (it.next()) |y| {
                if (y >= rows) break;
                const old = self.row_prints[y];
                const new = self.rowPrint(y);
                self.row_prints[y] = new;
                if (std.meta.eql(old, new)) continue;
                new.damage(old, y, rows, &self.damage);
            }

            // The cursor moves and blinks without dirtying a row.
            const old = self.cursor_print;
            const new = self.cursorPrint();
            self.cursor_print = new;
            if (!std.meta.eql(old, new)) {
                if (old.rows) |span| self.damage.mark(span.lo, span.hi, rows);
                if (new.rows) |span| self.damage.mark(span.lo, span.hi, rows);
            }
        }

        /// The bytes of a text cell that hold data. The rest is padding,
        /// which is not initialized and must stay out of the hash.
        const cell_text_data_len = len: {
            const T = shaderpkg.CellText;
            const len = @offsetOf(T, "bools") + @sizeOf(@FieldType(T, "bools"));
            assert(len == 30);
            break :len len;
        };

        /// Folds one text cell into a row's fingerprint.
        fn printCell(
            self: *const Self,
            hasher: *std.hash.Wyhash,
            print: *damagepkg.Fingerprint,
            cell: *const shaderpkg.CellText,
        ) void {
            hasher.update(std.mem.asBytes(cell)[0..cell_text_data_len]);

            // The quad as the vertex shader places it, relative to its row.
            const cell_height = self.grid_metrics.cell_height;
            const top = @as(i64, cell_height) - cell.bearings[1];
            print.extend(top, top + cell.glyph_size[1], cell_height);
        }

        fn rowPrint(self: *const Self, y: usize) damagepkg.Fingerprint {
            const cols: usize = self.cells.size.columns;
            var hasher: std.hash.Wyhash = .init(0);
            hasher.update(std.mem.sliceAsBytes(self.cells.bg_cells[y * cols ..][0..cols]));
            var print: damagepkg.Fingerprint = .{};
            for (self.cells.fg_rows[y + 1].items) |*cell| self.printCell(&hasher, &print, cell);
            print.hash = hasher.final();
            return print;
        }

        /// The cursor's own cells, the uniforms that recolor the glyph under
        /// it, and the rows either one reaches.
        fn cursorPrint(self: *const Self) CursorPrint {
            const rows: usize = self.cells.size.rows;
            var hasher: std.hash.Wyhash = .init(0);
            var lo: usize = std.math.maxInt(usize);
            var hi: usize = 0;

            for ([_]usize{ 0, rows + 1 }) |list| {
                for (self.cells.fg_rows[list].items) |*cell| {
                    var print: damagepkg.Fingerprint = .{};
                    self.printCell(&hasher, &print, cell);
                    const y: usize = cell.grid_pos[1];
                    lo = @min(lo, y -| print.above);
                    hi = @max(hi, y + print.below);
                }
            }

            const pos = self.uniforms.cursor_pos;
            if (pos[1] < rows) {
                hasher.update(std.mem.asBytes(&pos));
                hasher.update(std.mem.asBytes(&self.uniforms.cursor_color));
                hasher.update(&.{@intFromBool(self.uniforms.bools.cursor_wide)});
                const print = self.row_prints[pos[1]];
                lo = @min(lo, @as(usize, pos[1]) -| print.above);
                hi = @max(hi, @as(usize, pos[1]) + print.below);
            }

            // ROOTSHELL-CURSOR: its cells and row cover everything these draw.
            if (comptime has_drawn_cursor) {
                hasher.update(std.mem.asBytes(&self.uniforms.cursor_rect));
                hasher.update(std.mem.asBytes(&self.uniforms.cursor_radius));
                hasher.update(std.mem.asBytes(&self.uniforms.cursor_thickness));
                hasher.update(std.mem.asBytes(&self.uniforms.cursor_shadow));
                hasher.update(std.mem.asBytes(&self.uniforms.cursor_shape));
                const line = self.uniforms.cursor_line_row;
                if (line < rows) {
                    hasher.update(std.mem.asBytes(&line));
                    hasher.update(std.mem.asBytes(&self.uniforms.cursor_line_color));
                    lo = @min(lo, line);
                    hi = @max(hi, line);
                }
            }

            return .{
                .hash = hasher.final(),
                .rows = if (lo > hi) null else .{
                    .lo = @intCast(@min(lo, damagepkg.max_rows - 1)),
                    .hi = @intCast(@min(hi, damagepkg.max_rows - 1)),
                },
            };
        }

        fn rebuildRow(
            self: *Self,
            y: terminal.size.CellCountInt,
            row: terminal.page.Row,
            cells: *std.MultiArrayList(terminal.RenderState.Cell),
            preedit_range: ?PreeditRange,
            selection: ?[2]terminal.size.CellCountInt,
            highlights: *const std.ArrayList(terminal.RenderState.Highlight),
            links: *const terminal.RenderState.CellSet,
        ) !void {
            const state = &self.terminal_state;

            // If our viewport is wider than our cell contents buffer,
            // we still only process cells up to the width of the buffer.
            const cells_slice = cells.slice();
            const cells_len = @min(cells_slice.len, self.cells.size.columns);
            const cells_raw = cells_slice.items(.raw);
            const cells_style = cells_slice.items(.style);

            // On primary screen, we still apply vertical padding
            // extension under certain conditions we feel are safe.
            //
            // This helps make some scenarios look better while
            // avoiding scenarios we know do NOT look good.
            switch (self.config.padding_color) {
                // These already have the correct values set above.
                .background, .@"extend-always" => {},

                // Apply heuristics for padding extension.
                .extend => if (y == 0) {
                    self.uniforms.padding_extend.up = !rowNeverExtendBg(
                        row,
                        cells_raw,
                        cells_style,
                        &state.colors.palette,
                        state.colors.background,
                    );
                } else if (y == self.cells.size.rows - 1) {
                    self.uniforms.padding_extend.down = !rowNeverExtendBg(
                        row,
                        cells_raw,
                        cells_style,
                        &state.colors.palette,
                        state.colors.background,
                    );
                },
            }

            // Iterator of runs for shaping.
            var run_iter_opts: font.shape.RunOptions = .{
                .grid = self.font_grid,
                .cells = cells_slice,
                .selection = if (selection) |s| s else null,

                // We want to do font shaping as long as the cursor is
                // visible on this viewport.
                .cursor_x = cursor_x: {
                    const vp = state.cursor.viewport orelse break :cursor_x null;
                    if (state.viewportStart() + vp.y != y) break :cursor_x null;
                    break :cursor_x vp.x;
                },
            };
            run_iter_opts.applyBreakConfig(self.config.font_shaping_break);
            var run_iter = self.font_shaper.runIterator(run_iter_opts);
            var shaper_run: ?font.shape.TextRun = try run_iter.next(self.alloc);
            var shaper_cells: ?[]const font.shape.Cell = null;
            var shaper_cells_i: usize = 0;

            for (
                0..,
                cells_raw[0..cells_len],
                cells_style[0..cells_len],
            ) |x, *cell, *managed_style| {
                // If this cell falls within our preedit range then we
                // skip this because preedits are setup separately.
                if (preedit_range) |range| preedit: {
                    // We're not on the preedit line, no actions necessary.
                    if (range.y != y) break :preedit;
                    // We're before the preedit range, no actions necessary.
                    if (x < range.x[0]) break :preedit;
                    // We're in the preedit range, skip this cell.
                    if (x <= range.x[1]) continue;
                    // After exiting the preedit range we need to catch
                    // the run position up because of the missed cells.
                    // In all other cases, no action is necessary.
                    if (x != range.x[1] + 1) break :preedit;

                    // Step the run iterator until we find a run that ends
                    // after the current cell, which will be the soonest run
                    // that might contain glyphs for our cell.
                    while (shaper_run) |run| {
                        if (run.offset + run.cells > x) break;
                        shaper_run = try run_iter.next(self.alloc);
                        shaper_cells = null;
                        shaper_cells_i = 0;
                    }

                    const run = shaper_run orelse break :preedit;

                    // If we haven't shaped this run, do so now.
                    shaper_cells = shaper_cells orelse
                        // Try to read the cells from the shaping cache if we can.
                        self.font_shaper_cache.get(run) orelse
                        cache: {
                            // Otherwise we have to shape them.
                            const new_cells = try self.font_shaper.shape(run);

                            // Try to cache them. If caching fails for any reason we
                            // continue because it is just a performance optimization,
                            // not a correctness issue.
                            self.font_shaper_cache.put(
                                self.alloc,
                                run,
                                new_cells,
                            ) catch |err| {
                                log.warn(
                                    "error caching font shaping results err={}",
                                    .{err},
                                );
                            };

                            // The cells we get from direct shaping are always owned
                            // by the shaper and valid until the next shaping call so
                            // we can safely use them.
                            break :cache new_cells;
                        };

                    // Advance our index until we reach or pass
                    // our current x position in the shaper cells.
                    const shaper_cells_unwrapped = shaper_cells.?;
                    while (run.offset + shaper_cells_unwrapped[shaper_cells_i].x < x) {
                        shaper_cells_i += 1;
                    }
                }

                const wide = cell.wide;
                const style: terminal.Style = if (cell.hasStyling())
                    managed_style.*
                else
                    .{};

                // True if this cell is selected
                const selected: enum {
                    false,
                    selection,
                    search,
                    search_selected,
                } = selected: {
                    // Order below matters for precedence.

                    // Selection should take the highest precedence.
                    const x_compare = if (wide == .spacer_tail)
                        x -| 1
                    else
                        x;
                    if (selection) |sel| {
                        if (x_compare >= sel[0] and
                            x_compare <= sel[1]) break :selected .selection;
                    }

                    // If we're highlighted, then we're selected. In the
                    // future we want to use a different style for this
                    // but this to get started.
                    for (highlights.items) |hl| {
                        if (x_compare >= hl.range[0] and
                            x_compare <= hl.range[1])
                        {
                            const tag: HighlightTag = @fromBackingInt(hl.tag);
                            break :selected switch (tag) {
                                .search_match => .search,
                                .search_match_selected => .search_selected,
                            };
                        }
                    }

                    break :selected .false;
                };

                // The `_style` suffixed values are the colors based on
                // the cell style (SGR), before applying any additional
                // configuration, inversions, selections, etc.
                const bg_style = style.bg(
                    cell,
                    &state.colors.palette,
                );
                const fg_style = style.fg(.{
                    .default = state.colors.foreground,
                    .palette = &state.colors.palette,
                    .bold = self.config.bold_color,
                });

                // The final background color for the cell.
                const bg = switch (selected) {
                    // If we have an explicit selection background color
                    // specified in the config, use that.
                    //
                    // If no configuration, then our selection background
                    // is our foreground color.
                    .selection => if (self.config.selection_background) |v| switch (v) {
                        .color => |color| color.toTerminalRGB(),
                        .@"cell-foreground" => if (style.flags.inverse) bg_style else fg_style,
                        .@"cell-background" => if (style.flags.inverse) fg_style else bg_style,
                    } else state.colors.foreground,

                    .search => switch (self.config.search_background) {
                        .color => |color| color.toTerminalRGB(),
                        .@"cell-foreground" => if (style.flags.inverse) bg_style else fg_style,
                        .@"cell-background" => if (style.flags.inverse) fg_style else bg_style,
                    },

                    .search_selected => switch (self.config.search_selected_background) {
                        .color => |color| color.toTerminalRGB(),
                        .@"cell-foreground" => if (style.flags.inverse) bg_style else fg_style,
                        .@"cell-background" => if (style.flags.inverse) fg_style else bg_style,
                    },

                    // Not selected
                    .false => if (style.flags.inverse != isCovering(cell.codepoint()))
                        // Two cases cause us to invert (use the fg color as the bg)
                        // - The "inverse" style flag.
                        // - A "covering" glyph; we use fg for bg in that
                        //   case to help make sure that padding extension
                        //   works correctly.
                        //
                        // If one of these is true (but not the other)
                        // then we use the fg style color for the bg.
                        fg_style
                    else
                        // Otherwise they cancel out.
                        bg_style,
                };

                var fg = fg: {
                    // Our happy-path non-selection background color
                    // is our style or our configured defaults.
                    const final_bg = bg_style orelse state.colors.background;

                    // Whether we need to use the bg color as our fg color:
                    // - Cell is selected, inverted, and set to cell-foreground
                    // - Cell is selected, not inverted, and set to cell-background
                    // - Cell is inverted and not selected
                    break :fg switch (selected) {
                        .selection => if (self.config.selection_foreground) |v| switch (v) {
                            .color => |color| color.toTerminalRGB(),
                            .@"cell-foreground" => if (style.flags.inverse) final_bg else fg_style,
                            .@"cell-background" => if (style.flags.inverse) fg_style else final_bg,
                        } else state.colors.background,

                        .search => switch (self.config.search_foreground) {
                            .color => |color| color.toTerminalRGB(),
                            .@"cell-foreground" => if (style.flags.inverse) final_bg else fg_style,
                            .@"cell-background" => if (style.flags.inverse) fg_style else final_bg,
                        },

                        .search_selected => switch (self.config.search_selected_foreground) {
                            .color => |color| color.toTerminalRGB(),
                            .@"cell-foreground" => if (style.flags.inverse) final_bg else fg_style,
                            .@"cell-background" => if (style.flags.inverse) fg_style else final_bg,
                        },

                        .false => if (style.flags.inverse)
                            final_bg
                        else
                            fg_style,
                    };
                };

                // Foreground alpha for this cell.
                const original_alpha: u8 = if (style.flags.faint) self.config.faint_opacity else 255;
                var alpha = original_alpha;

                // Set the cell's background color.
                const cell_bg_alpha = blk: {
                    const rgb = bg orelse state.colors.background;

                    // Determine our background alpha. If we have transparency configured
                    // then this is dynamic depending on some situations. This is all
                    // in an attempt to make transparency look the best for various
                    // situations. See inline comments.
                    const bg_alpha: u8 = bg_alpha: {
                        const default: u8 = 255;

                        // Cells that are selected should be fully opaque.
                        if (selected != .false) break :bg_alpha default;

                        // Cells that are reversed should be fully opaque.
                        if (style.flags.inverse) break :bg_alpha default;

                        // If the user requested to have opacity on all cells, apply it.
                        if (self.config.background_opacity_cells and bg_style != null) {
                            var opacity: f64 = @floatFromInt(default);
                            opacity *= self.config.background_opacity;
                            break :bg_alpha @intFromFloat(opacity);
                        }

                        // Cells that have an explicit bg color should be fully opaque.
                        if (bg_style != null) break :bg_alpha default;

                        // Otherwise, we won't draw the bg for this cell,
                        // we'll let the already-drawn background color
                        // show through.
                        break :bg_alpha 0;
                    };

                    self.cells.bgCell(y, x).* = .{
                        rgb.r, rgb.g, rgb.b, bg_alpha,
                    };
                    break :blk bg_alpha;
                };

                // If the invisible flag is set on this cell then we
                // don't need to render any foreground elements, so
                // we just skip all glyphs with this x coordinate.
                //
                // NOTE: This behavior matches xterm. Some other terminal
                // emulators, e.g. Alacritty, still render text decorations
                // and only make the text itself invisible. The decision
                // has been made here to match xterm's behavior for this.
                if (style.flags.invisible) {
                    continue;
                }

                // Give links a single underline, unless they already have
                // an underline, in which case use a double underline to
                // distinguish them.
                const underline: terminal.Attribute.Underline = underline: {
                    // Links use viewport rows; rows above it have none.
                    if (y >= state.viewportStart() and links.contains(.{
                        .x = @intCast(x),
                        .y = @intCast(y - state.viewportStart()),
                    })) {
                        break :underline if (style.flags.underline == .single)
                            .double
                        else
                            .single;
                    }
                    break :underline style.flags.underline;
                };

                // Resolve after selection, inversion and concealment. Keep
                // decoration colors in sync, except for explicit SGR 58 ink.
                if (self.config.improve_text_contrast and contrast.eligible(cell.codepoint())) {
                    const space: contrast.Space = .{
                        // The shader flag also means "skip conversion" on
                        // an sRGB target. Use the source primaries here.
                        .p3 = self.config.colorspace == .@"display-p3",
                        .linear_blend = self.uniforms.bools.use_linear_blending,
                    };
                    const effective_bg = space.composite(.{
                        .rgb = bg orelse state.colors.background,
                        .alpha = cell_bg_alpha,
                    }, state.colors.background);
                    const ink = self.contrast_cache.resolve(.{ .rgb = fg, .alpha = alpha }, effective_bg, space);
                    fg = ink.rgb;
                    alpha = ink.alpha;
                }

                // We draw underlines first so that they layer underneath text.
                // This improves readability when a colored underline is used
                // which intersects parts of the text (descenders).
                const underline_color = if (underline != .none) style.underlineColor(&state.colors.palette) else null;
                if (underline != .none) self.addUnderline(
                    @intCast(x),
                    @intCast(y),
                    underline,
                    underline_color orelse fg,
                    if (underline_color != null) original_alpha else alpha,
                ) catch |err| {
                    log.warn(
                        "error adding underline to cell, will be invalid x={} y={}, err={}",
                        .{ x, y, err },
                    );
                };

                if (style.flags.overline) self.addOverline(@intCast(x), @intCast(y), fg, alpha) catch |err| {
                    log.warn(
                        "error adding overline to cell, will be invalid x={} y={}, err={}",
                        .{ x, y, err },
                    );
                };

                // If we're at or past the end of our shaper run then
                // we need to get the next run from the run iterator.
                if (shaper_cells != null and shaper_cells_i >= shaper_cells.?.len) {
                    shaper_run = try run_iter.next(self.alloc);
                    shaper_cells = null;
                    shaper_cells_i = 0;
                }

                if (shaper_run) |run| glyphs: {
                    // If we haven't shaped this run yet, do so.
                    shaper_cells = shaper_cells orelse
                        // Try to read the cells from the shaping cache if we can.
                        self.font_shaper_cache.get(run) orelse
                        cache: {
                            // Otherwise we have to shape them.
                            const new_cells = try self.font_shaper.shape(run);

                            // Try to cache them. If caching fails for any reason we
                            // continue because it is just a performance optimization,
                            // not a correctness issue.
                            self.font_shaper_cache.put(
                                self.alloc,
                                run,
                                new_cells,
                            ) catch |err| {
                                log.warn(
                                    "error caching font shaping results err={}",
                                    .{err},
                                );
                            };

                            // The cells we get from direct shaping are always owned
                            // by the shaper and valid until the next shaping call so
                            // we can safely use them.
                            break :cache new_cells;
                        };

                    const shaped_cells = shaper_cells orelse break :glyphs;

                    // If there are no shaper cells for this run, ignore it.
                    // This can occur for runs of empty cells, and is fine.
                    if (shaped_cells.len == 0) break :glyphs;

                    // If we encounter a shaper cell to the left of the current
                    // cell then we have some problems. This logic relies on x
                    // position monotonically increasing.
                    assert(run.offset + shaped_cells[shaper_cells_i].x >= x);

                    // NOTE: An assumption is made here that a single cell will never
                    // be present in more than one shaper run. If that assumption is
                    // violated, this logic breaks.

                    while (shaper_cells_i < shaped_cells.len and
                        run.offset + shaped_cells[shaper_cells_i].x == x) : ({
                        shaper_cells_i += 1;
                    }) {
                        self.addGlyph(
                            @intCast(x),
                            @intCast(y),
                            state.cols,
                            cells_raw,
                            shaped_cells[shaper_cells_i],
                            shaper_run.?,
                            fg,
                            alpha,
                        ) catch |err| {
                            log.warn(
                                "error adding glyph to cell, will be invalid x={} y={}, err={}",
                                .{ x, y, err },
                            );
                        };
                    }
                }

                // Finally, draw a strikethrough if necessary.
                if (style.flags.strikethrough) self.addStrikethrough(
                    @intCast(x),
                    @intCast(y),
                    fg,
                    alpha,
                ) catch |err| {
                    log.warn(
                        "error adding strikethrough to cell, will be invalid x={} y={}, err={}",
                        .{ x, y, err },
                    );
                };
            }
        }

        /// Add an underline decoration to the specified cell
        fn addUnderline(
            self: *Self,
            x: terminal.size.CellCountInt,
            y: terminal.size.CellCountInt,
            style: terminal.Attribute.Underline,
            color: terminal.color.RGB,
            alpha: u8,
        ) !void {
            const sprite: font.Sprite = switch (style) {
                .none => unreachable,
                .single => .underline,
                .double => .underline_double,
                .dotted => .underline_dotted,
                .dashed => .underline_dashed,
                .curly => .underline_curly,
            };

            const render = try self.font_grid.renderGlyph(
                self.alloc,
                font.sprite_index,
                @backingInt(sprite),
                .{
                    .cell_width = 1,
                    .grid_metrics = self.grid_metrics,
                },
            );

            try self.cells.add(self.alloc, .underline, .{
                .atlas = .grayscale,
                .grid_pos = .{ @intCast(x), @intCast(y) },
                .color = .{ color.r, color.g, color.b, alpha },
                .glyph_pos = .{ render.glyph.atlas_x, render.glyph.atlas_y },
                .glyph_size = .{ render.glyph.width, render.glyph.height },
                .bearings = .{
                    @intCast(render.glyph.offset_x),
                    @intCast(render.glyph.offset_y),
                },
            });
        }

        /// Add a overline decoration to the specified cell
        fn addOverline(
            self: *Self,
            x: terminal.size.CellCountInt,
            y: terminal.size.CellCountInt,
            color: terminal.color.RGB,
            alpha: u8,
        ) !void {
            const render = try self.font_grid.renderGlyph(
                self.alloc,
                font.sprite_index,
                @backingInt(font.Sprite.overline),
                .{
                    .cell_width = 1,
                    .grid_metrics = self.grid_metrics,
                },
            );

            try self.cells.add(self.alloc, .overline, .{
                .atlas = .grayscale,
                .grid_pos = .{ @intCast(x), @intCast(y) },
                .color = .{ color.r, color.g, color.b, alpha },
                .glyph_pos = .{ render.glyph.atlas_x, render.glyph.atlas_y },
                .glyph_size = .{ render.glyph.width, render.glyph.height },
                .bearings = .{
                    @intCast(render.glyph.offset_x),
                    @intCast(render.glyph.offset_y),
                },
            });
        }

        /// Add a strikethrough decoration to the specified cell
        fn addStrikethrough(
            self: *Self,
            x: terminal.size.CellCountInt,
            y: terminal.size.CellCountInt,
            color: terminal.color.RGB,
            alpha: u8,
        ) !void {
            const render = try self.font_grid.renderGlyph(
                self.alloc,
                font.sprite_index,
                @backingInt(font.Sprite.strikethrough),
                .{
                    .cell_width = 1,
                    .grid_metrics = self.grid_metrics,
                },
            );

            try self.cells.add(self.alloc, .strikethrough, .{
                .atlas = .grayscale,
                .grid_pos = .{ @intCast(x), @intCast(y) },
                .color = .{ color.r, color.g, color.b, alpha },
                .glyph_pos = .{ render.glyph.atlas_x, render.glyph.atlas_y },
                .glyph_size = .{ render.glyph.width, render.glyph.height },
                .bearings = .{
                    @intCast(render.glyph.offset_x),
                    @intCast(render.glyph.offset_y),
                },
            });
        }

        // Add a glyph to the specified cell.
        fn addGlyph(
            self: *Self,
            x: terminal.size.CellCountInt,
            y: terminal.size.CellCountInt,
            cols: usize,
            cell_raws: []const terminal.page.Cell,
            shaper_cell: font.shape.Cell,
            shaper_run: font.shape.TextRun,
            color: terminal.color.RGB,
            alpha: u8,
        ) !void {
            const cell = cell_raws[x];
            const cp = cell.codepoint();

            // Render
            const render = try self.font_grid.renderGlyph(
                self.alloc,
                shaper_run.font_index,
                shaper_cell.glyph_index,
                .{
                    .grid_metrics = self.grid_metrics,
                    .thicken = self.config.font_thicken,
                    .thicken_strength = self.config.font_thicken_strength,
                    .cell_width = cell.gridWidth(),
                    // If there's no Nerd Font constraint for this codepoint
                    // then, if it's a symbol, we constrain it to fit inside
                    // its cell(s), we don't modify the alignment at all.
                    .constraint = getConstraint(cp) orelse
                        if (cellpkg.isSymbol(cp)) .{
                            .size = .fit,
                        } else .none,
                    .constraint_width = constraintWidth(
                        cell_raws,
                        x,
                        cols,
                    ),
                },
            );

            // If the glyph is 0 width or height, it will be invisible
            // when drawn, so don't bother adding it to the buffer.
            if (render.glyph.width == 0 or render.glyph.height == 0) {
                return;
            }

            try self.cells.add(self.alloc, .text, .{
                .atlas = switch (render.presentation) {
                    .emoji => .color,
                    .text => .grayscale,
                },
                .bools = .{ .no_min_contrast = noMinContrast(cp) },
                .grid_pos = .{ @intCast(x), @intCast(y) },
                .color = .{ color.r, color.g, color.b, alpha },
                .glyph_pos = .{ render.glyph.atlas_x, render.glyph.atlas_y },
                .glyph_size = .{ render.glyph.width, render.glyph.height },
                .bearings = .{
                    @intCast(render.glyph.offset_x + shaper_cell.x_offset),
                    @intCast(render.glyph.offset_y + shaper_cell.y_offset),
                },
            });
        }

        fn addCursor(
            self: *Self,
            cursor_state: *const terminal.RenderState.Cursor,
            cursor_style: renderer.CursorStyle,
            cursor_color: terminal.color.RGB,
        ) void {
            const cursor_vp = cursor_state.viewport orelse return;

            // Add the cursor. We render the cursor over the wide character if
            // we're on the wide character tail.
            const wide, const x = cell: {
                // The cursor goes over the screen cursor position.
                if (!cursor_vp.wide_tail) break :cell .{
                    cursor_state.cell.wide == .wide,
                    cursor_vp.x,
                };

                // If we're part of a wide character, we move the cursor back
                // to the actual character.
                break :cell .{ true, cursor_vp.x - 1 };
            };

            const alpha: u8 = if (!self.focused) switch (self.config.cursor_style_unfocused) {
                .hollow, .underline, .hidden => 255,
                .faded => self.blendAlpha(
                    cursor_color,
                    self.terminal_state.colors.background,
                    self.config.cursor_opacity * 0.45,
                ),
            } else alpha: {
                const base = 255.0 * self.config.cursor_opacity;
                const effective = base * self.cursor_blink_alpha;
                break :alpha @intFromFloat(@ceil(effective));
            };

            // ROOTSHELL-CURSOR: draw rounded cursors, the shapes with no
            // sprite, and shadows without the font atlas.
            var shadow: ?shaderpkg.CellText = null;
            if (comptime has_drawn_cursor) {
                if (cursor_shape.geometry(cursor_style, .{
                    .metrics = self.grid_metrics,
                    .wide = wide,
                    .roundness = self.config.cursor_corner_radius,
                    .thickness_adjust = self.config.cursor_thickness_adjust,
                    .space_left = x * self.grid_metrics.cell_width + self.size.padding.left,
                })) |g| {
                    const grid_pos: [2]u16 = .{ x, @intCast(self.terminal_state.viewportStart() + cursor_vp.y) };
                    if (g.drawn or self.config.cursor_shadow) self.setDrawnCursor(g, grid_pos);
                    if (self.config.cursor_shadow) shadow = self.drawnCursorCell(
                        g,
                        grid_pos,
                        self.cursorShadowReach(),
                        shadowColor(cursor_color, alpha),
                    );
                    if (g.drawn) {
                        var cell = self.drawnCursorCell(
                            g,
                            grid_pos,
                            0,
                            .{ cursor_color.r, cursor_color.g, cursor_color.b, alpha },
                        );
                        cell.bools = .{ .is_cursor_glyph = true };
                        self.cells.setCursor(cell, cursor_style, shadow);
                        return;
                    }
                }
            }

            const render = switch (cursor_style) {
                .block,
                .block_hollow,
                .bar,
                .underline,
                .corners,
                .ibeam,
                => render: {
                    const sprite: font.Sprite = switch (cursor_style) {
                        .block => .cursor_rect,
                        .block_hollow, .corners => .cursor_hollow_rect,
                        .bar, .ibeam => .cursor_bar,
                        .underline => .cursor_underline,
                        .lock, .rootshell => unreachable,
                    };

                    break :render self.font_grid.renderGlyph(
                        self.alloc,
                        font.sprite_index,
                        @backingInt(sprite),
                        .{
                            .cell_width = if (wide) 2 else 1,
                            .grid_metrics = self.grid_metrics,
                        },
                    ) catch |err| {
                        log.warn("error rendering cursor glyph err={}", .{err});
                        return;
                    };
                },

                .lock => self.font_grid.renderCodepoint(
                    self.alloc,
                    0xF023, // lock symbol
                    .regular,
                    .text,
                    .{
                        .cell_width = if (wide) 2 else 1,
                        .grid_metrics = self.grid_metrics,
                    },
                ) catch |err| {
                    log.warn("error rendering cursor glyph err={}", .{err});
                    return;
                } orelse {
                    // This should never happen because we embed nerd
                    // fonts so we just log and return instead of fallback.
                    log.warn("failed to find lock symbol for cursor codepoint=0xF023", .{});
                    return;
                },

                .rootshell => self.font_grid.renderCodepoint(
                    self.alloc,
                    '#',
                    .regular,
                    .text,
                    .{
                        .cell_width = if (wide) 2 else 1,
                        .grid_metrics = self.grid_metrics,
                    },
                ) catch |err| {
                    log.warn("error rendering cursor glyph err={}", .{err});
                    return;
                } orelse {
                    log.warn("failed to find '#' for rootshell cursor", .{});
                    return;
                },
            };

            self.cells.setCursor(.{
                .atlas = .grayscale,
                .bools = .{ .is_cursor_glyph = true },
                .grid_pos = .{ x, @intCast(self.terminal_state.viewportStart() + cursor_vp.y) },
                .color = .{ cursor_color.r, cursor_color.g, cursor_color.b, alpha },
                .glyph_pos = .{ render.glyph.atlas_x, render.glyph.atlas_y },
                .glyph_size = .{ render.glyph.width, render.glyph.height },
                .bearings = .{
                    @intCast(render.glyph.offset_x),
                    @intCast(render.glyph.offset_y),
                },
            }, cursor_style, shadow);
        }

        /// ROOTSHELL-CURSOR: whether the graphics API's shaders can draw the
        /// cursor from its geometry. Others fall back to the font's sprites.
        const has_drawn_cursor = @hasField(shaderpkg.Uniforms, "cursor_shape");

        /// Clears everything the shader draws for the cursor.
        fn resetDrawnCursor(self: *Self) void {
            if (comptime !has_drawn_cursor) return;
            self.uniforms.cursor_rect = @splat(0);
            self.uniforms.cursor_radius = 0;
            self.uniforms.cursor_thickness = 0;
            self.uniforms.cursor_shadow = 0;
            self.uniforms.cursor_shape = 0;
        }

        fn setDrawnCursor(self: *Self, g: cursor_shape.Geometry, grid_pos: [2]u16) void {
            const left = @as(i64, grid_pos[0]) * self.grid_metrics.cell_width + g.x;
            const top = @as(i64, grid_pos[1]) * self.grid_metrics.cell_height + g.y;
            self.uniforms.cursor_rect = .{
                @floatFromInt(left),
                @floatFromInt(top),
                @floatFromInt(g.width),
                @floatFromInt(g.height),
            };
            self.uniforms.cursor_radius = g.radius;
            self.uniforms.cursor_thickness = @floatFromInt(g.thickness);
            self.uniforms.cursor_shadow = @floatFromInt(self.cursorShadowReach());
            self.uniforms.cursor_shape = @backingInt(g.shape);
        }

        fn cursorShadowReach(self: *const Self) u32 {
            return @max(3, self.grid_metrics.cell_height / 6);
        }

        /// The quad for the cursor, grown by `reach` on every side.
        fn drawnCursorCell(
            self: *const Self,
            g: cursor_shape.Geometry,
            grid_pos: [2]u16,
            reach: u32,
            color: [4]u8,
        ) shaderpkg.CellText {
            const grow: i32 = @intCast(reach);
            return .{
                .atlas = .cursor,
                .bools = .{
                    .no_min_contrast = true,
                    .is_cursor_glyph = true,
                    .is_cursor_shadow = true,
                },
                .grid_pos = grid_pos,
                .color = color,
                .glyph_size = .{ g.width + 2 * reach, g.height + 2 * reach },
                .bearings = .{
                    @intCast(g.x - grow),
                    @intCast(@as(i32, @intCast(self.grid_metrics.cell_height)) - g.y + grow),
                },
            };
        }

        fn shadowColor(cursor: terminal.color.RGB, alpha: u8) [4]u8 {
            const v: u8 = if (cursor.perceivedLuminance() > 0.5) 0 else 255;
            return .{ v, v, v, @intCast(@as(u16, alpha) * 7 / 10) };
        }

        /// ROOTSHELL-CURSOR: a cursor color closer to its background than this
        /// contrast ratio is hard to find.
        const min_cursor_contrast = 1.8;

        const VisibleCursor = struct {
            cursor: terminal.color.RGB,
            text: terminal.color.RGB,
        };

        /// ROOTSHELL-CURSOR: colors for a cursor that can be seen on the
        /// cell it is on, or null if `wanted` already can.
        fn visibleCursor(
            self: *Self,
            wanted: terminal.color.RGB,
            style: terminal.Style,
            row: usize,
            col: usize,
        ) ?VisibleCursor {
            const state = &self.terminal_state;

            // What the row was built with, which knows about the selection
            // and search matches. Cells without a background are clear.
            const cell_bg = self.cells.bgCell(row, col).*;
            const bg: terminal.color.RGB = if (cell_bg[3] == 0)
                state.colors.background
            else
                .{ .r = cell_bg[0], .g = cell_bg[1], .b = cell_bg[2] };

            const style_fg = style.fg(.{
                .default = state.colors.foreground,
                .palette = &state.colors.palette,
                .bold = self.config.bold_color,
            });
            const fg = if (style.flags.inverse)
                style.bg(&state.cursor.cell, &state.colors.palette) orelse state.colors.background
            else
                style_fg;

            if (wanted.contrast(bg) >= min_cursor_contrast) return null;
            if (fg.contrast(bg) >= min_cursor_contrast) return .{ .cursor = fg, .text = bg };

            // Neither shows, as on hidden or selected text: whichever of black
            // and white stands out.
            const black: terminal.color.RGB = .{ .r = 0, .g = 0, .b = 0 };
            const white: terminal.color.RGB = .{ .r = 255, .g = 255, .b = 255 };
            return .{
                .cursor = if (black.contrast(bg) > white.contrast(bg)) black else white,
                .text = bg,
            };
        }

        /// ROOTSHELL-CURSOR: choose the row to tint, whether or not the
        /// cursor is in its visible blink phase.
        fn updateCursorLine(self: *Self) void {
            if (comptime !has_drawn_cursor) return;
            const state = &self.terminal_state;
            self.uniforms.cursor_line_row = std.math.maxInt(u32);
            self.uniforms.cursor_line_color = @splat(0);

            if (!self.config.cursor_line or !self.focused) return;
            if (state.screen != .primary or !state.cursor.visible) return;
            const cursor_vp = state.cursor.viewport orelse return;

            const cursor_color = state.colors.cursor orelse color: {
                if (self.config.cursor_color) |c| {
                    if (c.toTerminalRGB()) |rgb| break :color rgb;
                }
                break :color state.colors.foreground;
            };
            self.uniforms.cursor_line_row = @intCast(state.viewportStart() + cursor_vp.y);

            // Most of the way to the background already, so that the alpha is
            // large enough to be exact in 8 bits.
            const background = state.colors.background;
            // A tint in the background's own color would not show.
            const color = if (cursor_color.contrast(background) < min_cursor_contrast)
                state.colors.foreground
            else
                cursor_color;
            const tint = cursor_shape.mix(color, background, 0.35);
            self.uniforms.cursor_line_color = .{
                tint.r,
                tint.g,
                tint.b,
                self.blendAlpha(tint, background, 0.25),
            };
        }

        /// ROOTSHELL-CURSOR: an alpha that looks the same whichever way the
        /// target blends.
        fn blendAlpha(
            self: *const Self,
            over: terminal.color.RGB,
            under: terminal.color.RGB,
            amount: f64,
        ) u8 {
            const alpha = if (self.uniforms.bools.use_linear_blending)
                cursor_shape.linearAlpha(over, under, amount)
            else
                amount;
            return @intFromFloat(@round(255.0 * alpha));
        }

        fn addPreeditCell(
            self: *Self,
            cp: renderer.State.Preedit.Codepoint,
            coord: terminal.Coordinate,
            screen_fg: terminal.color.RGB,
        ) !void {
            // Render the glyph for our preedit text
            const render_ = self.font_grid.renderCodepoint(
                self.alloc,
                @intCast(cp.codepoint),
                .regular,
                .text,
                .{
                    .grid_metrics = self.grid_metrics,
                    .thicken = self.config.font_thicken,
                    .thicken_strength = self.config.font_thicken_strength,
                },
            ) catch |err| {
                log.warn("error rendering preedit glyph err={}", .{err});
                return;
            };
            const render = render_ orelse {
                log.warn("failed to find font for preedit codepoint={X}", .{cp.codepoint});
                return;
            };

            // Add our text
            try self.cells.add(self.alloc, .text, .{
                .atlas = .grayscale,
                .grid_pos = .{ @intCast(coord.x), @intCast(coord.y) },
                .color = .{ screen_fg.r, screen_fg.g, screen_fg.b, 255 },
                .glyph_pos = .{ render.glyph.atlas_x, render.glyph.atlas_y },
                .glyph_size = .{ render.glyph.width, render.glyph.height },
                .bearings = .{
                    @intCast(render.glyph.offset_x),
                    @intCast(render.glyph.offset_y),
                },
            });

            // Add underline
            try self.addUnderline(@intCast(coord.x), @intCast(coord.y), .single, screen_fg, 255);
            if (cp.wide and coord.x < self.cells.size.columns - 1) {
                try self.addUnderline(@intCast(coord.x + 1), @intCast(coord.y), .single, screen_fg, 255);
            }
        }

        /// Sync the atlas data to the given texture. This copies the bytes
        /// associated with the atlas to the given texture. If the atlas no
        /// longer fits into the texture, the texture will be resized.
        fn syncAtlasTexture(
            self: *const Self,
            atlas: *const font.Atlas,
            texture: *Texture,
        ) !void {
            if (atlas.size > texture.width) {
                // Free our old texture
                texture.*.deinit();

                // Reallocate
                texture.* = try self.api.initAtlasTexture(atlas);
            }

            try texture.replaceRegion(0, 0, atlas.size, atlas.size, atlas.data);
        }
    };
}

test "cursor effect follows terminal visibility and screen, independent of blinking" {
    const expect = std.testing.expect;
    var state: terminal.RenderState = .empty;
    try expect(cursorEffectScreen(&state, false) == null);
    state.cursor.viewport = .{ .x = 3, .y = 1, .wide_tail = false };
    state.cursor.blinking = true;
    try expect(cursorEffectScreen(&state, false) == .primary);
    state.screen = .alternate;
    state.cursor.visible = false;
    try expect(cursorEffectScreen(&state, false) == null);
    state.cursor.visible = true;
    try expect(cursorEffectScreen(&state, false) == .alternate);
    try expect(cursorEffectScreen(&state, true) == null);
}

test "cursor shader bypass during scroll and between moves" {
    const expect = std.testing.expect;
    try expect(cursorEffectNeedsPass(.none, true, false));
    try expect(cursorEffectNeedsPass(.none, false, false));
    try expect(!cursorEffectNeedsPass(.trail, true, true));
    try expect(!cursorEffectNeedsPass(.overlay, true, false));
    try expect(!cursorEffectNeedsPass(.trail, false, false));
    try expect(cursorEffectNeedsPass(.trail, false, true));
    try expect(cursorEffectNeedsPass(.overlay, false, false));
}

test "custom shader animation activity policy" {
    const expect = std.testing.expect;

    try expect(!customShaderAnimationActive(false, true, true, .always, true));
    try expect(!customShaderAnimationActive(true, false, false, .always, true));
    try expect(!customShaderAnimationActive(true, true, true, .false, true));
    try expect(customShaderAnimationActive(true, true, true, .true, false));
    try expect(!customShaderAnimationActive(true, true, false, .true, false));
    try expect(customShaderAnimationActive(true, true, false, .true, true));
    try expect(customShaderAnimationActive(true, false, true, .always, false));

    try std.testing.expectEqual(
        CustomShaderWakeMode.none,
        customShaderWakeMode(false, false, true),
    );
    try std.testing.expectEqual(
        CustomShaderWakeMode.draw,
        customShaderWakeMode(true, false, true),
    );
    try std.testing.expectEqual(
        CustomShaderWakeMode.watchdog,
        customShaderWakeMode(true, true, true),
    );
    try std.testing.expectEqual(
        CustomShaderWakeMode.none,
        customShaderWakeMode(true, true, false),
    );
}

test "cursor shader tail survives focus loss until final submission" {
    const expect = std.testing.expect;
    try expect(cursorAnimationMayStart(.true, true));
    try expect(!cursorAnimationMayStart(.true, false));
    try expect(cursorAnimationMayStart(.always, false));
    try expect(!cursorAnimationMayStart(.false, true));

    var pending = true;
    // A still-visible, unfocused preview must keep the existing tail awake.
    pending = cursorAnimationPendingAfterFrame(pending, 0.2, 0.19, true);
    try expect(customShaderAnimationActive(true, false, pending, .true, false));
    // A dropped/failed final frame (also a hidden surface) consumes no work.
    pending = cursorAnimationPendingAfterFrame(pending, 0.2, 0.3, false);
    try expect(pending);
    try expect(customShaderWakeMode(pending, false, true) == .draw);
    try expect(customShaderWakeMode(pending, true, true) == .watchdog);
    // The first successful frame after expiry settles and parks the renderer.
    pending = cursorAnimationPendingAfterFrame(pending, 0.2, 0.3, true);
    try expect(!pending);
    try expect(customShaderWakeMode(pending, true, true) == .none);
    try expect(!customShaderAnimationActive(true, false, pending, .true, false));
    try expect(!cursorAnimationPendingAfterFrame(true, 0.2, 0.2, true));
    // Focus changes and elapsed time alone cannot resurrect retired work.
    try expect(!cursorAnimationPendingAfterFrame(false, 0.2, 0, true));
    try expect(!customShaderAnimationActive(true, false, false, .true, true));
    try expect(!cursorAnimationPendingAfterFrame(true, null, 0, true));
}

test {
    _ = contrast;
}

test "cursor shader pipeline failure retries fetch then disables a failed texture chain" {
    var shader: shadertoy.LoadedShader = .{
        .source = "",
        .metadata = .{
            .cursor_animation_duration = 0.8,
            .is_continuous = false,
            .cursor_effect = .overlay,
            .cursor_local = .arc,
        },
    };
    try std.testing.expectError(error.CursorFetchUnavailable, activeShaders(&.{shader}, 0));
    shader.metadata.cursor_local = null;
    try std.testing.expectEqual(0, (try activeShaders(&.{shader}, 0)).len);
    try std.testing.expectEqual(1, (try activeShaders(&.{shader}, 1)).len);
    try std.testing.expectEqual(0, (try activeShaders(&.{ shader, shader }, 0)).len);
    try std.testing.expectEqual(2, (try activeShaders(&.{ shader, shader }, 2)).len);
}
