const std = @import("std");
const c = @import("c");
const omastation = @import("omastation");

const kde = omastation.session.kde;
const KdeDesktop = kde.desktop.KdeDesktop;
const kde_outputs = kde.outputs;
const kde_dbus = kde.dbus;
const kde_ini = kde.ini;
const kde_kbd = kde.keyboard;
const kde_altdrag = kde.altdrag;
const kwin_bridge = kde.kwin_bridge;
const multimon = omastation.session.multimon;
const window_fit = omastation.session.window_fit;
const clipboard = omastation.session.clipboard;
const remoteapp = omastation.session.remoteapp;
const toplevels = omastation.session.toplevels;
const fastpath = omastation.fastpath;
const cliprdr = omastation.channel.cliprdr;
const rail = omastation.channel.rail;
const bytes = omastation.bytes;
const wl = omastation.wl;
const Encoder = omastation.server.encoder.Encoder;
const Rect = window_fit.Rect;

extern "c" var environ: [*:null]?[*:0]u8;

pub const std_options: std.Options = .{
    .log_level = .info,
};

const TestEnv = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    wayland_display: []const u8,
    dbus_address: []const u8,
    runtime_dir: []const u8,
    helpers_dir: []const u8,
    ready_file: ?[]const u8 = null,
    output_name: ?[]const u8 = null,
    log_path: ?[]const u8 = null,

    fn kdeConfig(self: *const TestEnv) omastation.session.backend.KdeConfig {
        return .{
            .wayland_display = self.wayland_display,
            .dbus_address = self.dbus_address,
            .runtime_dir = self.runtime_dir,
        };
    }

    fn helperPath(self: *const TestEnv, a: std.mem.Allocator, name: []const u8) ![]u8 {
        return std.fmt.allocPrint(a, "{s}/{s}", .{ self.helpers_dir, name });
    }

    fn statePath(self: *const TestEnv, a: std.mem.Allocator, rel: []const u8) ![:0]u8 {
        const dir_z = try std.fmt.allocPrintSentinel(a, "{s}/omastation", .{self.runtime_dir}, 0);
        defer a.free(dir_z);
        _ = c.mkdir(dir_z.ptr, 0o700);
        return std.fmt.allocPrintSentinel(a, "{s}/omastation/{s}", .{ self.runtime_dir, rel }, 0);
    }

    fn configPath(self: *const TestEnv, a: std.mem.Allocator, name: []const u8) ![:0]u8 {
        if (self.env.get("XDG_CONFIG_HOME")) |x| {
            if (x.len > 0) {
                const dir_z = try a.dupeSentinel(u8, x, 0);
                defer a.free(dir_z);
                _ = c.mkdir(dir_z.ptr, 0o755);
                return std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ x, name }, 0);
            }
        }
        const home = self.env.get("HOME") orelse "/home/qa";
        const cfg_z = try std.fmt.allocPrintSentinel(a, "{s}/.config", .{home}, 0);
        defer a.free(cfg_z);
        _ = c.mkdir(cfg_z.ptr, 0o755);
        return std.fmt.allocPrintSentinel(a, "{s}/.config/{s}", .{ home, name }, 0);
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var case_name: ?[]const u8 = null;
    var ready_file: ?[]const u8 = null;
    var output_name: ?[]const u8 = null;
    var log_path: ?[]const u8 = null;
    var check_build = false;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--check-build")) {
            check_build = true;
        } else if (std.mem.eql(u8, args[i], "--case") and i + 1 < args.len) {
            i += 1;
            case_name = args[i];
        } else if (std.mem.eql(u8, args[i], "--ready-file") and i + 1 < args.len) {
            i += 1;
            ready_file = args[i];
        } else if (std.mem.eql(u8, args[i], "--output") and i + 1 < args.len) {
            i += 1;
            output_name = args[i];
        } else if (std.mem.eql(u8, args[i], "--log") and i + 1 < args.len) {
            i += 1;
            log_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--help") or std.mem.eql(u8, args[i], "-h")) {
            std.debug.print(
                \\usage: omastation-kde-nestedtest [--check-build] [--case NAME] [--ready-file PATH] [--output NAME] [--log PATH]
                \\cases: 1-shm, 1-gpu, 2-shm, 2-gpu, 3-auto, 3-paint, 4, 5, 6, 7, 8,
                \\       9-clean, 9-crash-hold, 9-verify-recovered,
                \\       10-plugin, 10-plugin-prod, 10-unauth-stream
                \\
            , .{});
            return;
        }
    }

    if (check_build) {
        std.debug.print("omastation-kde-nestedtest: build OK\n", .{});
        return;
    }

    const env = init.environ_map;
    const wl_disp = env.get("WAYLAND_DISPLAY") orelse {
        std.debug.print("test-kde-nested skipped: WAYLAND_DISPLAY unset\n", .{});
        return;
    };
    const dbus_addr = env.get("DBUS_SESSION_BUS_ADDRESS") orelse {
        std.debug.print("test-kde-nested skipped: DBUS_SESSION_BUS_ADDRESS unset\n", .{});
        return;
    };
    const rt_dir = env.get("XDG_RUNTIME_DIR") orelse {
        std.debug.print("test-kde-nested skipped: XDG_RUNTIME_DIR unset\n", .{});
        return;
    };

    if (case_name == null and !kwinOnBus(dbus_addr)) {
        std.debug.print("test-kde-nested skipped: org.kde.KWin not found on session D-Bus\n", .{});
        return;
    }

    const helpers_dir = env.get("TIER2_HELPERS_DIR") orelse "/tmp/tier2-helpers";
    var te: TestEnv = .{
        .gpa = gpa,
        .io = init.io,
        .env = env,
        .wayland_display = wl_disp,
        .dbus_address = dbus_addr,
        .runtime_dir = rt_dir,
        .helpers_dir = helpers_dir,
        .ready_file = ready_file,
        .output_name = output_name,
        .log_path = log_path,
    };

    const selected = case_name orelse "1-shm";
    std.debug.print("=== [KDE-TIER2] running case: {s} ===\n", .{selected});
    const fds_before = countOpenFds();

    if (std.mem.eql(u8, selected, "1-shm")) {
        try case1EnterTakeover(&te, false);
    } else if (std.mem.eql(u8, selected, "1-gpu")) {
        try case1EnterTakeover(&te, true);
    } else if (std.mem.eql(u8, selected, "2-shm")) {
        try case2PixelCapture(&te, false);
    } else if (std.mem.eql(u8, selected, "2-gpu")) {
        try case2PixelCapture(&te, true);
    } else if (std.mem.eql(u8, selected, "3-auto")) {
        try case3CursorAuto(&te);
    } else if (std.mem.eql(u8, selected, "3-paint")) {
        try case3CursorPaint(&te);
    } else if (std.mem.eql(u8, selected, "4")) {
        try case4ResizeAndRelayout(&te);
    } else if (std.mem.eql(u8, selected, "5")) {
        try case5EisInput(&te);
    } else if (std.mem.eql(u8, selected, "6")) {
        try case6WindowFit(&te);
    } else if (std.mem.eql(u8, selected, "7")) {
        try case7Clipboard(&te);
    } else if (std.mem.eql(u8, selected, "8")) {
        try case8RemoteApp(&te);
    } else if (std.mem.eql(u8, selected, "9-clean")) {
        try case9CleanLeave(&te);
    } else if (std.mem.eql(u8, selected, "9-crash-hold")) {
        try case9CrashHold(&te);
    } else if (std.mem.eql(u8, selected, "9-verify-recovered")) {
        try case9VerifyRecovered(&te);
    } else if (std.mem.eql(u8, selected, "10-plugin")) {
        try case10KwinPlugin(&te, false);
    } else if (std.mem.eql(u8, selected, "10-plugin-prod")) {
        try case10KwinPlugin(&te, true);
    } else if (std.mem.eql(u8, selected, "10-unauth-stream")) {
        try case10UnauthStreamWorker(&te);
    } else {
        std.debug.print("unknown case: {s}\n", .{selected});
        return error.UnknownCase;
    }

    const fds_after = countOpenFds();
    std.debug.print("=== [KDE-TIER2] PASS case={s} (fds before={d}, after={d}) ===\n", .{ selected, fds_before, fds_after });
}

fn kwinOnBus(addr: []const u8) bool {
    var bus = kde_dbus.Bus.openAddress(addr) catch return false;
    defer bus.deinit();
    return bus.callBool(
        "org.freedesktop.DBus",
        "/org/freedesktop/DBus",
        "org.freedesktop.DBus",
        "NameHasOwner",
        &.{.{ .string = "org.kde.KWin" }},
        1000,
    ) catch false;
}

fn case1EnterTakeover(te: *const TestEnv, gpu_capture: bool) !void {
    const gpa = te.gpa;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    {
        var obs = try OutputObserver.init(gpa, te.wayland_display);
        defer obs.deinit();
        const v0 = obs.find("Virtual-0") orelse {
            std.debug.print("FAIL: initial Virtual-0 not found in kde_output_device_v2\n", .{});
            return error.InitialVirtual0Missing;
        };
        if (!v0.enabled) return error.InitialVirtual0Disabled;
        const m = v0.effectiveMode() orelse return error.InitialVirtual0NoMode;
        std.debug.print("pre-enter Virtual-0: enabled={} mode={d}x{d}@{d}mHz\n", .{ v0.enabled, m.width, m.height, m.refresh_mhz });
        if (m.width != 1024 or m.height != 768) {
            std.debug.print("FAIL: expected Virtual-0 1024x768, got {d}x{d}\n", .{ m.width, m.height });
            return error.WrongInitialVirtual0Mode;
        }
    }

    const restore_path = try te.statePath(a, "kde-console-restore.json");
    kde_outputs.RestoreSnapshot.removeFile(restore_path);

    const d = try KdeDesktop.create(gpa, te.kdeConfig(), .{
        .width = 1280,
        .height = 720,
        .scale_percent = 100,
        .cursor = .auto,
        .gpu_capture = gpu_capture,
        .lock_command = "",
        .console_state_path = restore_path,
    });
    defer d.destroy();

    try d.enter();

    try expect(d.eventsFd() >= 0, "eventsFd() >= 0");
    try expect(d.waylandFd() >= 0, "waylandFd() >= 0");
    try expect(d.handable(), "handable() == true");
    try expect(d.width() == 1280 and d.height() == 720, "desktop dimensions 1280x720");
    try expect(d.outputCount() == 1, "outputCount == 1");
    try expect(d.windowSource() != null, "KWin bridge windowSource != null");

    {
        var obs = try OutputObserver.init(gpa, te.wayland_display);
        defer obs.deinit();
        const rdp1 = obs.find("Virtual-RDP-1") orelse {
            std.debug.print("FAIL: Virtual-RDP-1 not found after enter()\n", .{});
            return error.VirtualRdp1Missing;
        };
        const m = rdp1.effectiveMode() orelse return error.VirtualRdp1NoMode;
        std.debug.print("post-enter Virtual-RDP-1: enabled={} mode={d}x{d} scale={d:.2}\n", .{ rdp1.enabled, m.width, m.height, rdp1.scale() });
        try expect(rdp1.enabled, "Virtual-RDP-1 enabled");
        try expect(m.width == 1280 and m.height == 720, "Virtual-RDP-1 mode 1280x720");

        const v0 = obs.find("Virtual-0") orelse {
            std.debug.print("FAIL: Virtual-0 disappeared instead of disabled\n", .{});
            return error.Virtual0Missing;
        };
        std.debug.print("post-enter Virtual-0: enabled={}\n", .{v0.enabled});
        try expect(!v0.enabled, "Virtual-0 disabled atomically on enter()");
    }

    const snap = (try kde_outputs.RestoreSnapshot.readFile(a, restore_path)) orelse {
        std.debug.print("FAIL: kde-console-restore.json missing at {s}\n", .{restore_path});
        return error.RestoreFileMissing;
    };
    var found_v0 = false;
    for (snap.outputs) |o| {
        std.debug.print("restore.json output: name={s} enabled={} {d}x{d} pos=({d},{d})\n", .{ o.name, o.enabled, o.width, o.height, o.x, o.y });
        if (std.mem.eql(u8, o.name, "Virtual-0")) {
            try expect(o.enabled, "restore.json Virtual-0 enabled=true");
            try expect(o.width == 1024 and o.height == 768, "restore.json Virtual-0 1024x768");
            found_v0 = true;
        }
    }
    try expect(found_v0, "restore.json recorded Virtual-0");

    const frame = try waitFrame(d, 0, 1280, 720, 6000);
    std.debug.print("case1 (gpu_capture={}): initial frame {d}x{d} dmabuf={} stride={d}\n", .{
        gpu_capture, frame.width, frame.height, frame.dmabuf != null, frame.stride,
    });
}

