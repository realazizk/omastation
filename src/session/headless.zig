//! A machine without a monitor (a mini PC on a shelf) that signs in by itself at boot would sit
//! unlocked until the first remote session ended: open to whoever plugs in a screen and a
//! keyboard. So when omastation starts with no physical monitor lit it locks the session, and
//! listens once the lock screen says it holds. With no screen at all, Omarchy's lock is armed
//! but pending ("no-real-screen"): it engages the moment any screen appears, a monitor plugged
//! in or the first client's RDP-1, which omastation then unlocks with the client's NLA
//! credentials, as after any disconnect. A desk with a monitor lit is left as it is.
//!
//! Hyprland started with nothing plugged in has no output at all: no workspace, and a window
//! opened finds no monitor (foot: "no monitors available") and never shows. RDP-1 created and
//! removed again leaves Hyprland's FALLBACK in its place, as after any session: windows open from
//! then on, and the lock screen has a screen to hold.
//!
//! FALLBACK is a new output each time the last one goes (Hyprland 0.56), and Omarchy takes it for
//! a monitor plugged in: it gets a block of its own and shows that block's first workspace (21),
//! which the next session finds on RDP-1 and renumbers into RDP-1's block (a window opened
//! meanwhile on 21 comes back as 3). The workspaces the RDP output had are left with no monitor
//! at all ("Workspace has no monitor" to a focus) until an output of that name comes back. So
//! once Omarchy is done with FALLBACK, the workspace RDP-1 showed (at boot, the one Omarchy gave
//! it) is moved there and shown, its floating windows where they were: windows opened while
//! nobody is connected open on it, and every number holds when a client comes. Hyprland brings
//! it back onto RDP-1 before RDP-1 has a position, a pixel up and left: the session puts
//! FALLBACK's floating windows back where they were. A config reload meanwhile (Hyprland reloads
//! as a plugin is loaded, so at each start of omastation) has Omarchy take that workspace into
//! FALLBACK's block: omastation gives the number back (`unmerge_command`).
//!
//! A box set up at a desk and then unplugged (a mini PC put on the shelf without a reboot) has
//! the desk monitor's workspaces on no monitor, with that monitor's block. Hyprland brings them
//! onto the first output that comes, and Omarchy renumbered them into RDP-1's block (11 12 13
//! came as 2 3 4). So with no desk monitor lit, RDP-1 stands
//! in for the unplugged monitor as it does for a lit one (wsblocks.absentDesks): it takes that
//! monitor's block for the session, and the monitor finds its workspaces under their numbers
//! when it is plugged in again.

const std = @import("std");
const c = @import("c");
const hypr = @import("hypr.zig");
const probe = @import("probe.zig");
const console = @import("console.zig");

const log = std.log.scoped(.headless);

/// No physical monitor lit: Hyprland's FALLBACK and the RDP outputs are not physical.
pub fn isHeadless(monitors: []const hypr.MonitorState) bool {
    for (monitors) |m| {
        if (m.disabled or hypr.isRdpOutput(m.name) or hypr.isFallback(m.name)) continue;
        return false;
    }
    return true;
}

pub const Options = struct {
    lock_command: []const u8,
    /// Prints the lock screen's status as JSON (desktop.default_locker_status_command).
    status_command: [:0]const u8,
    /// The shell may still be starting at boot: the lock is asked for again this often...
    retry_ms: i64 = 3000,
    /// ...and given up on after this long.
    give_up_ms: i64 = 20_000,
    /// Locked with a monitor lit too: one nobody looks at (a virtual monitor from an EDID file, a
    /// dummy plug) on a machine that signs in by itself.
    always: bool = false,
};

pub const Outcome = enum { not_headless, locked, gave_up, unknown };

const Status = struct {
    secure: bool = false,
    locked: bool = false,
    requested: bool = false,
    pending: bool = false,
    realScreens: u32 = 1,

    /// Held on every screen, or armed for the first one when there is none.
    fn holds(s: Status) bool {
        return s.secure or (s.locked and s.pending and s.realScreens == 0);
    }
};

