//! Graphics API wrapper for Metal.
pub const Metal = @This();

const std = @import("std");
const assert = @import("../quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");
const objc = @import("objc");
const macos = @import("macos");
const graphics = macos.graphics;
const apprt = @import("../apprt.zig");
const font = @import("../font/main.zig");
const configpkg = @import("../config.zig");
const rendererpkg = @import("../renderer.zig");
const Renderer = rendererpkg.GenericRenderer(Metal);
const shadertoy = @import("shadertoy.zig");

const mtl = @import("metal/api.zig");
const IOSurfaceLayer = @import("metal/IOSurfaceLayer.zig");
pub const Device = @import("metal/Device.zig");

pub const GraphicsAPI = Metal;
pub const Target = @import("metal/Target.zig");
pub const Frame = @import("metal/Frame.zig");
pub const RenderPass = @import("metal/RenderPass.zig");
pub const Pipeline = @import("metal/Pipeline.zig");
const bufferpkg = @import("metal/buffer.zig");
pub const Buffer = bufferpkg.Buffer;
pub const Sampler = @import("metal/Sampler.zig");
pub const Texture = @import("metal/Texture.zig");
pub const shaders = @import("metal/shaders.zig");

pub const custom_shader_target: shadertoy.Target = .msl;
// The fragCoord for Metal shaders is +Y = down.
pub const custom_shader_y_is_down = true;

/// Triple buffering. ROOTSHELL: five on the iOS family, where scroll updates
/// draw directly at the display rate and a blended (translucent) layer keeps
/// each frame in the compositor longer; three left draws waiting on a surface.
pub const swap_chain_count = switch (builtin.target.os.tag) {
    .ios, .maccatalyst, .visionos => 5,
    else => 3,
};

const log = std.log.scoped(.metal);

layer: IOSurfaceLayer,

/// The shared render device.
device: *const Device,

/// MTLCommandQueue
queue: objc.Object,

/// Alpha blending mode
blending: configpkg.Config.AlphaBlending,

/// Color space terminal colors are given in. See `outputsSRGB`.
colorspace: configpkg.Config.WindowColorspace,

/// When true, the render target is a half-float, extended-linear EDR surface
/// (rgba16float + extendedLinearDisplayP3) and the layer can present values
/// above 1.0.
///
/// Whether the EDR (half-float extended-linear) render target is engaged.
///
/// Defaults to `false` (8-bit SDR, native blending) so a non-boosted surface is
/// byte-identical to a build without this feature. It flips to `true` only when
/// the brightness gain crosses above 1.0 (see `Renderer.reconcileHDRBoost`),
/// which triggers a per-surface target/shader rebuild. The layer itself is
/// EDR-*capable* from birth (see `init`), so this content/target swap never
/// performs the window-corrupting mid-life EDR *capability* transition.
hdr_boost: bool = false,

/// Runtime surface reference for texture callbacks.
rt_surface: *apprt.Surface,

/// We start an AutoreleasePool before `drawFrame` and end it afterwards.
autorelease_pool: ?*objc.AutoreleasePool = null,