fn case2PixelCapture(te: *const TestEnv, gpu_capture: bool) !void {
    const gpa = te.gpa;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const restore_path = try te.statePath(a, "kde-console-restore.json");
    const d = try KdeDesktop.create(gpa, te.kdeConfig(), .{
        .width = 1280,
        .height = 720,
        .scale_percent = 100,
        .cursor = .auto,
        .gpu_capture = gpu_capture,
        .lock_command = "",
        .console_state_path = restore_path,
    });
    defer d.destroy();
    try d.enter();

    const qt_bin = try te.helperPath(a, "tier2_qt_app");
    const log_path = try std.fmt.allocPrint(a, "{s}/case2-qt.log", .{te.runtime_dir});
    var child = try ChildProc.spawn(a, &.{
        qt_bin,
        "--mode",
        "paint",
        "--color",
        "EE2233",
        "--w",
        "640",
        "--h",
        "480",
        "--title",
        "Tier2RedWindow",
        "--screen",
        "Virtual-RDP-1",
        "--frameless",
        "--log",
        log_path,
    }, log_path);
    defer child.stop();

    try waitForFileContains(a, log_path, "READY", 8000);
    try d.onPointer(fastpath.ptr_move, 2, 2, false);

    var enc = Encoder.init(gpa);
    defer enc.deinit();
    try enc.reset(1280, 720);

    var saw_dmabuf = false;
    var saw_shm = false;
    var verified_red = false;
    var best_red_count: usize = 0;

    const deadline = nowMs() + 10_000;
    while (nowMs() < deadline) {
        pumpDesktop(d, 50);
        const fs = d.frameSource(0);
        const f = fs.take() orelse continue;
        if (f.width != 1280 or f.height != 720) continue;

        if (f.dmabuf != null) {
            saw_dmabuf = true;
            const gh = fs.gpu() orelse return error.MissingGpuHandle;
            const changed = try gh.out.diff(gh.cap, &enc, f, .none);
            if (changed != null and enc.valid) {
                try enc.freshenAll();
                const red = countRedPixels(enc.shadow, enc.width * 4, enc.width, enc.height, .xrgb8888);
                if (red > best_red_count) best_red_count = red;
                if (red >= 640 * 480 / 2) {
                    verified_red = true;
                    break;
                }
            }
        } else {
            saw_shm = true;
            try expect(f.data.len >= @as(usize, f.stride) * f.height, "SHM frame buffer length >= stride*height");
            const red = countRedPixels(f.data, f.stride, f.width, f.height, f.format);
            if (red > best_red_count) best_red_count = red;
            if (red >= 640 * 480 / 2) {
                verified_red = true;
                break;
            }
        }
    }

    std.debug.print("case2 (gpu_capture={}): saw_dmabuf={} saw_shm={} best_red_pixels={d} (expected >= {d})\n", .{
        gpu_capture, saw_dmabuf, saw_shm, best_red_count, 640 * 480 / 2,
    });
    if (!gpu_capture) {
        try expect(!saw_dmabuf and saw_shm, "SHM mode must use SHM frames");
    } else {
        try expect(saw_dmabuf or saw_shm, "GPU mode must deliver DMA-BUF or graceful SHM fallback frames");
    }
    if (!verified_red) {
        std.debug.print("FAIL: expected solid #EE2233 red region (>= {d} pixels), max observed={d}\n", .{ 640 * 480 / 2, best_red_count });
        return error.RedRegionNotCaptured;
    }
}

fn countRedPixels(data: []const u8, stride: usize, width: u32, height: u32, fmt: wl.proto.WlShm.Format) usize {
    var count: usize = 0;
    const is_bgr = fmt == .xrgb8888 or fmt == .argb8888;
    var y: u32 = 0;
    while (y < height) : (y += 1) {
        const row = data[y * stride ..][0 .. @as(usize, width) * 4];
        var x: u32 = 0;
        while (x < width) : (x += 1) {
            const p = row[x * 4 ..][0..4];
            const r = if (is_bgr) p[2] else p[0];
            const g = p[1];
            const b = if (is_bgr) p[0] else p[2];
            if (r >= 0xDC and g <= 0x35 and b <= 0x45) count += 1;
        }
    }
    return count;
}

fn case3CursorAuto(te: *const TestEnv) !void {
    const gpa = te.gpa;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const restore_path = try te.statePath(a, "kde-console-restore.json");
    const d = try KdeDesktop.create(gpa, te.kdeConfig(), .{
        .width = 1280,
        .height = 720,
        .scale_percent = 100,
        .cursor = .auto,
        .gpu_capture = false,
        .lock_command = "",
        .console_state_path = restore_path,
    });
    defer d.destroy();
    try d.enter();

    const qt_bin = try te.helperPath(a, "tier2_qt_app");
    const log_path = try std.fmt.allocPrint(a, "{s}/case3-auto-bg.log", .{te.runtime_dir});
    var bg = try ChildProc.spawn(a, &.{
        qt_bin,
        "--mode",
        "paint",
        "--color",
        "000000",
        "--w",
        "1280",
        "--h",
        "720",
        "--title",
        "BlackBgAuto",
        "--screen",
        "Virtual-RDP-1",
        "--frameless",
        "--log",
        log_path,
    }, log_path);
    defer bg.stop();
    try waitForFileContains(a, log_path, "READY", 8000);

    const pts = [_][2]u16{ .{ 300, 220 }, .{ 420, 300 }, .{ 540, 360 } };
    var latest_frame_buf = try gpa.alloc(u8, 1280 * 720 * 4);
    defer gpa.free(latest_frame_buf);
    var have_frame = false;

    for (pts) |pt| {
        try d.onPointer(fastpath.ptr_move, pt[0], pt[1], false);
        const step_end = nowMs() + 500;
        while (nowMs() < step_end) {
            pumpDesktop(d, 30);
            if (d.takeFrame()) |f| {
                if (f.width == 1280 and f.height == 720 and f.dmabuf == null) {
                    for (0..f.height) |y| {
                        @memcpy(latest_frame_buf[y * 1280 * 4 ..][0 .. 1280 * 4], f.data[y * f.stride ..][0 .. 1280 * 4]);
                    }
                    have_frame = true;
                }
            }
        }
    }

    const ct = d.cursorTracker();
    std.debug.print("case3-auto: works={} painting={} hidden={} has_image={} shape_serial={d}\n", .{
        ct.works, ct.painting, ct.hidden, ct.image != null, ct.shape_serial,
    });
    try expect(ct.works, "cursorTracker().works == true");
    try expect(!ct.painting, "cursorTracker().painting == false (client draws pointer)");
    const img = ct.image orelse return error.MissingCursorImage;
    const nonzero_cursor_px = countNonZeroAlpha(img.pixels);
    std.debug.print("case3-auto cursor image: {d}x{d} hotspot=({d},{d}) nonzero_alpha_px={d}\n", .{
        img.width, img.height, img.hot_x, img.hot_y, nonzero_cursor_px,
    });
    try expect(img.width > 0 and img.height > 0, "cursor image non-empty dimensions");
    try expect(img.hot_x < img.width and img.hot_y < img.height, "cursor hotspot in bounds");
    try expect(nonzero_cursor_px > 0, "cursor image has visible pixels");

    try expect(have_frame, "must have captured 1280x720 frame");
    const box_nonblack = countNonBlackInBox(latest_frame_buf, 1280 * 4, 1280, 720, 540, 360, 48);
    std.debug.print("case3-auto: frame non-black pixels in 96x96 box around pointer (540,360) = {d}\n", .{box_nonblack});
    if (box_nonblack != 0) {
        std.debug.print("FAIL: cursor pixels leaked into video frame in metadata (--cursor auto) mode!\n", .{});
        return error.CursorBakedInAutoMode;
    }
}

fn case3CursorPaint(te: *const TestEnv) !void {
    const gpa = te.gpa;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const restore_path = try te.statePath(a, "kde-console-restore.json");
    const d = try KdeDesktop.create(gpa, te.kdeConfig(), .{
        .width = 1280,
        .height = 720,
        .scale_percent = 100,
        .cursor = .paint,
        .gpu_capture = false,
        .lock_command = "",
        .console_state_path = restore_path,
    });
    defer d.destroy();
    try d.enter();

    const qt_bin = try te.helperPath(a, "tier2_qt_app");
    const log_path = try std.fmt.allocPrint(a, "{s}/case3-paint-bg.log", .{te.runtime_dir});
    var bg = try ChildProc.spawn(a, &.{
        qt_bin,
        "--mode",
        "paint",
        "--color",
        "000000",
        "--w",
        "1280",
        "--h",
        "720",
        "--title",
        "BlackBgPaint",
        "--screen",
        "Virtual-RDP-1",
        "--frameless",
        "--log",
        log_path,
    }, log_path);
    defer bg.stop();
    try waitForFileContains(a, log_path, "READY", 8000);

    var latest_frame_buf = try gpa.alloc(u8, 1280 * 720 * 4);
    defer gpa.free(latest_frame_buf);
    var have_frame = false;

    const pts = [_][2]u16{ .{ 300, 220 }, .{ 540, 360 } };
    for (pts) |pt| {
        try d.onPointer(fastpath.ptr_move, pt[0], pt[1], false);
        const step_end = nowMs() + 600;
        while (nowMs() < step_end) {
            pumpDesktop(d, 30);
            if (d.takeFrame()) |f| {
                if (f.width == 1280 and f.height == 720 and f.dmabuf == null) {
                    for (0..f.height) |y| {
                        @memcpy(latest_frame_buf[y * 1280 * 4 ..][0 .. 1280 * 4], f.data[y * f.stride ..][0 .. 1280 * 4]);
                    }
                    have_frame = true;
                }
            }
        }
    }

    const ct = d.cursorTracker();
    std.debug.print("case3-paint: painting={} works={} has_image={} shape_serial={d}\n", .{
        ct.painting, ct.works, ct.image != null, ct.shape_serial,
    });
    try expect(ct.painting, "cursorTracker().painting == true in paint mode");
    try expect(ct.image == null, "metadata cursor image not used in paint mode");
    try expect(have_frame, "must have captured 1280x720 frame");

    const box_at_cur = countNonBlackInBox(latest_frame_buf, 1280 * 4, 1280, 720, 540, 360, 48);
    const box_at_old = countNonBlackInBox(latest_frame_buf, 1280 * 4, 1280, 720, 300, 220, 48);
    std.debug.print("case3-paint: non-black pixels around (540,360)={d}, around old (300,220)={d}\n", .{ box_at_cur, box_at_old });
    if (box_at_cur == 0) {
        std.debug.print("FAIL: cursor was NOT baked into captured frame in --cursor paint mode!\n", .{});
        return error.CursorNotBakedInPaintMode;
    }
    try expect(box_at_old == 0, "old cursor position cleared cleanly");
}

fn countNonZeroAlpha(pixels: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i + 3 < pixels.len) : (i += 4) {
        if (pixels[i + 3] != 0) n += 1;
    }
    return n;
}

fn countNonBlackInBox(data: []const u8, stride: usize, width: u32, height: u32, cx: u32, cy: u32, radius: u32) usize {
    const x0 = if (cx > radius) cx - radius else 0;
    const y0 = if (cy > radius) cy - radius else 0;
    const x1 = @min(width, cx + radius);
    const y1 = @min(height, cy + radius);
    var count: usize = 0;
    var y = y0;
    while (y < y1) : (y += 1) {
        const row = data[y * stride ..][0 .. @as(usize, width) * 4];
        var x = x0;
        while (x < x1) : (x += 1) {
            const p = row[x * 4 ..][0..4];
            if (p[0] > 4 or p[1] > 4 or p[2] > 4) count += 1;
        }
    }
    return count;
}