/// What the lock screen says; null if it did not answer (not running yet, or another locker).
pub fn parseStatus(gpa: std.mem.Allocator, out: []const u8) ?Status {
    const start = std.mem.indexOfScalar(u8, out, '{') orelse return null;
    const end = std.mem.lastIndexOfScalar(u8, out, '}') orelse return null;
    if (end < start) return null;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    return std.json.parseFromSliceLeaky(Status, arena.allocator(), out[start .. end + 1], .{ .ignore_unknown_fields = true }) catch null;
}

/// Blocks at most `give_up_ms`; call before listening.
pub fn lockAtStart(ipc: *const hypr.Ipc, gpa: std.mem.Allocator, o: Options) Outcome {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const monitors = hypr.monitors(ipc, arena.allocator()) catch |err| {
        log.warn("the monitors cannot be listed ({t}): the session is not locked at start", .{err});
        return .unknown;
    };
    const headless = isHeadless(monitors);
    if (!headless and !o.always) return .not_headless;
    if (headless and monitors.len == 0) {
        bringUpFallback(ipc, gpa);
    } else if (headless) {
        // FALLBACK is up (omastation restarted with nobody connected): loading the plugin
        // reloaded Hyprland's config, and Omarchy took what FALLBACK shows into its own block.
        ipc.command(gpa, unmerge_command) catch |err| log.debug("giving the workspaces their numbers back failed: {t}", .{err});
    }
    const start = nowMs();
    var next_request: i64 = start;
    var answered = false;
    while (nowMs() - start < o.give_up_ms) {
        const status = queryStatus(gpa, o.status_command);
        if (status) |s| {
            answered = true;
            if (s.holds()) {
                if (!headless)
                    log.info("--lock-at-start: the session is locked until a client signs in", .{})
                else if (s.secure)
                    log.info("no monitor at the desk: the session is locked until a client signs in", .{})
                else
                    log.info("no screen at all: the session's lock engages with the first one (a monitor, or a client's), until a client signs in", .{});
                return .locked;
            }
        }
        // A lock under way is waited for, not asked for again.
        const under_way = if (status) |s| s.requested or s.pending or s.locked else false;
        if (!under_way and nowMs() >= next_request) {
            var buf: [1100]u8 = undefined;
            if (hypr.formatExec(&buf, o.lock_command)) |cmd| {
                ipc.command(gpa, cmd) catch |err| log.debug("lock request failed: {t}", .{err});
            } else |_| {}
            next_request = nowMs() + o.retry_ms;
        }
        sleepMs(250);
    }
    const why = if (headless) "no monitor at the desk" else "--lock-at-start";
    if (answered) {
        log.warn("{s}, and the session did not lock within {d} s: it stays open until a client signs in and leaves", .{ why, @divTrunc(o.give_up_ms, 1000) });
    } else {
        log.warn("{s}, and the lock screen never answered `{s}`: the session may stay open until a client signs in and leaves", .{ why, o.status_command });
    }
    return .gave_up;
}

/// RDP-1 created and removed: Hyprland then keeps its FALLBACK output, showing what RDP-1 showed.
fn bringUpFallback(ipc: *const hypr.Ipc, gpa: std.mem.Allocator) void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    ipc.command(gpa, "output create headless RDP-1") catch |err| {
        log.warn("no output at all, and none could be created ({t}): windows opened before a client connects find no monitor", .{err});
        return;
    };
    // Omarchy puts it on its own first workspace as it comes.
    sleepMs(300);
    const shown = waitFor(ipc, arena.allocator(), "RDP-1", 2000);
    ipc.command(gpa, remember_shown_command) catch {};
    ipc.command(gpa, "output remove RDP-1") catch |err| log.warn("removing the boot output failed: {t}", .{err});
    ipc.command(gpa, show_on_fallback_command) catch {};
    if (waitFor(ipc, arena.allocator(), "FALLBACK", 3000) == null) {
        log.warn("no output at all, and Hyprland's fallback output did not come up: windows opened before a client connects find no monitor", .{});
        return;
    }
    if (shown) |m| if (m.workspace.len > 0) {
        _ = checkFallbackShows(ipc, gpa, .{ .id = m.workspace_id, .name = m.workspace, .monitor = "FALLBACK" }, 2000);
    };
    log.info("no output at all: Hyprland's fallback output is up, for windows opened before a client connects", .{});
}

