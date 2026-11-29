//! `zig build test-nested`: floating-window fitting (src/session/window_fit.zig) against a real
//! Hyprland, a nested headless one in a private runtime directory, with a desk monitor, RDP
//! outputs, a bar and Quickshell fixture windows. Each display change is fitted as Desktop does
//! it: the same schedule, waiting for Hyprland to report the planned mode, then both passes.
//! Needs Hyprland and Quickshell, and a Wayland session to run in (the nested compositor renders
//! through it); that session is never touched.

const std = @import("std");
const c = @import("c");
const omastation = @import("omastation");
const hypr = omastation.session.hypr;
const window_fit = omastation.session.window_fit;
const multimon = omastation.session.multimon;
const singlePlan = omastation.session.desktop.singlePlan;
const Rect = window_fit.Rect;

const config =
    \\hl.monitor({ output = "HEADLESS-1", disabled = true })
    \\hl.monitor({ output = "WAYLAND-1", disabled = true })
    \\hl.monitor({ output = "DESK-1", mode = "1920x1080@60", position = "0x0", scale = 1 })
    \\hl.monitor({ output = "RDP-1", mode = "2560x1440@60", position = "1920x0", scale = 1 })
    \\hl.workspace_rule({ workspace = "1", monitor = "RDP-1", persistent = true })
    \\hl.workspace_rule({ workspace = "2", monitor = "RDP-1", persistent = true })
    \\hl.workspace_rule({ workspace = "3", monitor = "DESK-1", persistent = true })
    \\hl.config({ animations = { enabled = false }, general = { border_size = 0 },
    \\  misc = { disable_hyprland_logo = true, disable_splash_rendering = true } })
    \\
;

/// A bar on RDP-1 (its exclusive zone is the work area's top), and the windows.
const shell =
    \\import QtQuick
    \\import Quickshell
    \\ShellRoot {
    \\  PanelWindow {
    \\    screen: Quickshell.screens.find(s => s.name === "RDP-1")
    \\    anchors { top: true; left: true; right: true }
    \\    implicitHeight: 32; exclusiveZone: 32; color: "black"
    \\  }
    \\  FloatingWindow { visible: true; title: "fit-offscreen"; implicitWidth: 400; implicitHeight: 500 }
    \\  FloatingWindow { visible: true; title: "fit-oversized"; implicitWidth: 1400; implicitHeight: 1350 }
    \\  FloatingWindow { visible: true; title: "fit-minimum"; implicitWidth: 1000; implicitHeight: 1300; minimumSize: Qt.size(900, 1300) }
    \\  FloatingWindow { visible: true; title: "fit-unchanged"; implicitWidth: 300; implicitHeight: 300 }
    \\  FloatingWindow { visible: true; title: "fit-moved"; implicitWidth: 1200; implicitHeight: 600 }
    \\  FloatingWindow { visible: true; title: "fit-desk"; implicitWidth: 900; implicitHeight: 700 }
    \\}
    \\
;

