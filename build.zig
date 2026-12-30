const std = @import("std");

pub const system_libs = [_][]const u8{ "ssl", "crypto", "pam", "va", "va-drm", "gbm", "vulkan", "xkbcommon", "opus", "fdk-aac", "gsm", "fuse3", "pipewire-0.3", "libsystemd", "ei" };

// For translate-c: headers outside /usr/include.
const system_include_dirs = [_][]const u8{ "/usr/include/pipewire-0.3", "/usr/include/spa-0.2", "/usr/include/libei-1.0" };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const tc = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
    });
    for (system_include_dirs) |d| tc.addSystemIncludePath(.{ .cwd_relative = d });
    const c_mod = tc.createModule();

    const lib_mod = b.addModule("omastation", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    lib_mod.addImport("c", c_mod);
    for (system_libs) |l| lib_mod.linkSystemLibrary(l, .{});

    // Wayland bindings generated from protocols/*.xml.
    const wl_protocols_mod = addWaylandProtocols(b);
    lib_mod.addImport("wl_protocols", wl_protocols_mod);

    const exe = b.addExecutable(.{
        .name = "omastation",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "omastation", .module = lib_mod },
                .{ .name = "c", .module = c_mod },
            },
        }),
    });
    for (system_libs) |l| exe.root_module.linkSystemLibrary(l, .{});
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run the server").dependOn(&run_cmd.step);

    // `zig build bench -- --size 3840x2160`: CPU codec timings (src/bench.zig).
    const bench = b.addExecutable(.{
        .name = "omastation-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bench.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "c", .module = c_mod }},
        }),
    });
    for (system_libs) |l| bench.root_module.linkSystemLibrary(l, .{});
    const run_bench = b.addRunArtifact(bench);
    run_bench.addPassthruArgs();
    b.step("bench", "Time the CPU codecs (RemoteFX, progressive) on synthetic frames").dependOn(&run_bench.step);

    // `zig build capbench -- --output NAME --mode dmabuf`: what capturing an output costs, the
    // compositor's side included (src/capbench.zig); run it against a nested compositor.
    const capbench = b.addExecutable(.{
        .name = "omastation-capbench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/capbench.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "omastation", .module = lib_mod },
                .{ .name = "c", .module = c_mod },
            },
        }),
    });
    for (system_libs) |l| capbench.root_module.linkSystemLibrary(l, .{});
    const run_capbench = b.addRunArtifact(capbench);
    run_capbench.addPassthruArgs();
    const capbench_step = b.step("capbench", "Measure output capture (shm or dmabuf) against WAYLAND_DISPLAY");
    capbench_step.dependOn(&b.addInstallArtifact(capbench, .{}).step);
    capbench_step.dependOn(&run_capbench.step);

    // `zig build cursorprobe -- --output NAME`: every image the compositor's cursor capture gives
    // (src/cursorprobe.zig); run it against a nested compositor and change the cursor there.
    const cursorprobe = b.addExecutable(.{
        .name = "omastation-cursorprobe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cursorprobe.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "omastation", .module = lib_mod },
                .{ .name = "c", .module = c_mod },
            },
        }),
    });
    for (system_libs) |l| cursorprobe.root_module.linkSystemLibrary(l, .{});
    const run_cursorprobe = b.addRunArtifact(cursorprobe);
    run_cursorprobe.addPassthruArgs();
    const cursorprobe_step = b.step("cursorprobe", "Print the cursor images WAYLAND_DISPLAY's cursor capture gives");
    cursorprobe_step.dependOn(&b.addInstallArtifact(cursorprobe, .{}).step);
    cursorprobe_step.dependOn(&run_cursorprobe.step);

    // `zig build test-nested`: window fitting against a nested headless Hyprland (src/nestedtest.zig);
    // needs Hyprland and Quickshell, run inside a Wayland session.
    const nestedtest = b.addExecutable(.{
        .name = "omastation-nestedtest",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/nestedtest.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "omastation", .module = lib_mod },
                .{ .name = "c", .module = c_mod },
            },
        }),
    });
    for (system_libs) |l| nestedtest.root_module.linkSystemLibrary(l, .{});
    b.step("test-nested", "Fit floating windows on a nested headless Hyprland (needs Hyprland, Quickshell, a Wayland session)").dependOn(&b.addRunArtifact(nestedtest).step);

    const kde_nestedtest = b.addExecutable(.{
        .name = "omastation-kde-nestedtest",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/kde_nestedtest.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "omastation", .module = lib_mod },
                .{ .name = "c", .module = c_mod },
            },
        }),
    });
    for (system_libs) |l| kde_nestedtest.root_module.linkSystemLibrary(l, .{});
    const run_kde_nested = b.addRunArtifact(kde_nestedtest);
    run_kde_nested.addPassthruArgs();
    const kde_nested_step = b.step("test-kde-nested", "Run KDE Plasma Wayland (KWin) live integration tests");
    kde_nested_step.dependOn(&b.addInstallArtifact(kde_nestedtest, .{}).step);
    kde_nested_step.dependOn(&run_kde_nested.step);

    const test_filters = b.option([]const []const u8, "test-filter", "unit tests: only those whose name contains this") orelse &.{};
    const lib_tests = b.addTest(.{ .root_module = lib_mod, .filters = test_filters });
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(lib_tests).step);
    const exe_tests = b.addTest(.{ .name = "main", .root_module = exe.root_module });
    test_step.dependOn(&b.addRunArtifact(exe_tests).step);
}

const wl_protocol_xmls = [_][]const u8{
    "protocols/wayland.xml",
    "protocols/linux-dmabuf-v1.xml",
    "protocols/ext-image-capture-source-v1.xml",
    "protocols/ext-image-copy-capture-v1.xml",
    "protocols/ext-data-control-v1.xml",
    "protocols/wlr-screencopy-unstable-v1.xml",
    "protocols/wlr-virtual-pointer-unstable-v1.xml",
    "protocols/virtual-keyboard-unstable-v1.xml",
    "protocols/zkde-screencast-unstable-v1.xml",
    "protocols/kde-output-device-v2.xml",
    "protocols/kde-output-management-v2.xml",
    "protocols/dpms.xml",
    "protocols/keystate.xml",
};

fn addWaylandProtocols(b: *std.Build) *std.Build.Module {
    const scanner = b.addExecutable(.{
        .name = "wl-scanner",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wl/scanner.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const gen = b.addRunArtifact(scanner);
    const out = gen.addOutputFileArg("wl_protocols.zig");
    for (wl_protocol_xmls) |x| gen.addFileArg(b.path(x));
    b.step("wl-gen", "Generate the Wayland protocol bindings (inspect with --verbose)").dependOn(&gen.step);
    return b.createModule(.{ .root_source_file = out });
}