fn case4ResizeAndRelayout(te: *const TestEnv) !void {
    const gpa = te.gpa;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const restore_path = try te.statePath(a, "kde-console-restore.json");
    const d = try KdeDesktop.create(gpa, te.kdeConfig(), .{
        .width = 1280,
        .height = 720,
        .scale_percent = 100,
        .cursor = .auto,
        .gpu_capture = false,
        .lock_command = "",
        .console_state_path = restore_path,
    });
    defer d.destroy();
    try d.enter();

    _ = try waitFrame(d, 0, 1280, 720, 6000);
    const orig_stream = d.streams[0] orelse return error.MissingStream0;
    const orig_serial = orig_stream.object_serial;
    const orig_node = orig_stream.node_id;

    try d.resize(1920, 1080, 100);
    try d.onPointer(fastpath.ptr_move, 960, 540, false);
    const f1920 = try waitFrame(d, 0, 1920, 1080, 8000);
    std.debug.print("case4a resize 1920x1080: got frame {d}x{d}, same_stream={} serial={?d}->{?d} node={?d}->{?d}\n", .{
        f1920.width,
        f1920.height,
        d.streams[0] == orig_stream,
        orig_serial,
        if (d.streams[0]) |s| s.object_serial else null,
        orig_node,
        if (d.streams[0]) |s| s.node_id else null,
    });
    try expect(d.streams[0] == orig_stream, "Virtual-RDP-1 must resize IN-PLACE without recreating stream");
    {
        var obs = try OutputObserver.init(gpa, te.wayland_display);
        defer obs.deinit();
        const r1 = obs.find("Virtual-RDP-1") orelse return error.VirtualRdp1Missing;
        const m = r1.effectiveMode() orelse return error.VirtualRdp1NoMode;
        try expect(m.width == 1920 and m.height == 1080, "kde_output_device_v2 Virtual-RDP-1 mode == 1920x1080");
    }

    try d.resize(800, 600, 125);
    try d.onPointer(fastpath.ptr_move, 400, 300, false);
    const f800 = try waitFrame(d, 0, 800, 600, 8000);
    std.debug.print("case4b resize 800x600@125%: got frame {d}x{d}\n", .{ f800.width, f800.height });
    try expect(d.streams[0] == orig_stream, "Virtual-RDP-1 still in-place after scaled resize");
    {
        const mgr = d.outputs_mgr orelse return error.OutputsMgrMissing;
        const own_r1 = mgr.findDeviceByName("Virtual-RDP-1") orelse return error.OwnVirtualRdp1Missing;
        const own_m = own_r1.effectiveMode() orelse return error.OwnVirtualRdp1NoMode;
        std.debug.print("case4b KdeDesktop internal Virtual-RDP-1 device: mode={d}x{d} scale={d:.3}\n", .{
            own_m.width, own_m.height, own_r1.scale(),
        });
        try expect(own_m.width == 800 and own_m.height == 600, "KdeDesktop internal Virtual-RDP-1 mode == 800x600");
        try expect(@abs(own_r1.scale() - 1.25) < 0.01, "KdeDesktop internal Virtual-RDP-1 scale == 1.25");
    }
    {
        var obs = try OutputObserver.init(gpa, te.wayland_display);
        defer obs.deinit();
        const r1 = obs.find("Virtual-RDP-1") orelse return error.VirtualRdp1Missing;
        const m = r1.effectiveMode() orelse return error.VirtualRdp1NoMode;
        std.debug.print("case4b Virtual-RDP-1 device: mode={d}x{d} scale={d:.3}\n", .{ m.width, m.height, r1.scale() });
        try expect(m.width == 800 and m.height == 600, "Virtual-RDP-1 mode == 800x600");
        try expect(@abs(r1.scale() - 1.25) < 0.01, "Virtual-RDP-1 scale == 1.25");
    }

    var lay2: multimon.Layout = .{ .count = 2 };
    lay2.monitors[0] = .{
        .left = 0,
        .top = 0,
        .width = 1280,
        .height = 720,
        .primary = true,
        .attributes = .{ .desktop_scale_factor = 100, .device_scale_factor = 100 },
    };
    lay2.monitors[1] = .{
        .left = 1280,
        .top = 0,
        .width = 1440,
        .height = 900,
        .primary = false,
        .attributes = .{ .desktop_scale_factor = 150, .device_scale_factor = 100 },
    };
    try d.relayout(&lay2);
    try expect(d.outputCount() == 2, "outputCount == 2");
    try d.onPointer(fastpath.ptr_move, 640, 360, false);
    try d.onPointer(fastpath.ptr_move, 1600, 300, false);
    const f2_0 = try waitFrame(d, 0, 1280, 720, 8000);
    const f2_1 = try waitFrame(d, 1, 1440, 900, 8000);
    std.debug.print("case4c 2-mon frames: RDP-1={d}x{d}, RDP-2={d}x{d}\n", .{ f2_0.width, f2_0.height, f2_1.width, f2_1.height });
    {
        var obs = try OutputObserver.init(gpa, te.wayland_display);
        defer obs.deinit();
        const r1 = obs.find("Virtual-RDP-1") orelse return error.VirtualRdp1Missing;
        const r2 = obs.find("Virtual-RDP-2") orelse return error.VirtualRdp2Missing;
        try expect(r1.enabled and @abs(r1.scale() - 1.0) < 0.01, "Virtual-RDP-1 enabled @ 1.0");
        try expect(r2.enabled and @abs(r2.scale() - 1.5) < 0.01, "Virtual-RDP-2 enabled @ 1.5");
    }

    var lay3 = lay2;
    lay3.count = 3;
    lay3.monitors[2] = .{
        .left = 1280 + 1440,
        .top = 0,
        .width = 1024,
        .height = 768,
        .primary = false,
        .attributes = .{ .desktop_scale_factor = 100, .device_scale_factor = 100 },
    };
    try d.relayout(&lay3);
    try expect(d.outputCount() == 3, "outputCount == 3");
    try d.onPointer(fastpath.ptr_move, 3000, 300, false);
    const f3_0 = try waitFrame(d, 0, 1280, 720, 8000);
    const f3_1 = try waitFrame(d, 1, 1440, 900, 8000);
    const f3_2 = try waitFrame(d, 2, 1024, 768, 8000);
    std.debug.print("case4d 3-mon frames: RDP-1={d}x{d}, RDP-2={d}x{d}, RDP-3={d}x{d}\n", .{
        f3_0.width, f3_0.height, f3_1.width, f3_1.height, f3_2.width, f3_2.height,
    });

    var lay1: multimon.Layout = .{ .count = 1 };
    lay1.monitors[0] = lay2.monitors[0];
    try d.relayout(&lay1);
    try expect(d.outputCount() == 1, "outputCount == 1 after shrink");
    try d.onPointer(fastpath.ptr_move, 640, 360, false);
    _ = try waitFrame(d, 0, 1280, 720, 8000);

    const rm_deadline = nowMs() + 5000;
    while (true) {
        var obs = try OutputObserver.init(gpa, te.wayland_display);
        defer obs.deinit();
        const has2 = obs.find("Virtual-RDP-2") != null;
        const has3 = obs.find("Virtual-RDP-3") != null;
        if (!has2 and !has3) break;
        if (nowMs() >= rm_deadline) {
            std.debug.print("FAIL: excess virtual outputs still present: RDP-2={} RDP-3={}\n", .{ has2, has3 });
            return error.ExcessOutputsNotRemoved;
        }
        pumpDesktop(d, 50);
    }
    std.debug.print("case4e: Virtual-RDP-2 and Virtual-RDP-3 cleanly removed\n", .{});
}

fn case5EisInput(te: *const TestEnv) !void {
    const gpa = te.gpa;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const kcminput_path = try te.configPath(a, "kcminputrc");
    const orig_kcminput =
        \\# Tier 2 QA original kcminputrc
        \\[Keyboard]
        \\KeyRepeat=repeat
        \\RepeatDelay=600
        \\
    ;
    try kde_ini.writeAtomic(kcminput_path, orig_kcminput);

    const restore_path = try te.statePath(a, "kde-console-restore.json");
    const repeat_state = try te.statePath(a, "kde-repeat-restore");
    const d = try KdeDesktop.create(gpa, te.kdeConfig(), .{
        .width = 1280,
        .height = 720,
        .scale_percent = 100,
        .cursor = .auto,
        .gpu_capture = false,
        .lock_command = "",
        .console_state_path = restore_path,
        .repeat_state_path = repeat_state,
    });
    var desktop_destroyed = false;
    defer if (!desktop_destroyed) d.destroy();
    try d.enter();

    {
        const active_cfg = (try kde_ini.readFile(a, kcminput_path)) orelse return error.MissingKcminputrc;
        const val = kde_ini.get(active_cfg, "Keyboard", "KeyRepeat") orelse "";
        std.debug.print("case5: active kcminputrc KeyRepeat='{s}'\n", .{val});
        try expect(std.mem.eql(u8, val, "nothing"), "kcminputrc KeyRepeat must be 'nothing' while active");
    }

    const has_text_cap = if (d.eis_client) |*ec| ec.hasText() else false;
    std.debug.print("case5: EIS hasKeyboard={} hasPointerAbs={} hasText={}\n", .{
        if (d.eis_client) |*ec| ec.hasKeyboard() else false,
        if (d.eis_client) |*ec| ec.hasPointerAbs() else false,
        has_text_cap,
    });

    const qt_bin = try te.helperPath(a, "tier2_qt_app");
    const log_path = try std.fmt.allocPrint(a, "{s}/case5-input.log", .{te.runtime_dir});
    var child = try ChildProc.spawn(a, &.{
        qt_bin,
        "--mode",
        "input",
        "--w",
        "900",
        "--h",
        "500",
        "--title",
        "Tier2InputApp",
        "--log",
        log_path,
    }, log_path);
    defer child.stop();

    try waitForFileContains(a, log_path, "READY", 8000);

    const br = d.bridge orelse return error.BridgeUnavailable;
    const win_info = try waitForBridgeWindow(d, br, "Tier2InputApp", 6000);
    const scr = br.currentSnapshot().screens[0];
    try br.setWindowGeometry(win_info.address, scr.x + 100, scr.y + 80, 900, 500);
    try br.activateWindow(win_info.address);
    pumpDesktop(d, 300);

    try d.onPointer(fastpath.ptr_move, 550, 330, false);
    pumpDesktop(d, 80);
    try d.onPointer(fastpath.ptr_button1 | fastpath.ptr_down, 550, 330, false);
    pumpDesktop(d, 40);
    try d.onPointer(fastpath.ptr_button1, 550, 330, false);
    pumpDesktop(d, 80);
    try d.onPointer(fastpath.ptr_move, 570, 340, false);
    pumpDesktop(d, 50);
    try d.onPointer(fastpath.ptr_wheel | fastpath.ptr_wheel_negative | 0x88, 0, 0, false);
    pumpDesktop(d, 50);
    try d.onPointer(fastpath.ptr_wheel | 0x78, 0, 0, false);
    pumpDesktop(d, 100);

    for ([_]u8{ 0x23, 0x12, 0x26, 0x26, 0x18 }) |sc| {
        try d.onScancode(sc, 0);
        try d.onScancode(sc, fastpath.kbd_release);
        pumpDesktop(d, 20);
    }

    try d.onScancode(0x2A, 0);
    for ([_]u8{ 0x1E, 0x30, 0x2E }) |sc| {
        try d.onScancode(sc, 0);
        try d.onScancode(sc, fastpath.kbd_release);
        pumpDesktop(d, 20);
    }
    try d.onScancode(0x2A, fastpath.kbd_release);
    pumpDesktop(d, 60);

    try d.onSync(fastpath.sync_caps_lock | fastpath.sync_num_lock);
    pumpDesktop(d, 150);
    const locks_on = d.keyboardLocks();
    std.debug.print("case5: keyboardLocks after onSync(caps|num) = {any}\n", .{locks_on});
    try expect(locks_on != null, "keyboardLocks() non-null");
    try expect(locks_on.?.on.caps and locks_on.?.on.num, "CapsLock and NumLock active after onSync");

    try d.onScancode(0x2C, 0);
    try d.onScancode(0x2C, fastpath.kbd_release);
    pumpDesktop(d, 60);

    try d.onSync(0);
    pumpDesktop(d, 150);
    const locks_off = d.keyboardLocks();
    std.debug.print("case5: keyboardLocks after onSync(0) = {any}\n", .{locks_off});
    try expect(locks_off != null and !locks_off.?.on.caps and !locks_off.?.on.num, "CapsLock and NumLock cleared after onSync(0)");

    try d.onUnicode(0x00E9, false);
    try d.onUnicode(0x00E9, true);
    pumpDesktop(d, 80);
    try d.onUnicode(0x20AC, false);
    try d.onUnicode(0x20AC, true);
    pumpDesktop(d, 80);
    try d.onUnicode(0xD83D, false);
    try d.onUnicode(0xD83D, true);
    try d.onUnicode(0xDE00, false);
    try d.onUnicode(0xDE00, true);
    pumpDesktop(d, 300);

    if (d.eis_client) |*ec| _ = ec.ping(2000) catch false;
    pumpDesktop(d, 300);

    const log_bytes = (try readFileSlice(a, log_path)) orelse return error.InputLogMissing;
    std.debug.print("--- case5 Qt input log ---\n{s}--- end log ---\n", .{log_bytes});

    try expect(std.mem.indexOf(u8, log_bytes, "MOUSE_MOVE ") != null, "Qt app received MOUSE_MOVE");
    try expect(std.mem.indexOf(u8, log_bytes, "MOUSE_PRESS btn=1 ") != null, "Qt app received left MOUSE_PRESS");
    try expect(std.mem.indexOf(u8, log_bytes, "MOUSE_RELEASE btn=1 ") != null, "Qt app received left MOUSE_RELEASE");
    try expect(std.mem.indexOf(u8, log_bytes, "WHEEL ") != null, "Qt app received WHEEL scroll");

    const final_text = try extractLastHexField(a, log_bytes, "TEXT_HEX ");
    std.debug.print("case5: final QLineEdit UTF-8 text = \"{s}\" (len={d})\n", .{ final_text, final_text.len });

    const want_scancode_prefix = "helloABCZ";
    const want_full = "helloABCZ\xc3\xa9\xe2\x82\xac\xf0\x9f\x98\x80";
    if (!std.mem.startsWith(u8, final_text, want_scancode_prefix)) {
        std.debug.print("FAIL: scancode/shift/capslock text mismatch: want prefix '{s}', got '{s}'\n", .{ want_scancode_prefix, final_text });
        return error.ScancodeInputMismatch;
    }
    if (!std.mem.eql(u8, final_text, want_full)) {
        std.debug.print("FAIL: Unicode input mismatch! want='{s}' (hex={s}), got='{s}' (hex={s})\n", .{
            want_full,
            try hexAlloc(a, want_full),
            final_text,
            try hexAlloc(a, final_text),
        });
        return error.UnicodeInputMismatch;
    }

    child.stop();
    d.destroy();
    desktop_destroyed = true;

    const restored_cfg = (try kde_ini.readFile(a, kcminput_path)) orelse return error.RestoredKcminputrcMissing;
    const restored_val = kde_ini.get(restored_cfg, "Keyboard", "KeyRepeat") orelse "";
    std.debug.print("case5: post-leave kcminputrc KeyRepeat='{s}' (exact_match={})\n", .{
        restored_val, std.mem.eql(u8, restored_cfg, orig_kcminput),
    });
    try expect(std.mem.eql(u8, restored_val, "repeat"), "kcminputrc KeyRepeat restored to 'repeat'");
    try expect(std.mem.eql(u8, restored_cfg, orig_kcminput), "kcminputrc byte-for-byte restored on leave()");
}