/// A step before the RDP outputs go: the workspace RDP-1 shows, kept in Hyprland's Lua state for
/// `show_on_fallback_command` (a step of omastation-recover's plan too).
pub const remember_shown_command = "eval local m = hl.get_monitor(\"RDP-1\") local w = m and m.active_workspace " ++
    "omastation_shown = nil " ++
    "if w and not w.special then omastation_shown = (w.id and w.id > 0) and tostring(w.id) or (\"name:\" .. w.name) end";

/// The step after them: FALLBACK shows that workspace, moved over (with no monitor, it would not
/// be focused) or recreated if it went. It runs in Hyprland on a timer, 50 ms on and then every
/// 100 ms while FALLBACK is not up or omastation holds Omarchy's reconcile (4 s at most): after
/// Omarchy's reconcile for the RDP output gone (on a 1 ms timer) and for FALLBACK come, which
/// would otherwise show 21 on it again or take the workspace into FALLBACK's block. A session
/// already back (RDP-1 up) ends it. Floating windows are put back where they were: a workspace
/// with no monitor reaches one with them wrapped to its size.
pub const show_on_fallback_command = "eval local sel = omastation_shown omastation_shown = nil " ++
    "if not sel then return end " ++
    "local tries = 0 " ++
    "local function show() " ++
    "tries = tries + 1 " ++
    "if hl.get_monitor(\"RDP-1\") then return end " ++
    "if omastation_hold or not hl.get_monitor(\"FALLBACK\") then " ++
    "if tries < 40 then hl.timer(show, { type = \"oneshot\", timeout = 100 }) end " ++
    "return end " ++
    "local w = hl.get_workspace(sel) " ++
    "if w and not (w.monitor and w.monitor.name == \"FALLBACK\") then " ++
    "local floats = {} " ++
    "for _, c in ipairs(hl.get_windows()) do " ++
    "if c.floating and c.workspace and ((w.id and c.workspace.id == w.id) or (not w.id and c.workspace.name == w.name)) then floats[#floats + 1] = { a = c.address, x = c.at.x, y = c.at.y } end " ++
    "end " ++
    "pcall(hl.dispatch, hl.dsp.workspace.move({ workspace = sel, monitor = \"FALLBACK\" })) " ++
    "for _, f in ipairs(floats) do pcall(hl.dispatch, hl.dsp.window.move({ x = f.x, y = f.y, window = \"address:\" .. f.a })) end " ++
    "end " ++
    "pcall(hl.dispatch, hl.dsp.focus({ monitor = \"FALLBACK\" })) " ++
    "pcall(hl.dispatch, hl.dsp.focus({ workspace = sel })) " ++
    "end " ++
    "hl.timer(show, { type = \"oneshot\", timeout = 50 })";

/// The restore steps for a desk with no monitor: `remember_shown_command` before the first RDP
/// output goes, `show_on_fallback_command` last.
pub fn withFallbackShow(arena: std.mem.Allocator, steps: []const console.Step) ![]console.Step {
    var out: std.ArrayList(console.Step) = .empty;
    try out.ensureTotalCapacity(arena, steps.len + 2);
    var remembered = false;
    for (steps) |st| {
        if (!remembered and std.mem.startsWith(u8, st.cmd, "output remove ")) {
            out.appendAssumeCapacity(.{ .cmd = remember_shown_command, .critical = false });
            remembered = true;
        }
        out.appendAssumeCapacity(st);
    }
    if (remembered) out.appendAssumeCapacity(.{ .cmd = show_on_fallback_command, .critical = false });
    return out.toOwnedSlice(arena);
}