/// Where each window starts on the 2560x1440 RDP-1 (x 1920..4480, the bar's 32 above), or the desk.
const Fixture = struct { title: []const u8, workspace: []const u8, at: Rect };
const fixtures = [_]Fixture{
    // On a workspace not shown: inside at 2560 wide, off the right edge at 656.
    .{ .title = "fit-offscreen", .workspace = "2", .at = .{ .x = 3900, .y = 700, .w = 400, .h = 500 } },
    .{ .title = "fit-oversized", .workspace = "1", .at = .{ .x = 2000, .y = 60, .w = 1400, .h = 1350 } },
    .{ .title = "fit-minimum", .workspace = "1", .at = .{ .x = 3400, .y = 100, .w = 1000, .h = 1300 } },
    .{ .title = "fit-unchanged", .workspace = "1", .at = .{ .x = 1960, .y = 80, .w = 300, .h = 300 } },
    .{ .title = "fit-moved", .workspace = "1", .at = .{ .x = 2200, .y = 400, .w = 1200, .h = 600 } },
    // On the desk, reaching into RDP-1's area.
    .{ .title = "fit-desk", .workspace = "3", .at = .{ .x = 1500, .y = 100, .w = 900, .h = 700 } },
};

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator;
    const env = init.environ_map;
    const parent_rt = env.get("XDG_RUNTIME_DIR") orelse return skip("no XDG_RUNTIME_DIR");
    const parent_wl = env.get("WAYLAND_DISPLAY") orelse return skip("no WAYLAND_DISPLAY: run it in a Wayland session");
    var n: Nested = .{};
    // Short: Wayland socket paths must fit sun_path.
    @memcpy(n.dir_buf[0.."/tmp/omn-XXXXXX".len], "/tmp/omn-XXXXXX");
    if (c.mkdtemp(&n.dir_buf) == null) return error.TempDirFailed;
    n.dir = std.mem.sliceTo(&n.dir_buf, 0);
    var ok = false;
    defer n.stop(ok);
    try n.start(gpa, parent_rt, parent_wl, env.get("PATH") orelse "/usr/bin", env.get("HOME") orelse "/");
    try run(gpa, &n);
    ok = true;
    std.debug.print("nested Hyprland: floating windows fitted to a portrait RDP-1 and its bar, grown back on a 3840x2160 @1.5 one, and left across two RDP outputs\n", .{});
}

fn skip(why: []const u8) void {
    std.debug.print("test-nested skipped: {s}\n", .{why});
}

fn run(gpa: std.mem.Allocator, n: *Nested) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [512]u8 = undefined;

    // Every fixture floating, sized and placed.
    var addrs: [fixtures.len]u64 = undefined;
    for (fixtures, &addrs) |f, *a| {
        const w = try n.window(arena, f.title);
        a.* = w.address;
        try n.cmd(gpa, try hypr.formatMoveWindowToWorkspace(&buf, a.*, f.workspace));
        if (!w.floating) try n.cmd(gpa, try hypr.formatFloatWindow(&buf, a.*, true));
        try n.cmd(gpa, try hypr.formatResizeWindowPixel(&buf, a.*, f.at.w, f.at.h));
        try n.cmd(gpa, try hypr.formatMoveWindowPixel(&buf, a.*, f.at.x, f.at.y));
    }
    sleepMs(300);
    for (fixtures) |f| try expectAt(f.title, f.at, Rect.of(try n.window(arena, f.title)));

    var mem: window_fit.Memory = .{};

    // Portrait, as a phone held upright: 656x1280, the bar's 32 off the top.
    try n.cmd(gpa, try hypr.formatMonitorRule(&buf, "RDP-1", 656, 1280, 60, 1920, 0, 1, 0));
    var plan = singlePlan(hypr.fitDesktop(656, 1280, 100), 1920);
    try fitLikeDesktop(gpa, n, &plan, &mem);
    const area: Rect = .{ .x = 1920, .y = 32, .w = 656, .h = 1248 };
    try expectAt("fit-offscreen", .{ .x = 2176, .y = 700, .w = 400, .h = 500 }, Rect.of(try n.window(arena, "fit-offscreen")));
    try expectAt("fit-oversized", area, Rect.of(try n.window(arena, "fit-oversized")));
    try expectAt("fit-moved", .{ .x = 1920, .y = 400, .w = 656, .h = 600 }, Rect.of(try n.window(arena, "fit-moved")));
    try expectAt("fit-unchanged", fixtures[3].at, Rect.of(try n.window(arena, "fit-unchanged")));
    try expectAt("fit-desk", fixtures[5].at, Rect.of(try n.window(arena, "fit-desk")));
    // The app keeps 900x1300 at least: its top-left in reach, at the work area's.
    const minimum = Rect.of(try n.window(arena, "fit-minimum"));
    if (minimum.x != area.x or minimum.y != area.y or minimum.w < 900 or minimum.h < 1300) {
        std.debug.print("fit-minimum: want its top-left at {d},{d} and at least 900x1300, got {any}\n", .{ area.x, area.y, minimum });
        return error.MinimumNotReachable;
    }
    const offscreen = try n.window(arena, "fit-offscreen");
    if (!std.mem.eql(u8, offscreen.workspace, "2")) return error.WorkspaceChanged;

    // Dragged by the user while small: it stays where they put it.
    const dragged: Rect = .{ .x = 1950, .y = 500, .w = 656, .h = 600 };
    try n.cmd(gpa, try hypr.formatMoveWindowPixel(&buf, addrs[4], dragged.x, dragged.y));
    sleepMs(200);

    // Back on a big client, at a fractional scale: 2560x1440 logical again.
    try n.cmd(gpa, try hypr.formatMonitorRule(&buf, "RDP-1", 3840, 2160, 60, 1920, 0, 1.5, 0));
    plan = singlePlan(hypr.fitDesktop(3840, 2160, 150), 1920);
    try fitLikeDesktop(gpa, n, &plan, &mem);
    for ([_]usize{ 0, 1, 2, 3, 5 }) |i| try expectAt(fixtures[i].title, fixtures[i].at, Rect.of(try n.window(arena, fixtures[i].title)));
    try expectAt("fit-moved", dragged, Rect.of(try n.window(arena, "fit-moved")));
    if (mem.len != 0) return error.MemoryNotEmpty;

    // A second output right of RDP-1, and a window across both: their work areas hold it.
    try hypr.createHeadless(&n.ipc, gpa, "RDP-2");
    try n.cmd(gpa, try hypr.formatMonitorRule(&buf, "RDP-2", 1920, 1080, 60, 4480, 0, 1, 0));
    const across: Rect = .{ .x = 4300, .y = 300, .w = 300, .h = 300 };
    try n.cmd(gpa, try hypr.formatMoveWindowPixel(&buf, addrs[3], across.x, across.y));
    plan.count = 2;
    plan.outputs[1] = .{ .monitor = 1, .width = 1920, .height = 1080, .scale_k = 120, .x = 4480, .y = 0, .origin_x = 0, .origin_y = 0 };
    plan.outputs[1].name_len = @intCast((try multimon.outputName(&plan.outputs[1].name_buf, 1)).len);
    try fitLikeDesktop(gpa, n, &plan, &mem);
    try expectAt("fit-unchanged across RDP-1 and RDP-2", across, Rect.of(try n.window(arena, "fit-unchanged")));
}