fn case6WindowFit(te: *const TestEnv) !void {
    const gpa = te.gpa;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const restore_path = try te.statePath(a, "kde-console-restore.json");
    const d = try KdeDesktop.create(gpa, te.kdeConfig(), .{
        .width = 1280,
        .height = 720,
        .scale_percent = 100,
        .cursor = .auto,
        .gpu_capture = false,
        .lock_command = "",
        .console_state_path = restore_path,
    });
    defer d.destroy();
    try d.enter();

    const br = d.bridge orelse return error.BridgeUnavailable;
    const qt_bin = try te.helperPath(a, "tier2_qt_app");

    const bar_log = try std.fmt.allocPrint(a, "{s}/case6-bar.log", .{te.runtime_dir});
    var bar = try ChildProc.spawn(a, &.{
        qt_bin,
        "--mode",
        "bar",
        "--height",
        "40",
        "--screen",
        "Virtual-RDP-1",
        "--title",
        "Tier2TopBar",
        "--log",
        bar_log,
    }, bar_log);
    defer bar.stop();
    try waitForFileContains(a, bar_log, "READY", 8000);

    var ox: i32 = 0;
    var oy: i32 = 0;
    {
        const deadline = nowMs() + 5000;
        var got_bar = false;
        while (nowMs() < deadline) {
            try br.refreshSnapshot(3000);
            const snap = br.currentSnapshot();
            for (snap.screens) |s| {
                if (std.mem.eql(u8, s.name, "Virtual-RDP-1")) {
                    ox = s.x;
                    oy = s.y;
                    if (s.max_y == s.y + 40 and s.max_h == s.height - 40) {
                        std.debug.print("case6: Virtual-RDP-1 MaximizeArea confirmed: ({d},{d}) {d}x{d} (screen {d}x{d})\n", .{
                            s.max_x, s.max_y, s.max_w, s.max_h, s.width, s.height,
                        });
                        got_bar = true;
                        break;
                    }
                }
            }
            if (got_bar) break;
            pumpDesktop(d, 50);
        }
        try expect(got_bar, "LayerShellQt 40px top bar must reserve 40px from KWin MaximizeArea");
    }

    const Spec = struct { title: []const u8, w: i32, h: i32, rel_x: i32, rel_y: i32, minimize: bool };
    const specs = [_]Spec{
        .{ .title = "fit-oversized", .w = 1100, .h = 640, .rel_x = 20, .rel_y = 50, .minimize = false },
        .{ .title = "fit-offscreen", .w = 300, .h = 300, .rel_x = 950, .rel_y = 350, .minimize = false },
        .{ .title = "fit-normal", .w = 250, .h = 200, .rel_x = 50, .rel_y = 80, .minimize = false },
        .{ .title = "fit-minimized", .w = 1000, .h = 600, .rel_x = 10, .rel_y = 50, .minimize = true },
    };

    var procs: [specs.len]ChildProc = undefined;
    var spawned: usize = 0;
    defer for (0..spawned) |k| procs[k].stop();

    for (specs, 0..) |sp, idx| {
        const lpath = try std.fmt.allocPrint(a, "{s}/case6-{s}.log", .{ te.runtime_dir, sp.title });
        const ws = try std.fmt.allocPrint(a, "{d}", .{sp.w});
        const hs = try std.fmt.allocPrint(a, "{d}", .{sp.h});
        procs[idx] = try ChildProc.spawn(a, &.{
            qt_bin,
            "--mode",
            "window",
            "--title",
            sp.title,
            "--w",
            ws,
            "--h",
            hs,
            "--log",
            lpath,
        }, lpath);
        spawned += 1;
    }

    var addrs: [specs.len]u64 = undefined;
    var home_rects: [specs.len]Rect = undefined;
    for (specs, 0..) |sp, idx| {
        const w = try waitForBridgeWindow(d, br, sp.title, 8000);
        addrs[idx] = w.address;
        try br.setWindowGeometry(w.address, ox + sp.rel_x, oy + sp.rel_y, sp.w, sp.h);
    }
    pumpDesktop(d, 400);
    try waitForFitComplete(d, 4000);
    for (specs, 0..) |sp, idx| {
        try br.setWindowGeometry(addrs[idx], ox + sp.rel_x, oy + sp.rel_y, sp.w, sp.h);
    }
    pumpDesktop(d, 400);
    try br.refreshSnapshot(3000);
    for (specs, 0..) |sp, idx| {
        const w = br.currentSnapshot().findByAddress(addrs[idx]) orelse return error.MissingFixtureWindow;
        home_rects[idx] = .{ .x = w.x, .y = w.y, .w = w.width, .h = w.height };
        std.debug.print("case6 initial {s}: ({d},{d}) {d}x{d} min={}\n", .{ sp.title, w.x, w.y, w.width, w.height, w.minimized });
        if (sp.minimize) {
            try br.minimizeWindow(addrs[idx]);
        }
    }
    {
        var got_min = false;
        for (0..20) |_| {
            pumpDesktop(d, 50);
            try br.refreshSnapshot(3000);
            if (br.currentSnapshot().findByAddress(addrs[3])) |mw| {
                if (mw.minimized) {
                    got_min = true;
                    break;
                }
            }
        }
        try expect(got_min, "fit-minimized confirmed minimized before resize");
    }

    try d.resize(800, 600, 100);
    try waitForFitComplete(d, 8000);
    pumpDesktop(d, 400);
    try br.refreshSnapshot(3000);

    const s_small = findScreenInSnap(br.currentSnapshot(), "Virtual-RDP-1") orelse return error.VirtualRdp1Missing;
    std.debug.print("case6 small screen: ({d},{d}) {d}x{d} max=({d},{d}) {d}x{d}\n", .{
        s_small.x, s_small.y, s_small.width, s_small.height, s_small.max_x, s_small.max_y, s_small.max_w, s_small.max_h,
    });
    try expect(s_small.width == 800 and s_small.height == 600, "small screen 800x600");
    try expect(s_small.max_y == s_small.y + 40 and s_small.max_h == 560, "small screen MaximizeArea below 40px bar");

    const small_over = br.currentSnapshot().findByAddress(addrs[0]) orelse return error.MissingFixtureWindow;
    const small_off = br.currentSnapshot().findByAddress(addrs[1]) orelse return error.MissingFixtureWindow;
    const small_norm = br.currentSnapshot().findByAddress(addrs[2]) orelse return error.MissingFixtureWindow;
    const small_min = br.currentSnapshot().findByAddress(addrs[3]) orelse return error.MissingFixtureWindow;

    std.debug.print("case6 after 800x600:\n  oversized: ({d},{d}) {d}x{d}\n  offscreen: ({d},{d}) {d}x{d}\n  normal:    ({d},{d}) {d}x{d}\n  minimized: ({d},{d}) {d}x{d} min={}\n", .{
        small_over.x,        small_over.y, small_over.width, small_over.height,
        small_off.x,         small_off.y,  small_off.width,  small_off.height,
        small_norm.x,        small_norm.y, small_norm.width, small_norm.height,
        small_min.x,         small_min.y,  small_min.width,  small_min.height,
        small_min.minimized,
    });

    try expect(small_over.x >= s_small.max_x, "fit-oversized.x >= max_x");
    try expect(small_over.y >= s_small.max_y, "fit-oversized.y >= max_y (below 40px bar)");
    try expect(small_over.x + small_over.width <= s_small.max_x + s_small.max_w + 2, "fit-oversized fits horizontally");
    try expect(small_over.y + small_over.height <= s_small.max_y + s_small.max_h + 2, "fit-oversized fits vertically");
    try expect(small_over.width <= 802 and small_over.height <= 562, "fit-oversized shrunk to work area");

    try expect(small_off.x >= s_small.max_x, "fit-offscreen.x >= max_x");
    try expect(small_off.y >= s_small.max_y, "fit-offscreen.y >= max_y");
    try expect(small_off.x + small_off.width <= s_small.max_x + s_small.max_w + 2, "fit-offscreen brought inside right edge");
    try expect(small_off.y + small_off.height <= s_small.max_y + s_small.max_h + 2, "fit-offscreen inside bottom edge");
    try expect(nearI32(small_off.width, home_rects[1].w, 4) and nearI32(small_off.height, home_rects[1].h, 4), "fit-offscreen kept original size");

    try expect(nearRect(.{ .x = small_norm.x, .y = small_norm.y, .w = small_norm.width, .h = small_norm.height }, home_rects[2], 2), "fit-normal untouched");

    try expect(small_min.minimized, "fit-minimized stayed minimized");
    {
        var fitted_over = false;
        var fitted_off = false;
        for (d.fitted.entries[0..d.fitted.len]) |e| {
            if (e.address == addrs[0]) fitted_over = true;
            if (e.address == addrs[1]) fitted_off = true;
            try expect(e.address != addrs[2], "window_fit skipped fit-normal");
            try expect(e.address != addrs[3], "window_fit skipped fit-minimized");
        }
        try expect(fitted_over and fitted_off, "window_fit recorded fit-oversized and fit-offscreen");
    }

    try d.resize(1280, 720, 100);
    try waitForFitComplete(d, 8000);
    pumpDesktop(d, 400);
    try br.refreshSnapshot(3000);

    const big_over = br.currentSnapshot().findByAddress(addrs[0]) orelse return error.MissingFixtureWindow;
    const big_off = br.currentSnapshot().findByAddress(addrs[1]) orelse return error.MissingFixtureWindow;
    const big_norm = br.currentSnapshot().findByAddress(addrs[2]) orelse return error.MissingFixtureWindow;
    const big_min = br.currentSnapshot().findByAddress(addrs[3]) orelse return error.MissingFixtureWindow;
    std.debug.print("case6 after grow back 1280x720:\n  oversized: ({d},{d}) {d}x{d} (home: {d},{d} {d}x{d})\n  offscreen: ({d},{d}) {d}x{d} (home: {d},{d} {d}x{d})\n  normal:    ({d},{d}) {d}x{d}\n", .{
        big_over.x,      big_over.y,      big_over.width,  big_over.height,
        home_rects[0].x, home_rects[0].y, home_rects[0].w, home_rects[0].h,
        big_off.x,       big_off.y,       big_off.width,   big_off.height,
        home_rects[1].x, home_rects[1].y, home_rects[1].w, home_rects[1].h,
        big_norm.x,      big_norm.y,      big_norm.width,  big_norm.height,
    });

    try expect(nearRect(.{ .x = big_over.x, .y = big_over.y, .w = big_over.width, .h = big_over.height }, home_rects[0], 4), "fit-oversized grew back to home geometry");
    try expect(nearRect(.{ .x = big_off.x, .y = big_off.y, .w = big_off.width, .h = big_off.height }, home_rects[1], 4), "fit-offscreen moved back to home geometry");
    try expect(nearRect(.{ .x = big_norm.x, .y = big_norm.y, .w = big_norm.width, .h = big_norm.height }, home_rects[2], 2), "fit-normal still untouched");
    try expect(big_min.minimized, "fit-minimized still minimized after grow-back");
}