/// Omarchy renumbers the workspace FALLBACK shows into FALLBACK's own block whenever it reconciles
/// with no other monitor: on any config reload, and Hyprland reloads its config as a plugin is
/// loaded, so at every start of omastation. It keeps where each one came from (`merged`, its
/// `...-merged` state file) and gives the number back once that monitor returns, but by then
/// RDP-1 has started on a workspace of its own and the number can be taken (the windows came back
/// on 2, not 3). So while nobody is connected (omastation's start with no desk, and before a
/// session makes RDP-1), every workspace Omarchy took from RDP-1, or into FALLBACK's block from
/// any monitor (one unplugged from the desk), gets its number back and the record goes. Omarchy's
/// tables are locals of its module, reached through its reconcile function (ours wraps it: see
/// wsblocks.hold_command) and, for its blocks, through `o.workspaces.workspace_id`.
pub const unmerge_command = "eval local M = o and o.workspaces " ++
    "local R = omastation_reconcile or (type(M) == \"table\" and M.reconcile) " ++
    "if type(R) ~= \"function\" then return end " ++
    "local function up(f, name) if type(f) ~= \"function\" then return nil end " ++
    "for i = 1, 255 do local n, v = debug.getupvalue(f, i) if n == nil then return nil end if n == name then return v end end end " ++
    "local merged, save_merged = up(R, \"merged\"), up(R, \"save_merged\") " ++
    "if type(merged) ~= \"table\" then return end " ++
    "local blocks = type(M) == \"table\" and up(up(M.workspace_id, \"assign\"), \"blocks\") " ++
    "local fb = type(blocks) == \"table\" and blocks.FALLBACK " ++
    "local back = {} " ++
    "for id, origin in pairs(merged) do " ++
    "if type(id) == \"number\" and type(origin) == \"table\" and type(origin.id) == \"number\" " ++
    "and (origin.identity == \"RDP-1\" or (type(fb) == \"number\" and (id - 1) // 10 == fb)) then back[#back + 1] = { id = id, to = origin.id } end " ++
    "end " ++
    "table.sort(back, function(a, b) return a.to < b.to end) " ++
    "local n = 0 " ++
    "for _, b in ipairs(back) do " ++
    "if hl.get_workspace(b.id) and not hl.get_workspace(b.to) and pcall(hl.dispatch, hl.dsp.workspace.change_id({ workspace = tostring(b.id), id = b.to })) then merged[b.id] = nil n = n + 1 end " ++
    "end " ++
    "if n > 0 and type(save_merged) == \"function\" then save_merged() end";

/// A step before a session creates RDP-1 with no desk: the floating windows on FALLBACK and their
/// places on it, for `put_back_floats_command`.
pub const remember_floats_command = "eval omastation_floats = {} " ++
    "local fb = hl.get_monitor(\"FALLBACK\") " ++
    "if fb then for _, c in ipairs(hl.get_windows()) do " ++
    "if c.floating and c.monitor and c.monitor.name == \"FALLBACK\" then " ++
    "omastation_floats[#omastation_floats + 1] = { a = c.address, x = c.at.x - fb.x, y = c.at.y - fb.y } end " ++
    "end end";

/// The step after the session's outputs are made: those windows at the same places on the RDP
/// output they are on. Hyprland brings the workspace an output showed back onto it as it
/// connects, before it has a position ((-1,-1), "unset"), so floating windows came a pixel up and
/// left each session. A place outside the output (a smaller client this time) is left to
/// window_fit. On a Hyprland timer, until the output has its position (1 s at most).
pub const put_back_floats_command = "eval local saved = omastation_floats omastation_floats = nil " ++
    "if not saved or #saved == 0 then return end " ++
    "local tries = 0 " ++
    "local function put() " ++
    "tries = tries + 1 " ++
    "for _, f in ipairs(saved) do " ++
    "local c = hl.get_window(\"address:\" .. f.a) " ++
    "local m = c and c.floating and c.monitor " ++
    "if m and m.name:match(\"^RDP%-\") then " ++
    "if m.x == -1 and m.y == -1 then " ++
    "if tries < 10 then hl.timer(put, { type = \"oneshot\", timeout = 100 }) end " ++
    "return end " ++
    "local s = (m.scale and m.scale > 0) and m.scale or 1 " ++
    "if f.x >= 0 and f.y >= 0 and f.x < m.width / s and f.y < m.height / s and (c.at.x ~= m.x + f.x or c.at.y ~= m.y + f.y) then " ++
    "pcall(hl.dispatch, hl.dsp.window.move({ x = m.x + f.x, y = m.y + f.y, window = \"address:\" .. f.a })) end " ++
    "end " ++
    "end " ++
    "end " ++
    "hl.timer(put, { type = \"oneshot\", timeout = 100 })";