/// Desktop.fitWindows' sequence: debounce, wait for the planned mode, size pass, place pass.
fn fitLikeDesktop(gpa: std.mem.Allocator, n: *Nested, plan: *const multimon.SessionPlan, mem: *window_fit.Memory) !void {
    var s: window_fit.Schedule = .{};
    s.request(nowMs());
    while (s.due_ms != null) {
        const now = nowMs();
        const pass = s.due(now) orelse {
            sleepMs(10);
            continue;
        };
        window_fit.run(&n.ipc, gpa, plan, mem, pass) catch |err| {
            if (err != error.NotSettled) return err;
            if (!s.notSettled(now)) return error.NeverSettled;
            continue;
        };
        s.ran(now);
    }
    // Hyprland applies the last moves asynchronously too.
    sleepMs(200);
}

fn expectAt(what: []const u8, want: Rect, got: Rect) !void {
    if (std.meta.eql(want, got)) return;
    std.debug.print("{s}: want {d},{d} {d}x{d}, got {d},{d} {d}x{d}\n", .{ what, want.x, want.y, want.w, want.h, got.x, got.y, got.w, got.h });
    return error.WrongGeometry;
}

/// The nested compositor and the fixture client, in `dir` (removed after a pass, kept after a failure).
const Nested = struct {
    dir_buf: [32:0]u8 = @splat(0),
    dir: []const u8 = "",
    hyprland: c.pid_t = 0,
    quickshell: c.pid_t = 0,
    ipc: hypr.Ipc = .{},

    fn start(n: *Nested, gpa: std.mem.Allocator, parent_rt: []const u8, parent_wl: []const u8, path: []const u8, home: []const u8) !void {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        try writeFile(a, n.dir, "hyprland.lua", config);
        try writeFile(a, n.dir, "shell.qml", shell);
        const parent = if (std.fs.path.isAbsolute(parent_wl)) parent_wl else try std.fs.path.join(a, &.{ parent_rt, parent_wl });
        const base_env = [_][]const u8{
            try std.fmt.allocPrint(a, "XDG_RUNTIME_DIR={s}", .{n.dir}),
            try std.fmt.allocPrint(a, "PATH={s}", .{path}),
            try std.fmt.allocPrint(a, "HOME={s}", .{home}),
            try std.fmt.allocPrint(a, "XDG_CACHE_HOME={s}/cache", .{n.dir}),
        };
        n.hyprland = try spawn(a, &.{ "Hyprland", "--config", try std.fmt.allocPrint(a, "{s}/hyprland.lua", .{n.dir}) }, &(base_env ++ [_][]const u8{
            "AQ_BACKEND=headless",
            try std.fmt.allocPrint(a, "WAYLAND_DISPLAY={s}", .{parent}),
        }), try std.fmt.allocPrint(a, "{s}/hyprland.log", .{n.dir}));
        try n.waitForSocket(a);
        try hypr.createHeadless(&n.ipc, gpa, "DESK-1");
        try hypr.createHeadless(&n.ipc, gpa, "RDP-1");
        sleepMs(400);
        const display = try n.waylandSocket(a);
        n.quickshell = try spawn(a, &.{ "quickshell", "-n", "-p", try std.fmt.allocPrint(a, "{s}/shell.qml", .{n.dir}) }, &(base_env ++ [_][]const u8{
            "QT_QPA_PLATFORM=wayland",
            try std.fmt.allocPrint(a, "WAYLAND_DISPLAY={s}", .{display}),
        }), try std.fmt.allocPrint(a, "{s}/quickshell.log", .{n.dir}));
        var waited: u32 = 0;
        while (true) : (waited += 100) {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const clients = try hypr.clients(&n.ipc, arena.allocator());
            var seen: usize = 0;
            for (clients) |cl| if (std.mem.startsWith(u8, cl.title, "fit-")) {
                seen += 1;
            };
            if (seen == fixtures.len) break;
            if (waited >= 10_000) return error.FixtureWindowsMissing;
            sleepMs(100);
        }
    }

    fn waitForSocket(n: *Nested, a: std.mem.Allocator) !void {
        const hypr_dir = try std.fmt.allocPrintSentinel(a, "{s}/hypr", .{n.dir}, 0);
        var waited: u32 = 0;
        while (waited < 10_000) : (waited += 100) {
            sleepMs(100);
            const dir = c.opendir(hypr_dir.ptr) orelse continue;
            defer _ = c.closedir(dir);
            while (c.readdir(dir)) |ent| {
                const name = std.mem.sliceTo(&ent.*.d_name, 0);
                if (name.len == 0 or name[0] == '.') continue;
                const sock = try std.fmt.bufPrintSentinel(&n.ipc.path_buf, "{s}/{s}/.socket.sock", .{ hypr_dir, name }, 0);
                if (c.access(sock.ptr, c.F_OK) != 0) continue;
                n.ipc.path_len = sock.len;
                return;
            }
        }
        return error.NestedHyprlandMissing;
    }

    fn waylandSocket(n: *Nested, a: std.mem.Allocator) ![]const u8 {
        const dir = c.opendir((try a.dupeSentinel(u8, n.dir, 0)).ptr) orelse return error.NoWaylandSocket;
        defer _ = c.closedir(dir);
        while (c.readdir(dir)) |ent| {
            const name = std.mem.sliceTo(&ent.*.d_name, 0);
            if (std.mem.startsWith(u8, name, "wayland-") and !std.mem.endsWith(u8, name, ".lock")) return a.dupe(u8, name);
        }
        return error.NoWaylandSocket;
    }

    fn cmd(n: *Nested, gpa: std.mem.Allocator, command: []const u8) !void {
        try n.ipc.command(gpa, command);
    }

    fn window(n: *Nested, arena: std.mem.Allocator, title: []const u8) !hypr.ClientState {
        for (try hypr.clients(&n.ipc, arena)) |w| if (std.mem.eql(u8, w.title, title)) return w;
        std.debug.print("no window titled {s}\n", .{title});
        return error.MissingFixtureWindow;
    }

    fn stop(n: *Nested, ok: bool) void {
        for ([_]c.pid_t{ n.quickshell, n.hyprland }) |pid| if (pid > 0) end(pid);
        if (!ok) {
            std.debug.print("nested Hyprland's files kept in {s}\n", .{n.dir});
            return;
        }
        var a = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer a.deinit();
        const rm = spawn(a.allocator(), &.{ "rm", "-rf", n.dir }, &.{}, "/dev/null") catch return;
        _ = c.waitpid(rm, null, 0);
    }
};