pub fn init(
    alloc: Allocator,
    device: *const Device,
    opts: rendererpkg.Options,
) !Metal {
    comptime switch (builtin.target.os.tag) {
        .macos, .ios, .maccatalyst, .visionos => {},
        else => @compileError("unsupported platform for Metal"),
    };

    _ = alloc;

    // Create a MTLCommandQueue for our app-scoped MTLDevice.
    const mtl_device = device.device;
    const queue = mtl_device.msgSend(objc.Object, objc.sel("newCommandQueue"), .{});
    errdefer queue.release();

    const ViewInfo = struct {
        view: objc.Object,
        scaleFactor: f64,
    };

    // Get the metadata about our underlying view that we'll be rendering to.
    const info: ViewInfo = switch (apprt.runtime) {
        apprt.embedded => .{
            .scaleFactor = @floatCast(opts.rt_surface.content_scale.x),
            .view = switch (opts.rt_surface.platform) {
                .macos => |v| v.nsview,
                .ios => |v| v.uiview,
            },
        },

        else => @compileError("unsupported apprt for metal"),
    };

    // Create an IOSurfaceLayer which we can assign to the view to make
    // it in to a "layer-hosting view", so that we can manually control
    // the layer contents.
    var layer = try IOSurfaceLayer.init();
    errdefer layer.release();

    // Add our layer to the view.
    //
    // On macOS we do this by making the view "layer-hosting"
    // by assigning it to the view's `layer` property BEFORE
    // setting `wantsLayer` to `true`.
    //
    // On iOS, views are always layer-backed, and `layer`
    // is readonly, so instead we add it as a sublayer.
    switch (comptime builtin.target.os.tag) {
        .macos => {
            info.view.setProperty("layer", layer.layer.value);
            info.view.setProperty("wantsLayer", true);
        },

        .ios, .maccatalyst, .visionos => {
            const view_layer = objc.Object.fromId(info.view.getProperty(?*anyopaque, "layer"));
            // Retain view_layer to prevent cf_release_thread from cleaning it up prematurely
            // getProperty may return an autoreleased object on iOS/visionOS
            _ = view_layer.retain();
            defer view_layer.release();
            view_layer.msgSend(void, objc.sel("addSublayer:"), .{layer.layer.value});
        },

        else => @compileError("unsupported target for Metal"),
    }

    // Ensure that if our layer is oversized it
    // does not overflow the bounds of the view.
    info.view.setProperty("clipsToBounds", true);

    // Ensure that our layer has a content scale set to
    // match the scale factor of the window. This avoids
    // magnification issues leading to blurry rendering.
    layer.layer.setProperty("contentsScale", info.scaleFactor);

    // This makes it so that our display callback will actually be called.
    layer.layer.setProperty("needsDisplayOnBoundsChange", true);

    // Declare the layer EDR-CAPABLE for its whole lifetime, once, here at
    // creation (on the main thread, before the surface ever presents). This is
    // the cheap per-layer `preferredDynamicRange` flag — NOT a float target and
    // NOT linear blending. The render target stays 8-bit SDR (native blending)
    // until the user actually boosts; only then does the *content* switch to the
    // half-float EDR target, inside an already-capable layer/window.
    //
    // Why born-capable rather than toggled on demand: transitioning a window
    // from standard to EDR mid-life corrupts that window's compositing for ALL
    // its surfaces — existing, occluded, even tabs created afterward — until the
    // app restarts. A window that's EDR-capable from birth shows EDR content
    // without any such transition (this is why brand-new windows work). Keeping
    // the flag constant means a boost is just a per-surface content/target swap
    // inside a window that was already prepared for it.
    //
    // At gain 1.0 nothing exceeds 1.0, so the display's EDR headroom never ramps
    // and this is a visual + power no-op; on SDR panels the flag is inert. It's
    // per-layer (unlike the deprecated screen-wide `wantsExtendedDynamicRange-
    // Content`), so it doesn't tone-map or grey sibling/other-app content.
    layer.setPreferredDynamicRange(true);

    return .{
        .layer = layer,
        .device = device,
        .queue = queue,
        .blending = opts.config.blending,
        .colorspace = opts.config.colorspace,
        .rt_surface = opts.rt_surface,
    };
}

pub fn deinit(self: *Metal) void {
    self.queue.release();

    // The MTLDevice is app-scoped and destroyed
    // by the render device, not by us.

    self.layer.release();
}

/// Enable or disable the EDR (extended dynamic range) render path for the HDR
/// brightness boost. When enabled, subsequent target/shader rebuilds use a
/// half-float extended-linear surface (so fragment output can exceed 1.0);
/// when disabled we fall back to the normal 8-bit SDR target.
///
/// This ONLY flips the format selector. The layer's `preferredDynamicRange` is
/// set once at creation and left on (see `init`) — we never toggle the layer's
/// EDR capability mid-life, because that transition corrupts the whole window's
/// compositing. So a boost is purely a per-surface content/target swap inside a
/// window that's already EDR-capable.
///
/// Callers must also trigger a shader + target rebuild (the generic renderer
/// does this by setting `reinitialize_shaders` and bumping
/// `target_config_modified`).
pub fn setHDRBoost(self: *Metal, enabled: bool) void {
    self.hdr_boost = enabled;
}