/// A session's steps with no desk: `unmerge_command` and `remember_floats_command` before the
/// first RDP output is created, `put_back_floats_command` last. Nothing when none is created
/// (RDP-1 is already up).
pub fn withFallbackTakenBack(arena: std.mem.Allocator, steps: []const console.Step) ![]console.Step {
    var out: std.ArrayList(console.Step) = .empty;
    try out.ensureTotalCapacity(arena, steps.len + 3);
    var remembered = false;
    for (steps) |st| {
        if (!remembered and std.mem.startsWith(u8, st.cmd, "output create ")) {
            out.appendAssumeCapacity(.{ .cmd = unmerge_command, .critical = false });
            out.appendAssumeCapacity(.{ .cmd = remember_floats_command, .critical = false });
            remembered = true;
        }
        out.appendAssumeCapacity(st);
    }
    if (remembered) out.appendAssumeCapacity(.{ .cmd = put_back_floats_command, .critical = false });
    return out.toOwnedSlice(arena);
}

/// Whether FALLBACK comes to show `ws` within `timeout_ms`; a warning if not, as windows opened
/// before the next session then open on a workspace Omarchy renumbers.
pub fn checkFallbackShows(ipc: *const hypr.Ipc, gpa: std.mem.Allocator, ws: hypr.WorkspaceState, timeout_ms: i64) bool {
    if (ws.isSpecial()) return true;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var shown_buf: [64]u8 = undefined;
    var shown: []const u8 = "";
    var seen = false;
    const start = nowMs();
    while (nowMs() - start < timeout_ms) {
        _ = arena.reset(.retain_capacity);
        const ms = hypr.monitors(ipc, arena.allocator()) catch &.{};
        // A session already back: FALLBACK is gone, and nothing opens there.
        for (ms) |m| if (hypr.isRdpOutput(m.name)) return true;
        for (ms) |m| {
            if (!hypr.isFallback(m.name)) continue;
            if (std.mem.eql(u8, m.workspace, ws.name)) return true;
            seen = true;
            const n = @min(m.workspace.len, shown_buf.len);
            @memcpy(shown_buf[0..n], m.workspace[0..n]);
            shown = shown_buf[0..n];
        }
        sleepMs(50);
    }
    if (seen) {
        log.warn("Hyprland's fallback output shows workspace {s}, not {s} as the session did: windows opened before the next session open there, and Omarchy renumbers them then", .{ shown, ws.name });
    } else {
        log.warn("Hyprland's fallback output did not come up: windows opened before the next session find no monitor", .{});
    }
    return false;
}

/// The output called `name` once it is there, at most `timeout_ms`.
fn waitFor(ipc: *const hypr.Ipc, a: std.mem.Allocator, name: []const u8, timeout_ms: i64) ?hypr.MonitorState {
    const start = nowMs();
    while (nowMs() - start < timeout_ms) {
        const ms = hypr.monitors(ipc, a) catch &.{};
        for (ms) |m| if (std.mem.eql(u8, m.name, name)) return m;
        sleepMs(50);
    }
    return null;
}

fn queryStatus(gpa: std.mem.Allocator, cmd: [:0]const u8) ?Status {
    var p = probe.Probe.start(cmd.ptr, nowMs()) catch return null;
    while (true) {
        switch (p.poll(nowMs(), 2000)) {
            .pending => sleepMs(20),
            .timed_out => return null,
            .done => |d| return if (d.code == 0) parseStatus(gpa, d.output) else null,
        }
    }
}

fn nowMs() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(i64, ts.tv_sec) * 1000 + @divTrunc(@as(i64, ts.tv_nsec), 1_000_000);
}

fn sleepMs(ms: u32) void {
    var ts: c.struct_timespec = .{ .tv_sec = @intCast(ms / 1000), .tv_nsec = @intCast(@as(u64, ms % 1000) * 1_000_000) };
    while (c.nanosleep(&ts, &ts) != 0) {}
}

fn testMonitor(name: []const u8, disabled: bool) hypr.MonitorState {
    return .{ .name = name, .width = 1920, .height = 1080, .refresh = 60, .x = 0, .y = 0, .scale = 1, .transform = 0, .disabled = disabled, .workspace = "1" };
}