fn case7Clipboard(te: *const TestEnv) !void {
    const gpa = te.gpa;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const restore_path = try te.statePath(a, "kde-console-restore.json");
    const d = try KdeDesktop.create(gpa, te.kdeConfig(), .{
        .width = 1280,
        .height = 720,
        .scale_percent = 100,
        .cursor = .auto,
        .gpu_capture = false,
        .lock_command = "",
        .console_state_path = restore_path,
    });
    defer d.destroy();
    try d.enter();

    const wl_client = d.waylandClient() orelse return error.MissingWaylandClient;
    const bridge = try clipboard.Bridge.create(gpa, wl_client, .{
        .io = te.io,
        .active = true,
    });
    defer bridge.destroy();
    try expect(bridge.dc != null, "ext-data-control-v1 must bind on KWin 6.8.4");

    try bridge.start();
    try sendClipPdu(bridge, cliprdr.encodeCaps, .{cliprdr.GeneralCapability{ .flags = cliprdr.CB_USE_LONG_FORMAT_NAMES }});
    try sendClipPdu(bridge, cliprdr.encodeFormatList, .{ &[_]cliprdr.Format{}, cliprdr.NameEncoding.long });
    bridge.clearOutgoing();

    const clip_bin = try te.helperPath(a, "tier2_wl_clip");

    try sendClipPdu(bridge, cliprdr.encodeFormatList, .{ &[_]cliprdr.Format{.{ .id = cliprdr.CF_UNICODETEXT }}, cliprdr.NameEncoding.long });
    bridge.clearOutgoing();
    try d.dispatch();
    try bridge.service();

    const paste_out = try std.fmt.allocPrint(a, "{s}/case7-paste.txt", .{te.runtime_dir});
    const paste_log = try std.fmt.allocPrint(a, "{s}/case7-paste.log", .{te.runtime_dir});
    var paster = try ChildProc.spawn(a, &.{ clip_bin, "--get", "text/plain;charset=utf-8", "--out", paste_out }, paste_log);
    defer paster.stop();

    const rdp_text_utf16 = utf16LeWithNul("Hello from omastation RDP \xf0\x9f\x9a\x80\r\nline2");
    var answered_data_req = false;
    {
        const deadline = nowMs() + 6000;
        while (nowMs() < deadline) {
            pumpDesktop(d, 20);
            try bridge.service();
            if (!answered_data_req and bridge.outgoing().len > 0) {
                var msgs = clipboard.Messages{ .rest = bridge.outgoing() };
                while (msgs.next()) |pdu| {
                    if (cliprdr.decodeFormatDataRequest(pdu)) |fmt_id| {
                        if (fmt_id == cliprdr.CF_UNICODETEXT) {
                            try sendClipPdu(bridge, cliprdr.encodeFormatDataResponse, .{@as(?[]const u8, rdp_text_utf16)});
                            bridge.clearOutgoing();
                            answered_data_req = true;
                            break;
                        }
                    } else |_| {}
                }
            }
            if (paster.exited()) break;
        }
    }
    try expect(answered_data_req, "Bridge emitted FormatDataRequest for Wayland paste");
    const pasted = (try readFileSlice(a, paste_out)) orelse return error.PasteOutputMissing;
    std.debug.print("case7a Remote->Local pasted: \"{s}\"\n", .{pasted});
    try expect(std.mem.eql(u8, pasted, "Hello from omastation RDP \xf0\x9f\x9a\x80\nline2"), "Wayland client received exact UTF-8 text from omastation");

    const ready_b = try std.fmt.allocPrint(a, "{s}/case7b.ready", .{te.runtime_dir});
    _ = c.unlink((try a.dupeSentinel(u8, ready_b, 0)).ptr);
    const set_log_b = try std.fmt.allocPrint(a, "{s}/case7b-set.log", .{te.runtime_dir});
    var setter_b = try ChildProc.spawn(a, &.{ clip_bin, "--set-text", "Hello from KDE Plasma 6!", "--ready-file", ready_b }, set_log_b);
    defer setter_b.stop();
    try waitForFileContains(a, ready_b, "READY", 5000);

    var saw_local_text_fmt = false;
    {
        const deadline = nowMs() + 5000;
        while (nowMs() < deadline and !saw_local_text_fmt) {
            pumpDesktop(d, 20);
            try bridge.service();
            if (bridge.outgoing().len > 0) {
                var msgs = clipboard.Messages{ .rest = bridge.outgoing() };
                while (msgs.next()) |pdu| {
                    if (cliprdr.decodeFormatList(a, pdu, true)) |fl| {
                        for (fl.formats) |f| {
                            if (f.id == cliprdr.CF_UNICODETEXT) saw_local_text_fmt = true;
                        }
                    } else |_| {}
                }
                bridge.clearOutgoing();
            }
        }
    }
    try expect(saw_local_text_fmt, "Bridge announced CF_UNICODETEXT when Wayland client set selection");

    bridge.clearOutgoing();
    try sendClipPdu(bridge, cliprdr.encodeFormatListResponse, .{true});
    try sendClipPdu(bridge, cliprdr.encodeFormatDataRequest, .{cliprdr.CF_UNICODETEXT});

    var got_remote_text: ?[]u8 = null;
    {
        const deadline = nowMs() + 5000;
        while (nowMs() < deadline and got_remote_text == null) {
            pumpDesktop(d, 20);
            try bridge.service();
            if (bridge.outgoing().len > 0) {
                var msgs = clipboard.Messages{ .rest = bridge.outgoing() };
                while (msgs.next()) |pdu| {
                    if (cliprdr.decodeFormatDataResponse(pdu)) |resp| {
                        try expect(resp.ok, "FormatDataResponse ok");
                        got_remote_text = try utf16LeToUtf8Alloc(a, resp.data);
                        break;
                    } else |_| {}
                }
                bridge.clearOutgoing();
            }
        }
    }
    const rtxt = got_remote_text orelse return error.MissingLocalClipboardData;
    std.debug.print("case7b Local->Remote received: \"{s}\"\n", .{rtxt});
    try expect(std.mem.eql(u8, rtxt, "Hello from KDE Plasma 6!"), "omastation read exact text from Wayland client");
    setter_b.stop();

    const ready_c = try std.fmt.allocPrint(a, "{s}/case7c.ready", .{te.runtime_dir});
    _ = c.unlink((try a.dupeSentinel(u8, ready_c, 0)).ptr);
    const set_log_c = try std.fmt.allocPrint(a, "{s}/case7c-set.log", .{te.runtime_dir});
    var setter_c = try ChildProc.spawn(a, &.{
        clip_bin,
        "--set-text",
        "SuperSecretPassword123!",
        "--password-hint",
        "--ready-file",
        ready_c,
    }, set_log_c);
    defer setter_c.stop();
    try waitForFileContains(a, ready_c, "READY", 5000);

    var saw_exclude_fmt = false;
    {
        const deadline = nowMs() + 5000;
        while (nowMs() < deadline and !saw_exclude_fmt) {
            pumpDesktop(d, 20);
            try bridge.service();
            if (bridge.outgoing().len > 0) {
                var msgs = clipboard.Messages{ .rest = bridge.outgoing() };
                while (msgs.next()) |pdu| {
                    if (cliprdr.decodeFormatList(a, pdu, true)) |fl| {
                        for (fl.formats) |f| {
                            if (std.mem.eql(u8, f.name, cliprdr.name_exclude_from_monitor)) {
                                saw_exclude_fmt = true;
                            }
                        }
                    } else |_| {}
                }
                bridge.clearOutgoing();
            }
        }
    }
    std.debug.print("case7c-1 Local x-kde-passwordManagerHint -> RDP ExcludeClipboardContentFromMonitorProcessing: {}\n", .{saw_exclude_fmt});
    try expect(saw_exclude_fmt, "x-kde-passwordManagerHint propagated as ExcludeClipboardContentFromMonitorProcessing");
    setter_c.stop();

    try sendClipPdu(bridge, cliprdr.encodeFormatList, .{
        &[_]cliprdr.Format{
            .{ .id = cliprdr.CF_UNICODETEXT },
            .{ .id = 0xC100, .name = cliprdr.name_exclude_from_monitor },
        },
        cliprdr.NameEncoding.long,
    });
    bridge.clearOutgoing();
    try d.dispatch();
    try bridge.service();

    const mimes_log = try std.fmt.allocPrint(a, "{s}/case7c-mimes.log", .{te.runtime_dir});
    var lister = try ChildProc.spawn(a, &.{ clip_bin, "--list-mimes" }, mimes_log);
    defer lister.stop();
    try waitForProcExit(d, bridge, &lister, 4000);
    const mimes_txt = (try readFileSlice(a, mimes_log)) orelse "";
    std.debug.print("case7c-2 Wayland offered MIMEs:\n{s}", .{mimes_txt});
    try expect(std.mem.indexOf(u8, mimes_txt, cliprdr.mime_password_hint) != null, "Wayland selection offers x-kde-passwordManagerHint");

    const hint_out = try std.fmt.allocPrint(a, "{s}/case7c-hint.txt", .{te.runtime_dir});
    const hint_log = try std.fmt.allocPrint(a, "{s}/case7c-hint.log", .{te.runtime_dir});
    var hint_getter = try ChildProc.spawn(a, &.{ clip_bin, "--get", cliprdr.mime_password_hint, "--out", hint_out }, hint_log);
    defer hint_getter.stop();
    bridge.clearOutgoing();
    try waitForProcExit(d, bridge, &hint_getter, 4000);
    const hint_data = (try readFileSlice(a, hint_out)) orelse "";
    std.debug.print("case7c-2 x-kde-passwordManagerHint payload=\"{s}\", outgoing_bytes={d}\n", .{ hint_data, bridge.outgoing().len });
    try expect(std.mem.eql(u8, hint_data, cliprdr.password_hint_data), "x-kde-passwordManagerHint answered with 'secret'");
    try expect(bridge.outgoing().len == 0, "x-kde-passwordManagerHint answered locally with zero client roundtrip");
}

fn case8RemoteApp(te: *const TestEnv) !void {
    const gpa = te.gpa;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const restore_path = try te.statePath(a, "kde-console-restore.json");
    const d = try KdeDesktop.create(gpa, te.kdeConfig(), .{
        .width = 1280,
        .height = 720,
        .scale_percent = 100,
        .cursor = .auto,
        .gpu_capture = false,
        .lock_command = "",
        .console_state_path = restore_path,
    });
    defer d.destroy();
    try d.enter();

    const br = d.bridge orelse return error.BridgeUnavailable;
    const src = d.windowSource() orelse return error.MissingWindowSource;

    const qt_bin = try te.helperPath(a, "tier2_qt_app");
    const log_a = try std.fmt.allocPrint(a, "{s}/case8-alpha.log", .{te.runtime_dir});
    const log_b = try std.fmt.allocPrint(a, "{s}/case8-beta.log", .{te.runtime_dir});
    var win_a = try ChildProc.spawn(a, &.{ qt_bin, "--mode", "window", "--title", "RemoteApp-Alpha", "--w", "420", "--h", "300", "--log", log_a }, log_a);
    defer win_a.stop();
    var win_b = try ChildProc.spawn(a, &.{ qt_bin, "--mode", "window", "--title", "RemoteApp-Beta", "--w", "500", "--h", "350", "--log", log_b }, log_b);
    defer win_b.stop();

    const info_a = try waitForBridgeWindow(d, br, "RemoteApp-Alpha", 8000);
    const info_b = try waitForBridgeWindow(d, br, "RemoteApp-Beta", 8000);
    const scr = findScreenInSnap(br.currentSnapshot(), "Virtual-RDP-1") orelse return error.VirtualRdp1Missing;
    try br.setWindowGeometry(info_a.address, scr.x + 40, scr.y + 40, 420, 300);
    try br.setWindowGeometry(info_b.address, scr.x + 500, scr.y + 80, 500, 350);
    pumpDesktop(d, 300);
    try br.refreshSnapshot(3000);

    const ra_outputs = [_]toplevels.Output{.{ .name = d.outputInfo(0).name, .rdp_x = 0, .rdp_y = 0 }};
    var ra = remoteapp.RemoteApp.initSource(gpa, src, .{
        .windows = .{ .outputs = &ra_outputs },
    });
    defer ra.deinit();
    try ra.start();
    ra.setClient(.{
        .wnd_support_level = rail.window_level_supported_ex,
        .icons = false,
    });

    var batch = remoteapp.Batch.init(gpa);
    defer batch.deinit();
    try ra.desktopSync(&batch);

    var id_a: ?u32 = null;
    var id_b: ?u32 = null;
    var saw_desktop_order = false;
    var z_len: usize = 0;
    for (batch.orders.items) |ord| {
        switch (ord) {
            .window => |w| {
                const title_utf8 = if (w.state.title) |t| try utf16LeToUtf8Alloc(a, t) else "";
                std.debug.print("case8 desktopSync WindowOrder: id=0x{x} new={} title=\"{s}\" off={any} size={any}\n", .{
                    w.window_id, w.new, title_utf8, w.state.window_offset, w.state.window_size,
                });
                if (std.mem.eql(u8, title_utf8, "RemoteApp-Alpha")) {
                    id_a = w.window_id;
                    try expect(w.new, "Alpha order marked new");
                    try expect(w.state.window_size != null and w.state.window_size.?.width > 0, "Alpha has valid size");
                } else if (std.mem.eql(u8, title_utf8, "RemoteApp-Beta")) {
                    id_b = w.window_id;
                    try expect(w.new, "Beta order marked new");
                    try expect(w.state.window_size != null and w.state.window_size.?.width > 0, "Beta has valid size");
                }
            },
            .desktop => |desk| {
                saw_desktop_order = true;
                z_len = if (desk.z_order) |z| z.len else 0;
                std.debug.print("case8 desktopSync DesktopOrder: active={?x} z_order_len={d}\n", .{ desk.active_window_id, z_len });
            },
            else => {},
        }
    }
    const wid_a = id_a orelse return error.AlphaWindowOrderMissing;
    const wid_b = id_b orelse return error.BetaWindowOrderMissing;
    try expect(saw_desktop_order and z_len >= 2, "desktopSync emitted desktop z-order with both windows");

    try expect(ra.activate(.{ .window_id = wid_a, .enabled = true }) == .done, "activate Alpha == .done");
    try waitForCondition(d, br, 4000, struct {
        fn check(snap: *const kwin_bridge.Snapshot, addr: u64) bool {
            const w = snap.findByAddress(addr) orelse return false;
            return std.mem.eql(u8, snap.active_uuid, w.uuid);
        }
    }.check, info_a.address);
    try syncRemoteApp(d, &ra, &batch);

    try expect(ra.sysCommand(.{ .window_id = wid_a, .command = rail.sc_minimize }) == .done, "minimize Alpha == .done");
    try waitForCondition(d, br, 4000, struct {
        fn check(snap: *const kwin_bridge.Snapshot, addr: u64) bool {
            const w = snap.findByAddress(addr) orelse return false;
            return w.minimized;
        }
    }.check, info_a.address);
    try syncRemoteApp(d, &ra, &batch);
    try expect(ra.window(wid_a).?.show == .minimized, "RemoteApp model reflects Alpha minimized");

    try expect(ra.sysCommand(.{ .window_id = wid_a, .command = rail.sc_restore }) == .done, "restore Alpha == .done");
    try waitForCondition(d, br, 4000, struct {
        fn check(snap: *const kwin_bridge.Snapshot, addr: u64) bool {
            const w = snap.findByAddress(addr) orelse return false;
            return !w.minimized;
        }
    }.check, info_a.address);
    try syncRemoteApp(d, &ra, &batch);
    try expect(ra.window(wid_a).?.show == .normal, "RemoteApp model reflects Alpha unminimized");

    try expect(ra.sysCommand(.{ .window_id = wid_b, .command = rail.sc_maximize }) == .done, "maximize Beta == .done");
    try waitForCondition(d, br, 4000, struct {
        fn check(snap: *const kwin_bridge.Snapshot, addr: u64) bool {
            const w = snap.findByAddress(addr) orelse return false;
            return w.maximized;
        }
    }.check, info_b.address);
    try syncRemoteApp(d, &ra, &batch);
    {
        const wb = br.currentSnapshot().findByAddress(info_b.address).?;
        std.debug.print("case8 Beta maximized: ({d},{d}) {d}x{d} maximized={}\n", .{ wb.x, wb.y, wb.width, wb.height, wb.maximized });
        try expect(wb.maximized and wb.width >= 1200 and wb.height >= 680, "Beta maximized in KWin");
    }

    try expect(ra.windowMove(.{ .window_id = wid_a, .left = 120, .top = 90, .right = 580, .bottom = 410 }) == .done, "windowMove Alpha == .done");
    pumpDesktop(d, 350);
    try br.refreshSnapshot(3000);
    {
        const wa = br.currentSnapshot().findByAddress(info_a.address).?;
        const s = findScreenInSnap(br.currentSnapshot(), "Virtual-RDP-1").?;
        std.debug.print("case8 Alpha moved: got ({d},{d}) {d}x{d}, want ({d},{d}) 460x320\n", .{
            wa.x, wa.y, wa.width, wa.height, s.x + 120, s.y + 90,
        });
        try expect(nearI32(wa.x, s.x + 120, 4) and nearI32(wa.y, s.y + 90, 4), "Alpha moved to expected position");
        try expect(nearI32(wa.width, 460, 4) and nearI32(wa.height, 320, 4), "Alpha resized to expected dimensions");
    }

    try expect(ra.sysCommand(.{ .window_id = wid_b, .command = rail.sc_close }) == .done, "close Beta == .done");
    try waitForCondition(d, br, 5000, struct {
        fn check(snap: *const kwin_bridge.Snapshot, addr: u64) bool {
            return snap.findByAddress(addr) == null;
        }
    }.check, info_b.address);
    batch.reset();
    try syncRemoteApp(d, &ra, &batch);
    var saw_deleted = false;
    for (batch.orders.items) |ord| {
        switch (ord) {
            .window_deleted => |del| if (del.window_id == wid_b) {
                saw_deleted = true;
            },
            else => {},
        }
    }
    std.debug.print("case8 Beta closed: saw_window_deleted_order={}\n", .{saw_deleted});
    try expect(saw_deleted, "RemoteApp emitted window_deleted order for closed Beta");

    try expect(ra.sysCommand(.{ .window_id = wid_a, .command = rail.sc_close }) == .done, "close Alpha == .done");
    var saw_last_deleted = false;
    const close_deadline = nowMs() + 5000;
    while (nowMs() < close_deadline) {
        pumpDesktop(d, 25);
        try ra.readEvents();
        batch.reset();
        _ = try ra.update(nowMs(), &batch);
        for (batch.orders.items) |ord| {
            switch (ord) {
                .window_deleted => |del| if (del.window_id == wid_a) {
                    saw_last_deleted = true;
                },
                else => {},
            }
        }
        if (saw_last_deleted and ra.tracker.model.windows.len == 0) break;
    }
    std.debug.print("case8 last window Alpha closed (pure Notify): saw_deleted={} remaining={d}\n", .{
        saw_last_deleted, ra.tracker.model.windows.len,
    });
    try expect(saw_last_deleted, "RemoteApp emitted window_deleted for last window via pure Notify");
    try expect(ra.tracker.model.windows.len == 0, "RemoteApp model empty after last window closed");
}

