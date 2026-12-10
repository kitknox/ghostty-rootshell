const GhosttyXCFramework = @This();

const std = @import("std");
const Config = @import("Config.zig");
const SharedDeps = @import("SharedDeps.zig");
const GhosttyLib = @import("GhosttyLib.zig");
const LipoStep = @import("LipoStep.zig");
const XCFrameworkStep = @import("XCFrameworkStep.zig");
const Target = @import("xcframework.zig").Target;

xcframework: *XCFrameworkStep,
target: Target,

pub fn init(
    b: *std.Build,
    deps: *const SharedDeps,
    target: Target,
) !GhosttyXCFramework {
    // Universal macOS build
    const macos_universal = try GhosttyLib.initMacOSUniversal(b, deps);

    // Native macOS build
    const macos_native = try GhosttyLib.initStatic(b, &try deps.retarget(
        b,
        Config.genericMacOSTarget(b, null, Config.osVersionMin(.macos)),
    ));

    // iOS
    const ios = try GhosttyLib.initStatic(b, &try deps.retarget(
        b,
        b.resolveTargetQuery(.{
            .cpu_arch = .aarch64,
            .os_tag = .ios,
            .os_version_min = Config.osVersionMin(.ios),
            .abi = null,
        }),
    ));

    // iOS Simulator
    const ios_sim = try GhosttyLib.initStatic(b, &try deps.retarget(
        b,
        b.resolveTargetQuery(.{
            .cpu_arch = .aarch64,
            .os_tag = .ios,
            .os_version_min = Config.osVersionMin(.ios),
            .abi = .simulator,

            // We force the Apple CPU model because the simulator
            // doesn't support the generic CPU model as of Zig 0.14 due
            // to missing "altnzcv" instructions, which is false. This
            // surely can't be right but we can fix this if/when we get
            // back to running simulator builds.
            .cpu_model = .{ .explicit = &std.Target.aarch64.cpu.apple_a17 },
        }),
    ));

    // visionOS
    const visionos = try GhosttyLib.initStatic(b, &try deps.retarget(
        b,
        b.resolveTargetQuery(.{
            .cpu_arch = .aarch64,
            .os_tag = .visionos,
            .os_version_min = Config.osVersionMin(.visionos),
            .abi = null,
        }),
    ));

    // visionOS Simulator
    const visionos_sim = try GhosttyLib.initStatic(b, &try deps.retarget(
        b,
        b.resolveTargetQuery(.{
            .cpu_arch = .aarch64,
            .os_tag = .visionos,
            .os_version_min = Config.osVersionMin(.visionos),
            .abi = .simulator,
            .cpu_model = .{ .explicit = &std.Target.aarch64.cpu.apple_a17 },
        }),
    ));

    // Mac Catalyst Universal (arm64 + x86_64)
    const catalyst_universal = universal: {
        const catalyst_arm64 = try GhosttyLib.initStatic(b, &try deps.retarget(
            b,
            b.resolveTargetQuery(.{
                .cpu_arch = .aarch64,
                .os_tag = .maccatalyst,
                .os_version_min = Config.osVersionMin(.maccatalyst),

                // We force the Apple CPU model to avoid compilation issues
                // with NEON intrinsics in dependencies like simdutf
                .cpu_model = .{ .explicit = &std.Target.aarch64.cpu.apple_a17 },
            }),
        ));

        const catalyst_x86_64 = try GhosttyLib.initStatic(b, &try deps.retarget(
            b,
            b.resolveTargetQuery(.{
                .cpu_arch = .x86_64,
                .os_tag = .maccatalyst,
                .os_version_min = Config.osVersionMin(.maccatalyst),
            }),
        ));

        const universal = LipoStep.create(b, .{
            .name = "ghostty-catalyst",
            .out_name = "libghostty-catalyst.a",
            .input_a = catalyst_arm64.output,
            .input_b = catalyst_x86_64.output,
        });

        break :universal GhosttyLib{
            .step = universal.step,
            .output = universal.output,
            .dsym = null, // Universal binaries can't have dSYMs
            .pkg_config = null,
            .pkg_config_static = null,
        };
    };

    // Generate a headers directory with only ghostty.h and the module
    // map. We can't use include/ directly because it also contains the
    // libghostty-vt headers under include/ghostty/, which would trigger
    // "umbrella header does not include header" warnings from Clang's
    // module system.
    const wf = b.addWriteFiles();
    _ = wf.addCopyFile(b.path("include/ghostty.h"), "ghostty.h");
    _ = wf.addCopyFile(b.path("include/module.modulemap"), "module.modulemap");
    const headers = wf.getDirectory();

    // The xcframework wraps our ghostty library so that we can link
    // it to the final app built with Swift.
    const xcframework = XCFrameworkStep.create(b, .{
        .name = "GhosttyKit",
        .out_path = .{ .source_tree = switch (target) {
            .native, .universal => "macos/GhosttyKit.xcframework",
            .rootshell_appstore => "macos/GhosttyKitAppStore.xcframework",
            .rootshell_standalone => "macos/GhosttyKitStandalone.xcframework",
        } },
        .libraries = switch (target) {
            .universal => &.{
                .{
                    .library = macos_universal.output,
                    .headers = headers,
                    .dsym = macos_universal.dsym,
                },
                .{
                    .library = ios.output,
                    .headers = headers,
                    .dsym = ios.dsym,
                },
                .{
                    .library = ios_sim.output,
                    .headers = headers,
                    .dsym = ios_sim.dsym,
                },
                .{
                    .library = visionos.output,
                    .headers = headers,
                    .dsym = visionos.dsym,
                },
                .{
                    .library = visionos_sim.output,
                    .headers = headers,
                    .dsym = visionos_sim.dsym,
                },
                .{
                    .library = catalyst_universal.output,
                    .headers = headers,
                    .dsym = catalyst_universal.dsym,
                },
            },

            .native => &.{.{
                .library = macos_native.output,
                .headers = headers,
                .dsym = macos_native.dsym,
            }},

            .rootshell_appstore => &.{
                .{
                    .library = ios.output,
                    .headers = headers,
                    .dsym = ios.dsym,
                },
                .{
                    .library = ios_sim.output,
                    .headers = headers,
                    .dsym = ios_sim.dsym,
                },
                .{
                    .library = visionos.output,
                    .headers = headers,
                    .dsym = visionos.dsym,
                },
                .{
                    .library = visionos_sim.output,
                    .headers = headers,
                    .dsym = visionos_sim.dsym,
                },
                .{
                    .library = catalyst_universal.output,
                    .headers = headers,
                    .dsym = catalyst_universal.dsym,
                },
            },

            .rootshell_standalone => &.{.{
                .library = catalyst_universal.output,
                .headers = headers,
                .dsym = catalyst_universal.dsym,
            }},
        },
    });

    return .{
        .xcframework = xcframework,
        .target = target,
    };
}

pub fn install(self: *const GhosttyXCFramework) void {
    const b = self.xcframework.step.owner;
    self.addStepDependencies(b.getInstallStep());
}

pub fn addStepDependencies(
    self: *const GhosttyXCFramework,
    other_step: *std.Build.Step,
) void {
    other_step.dependOn(self.xcframework.step);
}