test "headless: no physical monitor lit" {
    try std.testing.expect(isHeadless(&.{}));
    try std.testing.expect(isHeadless(&.{testMonitor("FALLBACK", false)}));
    // A session's outputs left behind are no desk.
    try std.testing.expect(isHeadless(&.{ testMonitor("RDP-1", false), testMonitor("DP-1", true) }));
    try std.testing.expect(!isHeadless(&.{ testMonitor("FALLBACK", false), testMonitor("HDMI-A-1", false) }));
    try std.testing.expect(!isHeadless(&.{testMonitor("eDP-1", false)}));
}

test "the lock screen's status" {
    const gpa = std.testing.allocator;
    const s = parseStatus(gpa, "{\"locked\":true,\"requested\":true,\"pending\":false,\"sessionLocked\":true,\"secure\":true,\"realScreens\":1}").?;
    try std.testing.expect(s.secure and s.locked and s.requested and !s.pending and s.holds());
    try std.testing.expect(!parseStatus(gpa, "{\"locked\":false}").?.holds());
    // Omarchy 4.5 with no screen at all: armed, engaging with the first screen.
    const armed = parseStatus(gpa, "{\"locked\":true,\"requested\":true,\"pending\":true,\"sessionLocked\":false,\"secure\":false,\"realScreens\":0,\"lastEvent\":\"lock-pending: no-real-screen\"}").?;
    try std.testing.expect(armed.holds());
    // Pending with a screen: not yet.
    try std.testing.expect(!parseStatus(gpa, "{\"locked\":true,\"pending\":true,\"secure\":false,\"realScreens\":1}").?.holds());
    try std.testing.expectEqual(@as(?Status, null), parseStatus(gpa, "omarchy-shell is not running"));
}

test "with no desk: FALLBACK shows what RDP-1 showed, and hands it back to the next session" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const steps = [_]console.Step{
        .{ .cmd = "eval hold", .critical = false },
        .{ .cmd = "output remove RDP-2", .critical = false },
        .{ .cmd = "output remove RDP-1", .critical = false },
        .{ .cmd = "eval release", .critical = false },
    };
    const out = try withFallbackShow(a, &steps);
    try std.testing.expectEqual(@as(usize, 6), out.len);
    try std.testing.expectEqualStrings("eval hold", out[0].cmd);
    try std.testing.expectEqualStrings(remember_shown_command, out[1].cmd);
    try std.testing.expectEqualStrings("output remove RDP-2", out[2].cmd);
    try std.testing.expectEqualStrings("output remove RDP-1", out[3].cmd);
    try std.testing.expectEqualStrings("eval release", out[4].cmd);
    try std.testing.expectEqualStrings(show_on_fallback_command, out[5].cmd);
    // Nothing goes: nothing to show.
    const none = try withFallbackShow(a, steps[0..1]);
    try std.testing.expectEqual(@as(usize, 1), none.len);
    // A session's start: FALLBACK's floating windows noted before RDP-1 is made, put back last.
    const enter = [_]console.Step{
        .{ .cmd = "eval rule", .critical = true },
        .{ .cmd = "output create headless RDP-1", .critical = true },
        .{ .cmd = "eval release", .critical = false },
    };
    const kept = try withFallbackTakenBack(a, &enter);
    try std.testing.expectEqual(@as(usize, 6), kept.len);
    try std.testing.expectEqualStrings(unmerge_command, kept[1].cmd);
    try std.testing.expectEqualStrings(remember_floats_command, kept[2].cmd);
    try std.testing.expectEqualStrings("output create headless RDP-1", kept[3].cmd);
    try std.testing.expectEqualStrings(put_back_floats_command, kept[5].cmd);
    try std.testing.expectEqual(@as(usize, 1), (try withFallbackTakenBack(a, enter[0..1])).len);
    // One IPC command per line in omastation-recover's plan.
    for ([_][]const u8{ remember_shown_command, show_on_fallback_command, unmerge_command, remember_floats_command, put_back_floats_command }) |cmd| {
        try std.testing.expect(std.mem.startsWith(u8, cmd, "eval "));
        try std.testing.expect(std.mem.indexOfScalar(u8, cmd, '\n') == null);
    }
}