/// ROOTSHELL: on iOS-family targets sRGB colors go to an sRGB-tagged target
/// unconverted, byte-identical to UIKit chrome instead of relying on the
/// compositor to undo a P3 conversion. macOS keeps upstream's P3 output.
pub fn outputsSRGB(self: *const Metal) bool {
    return builtin.target.os.tag != .macos and !self.hdr_boost and self.colorspace == .srgb;
}

pub fn loopEnter(self: *Metal) void {
    const renderer: *align(1) Renderer = @fieldParentPtr("api", self);
    self.layer.setDisplayCallback(
        @ptrCast(&displayCallback),
        @ptrCast(renderer),
    );
}

pub fn loopExit(self: *Metal) void {
    // Clear the display callback before the Renderer is freed.
    // The layer may still be in the view hierarchy (added as sublayer),
    // so Core Animation could call display() at any time. Without clearing
    // this, the callback would access the freed Renderer, causing a
    // use-after-free crash (manifests as lock corruption in drawFrame).
    self.layer.setDisplayCallback(null, null);
}

fn displayCallback(renderer: *Renderer) align(8) void {
    // macOS and Mac Catalyst use the layer's display callback for
    // synchronously-rendered, correctly-sized frames during window resize.
    // Without this, Core Animation can commit a layout pass with new layer
    // bounds before the renderer (driven by IOSDisplayLink at vsync cadence)
    // has produced a matching IOSurface, leaving the layer with stale or
    // empty contents — visible as a white tear on aggressive resize.
    //
    // Pure iOS/visionOS still skip this path: window-style resize is rare
    // there, and IOSDisplayLink-driven rendering is sufficient.
    if (comptime builtin.target.os.tag != .macos and builtin.target.os.tag != .maccatalyst) {
        return;
    }

    renderer.drawFrame(true) catch |err| {
        log.warn("Error drawing frame in display callback, err={}", .{err});
    };
}

/// Actions taken before doing anything in `drawFrame`.
///
/// Right now we use this to start an AutoreleasePool.
pub fn drawFrameStart(self: *Metal) void {
    assert(self.autorelease_pool == null);
    self.autorelease_pool = .init();
}

/// Actions taken after `drawFrame` is done.
///
/// Right now we use this to end our AutoreleasePool.
pub fn drawFrameEnd(self: *Metal) void {
    assert(self.autorelease_pool != null);
    self.autorelease_pool.?.deinit();
    self.autorelease_pool = null;
}

pub fn supportsCursorFetch(self: *const Metal) bool {
    // Simulator devices can advertise Apple1 but reject framebuffer reads.
    if (comptime builtin.target.abi == .simulator) return false;
    return self.device.device.msgSend(bool, objc.sel("supportsFamily:"), .{mtl.MTLGPUFamily.apple1});
}

pub fn initShaders(
    self: *const Metal,
    alloc: Allocator,
    custom_shaders: []const [:0]const u8,
) !shaders.Shaders {
    return try shaders.Shaders.init(
        alloc,
        self.device.device,
        custom_shaders,
        // In EDR mode the target is half-float so fragment output can exceed
        // 1.0; the shaders emit linear light (see `setBrightness`).
        if (self.hdr_boost)
            mtl.MTLPixelFormat.rgba16float
            // Using an `*_srgb` pixel format makes Metal gamma encode
            // the pixels written to it *after* blending, which means
            // we get linear alpha blending rather than gamma-incorrect
            // blending.
        else if (self.blending.isLinear())
            mtl.MTLPixelFormat.bgra8unorm_srgb
        else
            mtl.MTLPixelFormat.bgra8unorm,
    );
}

/// Get the current size of the runtime surface.
pub fn surfaceSize(self: *const Metal) !struct { width: u32, height: u32 } {
    const bounds = self.layer.layer.getProperty(graphics.Rect, "bounds");
    const scale = self.layer.layer.getProperty(f64, "contentsScale");

    // We need to clamp our runtime surface size to the maximum
    // possible texture size since we can't create a screen buffer (texture)
    // larger than that.
    return .{
        .width = @min(
            @as(u32, @intFromFloat(bounds.size.width * scale)),
            self.device.max_texture_size,
        ),
        .height = @min(
            @as(u32, @intFromFloat(bounds.size.height * scale)),
            self.device.max_texture_size,
        ),
    };
}