/// In its own process group, output to `log`.
fn spawn(a: std.mem.Allocator, argv: []const []const u8, env: []const []const u8, log: []const u8) !c.pid_t {
    const args = try a.alloc(?[*:0]const u8, argv.len + 1);
    for (argv, 0..) |s, i| args[i] = (try a.dupeSentinel(u8, s, 0)).ptr;
    args[argv.len] = null;
    const envp = try a.alloc(?[*:0]const u8, env.len + 1);
    for (env, 0..) |s, i| envp[i] = (try a.dupeSentinel(u8, s, 0)).ptr;
    envp[env.len] = null;
    var fa: c.posix_spawn_file_actions_t = undefined;
    if (c.posix_spawn_file_actions_init(&fa) != 0) return error.SpawnFailed;
    defer _ = c.posix_spawn_file_actions_destroy(&fa);
    _ = c.posix_spawn_file_actions_addopen(&fa, 1, (try a.dupeSentinel(u8, log, 0)).ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC, @as(c.mode_t, 0o644));
    _ = c.posix_spawn_file_actions_adddup2(&fa, 1, 2);
    var attr: c.posix_spawnattr_t = undefined;
    if (c.posix_spawnattr_init(&attr) != 0) return error.SpawnFailed;
    defer _ = c.posix_spawnattr_destroy(&attr);
    _ = c.posix_spawnattr_setflags(&attr, c.POSIX_SPAWN_SETPGROUP);
    _ = c.posix_spawnattr_setpgroup(&attr, 0);
    var pid: c.pid_t = 0;
    if (c.posix_spawnp(&pid, args[0].?, &fa, &attr, @ptrCast(args.ptr), @ptrCast(envp.ptr)) != 0) {
        std.debug.print("cannot run {s}\n", .{argv[0]});
        return error.SpawnFailed;
    }
    return pid;
}

