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
//! then on, and the lock screen has a screen to hold. FALLBACK would show a workspace of its own,
//! which Omarchy renumbers into RDP-1's block when a client comes: so it shows the workspace RDP-1
//! showed (at boot, the one Omarchy gave it), and windows opened while nobody is connected stay
//! where they open.

const std = @import("std");
const c = @import("c");
const hypr = @import("hypr.zig");
const probe = @import("probe.zig");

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
    if (!isHeadless(monitors)) return .not_headless;
    if (monitors.len == 0) bringUpFallback(ipc, gpa);
    const start = nowMs();
    var next_request: i64 = start;
    var answered = false;
    while (nowMs() - start < o.give_up_ms) {
        const status = queryStatus(gpa, o.status_command);
        if (status) |s| {
            answered = true;
            if (s.holds()) {
                if (s.secure)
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
    if (answered) {
        log.warn("no monitor at the desk, and the session did not lock within {d} s: it stays open until a client signs in and leaves", .{@divTrunc(o.give_up_ms, 1000)});
    } else {
        log.warn("no monitor at the desk, and the lock screen never answered `{s}`: the session may stay open until a client signs in and leaves", .{o.status_command});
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
    ipc.command(gpa, "output remove RDP-1") catch |err| log.warn("removing the boot output failed: {t}", .{err});
    if (waitFor(ipc, arena.allocator(), "FALLBACK", 3000) == null) {
        log.warn("no output at all, and Hyprland's fallback output did not come up: windows opened before a client connects find no monitor", .{});
        return;
    }
    if (shown) |m| if (m.workspace.len > 0) showOnFallback(ipc, gpa, .{ .id = m.workspace_id, .name = m.workspace, .monitor = "FALLBACK" });
    log.info("no output at all: Hyprland's fallback output is up, for windows opened before a client connects", .{});
}

/// FALLBACK shows `ws` (recreated if it went): windows opened while nobody is connected open
/// there, in the block RDP-1 has, and keep their numbers when a client comes.
pub fn showOnFallback(ipc: *const hypr.Ipc, gpa: std.mem.Allocator, ws: hypr.WorkspaceState) void {
    if (ws.isSpecial()) return;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    if (waitFor(ipc, arena.allocator(), "FALLBACK", 2000) == null) return;
    var buf: [700]u8 = undefined;
    var fb: [300]u8 = undefined;
    const focus_fallback = hypr.formatFocusMonitor(&fb, "FALLBACK") catch return;
    ipc.command(gpa, focus_fallback) catch {};
    const cmd = hypr.formatFocusWorkspaceHere(&buf, ws) catch return;
    ipc.command(gpa, cmd) catch |err| log.debug("showing workspace {s} on FALLBACK failed: {t}", .{ ws.name, err });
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