const orig_kwinrc_fixture =
    \\# Original kwinrc for Tier 2 QA
    \\[MouseBindings]
    \\CommandAllKey=Meta
    \\CommandWindow1=Activate, raise and pass click
    \\
    \\[Windows]
    \\FocusPolicy=ClickToFocus
    \\
;

const orig_kxkbrc_fixture =
    \\# Original kxkbrc for Tier 2 QA
    \\[Layout]
    \\LayoutList=us
    \\VariantList=
    \\Use=true
    \\
;

const orig_kcminputrc_fixture =
    \\# Original kcminputrc for Tier 2 QA
    \\[Keyboard]
    \\KeyRepeat=repeat
    \\RepeatDelay=500
    \\RepeatRate=30
    \\
;

fn seedConfigFixtures(te: *const TestEnv, a: std.mem.Allocator) !void {
    try kde_ini.writeAtomic(try te.configPath(a, "kwinrc"), orig_kwinrc_fixture);
    try kde_ini.writeAtomic(try te.configPath(a, "kxkbrc"), orig_kxkbrc_fixture);
    try kde_ini.writeAtomic(try te.configPath(a, "kcminputrc"), orig_kcminputrc_fixture);
}

fn verifyConfigFixturesRestored(te: *const TestEnv, a: std.mem.Allocator) !void {
    const kwinrc = (try kde_ini.readFile(a, try te.configPath(a, "kwinrc"))) orelse return error.MissingKwinrc;
    const kxkbrc = (try kde_ini.readFile(a, try te.configPath(a, "kxkbrc"))) orelse return error.MissingKxkbrc;
    const kcminputrc = (try kde_ini.readFile(a, try te.configPath(a, "kcminputrc"))) orelse return error.MissingKcminputrc;

    if (!std.mem.eql(u8, kwinrc, orig_kwinrc_fixture)) {
        std.debug.print("FAIL: kwinrc not byte-for-byte restored!\nWANT:\n{s}\nGOT:\n{s}\n", .{ orig_kwinrc_fixture, kwinrc });
        return error.KwinrcNotRestored;
    }
    if (!std.mem.eql(u8, kxkbrc, orig_kxkbrc_fixture)) {
        std.debug.print("FAIL: kxkbrc not byte-for-byte restored!\nWANT:\n{s}\nGOT:\n{s}\n", .{ orig_kxkbrc_fixture, kxkbrc });
        return error.KxkbrcNotRestored;
    }
    if (!std.mem.eql(u8, kcminputrc, orig_kcminputrc_fixture)) {
        std.debug.print("FAIL: kcminputrc not byte-for-byte restored!\nWANT:\n{s}\nGOT:\n{s}\n", .{ orig_kcminputrc_fixture, kcminputrc });
        return error.KcminputrcNotRestored;
    }
    std.debug.print("case9: kwinrc, kxkbrc, kcminputrc all byte-for-byte restored!\n", .{});
}

fn verifyPostRestoreDesktopState(te: *const TestEnv, a: std.mem.Allocator) !void {
    try verifyConfigFixturesRestored(te, a);

    const restore_path = try te.statePath(a, "kde-console-restore.json");
    try expect(c.access(restore_path.ptr, c.F_OK) != 0, "kde-console-restore.json must be deleted after restore");

    {
        var bus = try kde_dbus.Bus.openAddress(te.dbus_address);
        defer bus.deinit();
        const loaded = try bus.callBool(
            "org.kde.KWin",
            "/Scripting",
            "org.kde.kwin.Scripting",
            "isScriptLoaded",
            &.{.{ .string = kwin_bridge.plugin_name }},
            2000,
        );
        std.debug.print("case9: KWin isScriptLoaded('omastation_bridge') = {}\n", .{loaded});
        try expect(!loaded, "KWin bridge script must be unloaded after leave/recover");
    }

    const deadline = nowMs() + 5000;
    while (true) {
        var obs = try OutputObserver.init(te.gpa, te.wayland_display);
        defer obs.deinit();
        const v0 = obs.find("Virtual-0");
        var any_rdp = false;
        for (obs.mgr.devices.items) |dev| {
            if (!dev.removed and kde_outputs.isRdpOutput(dev.name())) any_rdp = true;
        }
        if (v0 != null and v0.?.enabled and !any_rdp) {
            const m = v0.?.effectiveMode() orelse return error.Virtual0NoMode;
            std.debug.print("case9: Virtual-0 restored enabled=true mode={d}x{d}, Virtual-RDP-* gone!\n", .{ m.width, m.height });
            try expect(m.width == 1024 and m.height == 768, "Virtual-0 restored to 1024x768");
            return;
        }
        if (nowMs() >= deadline) {
            std.debug.print("FAIL: post-restore output state wrong: v0_found={} v0_enabled={} any_rdp={}\n", .{
                v0 != null, if (v0) |x| x.enabled else false, any_rdp,
            });
            return error.OutputsNotRestored;
        }
        sleepMs(100);
    }
}

fn case9CleanLeave(te: *const TestEnv) !void {
    const gpa = te.gpa;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try seedConfigFixtures(te, a);

    const restore_path = try te.statePath(a, "kde-console-restore.json");
    const binds_path = try te.statePath(a, "kde-alt-drag");
    const kbd_path = try te.statePath(a, "kde-kbd-restore");
    const repeat_path = try te.statePath(a, "kde-repeat-restore");

    const d = try KdeDesktop.create(gpa, te.kdeConfig(), .{
        .width = 1280,
        .height = 720,
        .scale_percent = 100,
        .keyboard_layout = 0x00000407,
        .cursor = .auto,
        .gpu_capture = false,
        .lock_command = "",
        .console_state_path = restore_path,
        .binds_state_path = binds_path,
        .kbd_state_path = kbd_path,
        .repeat_state_path = repeat_path,
    });
    var destroyed = false;
    defer if (!destroyed) d.destroy();

    try d.enter();
    d.setAltDrag(true);
    pumpDesktop(d, 300);

    {
        const kwin_mid = (try kde_ini.readFile(a, try te.configPath(a, "kwinrc"))) orelse return error.MissingKwinrc;
        const kxkb_mid = (try kde_ini.readFile(a, try te.configPath(a, "kxkbrc"))) orelse return error.MissingKxkbrc;
        const kcm_mid = (try kde_ini.readFile(a, try te.configPath(a, "kcminputrc"))) orelse return error.MissingKcminputrc;
        try expect(std.mem.eql(u8, kde_ini.get(kwin_mid, "MouseBindings", "CommandAllKey") orelse "", "Alt"), "mid-session kwinrc CommandAllKey=Alt");
        try expect(std.mem.indexOf(u8, kde_ini.get(kxkb_mid, "Layout", "LayoutList") orelse "", "de") != null, "mid-session kxkbrc has 'de' layout");
        try expect(std.mem.eql(u8, kde_ini.get(kcm_mid, "Keyboard", "KeyRepeat") orelse "", "nothing"), "mid-session kcminputrc KeyRepeat=nothing");
        try expect(c.access(restore_path.ptr, c.F_OK) == 0, "mid-session kde-console-restore.json exists");
    }

    d.leave();
    d.destroy();
    destroyed = true;

    try verifyPostRestoreDesktopState(te, a);
}

fn case9CrashHold(te: *const TestEnv) !void {
    const gpa = te.gpa;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try seedConfigFixtures(te, a);

    const restore_path = try te.statePath(a, "kde-console-restore.json");
    const binds_path = try te.statePath(a, "kde-alt-drag");
    const kbd_path = try te.statePath(a, "kde-kbd-restore");
    const repeat_path = try te.statePath(a, "kde-repeat-restore");

    const d = try KdeDesktop.create(gpa, te.kdeConfig(), .{
        .width = 1280,
        .height = 720,
        .scale_percent = 100,
        .keyboard_layout = 0x00000407,
        .cursor = .auto,
        .gpu_capture = false,
        .lock_command = "",
        .console_state_path = restore_path,
        .binds_state_path = binds_path,
        .kbd_state_path = kbd_path,
        .repeat_state_path = repeat_path,
    });
    try d.enter();
    d.setAltDrag(true);
    pumpDesktop(d, 300);

    try expect(c.access(restore_path.ptr, c.F_OK) == 0, "crash-hold: kde-console-restore.json exists");
    try expect(c.access(binds_path.ptr, c.F_OK) == 0, "crash-hold: kde-alt-drag backup exists");
    try expect(c.access(kbd_path.ptr, c.F_OK) == 0, "crash-hold: kde-kbd-restore backup exists");
    try expect(c.access(repeat_path.ptr, c.F_OK) == 0, "crash-hold: kde-repeat-restore backup exists");

    if (te.ready_file) |rf| {
        const rf_z = try a.dupeSentinel(u8, rf, 0);
        try kde_ini.writeAtomic(rf_z, "READY\n");
    }

    while (true) {
        pumpDesktop(d, 200);
    }
}

fn case9VerifyRecovered(te: *const TestEnv) !void {
    var arena_state = std.heap.ArenaAllocator.init(te.gpa);
    defer arena_state.deinit();
    try verifyPostRestoreDesktopState(te, arena_state.allocator());
}

const UnauthStreamState = struct {
    object_serial: ?u64 = null,
    node_id: ?u32 = null,
    failed: bool = false,
    closed: bool = false,

    fn onEvent(self: *UnauthStreamState, msg: *wl.wire.Message) wl.Error!void {
        switch (try msg.decode(wl.proto.ZkdeScreencastStreamUnstableV1)) {
            .serial => |ev| {
                self.object_serial = (@as(u64, ev.object_serial_hi) << 32) | @as(u64, ev.object_serial_low);
            },
            .created => |ev| {
                self.node_id = ev.node;
            },
            .failed => |ev| {
                self.failed = true;
                std.debug.print("unauth-stream: screencast failed: {s}\n", .{ev.@"error"});
            },
            .closed => {
                self.closed = true;
            },
        }
    }
};

