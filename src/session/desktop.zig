const std = @import("std");
const wl = @import("../wl/wl.zig");
const hypr = @import("hypr.zig");
const multimon = @import("multimon.zig");
const rdpei = @import("../channel/rdpei.zig");
const keyboard = @import("../input/keyboard.zig");
const cursor_mod = @import("cursor.zig");
const gpucap = @import("../gpu/capture.zig");
const backend_mod = @import("backend.zig");
const hypr_desktop = @import("hypr_desktop.zig");
const kde_desktop = @import("kde/desktop.zig");

pub const Error = error{
    EnterFailed,
    OutputMissing,
    FenceUnavailable,
    LockFailed,
    NoSpaceLeft,
    BadLayout,
    HelperRefused,
    UnsupportedBackend,
} || hypr.Error || wl.Error || keyboard.Error;

pub const default_locker_status_command = "LANG=C.UTF-8 OMARCHY_PATH=${OMARCHY_PATH:-/usr/share/omarchy} PATH=/usr/share/omarchy/bin:$PATH exec omarchy-shell lock status";

pub const CursorMode = cursor_mod.Mode;

pub const Options = struct {
    width: u32,
    height: u32,
    scale_percent: u32 = 100,
    /// TS_UD_CS_CORE.keyboardLayout (Windows KLID); 0 = unknown.
    keyboard_layout: u32 = 0,
    lock_command: []const u8 = "omarchy-system-lock",
    /// Prints the lock screen's status as JSON; exit 127 means another locker, given a fixed settle time.
    locker_status_command: [:0]const u8 = default_locker_status_command,
    helper_socket: [:0]const u8 = "/run/omastation/helper.sock",
    require_fence: bool = false,
    cursor: cursor_mod.Mode = .auto,
    capture_backend: wl.capture.Backend = .ext,
    /// Capture into dmabufs and find changes on the GPU (src/gpu/capture.zig), each output
    /// falling back to shm on its own.
    gpu_capture: bool = false,
    frame_interval_ms: u32 = 0,
    /// Option + drag bindings added, for omastation-recover after a crash; null: none.
    binds_state_path: ?[:0]const u8 = null,
    /// Console restore plan while remote, for omastation-recover after a crash; null: none.
    console_state_path: ?[:0]const u8 = null,
    kbd_state_path: ?[:0]const u8 = null,
    repeat_state_path: ?[:0]const u8 = null,
    /// Omarchy's per-monitor workspace blocks (wsblocks.zig), tried in order; empty: left alone.
    omarchy_blocks_paths: []const [:0]const u8 = &.{},
    /// The command giving those blocks back, while taken: for omastation-recover after a crash,
    /// and for the next session if this one never gave them back.
    blocks_state_path: ?[:0]const u8 = null,
    /// Validated. Null or one monitor: a single RDP-1 of width x height at scale_percent.
    layout: ?multimon.Layout = null,
};

pub const OutputInfo = struct {
    /// Plan order: 0 is RDP-1, the primary monitor.
    index: u8,
    /// "RDP-<index+1>"; valid until the next relayout.
    name: []const u8,
    /// Index of the client monitor (TS_MONITOR_DEF order) it shows.
    monitor: u8,
    /// Also the RDPGFX surface size.
    width: u32,
    height: u32,
    scale_k: u32,
    /// MAP_SURFACE_TO_OUTPUT origin (MS-RDPEGFX 2.2.2.20).
    origin_x: u32,
    origin_y: u32,
};

pub const TouchMode = enum {
    off,
    devices,
    /// No helper: contacts drive the virtual pointers (rdpei.Emulator).
    emulated,
};

pub const TouchOptions = struct {
    /// Also create pen tablets (MS-RDPEI V200 or later).
    pen: bool = true,
};

pub const Tick = enum { none, desk_took_over };

pub const LingerWake = enum {
    none,
    woken,
    expired,
    desk,
    lost,
};

pub const KeyboardLocks = struct {
    on: keyboard.Locks,
    known: keyboard.Locks,
};