/// Initialize a new render target which can be presented by this API.
pub fn initTarget(self: *const Metal, width: usize, height: usize) !Target {
    return Target.init(.{
        .device = self.device.device,
        // In EDR mode the target is half-float so it can store values >1.0;
        // Target.init derives the IOSurface format + extended-linear colorspace
        // from this. Otherwise an `*_srgb` pixel format makes Metal gamma encode
        // the pixels written to it *after* blending, which means we get linear
        // alpha blending rather than gamma-incorrect blending.
        //
        // The layer's `preferredDynamicRange` is updated alongside this in
        // `setHDRBoost`, only ever for a visible surface (see the renderer's
        // visibility-gated reconcile).
        .pixel_format = if (self.hdr_boost)
            .rgba16float
        else if (self.blending.isLinear())
            .bgra8unorm_srgb
        else
            .bgra8unorm,
        .srgb = self.outputsSRGB(),
        .storage_mode = self.device.default_storage_mode,
        .width = width,
        .height = height,
    });
}

/// Present the provided target.
pub inline fn present(self: *Metal, target: Target, sync: bool) !void {
    if (sync) {
        self.layer.setSurfaceSync(target.surface);
    } else {
        try self.layer.setSurface(target.surface);
    }
}

/// Returns the options to use when constructing buffers.
pub inline fn bufferOptions(self: Metal) bufferpkg.Options {
    return .{
        .device = self.device.device,
        .resource_options = .{
            // Indicate that the CPU writes to this resource but never reads it.
            .cpu_cache_mode = .write_combined,
            .storage_mode = self.device.default_storage_mode,
        },
    };
}

pub const instanceBufferOptions = bufferOptions;
pub const uniformBufferOptions = bufferOptions;
pub const fgBufferOptions = bufferOptions;
pub const bgBufferOptions = bufferOptions;
pub const imageBufferOptions = bufferOptions;
pub const bgImageBufferOptions = bufferOptions;

/// Returns the options to use when constructing textures.
///
/// These are the custom-shader intermediate (front/back) textures. The main
/// Ghostty pass renders into one of them when custom shaders are enabled, so
/// the format MUST match the pipeline format chosen in `initShaders` — in EDR
/// mode that's `rgba16float`, otherwise binding the half-float pipeline against
/// an 8-bit texture trips Metal validation.
pub inline fn textureOptions(self: Metal) Texture.Options {
    return .{
        .device = self.device.device,
        // In EDR mode the intermediate is half-float to match the rgba16float
        // pipelines. Otherwise an `*_srgb` pixel format makes Metal gamma encode
        // the pixels written to it *after* blending, which means we get linear
        // alpha blending rather than gamma-incorrect blending.
        .pixel_format = if (self.hdr_boost)
            .rgba16float
        else if (self.blending.isLinear())
            .bgra8unorm_srgb
        else
            .bgra8unorm,
        .resource_options = .{
            // Indicate that the CPU writes to this resource but never reads it.
            .cpu_cache_mode = .write_combined,
            .storage_mode = self.device.default_storage_mode,
        },
        .usage = .{
            // textureOptions is currently only used for custom shaders,
            // which require both the shader read (for when multiple shaders
            // are chained) and render target (for the final output) usage.
            // Disabling either of these will lead to metal validation
            // errors in Xcode.
            .shader_read = true,
            .render_target = true,
        },
    };
}

pub inline fn samplerOptions(self: Metal) Sampler.Options {
    return .{
        .device = self.device.device,

        // These parameters match Shadertoy behaviors.
        .min_filter = .linear,
        .mag_filter = .linear,
        .s_address_mode = .clamp_to_edge,
        .t_address_mode = .clamp_to_edge,
    };
}