fn case10UnauthStreamWorker(te: *const TestEnv) !void {
    const gpa = te.gpa;
    const target_name = te.output_name orelse "Virtual-RDP-1";

    const cl = try wl.Client.connect(gpa, .{ .display = te.wayland_display });
    defer cl.deinit();
    try cl.roundtrip(3000);
    try cl.roundtrip(3000);

    const sc = cl.kde_screencast orelse {
        std.debug.print("unauth-stream: zkde_screencast_unstable_v1 missing\n", .{});
        return error.Unsupported;
    };
    const wl_out = cl.findOutput(target_name) orelse {
        std.debug.print("unauth-stream: wl_output '{s}' not found\n", .{target_name});
        return error.OutputMissing;
    };

    const stream_proxy = try sc.streamOutput(cl.conn, wl_out.proxy, @backingInt(wl.proto.ZkdeScreencastUnstableV1.Pointer.hidden));
    var st = UnauthStreamState{};
    cl.conn.setHandler(stream_proxy.id, wl.wire.Handler.init(UnauthStreamState, &st, UnauthStreamState.onEvent));
    defer {
        cl.conn.setHandler(stream_proxy.id, null);
        stream_proxy.close(cl.conn) catch {};
    }

    const ready_deadline = nowMs() + 5000;
    while (st.node_id == null and !st.failed and !st.closed) {
        if (nowMs() >= ready_deadline) return error.StreamReadyTimeout;
        var pfd = [_]c.struct_pollfd{.{ .fd = cl.fd(), .events = c.POLLIN, .revents = 0 }};
        _ = c.poll(&pfd, 1, 50);
        _ = try cl.dispatch();
    }
    if (st.failed or st.closed) return error.StreamFailed;

    const node_id = st.node_id orelse 0;
    var cur_w: u32 = if (wl_out.width > 0) @intCast(wl_out.width) else 1280;
    var cur_h: u32 = if (wl_out.height > 0) @intCast(wl_out.height) else 720;
    const cap = try kde.pw_capture.PwCapture.create(gpa, node_id, .{
        .gpu_capture = false,
        .name = "tier2-unauth-spy",
        .initial_width = cur_w,
        .initial_height = cur_h,
        .target_serial = st.object_serial,
    });
    defer cap.destroy();

    const log_fd: c_int = if (te.log_path) |lp| blk: {
        var lp_buf: [256]u8 = undefined;
        const lp_z = try std.fmt.bufPrintSentinel(&lp_buf, "{s}", .{lp}, 0);
        const fd = c.open(lp_z.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC | c.O_CLOEXEC, @as(c_uint, 0o644));
        if (fd < 0) return error.LogOpenFailed;
        break :blk fd;
    } else 1;
    defer if (te.log_path != null) {
        _ = c.close(log_fd);
    };

    var line_buf: [256]u8 = undefined;
    const ready_line = try std.fmt.bufPrint(&line_buf, "READY pid={d} node={d} serial={?d}\n", .{ c.getpid(), node_id, st.object_serial });
    _ = c.write(log_fd, ready_line.ptr, ready_line.len);

    var seq: u64 = 0;
    while (!st.closed and !st.failed) {
        var fds = [_]c.struct_pollfd{
            .{ .fd = cl.fd(), .events = c.POLLIN, .revents = 0 },
            .{ .fd = cap.fd(), .events = c.POLLIN, .revents = 0 },
        };
        _ = c.poll(&fds, fds.len, 100);
        _ = cl.dispatch() catch break;
        if (wl_out.width > 0 and wl_out.height > 0) {
            const nw: u32 = @intCast(wl_out.width);
            const nh: u32 = @intCast(wl_out.height);
            if (nw != cur_w or nh != cur_h) {
                cur_w = nw;
                cur_h = nh;
                cap.resize(cur_w, cur_h) catch {};
            }
        }
        cap.drainEvents();
        if (cap.takeFrame()) |f| {
            if (f.dmabuf == null and f.data.len >= @as(usize, f.stride) * f.height) {
                seq += 1;
                const red = countRedPixels(f.data, f.stride, f.width, f.height, f.format);
                const msg = try std.fmt.bufPrint(&line_buf, "FRAME seq={d} w={d} h={d} red={d}\n", .{ seq, f.width, f.height, red });
                _ = c.write(log_fd, msg.ptr, msg.len);
            }
        }
    }
}

const UnauthFrameInfo = struct {
    seq: u64 = 0,
    w: u32 = 0,
    h: u32 = 0,
    red: usize = 0,
};

fn parseLatestUnauthFrame(text: []const u8, min_seq: u64, want_w: u32, want_h: u32) ?UnauthFrameInfo {
    var best: ?UnauthFrameInfo = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (!std.mem.startsWith(u8, line, "FRAME ")) continue;
        var info = UnauthFrameInfo{};
        var toks = std.mem.tokenizeScalar(u8, line["FRAME ".len..], ' ');
        while (toks.next()) |tok| {
            if (std.mem.startsWith(u8, tok, "seq=")) {
                info.seq = std.fmt.parseInt(u64, tok[4..], 10) catch continue;
            } else if (std.mem.startsWith(u8, tok, "w=")) {
                info.w = std.fmt.parseInt(u32, tok[2..], 10) catch continue;
            } else if (std.mem.startsWith(u8, tok, "h=")) {
                info.h = std.fmt.parseInt(u32, tok[2..], 10) catch continue;
            } else if (std.mem.startsWith(u8, tok, "red=")) {
                info.red = std.fmt.parseInt(usize, tok[4..], 10) catch continue;
            }
        }
        if (info.seq > min_seq and info.w == want_w and info.h == want_h) {
            best = info;
        }
    }
    return best;
}

fn waitUnauthFrame(
    a: std.mem.Allocator,
    d: *KdeDesktop,
    log_path: []const u8,
    min_seq: u64,
    want_w: u32,
    want_h: u32,
    want_red_visible: ?bool,
    timeout_ms: i64,
) !UnauthFrameInfo {
    const log_z = try a.dupeSentinel(u8, log_path, 0);
    const deadline = nowMs() + timeout_ms;
    var last: ?UnauthFrameInfo = null;
    var poke_x: u16 = 8;
    while (nowMs() < deadline) {
        poke_x = if (poke_x == 8) 12 else 8;
        d.onPointer(fastpath.ptr_move, poke_x, 8, false) catch {};
        pumpDesktop(d, 60);
        if (try kde_ini.readFile(a, log_z)) |txt| {
            if (parseLatestUnauthFrame(txt, min_seq, want_w, want_h)) |info| {
                last = info;
                if (want_red_visible) |vis| {
                    if (vis and info.red >= 100_000) return info;
                    if (!vis and info.red == 0) return info;
                } else {
                    return info;
                }
            }
        }
    }
    std.debug.print("FAIL: timed out waiting for unauth frame {d}x{d} (min_seq={d}, want_red_visible={?}, last={?})\n", .{
        want_w, want_h, min_seq, want_red_visible, last,
    });
    if (try kde_ini.readFile(a, log_z)) |txt| {
        std.debug.print("--- unauth log ---\n{s}\n--- end unauth log ---\n", .{txt});
    }
    return error.UnauthFrameTimeout;
}

fn waitOwnRedCount(
    d: *KdeDesktop,
    want_w: u32,
    want_h: u32,
    want_visible: bool,
    min_red: usize,
    timeout_ms: i64,
) !usize {
    const deadline = nowMs() + timeout_ms;
    var last_red: ?usize = null;
    var poke_x: u16 = 4;
    while (nowMs() < deadline) {
        poke_x = if (poke_x == 4) 6 else 4;
        d.onPointer(fastpath.ptr_move, poke_x, 4, false) catch {};
        pumpDesktop(d, 50);
        const fs = d.frameSource(0);
        const f = fs.take() orelse continue;
        if (f.width != want_w or f.height != want_h or f.dmabuf != null) continue;
        const red = countRedPixels(f.data, f.stride, f.width, f.height, f.format);
        last_red = red;
        if (want_visible and red >= min_red) return red;
        if (!want_visible and red == 0) return red;
    }
    std.debug.print("FAIL: timed out waiting for own frame {d}x{d} want_visible={} (last_red={?d})\n", .{
        want_w, want_h, want_visible, last_red,
    });
    return error.OwnFrameExpectationFailed;
}

fn runBellHelper(a: std.mem.Allocator, bell_bin: []const u8, surface_flag: []const u8, log_path: []const u8) !void {
    var proc = try ChildProc.spawn(a, &.{ bell_bin, surface_flag }, log_path);
    defer proc.stop();
    const deadline = nowMs() + 5000;
    while (nowMs() < deadline) {
        if (proc.exited()) break;
        sleepMs(20);
    }
    try expect(proc.exited(), "tier2_wl_bell exited cleanly");
    try waitForFileContains(a, log_path, "BELL_SENT", 1000);
}

fn waitForBells(d: *KdeDesktop, expected: u32, timeout_ms: i64) !u32 {
    var total: u32 = 0;
    const deadline = nowMs() + timeout_ms;
    while (nowMs() < deadline) {
        pumpDesktop(d, 40);
        total += d.takeBells();
        if (total >= expected) {
            pumpDesktop(d, 150);
            total += d.takeBells();
            return total;
        }
    }
    return total;
}

fn case10KwinPlugin(te: *const TestEnv, production_reject_mode: bool) !void {
    const gpa = te.gpa;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const restore_path = try te.statePath(a, "kde-console-restore.json");
    const d = try KdeDesktop.create(gpa, te.kdeConfig(), .{
        .width = 1280,
        .height = 720,
        .scale_percent = 100,
        .cursor = .auto,
        .gpu_capture = false,
        .lock_command = "",
        .console_state_path = restore_path,
    });
    defer d.destroy();
    try d.enter();

    const plug_status = kde.desktop.ensureKWinPlugin(&d.bus.?);
    std.debug.print("case10 (prod_reject={}): KWin plugin status={t}\n", .{ production_reject_mode, plug_status });
    try expect(plug_status == .active, "KWin plugin 'omastation' must be loaded and active");

    const br = d.bridge orelse return error.MissingBridge;
    const qt_bin = try te.helperPath(a, "tier2_qt_app");
    const qt_log = try std.fmt.allocPrint(a, "{s}/case10-qt.log", .{te.runtime_dir});
    var red_win = try ChildProc.spawn(a, &.{
        qt_bin,
        "--mode",
        "paint",
        "--color",
        "EE2233",
        "--w",
        "640",
        "--h",
        "480",
        "--title",
        "Tier2ProtectedRed",
        "--screen",
        "Virtual-RDP-1",
        "--frameless",
        "--log",
        qt_log,
    }, qt_log);
    defer red_win.stop();

    try waitForFileContains(a, qt_log, "READY", 8000);
    const win = try waitForBridgeWindow(d, br, "Tier2ProtectedRed", 8000);
    std.debug.print("case10: spawned Tier2ProtectedRed addr=0x{x} geom={d}x{d}@({d},{d}) exclude={}\n", .{
        win.address, win.width, win.height, win.x, win.y, win.exclude_from_capture,
    });

    const own_base_red = try waitOwnRedCount(d, 1280, 720, true, 640 * 480 / 2, 8000);
    std.debug.print("case10 baseline (exclude=false): own_red={d}\n", .{own_base_red});

    if (production_reject_mode) {
        try br.setExcludeFromCapture(win.address, true);
        const own_prod_red = try waitOwnRedCount(d, 1280, 720, false, 0, 8000);
        std.debug.print("case10-prod (exclude=true, non-/usr/bin/omastation): own_red={d} (expected 0)\n", .{own_prod_red});
        try expect(own_prod_red == 0, "production KWin plugin must NOT exempt unauthorized binary even if env var set");
    } else {
        const unauth_bin = try te.helperPath(a, "unauth-capture-client");
        const unauth_log = try std.fmt.allocPrint(a, "{s}/case10-unauth.log", .{te.runtime_dir});
        const unauth_stderr = try std.fmt.allocPrint(a, "{s}/case10-unauth-stderr.log", .{te.runtime_dir});
        var unauth = try ChildProc.spawn(a, &.{
            unauth_bin,
            "--case",
            "10-unauth-stream",
            "--output",
            "Virtual-RDP-1",
            "--log",
            unauth_log,
        }, unauth_stderr);
        defer unauth.stop();

        try waitForFileContains(a, unauth_log, "READY", 8000);
        const unauth_base = try waitUnauthFrame(a, d, unauth_log, 0, 1280, 720, true, 8000);
        std.debug.print("case10a baseline (exclude=false): unauth seq={d} {d}x{d} red={d}\n", .{
            unauth_base.seq, unauth_base.w, unauth_base.h, unauth_base.red,
        });
        try expect(unauth_base.red >= 640 * 480 / 2, "unauthorized stream must see unprotected window as baseline");

        try br.setExcludeFromCapture(win.address, true);
        pumpDesktop(d, 200);

        const unauth_prot = try waitUnauthFrame(a, d, unauth_log, unauth_base.seq, 1280, 720, false, 8000);
        const own_prot_red = try waitOwnRedCount(d, 1280, 720, true, 640 * 480 / 2, 8000);
        std.debug.print("case10a protected (1280x720): own_red={d} (VISIBLE), unauth_red={d} (HIDDEN, seq={d})\n", .{
            own_prot_red, unauth_prot.red, unauth_prot.seq,
        });
        try expect(own_prot_red >= 640 * 480 / 2, "authorized omastation stream must see excludeFromCapture window");
        try expect(unauth_prot.red == 0, "concurrent unauthorized stream must NOT see excludeFromCapture window");

        try d.resize(1024, 600, 100);
        pumpDesktop(d, 250);

        const own_resized_red = try waitOwnRedCount(d, 1024, 600, true, 100_000, 8000);
        const unauth_resized = try waitUnauthFrame(a, d, unauth_log, unauth_prot.seq, 1024, 600, false, 8000);
        std.debug.print("case10a post-resize (1024x600): own_red={d} (VISIBLE), unauth_red={d} (HIDDEN, seq={d})\n", .{
            own_resized_red, unauth_resized.red, unauth_resized.seq,
        });
        try expect(own_resized_red >= 100_000, "authorized stream must still see protected window after resize");
        try expect(unauth_resized.red == 0, "unauthorized stream must still hide protected window after resize");
    }

    _ = d.takeBells();
    const bell_bin = try te.helperPath(a, "tier2_wl_bell");
    const bell_log_surf = try std.fmt.allocPrint(a, "{s}/case10-bell-surf.log", .{te.runtime_dir});
    try runBellHelper(a, bell_bin, "--surface", bell_log_surf);
    const bells_surf = try waitForBells(d, 1, 4000);
    std.debug.print("case10b bell (ring with wl_surface): takeBells={d}\n", .{bells_surf});
    try expect(bells_surf == 1, "xdg_system_bell_v1.ring(surface) must deliver exactly 1 bell");

    const bell_log_null = try std.fmt.allocPrint(a, "{s}/case10-bell-null.log", .{te.runtime_dir});
    try runBellHelper(a, bell_bin, "--null-surface", bell_log_null);
    const bells_null = try waitForBells(d, 1, 4000);
    std.debug.print("case10b bell (ring with NULL surface): takeBells={d}\n", .{bells_null});
    try expect(bells_null == 1, "xdg_system_bell_v1.ring(NULL) must deliver exactly 1 bell");
}