/// SIGTERM to the group, SIGKILL after 3 s.
fn end(pid: c.pid_t) void {
    _ = c.kill(-pid, c.SIGTERM);
    var waited: u32 = 0;
    while (c.waitpid(pid, null, c.WNOHANG) == 0) : (waited += 50) {
        if (waited >= 3000) {
            _ = c.kill(-pid, c.SIGKILL);
            _ = c.waitpid(pid, null, 0);
            return;
        }
        sleepMs(50);
    }
}

fn writeFile(a: std.mem.Allocator, dir: []const u8, name: []const u8, text: []const u8) !void {
    const path = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir, name }, 0);
    const fd = c.open(path.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC | c.O_CLOEXEC, @as(c_uint, 0o600));
    if (fd < 0) return error.WriteFailed;
    defer _ = c.close(fd);
    if (c.write(fd, text.ptr, text.len) != @as(isize, @intCast(text.len))) return error.WriteFailed;
}

fn nowMs() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(i64, ts.tv_sec) * 1000 + @divTrunc(@as(i64, ts.tv_nsec), 1_000_000);
}

fn sleepMs(ms: u32) void {
    var ts: c.struct_timespec = .{ .tv_sec = @intCast(ms / 1000), .tv_nsec = @intCast(@as(u64, ms % 1000) * std.time.ns_per_ms) };
    _ = c.nanosleep(&ts, null);
}