/// Pixel format for image texture options.
pub const ImageTextureFormat = enum {
    /// 1 byte per pixel grayscale.
    gray,
    /// 4 bytes per pixel RGBA.
    rgba,
    /// 4 bytes per pixel BGRA.
    bgra,

    fn toPixelFormat(
        self: ImageTextureFormat,
        srgb: bool,
    ) mtl.MTLPixelFormat {
        return switch (self) {
            .gray => if (srgb) .r8unorm_srgb else .r8unorm,
            .rgba => if (srgb) .rgba8unorm_srgb else .rgba8unorm,
            .bgra => if (srgb) .bgra8unorm_srgb else .bgra8unorm,
        };
    }
};

/// Returns the options to use when constructing textures for images.
pub inline fn imageTextureOptions(
    self: Metal,
    format: ImageTextureFormat,
    srgb: bool,
) Texture.Options {
    return .{
        .device = self.device.device,
        .pixel_format = format.toPixelFormat(srgb),
        .resource_options = .{
            // Indicate that the CPU writes to this resource but never reads it.
            .cpu_cache_mode = .write_combined,
            .storage_mode = self.device.default_storage_mode,
        },
        .usage = .{
            // We only need to read from this texture from a shader.
            .shader_read = true,
        },
    };
}

/// Initializes a Texture suitable for the provided font atlas.
pub fn initAtlasTexture(
    self: *const Metal,
    atlas: *const font.Atlas,
) Texture.Error!Texture {
    const pixel_format: mtl.MTLPixelFormat = switch (atlas.format) {
        .grayscale => .r8unorm,
        // `src/font/face/coretext.zig` has a `renderGlyph()` that requests
        // `.premultiplied_first` This is a premultiplied-alpha Display-P3
        // format with an sRGB transfer function that cannot use the graphics
        // API srgba decoding which expects straight-alpha
        .bgra => .bgra8unorm,
        else => @panic("unsupported atlas format for Metal texture"),
    };

    return try Texture.init(
        .{
            .device = self.device.device,
            .pixel_format = pixel_format,
            .resource_options = .{
                // Indicate that the CPU writes to this resource but never reads it.
                .cpu_cache_mode = .write_combined,
                .storage_mode = self.device.default_storage_mode,
            },
            .usage = .{
                // We only need to read from this texture from a shader.
                .shader_read = true,
            },
        },
        atlas.size,
        atlas.size,
        null,
    );
}

/// ROOTSHELL-PERF: a command buffer that is drawn and waited for but never
/// presented. Used by the bench's verify mode.
pub const OffscreenFrame = struct {
    buffer: objc.Object,

    pub inline fn renderPass(
        self: *const OffscreenFrame,
        attachments: []const RenderPass.Options.Attachment,
    ) RenderPass {
        return RenderPass.begin(.{
            .attachments = attachments,
            .command_buffer = self.buffer,
        });
    }

    /// Commit and wait for the GPU. False if presentation was revoked and
    /// nothing was drawn.
    pub fn finish(self: *const OffscreenFrame) bool {
        const presentation = rendererpkg.presentation;

        // Its own lease, held until the GPU is done, so a revocation
        // waits for this work like any other frame.
        if (!presentation.beginSubmit()) return false;
        defer presentation.endSubmit();

        const allowed = presentation.lockCommit();
        if (allowed) self.buffer.msgSend(void, objc.sel("commit"), .{});
        presentation.unlockCommit();
        if (!allowed) return false;
        self.buffer.msgSend(void, objc.sel("waitUntilCompleted"), .{});
        const status = self.buffer.getProperty(mtl.MTLCommandBufferStatus, "status");
        return status != .@"error";
    }
};

pub fn beginOffscreenFrame(self: *const Metal) OffscreenFrame {
    return .{ .buffer = self.queue.msgSend(objc.Object, objc.sel("commandBuffer"), .{}) };
}

/// Begin a frame.
pub inline fn beginFrame(
    self: *const Metal,
    /// Once the frame has been completed, the `frameCompleted` method
    /// on the renderer is called with the health status of the frame.
    renderer: *Renderer,
    /// The target is presented via the provided renderer's API when completed.
    target: *Target,
) !Frame {
    return try Frame.begin(.{ .queue = self.queue }, renderer, target);
}