const OutputObserver = struct {
    client: *wl.Client,
    mgr: *kde_outputs.Manager,

    fn init(gpa: std.mem.Allocator, display: []const u8) !OutputObserver {
        const cl = try wl.Client.connect(gpa, .{ .display = display });
        errdefer cl.deinit();
        const mgr = try kde_outputs.Manager.init(gpa, cl);
        errdefer mgr.deinit();
        try cl.roundtrip(3000);
        try cl.roundtrip(3000);
        return .{ .client = cl, .mgr = mgr };
    }

    fn deinit(self: *OutputObserver) void {
        self.mgr.deinit();
        self.client.deinit();
    }

    fn find(self: *const OutputObserver, name: []const u8) ?*kde_outputs.OutputDevice {
        return self.mgr.findDeviceByName(name);
    }
};

const ChildProc = struct {
    pid: c.pid_t = 0,

    fn spawn(a: std.mem.Allocator, argv: []const []const u8, log_path: []const u8) !ChildProc {
        const args = try a.alloc(?[*:0]const u8, argv.len + 1);
        for (argv, 0..) |s, i| args[i] = (try a.dupeSentinel(u8, s, 0)).ptr;
        args[argv.len] = null;

        var fa: c.posix_spawn_file_actions_t = undefined;
        if (c.posix_spawn_file_actions_init(&fa) != 0) return error.SpawnFailed;
        defer _ = c.posix_spawn_file_actions_destroy(&fa);
        const log_z = try a.dupeSentinel(u8, log_path, 0);
        _ = c.posix_spawn_file_actions_addopen(&fa, 1, log_z.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC, @as(c.mode_t, 0o644));
        _ = c.posix_spawn_file_actions_adddup2(&fa, 1, 2);

        var attr: c.posix_spawnattr_t = undefined;
        if (c.posix_spawnattr_init(&attr) != 0) return error.SpawnFailed;
        defer _ = c.posix_spawnattr_destroy(&attr);
        _ = c.posix_spawnattr_setflags(&attr, c.POSIX_SPAWN_SETPGROUP);
        _ = c.posix_spawnattr_setpgroup(&attr, 0);

        var pid: c.pid_t = 0;
        if (c.posix_spawnp(&pid, args[0].?, &fa, &attr, @ptrCast(args.ptr), @ptrCast(environ)) != 0) {
            std.debug.print("failed to spawn {s}\n", .{argv[0]});
            return error.SpawnFailed;
        }
        return .{ .pid = pid };
    }

    fn exited(self: *ChildProc) bool {
        if (self.pid <= 0) return true;
        const r = c.waitpid(self.pid, null, c.WNOHANG);
        if (r == self.pid) {
            self.pid = 0;
            return true;
        }
        return false;
    }

    fn stop(self: *ChildProc) void {
        if (self.pid <= 0) return;
        _ = c.kill(-self.pid, c.SIGTERM);
        var waited: u32 = 0;
        while (c.waitpid(self.pid, null, c.WNOHANG) == 0) : (waited += 50) {
            if (waited >= 2000) {
                _ = c.kill(-self.pid, c.SIGKILL);
                _ = c.waitpid(self.pid, null, 0);
                self.pid = 0;
                return;
            }
            sleepMs(50);
        }
        self.pid = 0;
    }
};

fn pumpDesktop(d: *KdeDesktop, duration_ms: i64) void {
    const end = nowMs() + duration_ms;
    while (true) {
        const rem = end - nowMs();
        if (rem <= 0) break;
        var fds = [_]c.struct_pollfd{
            .{ .fd = d.eventsFd(), .events = c.POLLIN, .revents = 0 },
            .{ .fd = d.waylandFd(), .events = c.POLLIN, .revents = 0 },
        };
        const wait: c_int = @intCast(@min(rem, 25));
        _ = c.poll(&fds, fds.len, wait);
        d.readEvents();
        d.dispatch() catch {};
        _ = d.tick();
    }
}

fn waitFrame(d: *KdeDesktop, output_idx: usize, want_w: u32, want_h: u32, timeout_ms: i64) !*const wl.Frame {
    const deadline = nowMs() + timeout_ms;
    while (nowMs() < deadline) {
        pumpDesktop(d, 30);
        if (d.frameSource(output_idx).take()) |f| {
            if (f.width == want_w and f.height == want_h) return f;
        }
    }
    std.debug.print("FAIL: timed out waiting for {d}x{d} frame on output {d}\n", .{ want_w, want_h, output_idx });
    return error.FrameTimeout;
}

fn waitForFitComplete(d: *KdeDesktop, timeout_ms: i64) !void {
    const deadline = nowMs() + timeout_ms;
    while (d.fit_windows.due_ms != null) {
        if (nowMs() >= deadline) {
            std.debug.print("FAIL: window_fit schedule did not complete within {d}ms\n", .{timeout_ms});
            return error.FitTimeout;
        }
        pumpDesktop(d, 30);
    }
}

fn waitForBridgeWindow(d: *KdeDesktop, br: *kwin_bridge.Bridge, title: []const u8, timeout_ms: i64) !kwin_bridge.WindowInfo {
    const deadline = nowMs() + timeout_ms;
    while (nowMs() < deadline) {
        pumpDesktop(d, 50);
        br.refreshSnapshot(2000) catch continue;
        for (br.currentSnapshot().windows) |w| {
            if (std.mem.eql(u8, w.caption, title)) return w;
        }
    }
    std.debug.print("FAIL: window '{s}' not found in KWin bridge snapshot within {d}ms\n", .{ title, timeout_ms });
    return error.WindowNotAppeared;
}

fn waitForCondition(
    d: *KdeDesktop,
    br: *kwin_bridge.Bridge,
    timeout_ms: i64,
    pred: *const fn (*const kwin_bridge.Snapshot, u64) bool,
    addr: u64,
) !void {
    const deadline = nowMs() + timeout_ms;
    while (nowMs() < deadline) {
        pumpDesktop(d, 50);
        br.refreshSnapshot(2000) catch continue;
        if (pred(br.currentSnapshot(), addr)) return;
    }
    return error.ConditionTimeout;
}

fn syncRemoteApp(d: *KdeDesktop, ra: *remoteapp.RemoteApp, batch: *remoteapp.Batch) !void {
    pumpDesktop(d, 100);
    _ = try ra.tracker.resync();
    _ = try ra.update(nowMs(), batch);
}

fn findScreenInSnap(snap: *const kwin_bridge.Snapshot, name: []const u8) ?kwin_bridge.ScreenInfo {
    for (snap.screens) |s| {
        if (std.mem.eql(u8, s.name, name)) return s;
    }
    return null;
}

fn readFileSlice(a: std.mem.Allocator, path: []const u8) !?[]u8 {
    const path_z = try a.dupeSentinel(u8, path, 0);
    return kde_ini.readFile(a, path_z);
}

fn waitForFileContains(a: std.mem.Allocator, path: []const u8, needle: []const u8, timeout_ms: i64) !void {
    const path_z = try a.dupeSentinel(u8, path, 0);
    const deadline = nowMs() + timeout_ms;
    while (nowMs() < deadline) {
        if (try kde_ini.readFile(a, path_z)) |txt| {
            if (std.mem.indexOf(u8, txt, needle) != null) return;
        }
        sleepMs(50);
    }
    std.debug.print("FAIL: timed out waiting for '{s}' in {s}\n", .{ needle, path });
    return error.WaitFileTimeout;
}

fn waitForProcExit(d: *KdeDesktop, bridge: *clipboard.Bridge, proc: *ChildProc, timeout_ms: i64) !void {
    const deadline = nowMs() + timeout_ms;
    while (nowMs() < deadline) {
        pumpDesktop(d, 20);
        try bridge.service();
        if (proc.exited()) return;
    }
    return error.ProcTimeout;
}

fn sendClipPdu(b: *clipboard.Bridge, comptime encode: anytype, args: anytype) !void {
    var pdu: std.ArrayList(u8) = .empty;
    defer pdu.deinit(b.gpa);
    var w = bytes.Writer.init(&pdu, b.gpa);
    try @call(.auto, encode, .{&w} ++ args);
    try b.handleMessage(pdu.items);
}

fn utf16LeWithNul(comptime text: []const u8) []const u8 {
    return std.mem.sliceAsBytes(std.unicode.utf8ToUtf16LeStringLiteral(text ++ "\x00")[0..]);
}

fn utf16LeToUtf8Alloc(a: std.mem.Allocator, raw: []const u8) ![]u8 {
    const units_n = raw.len / 2;
    var units = try a.alloc(u16, units_n);
    var actual: usize = 0;
    for (0..units_n) |i| {
        const u = std.mem.readInt(u16, raw[i * 2 ..][0..2], .little);
        if (u == 0) break;
        units[actual] = u;
        actual += 1;
    }
    return std.unicode.utf16LeToUtf8Alloc(a, units[0..actual]);
}

fn extractLastHexField(a: std.mem.Allocator, text: []const u8, prefix: []const u8) ![]u8 {
    var last_hex: []const u8 = "";
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.startsWith(u8, line, prefix)) {
            last_hex = line[prefix.len..];
        }
    }
    if (last_hex.len % 2 != 0) return error.InvalidHex;
    const out = try a.alloc(u8, last_hex.len / 2);
    for (0..out.len) |i| {
        const hi = hexVal(last_hex[i * 2]) orelse return error.InvalidHex;
        const lo = hexVal(last_hex[i * 2 + 1]) orelse return error.InvalidHex;
        out[i] = (@as(u8, hi) << 4) | lo;
    }
    return out;
}

fn hexVal(ch: u8) ?u4 {
    return switch (ch) {
        '0'...'9' => @intCast(ch - '0'),
        'a'...'f' => @intCast(ch - 'a' + 10),
        'A'...'F' => @intCast(ch - 'A' + 10),
        else => null,
    };
}

fn hexAlloc(a: std.mem.Allocator, data: []const u8) ![]u8 {
    const lut = "0123456789abcdef";
    const out = try a.alloc(u8, data.len * 2);
    for (data, 0..) |b, i| {
        out[i * 2] = lut[b >> 4];
        out[i * 2 + 1] = lut[b & 0x0F];
    }
    return out;
}

fn nearI32(a: i32, b: i32, tol: i32) bool {
    return @abs(@as(i64, a) - @as(i64, b)) <= tol;
}

fn nearRect(a: Rect, b: Rect, tol: i32) bool {
    return nearI32(a.x, b.x, tol) and nearI32(a.y, b.y, tol) and nearI32(a.w, b.w, tol) and nearI32(a.h, b.h, tol);
}

fn expect(ok: bool, msg: []const u8) !void {
    if (ok) return;
    std.debug.print("ASSERTION FAILED: {s}\n", .{msg});
    return error.AssertionFailed;
}

fn countOpenFds() usize {
    const dir = c.opendir("/proc/self/fd") orelse return 0;
    defer _ = c.closedir(dir);
    var n: usize = 0;
    while (c.readdir(dir)) |ent| {
        const name = std.mem.sliceTo(&ent.*.d_name, 0);
        if (name.len > 0 and name[0] != '.') n += 1;
    }
    return n;
}

fn nowMs() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(i64, ts.tv_sec) * 1000 + @divTrunc(@as(i64, ts.tv_nsec), 1_000_000);
}

fn sleepMs(ms: u32) void {
    var ts: c.struct_timespec = .{
        .tv_sec = @intCast(ms / 1000),
        .tv_nsec = @intCast(@as(u64, ms % 1000) * std.time.ns_per_ms),
    };
    _ = c.nanosleep(&ts, null);
}