pub fn singlePlan(fit: hypr.Fit, base_x: i32) multimon.SessionPlan {
    var p: multimon.SessionPlan = .{ .desktop_width = fit.width, .desktop_height = fit.height, .count = 1 };
    p.outputs[0] = .{ .monitor = 0, .width = fit.width, .height = fit.height, .scale_k = fit.k, .x = base_x, .y = 0, .origin_x = 0, .origin_y = 0 };
    p.outputs[0].name_len = @intCast((multimon.outputName(&p.outputs[0].name_buf, 0) catch unreachable).len);
    p.monitors[0] = .{ .left = 0, .top = 0, .right = @as(i32, @intCast(fit.width)) - 1, .bottom = @as(i32, @intCast(fit.height)) - 1, .primary = true };
    return p;
}

pub fn singleLayout(w: u32, h: u32, scale_percent: u32) multimon.Layout {
    var l: multimon.Layout = .{ .count = 1 };
    l.monitors[0] = .{ .left = 0, .top = 0, .width = w, .height = h, .primary = true, .attributes = .{ .desktop_scale_factor = scale_percent, .device_scale_factor = 100 } };
    return l;
}

pub const Desktop = struct {
    gpa: std.mem.Allocator,
    impl: Impl,

    pub const Impl = union(enum) {
        hypr: *hypr_desktop.HyprDesktop,
        kde: *kde_desktop.KdeDesktop,
    };

    pub const Tick = @import("desktop.zig").Tick;
    pub const LingerWake = @import("desktop.zig").LingerWake;

    pub const FrameSource = struct {
        d: *Desktop,
        index: u8,

        pub fn take(s: FrameSource) ?*const wl.Frame {
            return switch (s.d.impl) {
                .hypr => |h| h.frameSource(s.index).take(),
                .kde => |k| k.frameSource(s.index).take(),
            };
        }

        pub fn ready(s: FrameSource) bool {
            return switch (s.d.impl) {
                .hypr => |h| h.frameSource(s.index).ready(),
                .kde => |k| k.frameSource(s.index).ready(),
            };
        }

        pub fn request(s: FrameSource) Error!void {
            return switch (s.d.impl) {
                .hypr => |h| h.frameSource(s.index).request(),
                .kde => |k| k.frameSource(s.index).request(),
            };
        }

        pub fn state(s: FrameSource) wl.capture.State {
            return switch (s.d.impl) {
                .hypr => |h| h.frameSource(s.index).state(),
                .kde => |k| k.frameSource(s.index).state(),
            };
        }

        pub fn info(s: FrameSource) OutputInfo {
            return s.d.outputInfo(s.index);
        }

        pub fn gpu(s: FrameSource) ?gpucap.Handle {
            return switch (s.d.impl) {
                .hypr => |h| h.frameSource(s.index).gpu(),
                .kde => |k| k.frameSource(s.index).gpu(),
            };
        }
    };

    pub fn create(gpa: std.mem.Allocator, backend: backend_mod.DesktopBackend, opts: Options) Error!*Desktop {
        const d = try gpa.create(Desktop);
        errdefer gpa.destroy(d);
        const impl: Impl = switch (backend) {
            .hypr => |ipc| .{ .hypr = try hypr_desktop.HyprDesktop.create(gpa, ipc, opts) },
            .kde => |cfg| .{ .kde = try kde_desktop.KdeDesktop.create(gpa, cfg, opts) },
        };
        d.* = .{ .gpa = gpa, .impl = impl };
        return d;
    }

    pub fn createHypr(gpa: std.mem.Allocator, ipc: hypr.Ipc, opts: Options) Error!*Desktop {
        return create(gpa, .{ .hypr = ipc }, opts);
    }

    pub fn destroy(d: *Desktop) void {
        switch (d.impl) {
            .hypr => |h| h.destroy(),
            .kde => |k| k.destroy(),
        }
        d.gpa.destroy(d);
    }

    pub fn width(d: *const Desktop) u32 {
        return switch (d.impl) {
            .hypr => |h| h.width(),
            .kde => |k| k.width(),
        };
    }

    pub fn height(d: *const Desktop) u32 {
        return switch (d.impl) {
            .hypr => |h| h.height(),
            .kde => |k| k.height(),
        };
    }

    pub fn outputCount(d: *const Desktop) usize {
        return switch (d.impl) {
            .hypr => |h| h.outputCount(),
            .kde => |k| k.outputCount(),
        };
    }

    pub fn outputInfo(d: *const Desktop, i: usize) OutputInfo {
        return switch (d.impl) {
            .hypr => |h| h.outputInfo(i),
            .kde => |k| k.outputInfo(i),
        };
    }

    pub fn sessionPlan(d: *const Desktop) *const multimon.SessionPlan {
        return switch (d.impl) {
            .hypr => |h| h.sessionPlan(),
            .kde => |k| k.sessionPlan(),
        };
    }

    pub fn enter(d: *Desktop) Error!void {
        return switch (d.impl) {
            .hypr => |h| h.enter(),
            .kde => |k| k.enter(),
        };
    }

    pub fn restartCapture(d: *Desktop, i: usize) Error!void {
        return switch (d.impl) {
            .hypr => |h| h.restartCapture(i),
            .kde => |k| k.restartCapture(i),
        };
    }

    pub fn adopt(d: *Desktop, opts: Options) Error!void {
        return switch (d.impl) {
            .hypr => |h| h.adopt(opts),
            .kde => |k| k.adopt(opts),
        };
    }

    pub fn leave(d: *Desktop) void {
        switch (d.impl) {
            .hypr => |h| h.leave(),
            .kde => |k| k.leave(),
        }
    }

    pub fn eventsFd(d: *const Desktop) c_int {
        return switch (d.impl) {
            .hypr => |h| h.eventsFd(),
            .kde => |k| k.eventsFd(),
        };
    }

    pub fn readEvents(d: *Desktop) void {
        switch (d.impl) {
            .hypr => |h| h.readEvents(),
            .kde => |k| k.readEvents(),
        }
    }

    pub fn setAltDrag(d: *Desktop, on: bool) void {
        switch (d.impl) {
            .hypr => |h| h.setAltDrag(on),
            .kde => |k| k.setAltDrag(on),
        }
    }

    pub fn altDrag(d: *const Desktop) bool {
        return switch (d.impl) {
            .hypr => |h| h.altDrag(),
            .kde => |k| k.altDrag(),
        };
    }

    pub fn deskWantsIn(d: *Desktop) void {
        switch (d.impl) {
            .hypr => |h| h.deskWantsIn(),
            .kde => |k| k.deskWantsIn(),
        }
    }

    pub fn hasDeskActivity(d: *const Desktop) bool {
        return switch (d.impl) {
            .hypr => |h| h.hasDeskActivity(),
            .kde => |k| k.hasDeskActivity(),
        };
    }

    pub fn takeDeskActivity(d: *Desktop) bool {
        return switch (d.impl) {
            .hypr => |h| h.takeDeskActivity(),
            .kde => |k| k.takeDeskActivity(),
        };
    }

    pub fn takeBells(d: *Desktop) u32 {
        return switch (d.impl) {
            .hypr => |h| h.takeBells(),
            .kde => |k| k.takeBells(),
        };
    }

    pub fn tick(d: *Desktop) Desktop.Tick {
        return switch (d.impl) {
            .hypr => |h| h.tick(),
            .kde => |k| k.tick(),
        };
    }

    pub fn handable(d: *const Desktop) bool {
        return switch (d.impl) {
            .hypr => |h| h.handable(),
            .kde => |k| k.handable(),
        };
    }

    pub fn canLinger(d: *const Desktop) bool {
        return switch (d.impl) {
            .hypr => |h| h.canLinger(),
            .kde => |k| k.canLinger(),
        };
    }

    pub fn suspendForReconnect(d: *Desktop) void {
        switch (d.impl) {
            .hypr => |h| h.suspendForReconnect(),
            .kde => |k| k.suspendForReconnect(),
        }
    }

    pub fn parkForHandover(d: *Desktop) void {
        switch (d.impl) {
            .hypr => |h| h.parkForHandover(),
            .kde => |k| k.parkForHandover(),
        }
    }

    pub fn waitLingering(d: *Desktop, wake_fd: c_int, until_ms: i64) Desktop.LingerWake {
        return switch (d.impl) {
            .hypr => |h| h.waitLingering(wake_fd, until_ms),
            .kde => |k| k.waitLingering(wake_fd, until_ms),
        };
    }

    pub fn keyboardLocks(d: *const Desktop) ?KeyboardLocks {
        return switch (d.impl) {
            .hypr => |h| h.keyboardLocks(),
            .kde => |k| k.keyboardLocks(),
        };
    }

    pub fn remoteUnlocked(d: *Desktop) bool {
        return switch (d.impl) {
            .hypr => |h| h.remoteUnlocked(),
            .kde => |k| k.remoteUnlocked(),
        };
    }

    pub fn queryFds(d: *const Desktop) [2]c_int {
        return switch (d.impl) {
            .hypr => |h| h.queryFds(),
            .kde => |k| k.queryFds(),
        };
    }

    pub fn inputSuspended(d: *const Desktop) bool {
        return switch (d.impl) {
            .hypr => |h| h.inputSuspended(),
            .kde => |k| k.inputSuspended(),
        };
    }

    pub fn beginUnlock(d: *Desktop, password: []const u8) Error!void {
        return switch (d.impl) {
            .hypr => |h| h.beginUnlock(password),
            .kde => |k| k.beginUnlock(password),
        };
    }

    pub fn cancelUnlock(d: *Desktop) void {
        switch (d.impl) {
            .hypr => |h| h.cancelUnlock(),
            .kde => |k| k.cancelUnlock(),
        }
    }

    pub fn isUnlocking(d: *const Desktop) bool {
        return switch (d.impl) {
            .hypr => |h| h.isUnlocking(),
            .kde => |k| k.isUnlocking(),
        };
    }

    pub fn waylandFd(d: *const Desktop) c_int {
        return switch (d.impl) {
            .hypr => |h| h.waylandFd(),
            .kde => |k| k.waylandFd(),
        };
    }

    pub fn waylandClient(d: *const Desktop) ?*wl.Client {
        return switch (d.impl) {
            .hypr => |h| h.waylandClient(),
            .kde => |k| k.waylandClient(),
        };
    }

    pub fn cursorTracker(d: *Desktop) *cursor_mod.Tracker {
        return switch (d.impl) {
            .hypr => |h| h.cursorTracker(),
            .kde => |k| k.cursorTracker(),
        };
    }

    pub fn windowSource(d: *const Desktop) ?backend_mod.WindowSource {
        return switch (d.impl) {
            .hypr => |h| h.windowSource(),
            .kde => |k| k.windowSource(),
        };
    }

    pub fn dispatch(d: *Desktop) Error!void {
        return switch (d.impl) {
            .hypr => |h| h.dispatch(),
            .kde => |k| k.dispatch(),
        };
    }

    pub fn takeFrame(d: *Desktop) ?*const wl.Frame {
        return switch (d.impl) {
            .hypr => |h| h.takeFrame(),
            .kde => |k| k.takeFrame(),
        };
    }

    pub fn frameReady(d: *const Desktop) bool {
        return switch (d.impl) {
            .hypr => |h| h.frameReady(),
            .kde => |k| k.frameReady(),
        };
    }

    pub fn requestFrame(d: *Desktop) Error!void {
        return switch (d.impl) {
            .hypr => |h| h.requestFrame(),
            .kde => |k| k.requestFrame(),
        };
    }

    pub fn captureState(d: *const Desktop) wl.capture.State {
        return switch (d.impl) {
            .hypr => |h| h.captureState(),
            .kde => |k| k.captureState(),
        };
    }

    pub fn frameSource(d: *Desktop, i: usize) FrameSource {
        std.debug.assert(i < d.outputCount());
        return .{ .d = d, .index = @intCast(i) };
    }

    pub fn resize(d: *Desktop, w: u32, h: u32, scale_percent: u32) Error!void {
        return switch (d.impl) {
            .hypr => |hb| hb.resize(w, h, scale_percent),
            .kde => |k| k.resize(w, h, scale_percent),
        };
    }

    pub fn relayout(d: *Desktop, l: *const multimon.Layout) Error!void {
        return switch (d.impl) {
            .hypr => |h| h.relayout(l),
            .kde => |k| k.relayout(l),
        };
    }

    pub fn onScancode(d: *Desktop, code: u8, flags: u8) Error!void {
        return switch (d.impl) {
            .hypr => |h| h.onScancode(code, flags),
            .kde => |k| k.onScancode(code, flags),
        };
    }

    pub fn onUnicode(d: *Desktop, unit: u16, release: bool) Error!void {
        return switch (d.impl) {
            .hypr => |h| h.onUnicode(unit, release),
            .kde => |k| k.onUnicode(unit, release),
        };
    }

    pub fn onSync(d: *Desktop, toggles: u8) Error!void {
        return switch (d.impl) {
            .hypr => |h| h.onSync(toggles),
            .kde => |k| k.onSync(toggles),
        };
    }

    pub fn onPointer(d: *Desktop, flags: u16, x: u16, y: u16, extended: bool) Error!void {
        return switch (d.impl) {
            .hypr => |h| h.onPointer(flags, x, y, extended),
            .kde => |k| k.onPointer(flags, x, y, extended),
        };
    }

    pub fn onPointerRel(d: *Desktop, flags: u16, dx: i16, dy: i16) Error!void {
        return switch (d.impl) {
            .hypr => |h| h.onPointerRel(flags, dx, dy),
            .kde => |k| k.onPointerRel(flags, dx, dy),
        };
    }

    pub fn openTouch(d: *Desktop, o: TouchOptions) Error!TouchMode {
        return switch (d.impl) {
            .hypr => |h| h.openTouch(o),
            .kde => |k| k.openTouch(o),
        };
    }

    pub fn closeTouch(d: *Desktop) void {
        switch (d.impl) {
            .hypr => |h| h.closeTouch(),
            .kde => |k| k.closeTouch(),
        }
    }

    pub fn releaseTouch(d: *Desktop) void {
        switch (d.impl) {
            .hypr => |h| h.releaseTouch(),
            .kde => |k| k.releaseTouch(),
        }
    }

    pub fn onTouch(d: *Desktop, ev: *const rdpei.TouchEvent) Error!void {
        return switch (d.impl) {
            .hypr => |h| h.onTouch(ev),
            .kde => |k| k.onTouch(ev),
        };
    }

    pub fn onPen(d: *Desktop, ev: *const rdpei.PenEvent) Error!void {
        return switch (d.impl) {
            .hypr => |h| h.onPen(ev),
            .kde => |k| k.onPen(ev),
        };
    }

    pub fn onDismissHovering(d: *Desktop, contact_id: u8) Error!void {
        return switch (d.impl) {
            .hypr => |h| h.onDismissHovering(contact_id),
            .kde => |k| k.onDismissHovering(contact_id),
        };
    }

    pub fn touchMode(d: *const Desktop) TouchMode {
        return switch (d.impl) {
            .hypr => |h| h.touchMode(),
            .kde => |k| k.touchMode(),
        };
    }

    pub fn fenceDesk(d: *Desktop) Error!void {
        return switch (d.impl) {
            .hypr => |h| h.fenceDesk(),
            .kde => |k| k.fenceDesk(),
        };
    }

    pub fn helperLost(d: *Desktop) void {
        switch (d.impl) {
            .hypr => |h| h.helperLost(),
            .kde => |k| k.helperLost(),
        }
    }

    pub fn helperFd(d: *const Desktop) c_int {
        return switch (d.impl) {
            .hypr => |h| h.helperFd(),
            .kde => |k| k.helperFd(),
        };
    }

    pub fn readHelper(d: *Desktop) Error!bool {
        return switch (d.impl) {
            .hypr => |h| h.readHelper(),
            .kde => |k| k.readHelper(),
        };
    }
};

test "desktop facade compiles and dispatches to KDE backend" {
    std.testing.refAllDecls(Desktop);
    const d = try Desktop.create(std.testing.allocator, .{ .kde = .{
        .wayland_display = "/nonexistent/wayland-test",
        .dbus_address = "unix:path=/nonexistent/dbus-test",
    } }, .{ .width = 1280, .height = 720 });
    defer d.destroy();
    try std.testing.expectEqual(@as(u32, 1280), d.width());
    try std.testing.expectEqual(@as(u32, 720), d.height());
    try std.testing.expect(d.windowSource() == null);
    try std.testing.expectError(error.EnterFailed, d.enter());
}
