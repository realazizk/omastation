const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");
const wl = @import("../../wl/wl.zig");
const rdpei = @import("../../channel/rdpei.zig");
const gpucap = @import("../../gpu/capture.zig");
const fastpath = @import("../../proto/fastpath.zig");
const keyboard = @import("../../input/keyboard.zig");
const translate = @import("../../input/translate.zig");
const cursor_mod = @import("../cursor.zig");
const multimon = @import("../multimon.zig");
const hypr = @import("../hypr.zig");
const types = @import("../types.zig");
const backend_mod = @import("../backend.zig");
const desktop = @import("../desktop.zig");
const helper_proto = @import("../helper_proto.zig");
const window_fit = @import("../window_fit.zig");
const dbus = @import("dbus.zig");
const kde_eis = @import("eis.zig");
const kde_altdrag = @import("altdrag.zig");
const pw_capture = @import("pw_capture.zig");
const outputs_mod = @import("outputs.zig");
const kde_lock = @import("lock.zig");
const kde_kbd = @import("keyboard.zig");
const kde_touch = @import("touch.zig");
const kwin_bridge = @import("kwin_bridge.zig");

const log = std.log.scoped(.kde_desktop);

pub const Error = desktop.Error;
pub const Options = desktop.Options;
pub const OutputInfo = desktop.OutputInfo;
pub const TouchMode = desktop.TouchMode;
pub const TouchOptions = desktop.TouchOptions;
pub const Tick = desktop.Tick;
pub const LingerWake = desktop.LingerWake;
pub const KeyboardLocks = desktop.KeyboardLocks;

pub const PluginStatus = enum {
    active,
    unavailable,
};

pub fn ensureKWinPlugin(bus: *dbus.Bus) PluginStatus {
    const dest = "org.kde.KWin";
    const path = "/Plugins";
    const iface = "org.kde.KWin.Plugins";
    const name = "omastation";
    if (bus.getPropertyStringListContains(dest, path, iface, "LoadedPlugins", name, 1000) catch false) {
        return .active;
    }
    if (bus.getPropertyStringListContains(dest, path, iface, "AvailablePlugins", name, 1000) catch false) {
        if (bus.callBool(dest, path, iface, "LoadPlugin", &.{.{ .string = name }}, 2000) catch false) {
            return .active;
        }
    }
    return .unavailable;
}

pub const UserScale = struct {
    percent: u32,
    client_percent: u32,
};

const held_button_codes = [_]u32{
    translate.BTN_LEFT,
    translate.BTN_RIGHT,
    translate.BTN_MIDDLE,
    translate.BTN_SIDE,
    translate.BTN_EXTRA,
};

fn buttonBit(code: u32) u8 {
    for (held_button_codes, 0..) |b, i| if (b == code) return @as(u8, 1) << @intCast(i);
    return 0;
}

pub const KdeDesktop = struct {
    gpa: std.mem.Allocator,
    cfg: backend_mod.KdeConfig,
    opts: Options,
    plan: multimon.SessionPlan,
    layout: ?multimon.Layout = null,
    client_layout: multimon.Layout,
    user_scale: [multimon.max_monitors]?UserScale = @splat(null),

    entered: bool = false,
    live: bool = false,
    desk_owns: bool = false,
    contested_until_ms: ?i64 = null,
    refence_at_ms: ?i64 = null,
    next_dpms_check_ms: i64 = 0,
    captures_stale: bool = false,
    stream_pointer_mode: wl.proto.ZkdeScreencastUnstableV1.Pointer = .metadata,
    bells: u32 = 0,

    epoll_fd: c_int = -1,
    epoll_dbus_fd: c_int = -1,
    epoll_eis_fd: c_int = -1,
    epoll_pw_fds: [multimon.max_monitors]c_int = @splat(-1),

    bus: ?dbus.Bus = null,
    bell_slot: dbus.Slot = .{},
    wl_client: ?*wl.Client = null,
    outputs_mgr: ?*outputs_mod.Manager = null,
    lock_monitor: kde_lock.LockMonitor = kde_lock.LockMonitor.init(),
    eis_client: ?kde_eis.Client = null,
    eis_keymap_serial: u32 = 0,
    eis_modifiers_serial: u32 = 0,
    bridge: ?*kwin_bridge.Bridge = null,

    restore_arena: std.heap.ArenaAllocator,
    restore_snapshot: ?outputs_mod.RestoreSnapshot = null,

    streams: [multimon.max_monitors]?*outputs_mod.VirtualStream = @splat(null),
    captures: [multimon.max_monitors]?*pw_capture.PwCapture = @splat(null),
    cursor_inside: [multimon.max_monitors]bool = @splat(false),

    gpu_shared: ?*gpucap.Shared = null,
    gpu_out: [multimon.max_monitors]gpucap.Output = undefined,

    cursor: cursor_mod.Tracker,

    alt_drag: bool = false,
    alt_drag_ctl: ?kde_altdrag.AltDrag = null,
    layout_mgr: ?kde_kbd.LayoutManager = null,
    repeat_cfg: ?kde_kbd.RepeatConfig = null,
    shortcut_filter: kde_kbd.ShortcutFilter = .{},
    key_injector: ?kde_kbd.KeyInjector = null,

    held_buttons: u8 = 0,
    touch_ctl: kde_touch.TouchController = kde_touch.TouchController.init(),
    touch_lost: bool = false,

    fit_windows: window_fit.Schedule = .{},
    fitted: window_fit.Memory = .{},
    pre_resize_floats: [window_fit.Memory.capacity]PreResizeFloat = undefined,
    pre_resize_count: usize = 0,

    unlocking: ?kde_lock.Unlock = null,
    keys_ms: ?i64 = null,
    keys_delivered: bool = false,

    helper_fd: c_int = -1,
    helper_buf: [256]u8 = undefined,
    helper_len: usize = 0,
    helper_refused: bool = false,
    desk_activity: bool = false,

    pub const helper_timeout_ms: i32 = 3000;
    pub const desk_look_ms: i64 = 60_000;
    pub const look_retry_ms: i64 = 5_000;
    pub const refence_retry_ms: i64 = 500;
    pub const dpms_keepawake_ms: i64 = 30_000;

    const PreResizeFloat = struct {
        address: u64,
        stable_id: u64,
        rect: window_fit.Rect,
    };

    pub const FrameSource = struct {
        d: *KdeDesktop,
        index: u8,

        pub fn take(s: FrameSource) ?*const wl.Frame {
            const cap = s.d.captures[s.index] orelse return null;
            return cap.takeFrame();
        }

        pub fn ready(s: FrameSource) bool {
            const cap = s.d.captures[s.index] orelse return false;
            return cap.frameReady();
        }

        pub fn request(s: FrameSource) Error!void {
            const cap = s.d.captures[s.index] orelse return;
            cap.requestFrame() catch |err| return mapPwError(err);
        }

        pub fn state(s: FrameSource) wl.capture.State {
            const cap = s.d.captures[s.index] orelse return .stopped;
            return cap.state();
        }

        pub fn info(s: FrameSource) OutputInfo {
            return s.d.outputInfo(s.index);
        }

        pub fn gpu(s: FrameSource) ?gpucap.Handle {
            if (s.d.gpu_shared == null) return null;
            const cap = s.d.captures[s.index] orelse return null;
            return s.d.gpu_out[s.index].handle(cap);
        }
    };

    const TouchHelper = struct {
        d: *KdeDesktop,

        pub fn isConnected(h: TouchHelper) bool {
            return h.d.helper_fd >= 0;
        }

        pub fn deviceCommand(h: TouchHelper, cmd: helper_proto.Command) Error!void {
            return h.d.helperDeviceCommand(cmd);
        }

        pub fn sendFrames(h: TouchHelper, data: []const u8) void {
            h.d.helperSend(data);
        }
    };

    const TouchEis = struct {
        client: ?*kde_eis.Client,

        pub fn pointerAbs(t: TouchEis, lx: f64, ly: f64) void {
            if (t.client) |ec| ec.pointerAbs(lx, ly);
        }

        pub fn button(t: TouchEis, code: u32, pressed: bool) void {
            if (t.client) |ec| ec.button(code, pressed);
        }
    };

    pub fn create(gpa: std.mem.Allocator, cfg: backend_mod.KdeConfig, opts: Options) Error!*KdeDesktop {
        const d = try gpa.create(KdeDesktop);
        errdefer gpa.destroy(d);
        const fit = hypr.fitDesktop(opts.width, opts.height, opts.scale_percent);
        var plan = desktop.singlePlan(fit, 0);
        var layout: ?multimon.Layout = null;
        if (opts.layout) |l| if (l.count > 1) {
            plan = multimon.planSession(&l, .{}) catch return error.BadLayout;
            layout = l;
        };
        d.* = .{
            .gpa = gpa,
            .cfg = cfg,
            .opts = opts,
            .plan = plan,
            .layout = layout,
            .client_layout = layout orelse desktop.singleLayout(opts.width, opts.height, opts.scale_percent),
            .restore_arena = std.heap.ArenaAllocator.init(gpa),
            .cursor = cursor_mod.Tracker.init(gpa, opts.cursor),
        };
        if (opts.gpu_capture) {
            const sh = gpucap.Shared.create(gpa) catch |e| {
                d.cursor.deinit();
                d.restore_arena.deinit();
                return e;
            };
            d.gpu_shared = sh;
            for (&d.gpu_out) |*o| o.* = gpucap.Output.init(sh);
        }
        return d;
    }

    pub fn destroy(d: *KdeDesktop) void {
        d.cancelUnlock();
        d.leave();
        if (d.gpu_shared) |sh| {
            for (&d.gpu_out) |*o| o.deinit();
            sh.destroy();
            d.gpu_shared = null;
        }
        d.fitted.clear();
        d.cursor.deinit();
        d.restore_arena.deinit();
        d.gpa.destroy(d);
    }

    pub fn width(d: *const KdeDesktop) u32 {
        return d.plan.desktop_width;
    }

    pub fn height(d: *const KdeDesktop) u32 {
        return d.plan.desktop_height;
    }

    pub fn outputCount(d: *const KdeDesktop) usize {
        return d.plan.count;
    }

    pub fn outputInfo(d: *const KdeDesktop, i: usize) OutputInfo {
        const o = &d.plan.outputs[i];
        return .{
            .index = @intCast(i),
            .name = o.name(),
            .monitor = o.monitor,
            .width = o.width,
            .height = o.height,
            .scale_k = o.scale_k,
            .origin_x = o.origin_x,
            .origin_y = o.origin_y,
        };
    }

    pub fn sessionPlan(d: *const KdeDesktop) *const multimon.SessionPlan {
        return &d.plan;
    }

    pub fn enter(d: *KdeDesktop) Error!void {
        d.fenceDesk() catch |err| {
            if (d.opts.require_fence) return err;
            log.warn("desk input is NOT fenced ({t}); continuing", .{err});
            if (err == error.FenceUnavailable) d.refence_at_ms = nowMs() + refence_retry_ms;
        };
        errdefer if (!d.entered) d.unfenceDesk();

        d.epoll_fd = c.epoll_create1(c.EPOLL_CLOEXEC);
        if (d.epoll_fd < 0) return error.EnterFailed;
        errdefer if (!d.entered) d.closeEpoll();

        const bus_res = if (d.cfg.dbus_address) |addr|
            dbus.Bus.openAddress(addr)
        else
            dbus.Bus.openUser();
        d.bus = bus_res catch |err| {
            log.warn("KDE D-Bus connection failed: {t}", .{err});
            return error.EnterFailed;
        };
        errdefer if (!d.entered) d.closeBus();
        d.syncEpollBus();

        d.bell_slot = d.bus.?.matchSignal(null, null, "org.omastation.KWinBell", "Ring", onBellSignal, d) catch .{};
        errdefer if (!d.entered) d.bell_slot.deinit();

        _ = ensureKWinPlugin(&d.bus.?);

        d.lock_monitor.subscribe(&d.bus.?) catch |err| {
            log.warn("KDE ScreenSaver signal subscription failed ({t}); polling GetActive instead", .{err});
        };
        errdefer if (!d.entered) d.lock_monitor.deinit();

        d.wl_client = wl.Client.connect(d.gpa, .{ .display = d.cfg.wayland_display }) catch |err| {
            log.warn("KDE Wayland connection failed: {t}", .{err});
            return err;
        };
        errdefer if (!d.entered) d.closeWayland();

        const mgr = outputs_mod.Manager.init(d.gpa, d.wl_client.?) catch |err| {
            log.warn("KDE output manager init failed: {t}", .{err});
            return error.EnterFailed;
        };
        d.outputs_mgr = mgr;
        errdefer if (!d.entered) d.closeOutputsMgr();

        if (mgr.screencast == null or mgr.output_management == null) {
            log.warn("KWin Wayland globals unavailable (screencast={}, output_management={})", .{
                mgr.screencast != null,
                mgr.output_management != null,
            });
            return error.EnterFailed;
        }

        d.eis_client = kde_eis.Client.connectDbus(&d.bus.?, kde_eis.cap_all, 5000) catch |err| {
            log.warn("KWin EIS connectToEIS failed: {t}", .{err});
            return error.EnterFailed;
        };
        errdefer if (!d.entered) d.closeEis();
        d.syncEpollEis();
        d.pumpEisUntilReady(500);

        if (d.runtimeDir()) |rt| {
            if (kwin_bridge.Bridge.init(d.gpa, &d.bus.?, rt)) |br| {
                d.bridge = br;
                br.capturePlacement(d.gpa) catch |err| {
                    log.warn("KWin bridge capturePlacement failed ({t})", .{err});
                };
            } else |err| {
                log.warn("KWin scripting bridge unavailable ({t}); window restore/fit and RemoteApp disabled", .{err});
            }
        } else {
            log.warn("XDG_RUNTIME_DIR unset; KWin scripting bridge disabled", .{});
        }
        errdefer if (!d.entered) d.closeBridge();

        {
            var tmp = std.heap.ArenaAllocator.init(d.gpa);
            defer tmp.deinit();
            const devs = try mgr.activeDevices(tmp.allocator());
            _ = d.restore_arena.reset(.retain_capacity);
            const snap = try outputs_mod.RestoreSnapshot.capture(d.restore_arena.allocator(), devs);
            d.restore_snapshot = snap;
            d.writeRestoreFile();
        }
        errdefer if (!d.entered) {
            if (d.opts.console_state_path) |path| outputs_mod.RestoreSnapshot.removeFile(path);
        };
        {
            const base_x: i32 = 0;
            const eff = d.effectiveLayout();
            if (eff.count > 1) {
                d.plan = multimon.planSession(&eff, .{ .base_x = base_x }) catch return error.BadLayout;
                d.layout = eff;
            } else {
                const m = eff.monitors[0];
                const fit = hypr.fitDesktop(m.width, m.height, scalePercent(m));
                d.plan = desktop.singlePlan(fit, base_x);
                d.layout = null;
            }
        }
        d.pre_resize_count = 0;
        d.updateGpuOutputNames();

        errdefer if (!d.entered) d.stopAllStreamsAndCaptures();
        d.stream_pointer_mode = d.wantedPointerMode();
        for (0..d.plan.count) |i| {
            try d.createStreamAndCapture(i, d.stream_pointer_mode);
        }

        {
            var tmp = std.heap.ArenaAllocator.init(d.gpa);
            defer tmp.deinit();
            const a = tmp.allocator();
            const devs = try mgr.activeDevices(a);
            const changes = outputs_mod.planEnterConfig(a, devs, &d.plan) catch |err| {
                log.err("planEnterConfig failed: {t}", .{err});
                return error.EnterFailed;
            };
            const res = mgr.applyConfig(changes, outputs_mod.default_timeout_ms) catch |err| {
                log.err("KWin enter applyConfig failed: {t}", .{err});
                return error.EnterFailed;
            };
            if (!res.applied) {
                log.err("KWin rejected enter output config: {s} (timeout={})", .{ res.failureReason(), res.timed_out });
                return error.EnterFailed;
            }
        }
        d.entered = true;
        mgr.remote_active = true;

        d.moveWindowsToRdpOutputs();

        d.attachAllDpms();

        d.setupKeyboardAndBinds();

        d.live = true;
        const now = nowMs();
        d.fit_windows.request(now);
        d.next_dpms_check_ms = now + dpms_keepawake_ms;
        log.info("KDE remote session entered: {d} output(s), {d}x{d}", .{ d.plan.count, d.plan.desktop_width, d.plan.desktop_height });
    }

    pub fn restartCapture(d: *KdeDesktop, i: usize) Error!void {
        if (i >= d.plan.count) return error.BadLayout;
        if (!d.entered) return;
        const stream = d.streams[i] orelse {
            try d.createStreamAndCapture(i, d.wantedPointerMode());
            return;
        };
        d.stopCaptureAt(i);
        try d.startCaptureForStream(i, stream);
    }

    pub fn adopt(d: *KdeDesktop, opts: Options) Error!void {
        if (!d.entered or d.desk_owns) return error.EnterFailed;
        d.cancelUnlock();
        d.releaseKeys();
        d.releaseButtons();
        d.closeTouch();
        d.lock_monitor.forget();
        d.cursor.onNewClient();

        const old_klid = d.opts.keyboard_layout;
        d.opts = opts;

        if (opts.keyboard_layout != 0 and opts.keyboard_layout != old_klid) {
            if (d.layout_mgr) |*lm| {
                _ = lm.applyClientLayout(if (d.bus) |*b| b else null, opts.keyboard_layout) catch |err| {
                    log.warn("KDE keyboard layout switch on adopt failed ({t})", .{err});
                };
                d.pumpEisUntilReady(150);
                d.syncKeyInjectorFromEis();
            }
        }

        const new_client_layout = if (opts.layout) |l|
            (if (l.count > 1) l else desktop.singleLayout(opts.width, opts.height, opts.scale_percent))
        else
            desktop.singleLayout(opts.width, opts.height, opts.scale_percent);

        const same_layout = layoutsEqual(&d.client_layout, &new_client_layout);
        if (!same_layout) {
            if (new_client_layout.count > 1) {
                try d.relayout(&new_client_layout);
            } else {
                try d.resize(opts.width, opts.height, opts.scale_percent);
            }
        }

        for (0..d.plan.count) |i| {
            if (d.captures[i] == null) try d.restartCapture(i);
        }

        d.fit_windows.request(nowMs());
        log.info("KDE remote session adopted: {d} output(s), {d}x{d}", .{ d.plan.count, d.plan.desktop_width, d.plan.desktop_height });
    }

    pub fn leave(d: *KdeDesktop) void {
        d.cancelUnlock();

        if (d.alt_drag_ctl) |*ad| {
            ad.leave(if (d.bus) |*b| b else null);
            ad.deinit();
            d.alt_drag_ctl = null;
        }
        d.alt_drag = false;

        if (d.layout_mgr) |*lm| {
            lm.restore(if (d.bus) |*b| b else null);
            lm.deinit();
            d.layout_mgr = null;
        }
        if (d.repeat_cfg) |*rc| {
            rc.restoreHostRepeat(if (d.bus) |*b| b else null);
            rc.deinit();
            d.repeat_cfg = null;
        }
        d.shortcut_filter.deinit(d.gpa);

        d.closeTouch();
        d.releaseKeys();
        d.releaseButtons();
        if (d.key_injector) |*ki| {
            ki.deinit();
            d.key_injector = null;
        }

        d.fit_windows.cancel();
        d.fitted.clear();
        d.pre_resize_count = 0;
        d.user_scale = @splat(null);
        d.contested_until_ms = null;
        d.refence_at_ms = null;

        if (d.entered) {
            if (d.outputs_mgr) |mgr| mgr.remote_active = false;
            var may_restore = d.desk_owns or !d.live;
            if (!may_restore) {
                if (d.bus) |*b| {
                    may_restore = kde_lock.settleAndLock(
                        b,
                        if (d.eis_client) |*ec| ec else null,
                        d.keys_ms,
                        d.keys_delivered,
                        d.opts.lock_command,
                    );
                }
            } else if (!d.live) {
                log.warn("KDE remote mode abandoned before client saw anything: physical monitors restored without lock", .{});
            }

            if (may_restore) {
                const restored = d.applyPhysicalRestore();
                if (d.bridge) |br| {
                    br.restorePlacement() catch |err| {
                        log.warn("KWin restorePlacement failed ({t})", .{err});
                    };
                }
                if (restored) {
                    if (d.opts.console_state_path) |path| outputs_mod.RestoreSnapshot.removeFile(path);
                }
                d.stopAllStreamsAndCaptures();
                d.entered = false;
            } else {
                log.err("KDE session lock never confirmed: physical monitors stay OFF; reconnect, or lock and run `omastation kde-recover-outputs`", .{});
                d.stopAllStreamsAndCaptures();
            }
        } else {
            d.stopAllStreamsAndCaptures();
        }

        d.closeBridge();
        d.closeEis();
        d.closeOutputsMgr();
        d.closeWayland();
        d.lock_monitor.deinit();
        d.bell_slot.deinit();
        d.closeBus();
        d.closeEpoll();
        d.unfenceDesk();
        d.live = false;
        d.keys_ms = null;
        d.keys_delivered = false;
    }

    pub fn eventsFd(d: *const KdeDesktop) c_int {
        return d.epoll_fd;
    }

    pub fn readEvents(d: *KdeDesktop) void {
        if (d.bus) |*b| {
            _ = b.process() catch {};
        }
        if (d.eis_client) |*ec| {
            ec.dispatch();
            d.syncKeyInjectorFromEis();
        }
        const now = nowMs();
        for (0..d.plan.count) |i| {
            const cap = d.captures[i] orelse continue;
            cap.drainEvents();
            while (cap.takeCursor()) |upd| {
                d.onCursorUpdate(i, &upd, now);
            }
        }
        if (d.captures_stale) d.refreshCursorStreams();
    }

    pub fn waylandFd(d: *const KdeDesktop) c_int {
        return if (d.wl_client) |cl| cl.fd() else -1;
    }

    pub fn waylandClient(d: *const KdeDesktop) ?*wl.Client {
        return d.wl_client;
    }

    pub fn cursorTracker(d: *KdeDesktop) *cursor_mod.Tracker {
        return &d.cursor;
    }

    pub fn windowSource(d: *const KdeDesktop) ?backend_mod.WindowSource {
        if (d.bridge) |br| return .{ .kde = br };
        return null;
    }

    pub fn dispatch(d: *KdeDesktop) Error!void {
        if (d.wl_client) |cl| _ = try cl.dispatch();
        if (d.captures_stale) d.refreshCursorStreams();
    }

    pub fn setAltDrag(d: *KdeDesktop, on: bool) void {
        if (on == d.alt_drag) return;
        d.alt_drag = on;
        if (!d.entered) return;
        const ad = &(d.alt_drag_ctl orelse return);
        const bus_ptr: ?*dbus.Bus = if (d.bus) |*b| b else null;
        if (on) {
            _ = ad.enable(bus_ptr) catch |err| {
                log.warn("KDE Alt-drag enable failed ({t})", .{err});
            };
        } else {
            ad.disable(bus_ptr);
        }
    }

    pub fn altDrag(d: *const KdeDesktop) bool {
        return d.alt_drag;
    }

    pub fn hasDeskActivity(d: *const KdeDesktop) bool {
        return d.desk_activity;
    }

    pub fn takeDeskActivity(d: *KdeDesktop) bool {
        const a = d.desk_activity;
        d.desk_activity = false;
        return a;
    }

    pub fn takeBells(d: *KdeDesktop) u32 {
        const b = d.bells;
        d.bells = 0;
        return b;
    }

    pub fn deskWantsIn(d: *KdeDesktop) void {
        if (d.contested_until_ms != null or !d.entered) return;
        log.info("key pressed at the desk: showing the lock screen there", .{});
        if (d.unlocking != null) {
            log.info("remote unlock cancelled: the desk has the console", .{});
            d.cancelUnlock();
        }
        d.releaseKeys();
        d.releaseButtons();
        d.releaseTouch();

        const locked = if (d.bus) |*b|
            kde_lock.settleAndLock(
                b,
                if (d.eis_client) |*ec| ec else null,
                d.keys_ms,
                d.keys_delivered,
                d.opts.lock_command,
            )
        else
            false;
        if (!locked) {
            if (builtin.is_test) {
                log.warn("could not confirm KDE session lock; physical monitors stay OFF", .{});
            } else {
                log.err("could not confirm KDE session lock; physical monitors stay OFF", .{});
            }
            return;
        }

        _ = d.applyPhysicalRestore();
        d.unfenceDesk();
        d.touch_ctl.touch_devs = 0;
        d.touch_ctl.pen_devs = 0;
        d.contested_until_ms = nowMs() + desk_look_ms;
    }

    pub fn tick(d: *KdeDesktop) Tick {
        const now = nowMs();
        if (d.bridge) |br| {
            br.tick(now);
        } else if (d.bus) |*b| {
            d.lock_monitor.poll(b);
        }
        d.keepAwake(now);

        if (d.outputs_mgr) |mgr| {
            if (mgr.takePhysicalHotplug()) {
                d.onPhysicalHotplug();
            }
            if (mgr.takeUserScaleChanged()) |ev| {
                d.onUserScaleEvent(ev);
            }
        }
        if (d.captures_stale) d.refreshCursorStreams();

        d.fitWindows(now);
        d.refenceIfLost(now);
        d.stepUnlock(now);

        const until = d.contested_until_ms orelse return .none;
        const locked = if (d.bus) |*b| d.lock_monitor.isLocked(b) else true;
        if (!locked) {
            log.info("signed in at the desk: the desk takes the session", .{});
            d.desk_owns = true;
            d.contested_until_ms = null;
            return .desk_took_over;
        }
        if (now >= until) {
            if (!d.darkenPhysicalOutputs()) {
                log.err("a physical monitor could not be switched off: the desk's look goes on", .{});
                d.contested_until_ms = now + look_retry_ms;
                return .none;
            }
            log.info("nobody signed in at the desk: back to remote mode", .{});
            d.fenceDesk() catch |err| {
                log.warn("desk input is NOT fenced ({t})", .{err});
                if (err == error.FenceUnavailable) d.refence_at_ms = now + refence_retry_ms;
            };
            d.contested_until_ms = null;
            if (d.touch_ctl.touchMode() == .devices) {
                d.touch_ctl.relayout(d.gpa, &d.plan, if (d.layout) |*l| l else null, if (d.bus) |*b| b else null, d.touchHelper(), d.touchEis());
            }
        }
        return .none;
    }

    pub fn handable(d: *const KdeDesktop) bool {
        return d.entered and !d.desk_owns;
    }

    pub fn canLinger(d: *const KdeDesktop) bool {
        if (!d.entered or d.desk_owns or d.contested_until_ms != null) return false;
        return switch (d.captureState()) {
            .stopped, .failed => false,
            else => true,
        };
    }

    pub fn suspendForReconnect(d: *KdeDesktop) void {
        d.cancelUnlock();
        d.lock_monitor.forget();
        d.releaseKeys();
        d.releaseButtons();
        d.releaseTouch();
        d.stopCapturesOnly();
    }

    pub fn parkForHandover(d: *KdeDesktop) void {
        d.stopCapturesOnly();
    }

    pub fn waitLingering(d: *KdeDesktop, wake_fd: c_int, until_ms: i64) LingerWake {
        const now = nowMs();
        if (now >= until_ms) return .expired;
        if (d.desk_activity) {
            d.desk_activity = false;
            return .desk;
        }
        var fds = [_]c.struct_pollfd{
            .{ .fd = wake_fd, .events = c.POLLIN, .revents = 0 },
            .{ .fd = d.helper_fd, .events = c.POLLIN, .revents = 0 },
            .{ .fd = d.eventsFd(), .events = c.POLLIN, .revents = 0 },
            .{ .fd = d.waylandFd(), .events = c.POLLIN, .revents = 0 },
        };
        if (c.poll(&fds, fds.len, @intCast(@min(until_ms - now, 1000))) < 0) return .none;
        if (fds[0].revents != 0) return .woken;
        d.refenceIfLost(nowMs());
        if (fds[1].revents != 0) _ = d.readHelper() catch d.helperLost();
        if (d.desk_activity) {
            d.desk_activity = false;
            return .desk;
        }
        if (fds[2].revents != 0) d.readEvents();
        if (fds[3].revents != 0) d.dispatch() catch return .lost;
        if (d.tick() == .desk_took_over) return .desk;
        return if (nowMs() >= until_ms) .expired else .none;
    }

    pub fn keyboardLocks(d: *const KdeDesktop) ?KeyboardLocks {
        if (d.outputs_mgr) |mgr| {
            if (mgr.keystate.known) {
                return .{
                    .on = .{ .caps = mgr.keystate.caps, .num = mgr.keystate.num, .scroll = mgr.keystate.scroll },
                    .known = .{ .caps = true, .num = true, .scroll = true },
                };
            }
        }
        if (d.key_injector) |*ki| {
            return .{ .on = ki.locks(), .known = ki.lockSupport() };
        }
        return null;
    }

    pub fn remoteUnlocked(d: *KdeDesktop) bool {
        if (!d.entered or d.desk_owns or d.contested_until_ms != null) return false;
        const b = &(d.bus orelse return false);
        return d.lock_monitor.remoteUnlocked(b);
    }

    pub fn queryFds(_: *const KdeDesktop) [2]c_int {
        return .{ -1, -1 };
    }

    fn remoteInputAllowed(d: *const KdeDesktop) bool {
        return d.contested_until_ms == null and !d.desk_owns;
    }

    pub fn inputSuspended(d: *const KdeDesktop) bool {
        return !d.remoteInputAllowed();
    }

    fn remoteKeysAllowed(d: *const KdeDesktop) bool {
        if (!d.remoteInputAllowed()) return false;
        const u = &(d.unlocking orelse return true);
        return !u.blocksRemoteKeys();
    }

    pub fn beginUnlock(d: *KdeDesktop, password: []const u8) Error!void {
        d.cancelUnlock();
        d.unlocking = try kde_lock.Unlock.init(d.gpa, password, nowMs());
    }

    pub fn cancelUnlock(d: *KdeDesktop) void {
        if (d.unlocking) |*u| {
            u.cancel();
            u.deinit();
            d.unlocking = null;
        }
    }

    pub fn isUnlocking(d: *const KdeDesktop) bool {
        const u = &(d.unlocking orelse return false);
        return u.isActive();
    }

    pub fn takeFrame(d: *KdeDesktop) ?*const wl.Frame {
        return d.frameSource(0).take();
    }

    pub fn frameReady(d: *KdeDesktop) bool {
        return d.frameSource(0).ready();
    }

    pub fn requestFrame(d: *KdeDesktop) Error!void {
        return d.frameSource(0).request();
    }

    pub fn captureState(d: *const KdeDesktop) wl.capture.State {
        const cap = d.captures[0] orelse return .stopped;
        return cap.state();
    }

    pub fn frameSource(d: *KdeDesktop, i: usize) FrameSource {
        std.debug.assert(i < d.plan.count);
        return .{ .d = d, .index = @intCast(i) };
    }

    pub fn resize(d: *KdeDesktop, w: u32, h: u32, scale_percent: u32) Error!void {
        d.client_layout = desktop.singleLayout(w, h, scale_percent);
        const eff = d.effectiveLayout();
        return d.relayoutTo(&eff);
    }

    pub fn relayout(d: *KdeDesktop, l: *const multimon.Layout) Error!void {
        if (l.count == 0 or l.count > multimon.max_monitors) return error.BadLayout;
        d.client_layout = l.*;
        const eff = d.effectiveLayout();
        return d.relayoutTo(&eff);
    }

    fn relayoutTo(d: *KdeDesktop, l: *const multimon.Layout) Error!void {
        if (l.count == 0 or l.count > multimon.max_monitors) return error.BadLayout;
        const mgr = d.outputs_mgr orelse return error.EnterFailed;

        d.snapshotPreResizeFloats();

        const base_x: i32 = 0;

        const next_plan: multimon.SessionPlan = if (l.count > 1)
            multimon.planSession(l, .{ .base_x = base_x }) catch return error.BadLayout
        else blk: {
            const m = l.monitors[0];
            const fit = hypr.fitDesktop(m.width, m.height, scalePercent(m));
            break :blk desktop.singlePlan(fit, base_x);
        };

        const old_count = d.plan.count;
        const new_count = next_plan.count;
        const kept = @min(old_count, new_count);
        const ptr_mode = d.wantedPointerMode();

        for (0..kept) |i| {
            const cur = d.plan.outputs[i];
            const nxt = next_plan.outputs[i];
            if (d.streams[i] == null or d.stream_pointer_mode != ptr_mode) {
                d.stopOutputAt(i);
                d.plan.outputs[i] = nxt;
                try d.createStreamAndCapture(i, ptr_mode);
            } else if (cur.width != nxt.width or cur.height != nxt.height) {
                if (d.captures[i]) |cap| {
                    cap.resize(nxt.width, nxt.height) catch |err| {
                        log.warn("{s}: in-place PipeWire resize failed ({t}); recreating stream", .{ nxt.name(), err });
                        d.stopOutputAt(i);
                        d.plan.outputs[i] = nxt;
                        try d.createStreamAndCapture(i, ptr_mode);
                    };
                } else {
                    d.plan.outputs[i] = nxt;
                    try d.startCaptureForStream(i, d.streams[i].?);
                }
            }
        }

        if (new_count > old_count) {
            const saved_plan = d.plan;
            d.plan = next_plan;
            errdefer {
                for (old_count..new_count) |j| d.stopOutputAt(j);
                d.plan = saved_plan;
            }
            for (old_count..new_count) |i| {
                try d.createStreamAndCapture(i, ptr_mode);
            }
        } else {
            d.plan = next_plan;
        }
        d.stream_pointer_mode = ptr_mode;
        d.layout = if (l.count > 1) l.* else null;

        {
            var commit_arena = std.heap.ArenaAllocator.init(d.gpa);
            defer commit_arena.deinit();
            const ca = commit_arena.allocator();
            const devs = try mgr.activeDevices(ca);
            const changes = outputs_mod.planRelayoutConfig(ca, devs, &d.plan) catch |err| {
                log.err("planRelayoutConfig failed: {t}", .{err});
                return error.EnterFailed;
            };
            const res = mgr.applyConfig(changes, outputs_mod.default_timeout_ms) catch |err| {
                log.err("KWin relayout applyConfig failed: {t}", .{err});
                return error.EnterFailed;
            };
            if (!res.applied) {
                log.err("KWin rejected relayout output config: {s} (timeout={})", .{ res.failureReason(), res.timed_out });
                return error.EnterFailed;
            }
        }

        if (new_count < old_count) {
            for (new_count..old_count) |i| {
                d.stopOutputAt(i);
            }
        }

        d.updateGpuOutputNames();
        d.attachAllDpms();

        if (d.touch_ctl.touchMode() != .off) {
            d.touch_ctl.relayout(
                d.gpa,
                &d.plan,
                if (d.layout) |*ly| ly else null,
                if (d.bus) |*b| b else null,
                d.touchHelper(),
                d.touchEis(),
            );
        }

        d.fit_windows.request(nowMs());
        log.info("KDE relayout complete: {d} output(s), {d}x{d}", .{ d.plan.count, d.plan.desktop_width, d.plan.desktop_height });
    }

    pub fn onScancode(d: *KdeDesktop, code: u8, flags: u8) Error!void {
        const is_release = flags & fastpath.kbd_release != 0;
        if (!is_release and !d.remoteKeysAllowed()) return;
        const ec = &(d.eis_client orelse return);
        const ki = &(d.key_injector orelse return);
        const sent = ki.onScancode(ec, code, flags, &d.shortcut_filter);
        if (sent and !is_release) d.noteKey();
    }

    pub fn onUnicode(d: *KdeDesktop, unit: u16, release: bool) Error!void {
        if (!release and !d.remoteKeysAllowed()) return;
        const ec = &(d.eis_client orelse return);
        const ki = &(d.key_injector orelse return);
        if (ki.onUnicode(ec, unit, release)) d.noteKey();
    }

    pub fn onSync(d: *KdeDesktop, toggles: u8) Error!void {
        if (!d.remoteKeysAllowed()) return;
        const ec = &(d.eis_client orelse return);
        const ki = &(d.key_injector orelse return);
        const cur: ?keyboard.Locks = if (d.outputs_mgr) |mgr|
            (if (mgr.keystate.known) .{ .caps = mgr.keystate.caps, .num = mgr.keystate.num, .scroll = mgr.keystate.scroll } else null)
        else
            null;
        ki.onSync(ec, toggles, cur);
    }

    pub fn onPointer(d: *KdeDesktop, flags: u16, x: u16, y: u16, extended: bool) Error!void {
        if (!d.remoteInputAllowed()) return;
        const ec = &(d.eis_client orelse return);
        var buf: [2]translate.PointerEvent = undefined;
        for (translate.pointerEvents(flags, x, y, extended, &buf)) |ev| {
            switch (ev) {
                .motion => |m| d.sendPointerAbs(ec, m.x, m.y),
                .motion_rel => |m| {
                    ec.pointerRel(@floatFromInt(m.dx), @floatFromInt(m.dy));
                    d.cursor.onClientRelative();
                },
                .button => |b| d.sendPointerButton(ec, b.button, b.pressed),
                .axis => |a| {
                    if (a.vertical) ec.scrollDiscrete(0, a.value120) else ec.scrollDiscrete(a.value120, 0);
                },
            }
        }
    }

    pub fn onPointerRel(d: *KdeDesktop, flags: u16, dx: i16, dy: i16) Error!void {
        if (!d.remoteInputAllowed()) return;
        const ec = &(d.eis_client orelse return);
        var buf: [2]translate.PointerEvent = undefined;
        for (translate.relPointerEvents(flags, dx, dy, &buf)) |ev| {
            switch (ev) {
                .motion_rel => |m| {
                    ec.pointerRel(@floatFromInt(m.dx), @floatFromInt(m.dy));
                    d.cursor.onClientRelative();
                },
                .button => |b| d.sendPointerButton(ec, b.button, b.pressed),
                .motion => |m| d.sendPointerAbs(ec, m.x, m.y),
                .axis => |a| {
                    if (a.vertical) ec.scrollDiscrete(0, a.value120) else ec.scrollDiscrete(a.value120, 0);
                },
            }
        }
    }

    pub fn openTouch(d: *KdeDesktop, o: TouchOptions) Error!TouchMode {
        const mode = d.touch_ctl.open(
            d.gpa,
            &d.plan,
            if (d.layout) |*l| l else null,
            o.pen,
            if (d.bus) |*b| b else null,
            d.touchHelper(),
            d.touchEis(),
        ) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.BadLayout => error.BadLayout,
            error.NoSpaceLeft => error.NoSpaceLeft,
        };
        d.touch_lost = false;
        return mode;
    }

    pub fn closeTouch(d: *KdeDesktop) void {
        d.touch_ctl.close(d.gpa, &d.plan, d.touchHelper(), d.touchEis());
        d.touch_lost = false;
    }

    pub fn releaseTouch(d: *KdeDesktop) void {
        d.touch_ctl.releaseAll(d.gpa, &d.plan, d.touchHelper(), d.touchEis());
    }

    pub fn onTouch(d: *KdeDesktop, ev: *const rdpei.TouchEvent) Error!void {
        if (!d.remoteInputAllowed()) return;
        d.touch_ctl.onTouch(d.gpa, &d.plan, ev, d.touchHelper(), d.touchEis()) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.BadLayout => error.BadLayout,
            error.NoSpaceLeft => error.NoSpaceLeft,
        };
    }

    pub fn onPen(d: *KdeDesktop, ev: *const rdpei.PenEvent) Error!void {
        if (!d.remoteInputAllowed()) return;
        d.touch_ctl.onPen(d.gpa, &d.plan, ev, d.touchHelper(), d.touchEis()) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.BadLayout => error.BadLayout,
            error.NoSpaceLeft => error.NoSpaceLeft,
        };
    }

    pub fn onDismissHovering(d: *KdeDesktop, contact_id: u8) Error!void {
        d.touch_ctl.onDismissHovering(contact_id);
    }

    pub fn touchMode(d: *const KdeDesktop) TouchMode {
        return d.touch_ctl.touchMode();
    }

    pub fn fenceDesk(d: *KdeDesktop) Error!void {
        const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0);
        if (fd < 0) return error.FenceUnavailable;
        errdefer _ = c.close(fd);
        var addr: c.struct_sockaddr_un = std.mem.zeroes(c.struct_sockaddr_un);
        addr.sun_family = c.AF_UNIX;
        const path = d.opts.helper_socket;
        if (path.len >= addr.sun_path.len) return error.FenceUnavailable;
        @memcpy(addr.sun_path[0..path.len], path);
        const tv: c.struct_timeval = .{
            .tv_sec = @divTrunc(helper_timeout_ms, 1000),
            .tv_usec = @mod(helper_timeout_ms, 1000) * 1000,
        };
        if (c.setsockopt(fd, c.SOL_SOCKET, c.SO_SNDTIMEO, &tv, @sizeOf(c.struct_timeval)) != 0) return error.FenceUnavailable;
        if (c.connect(fd, .{ .__sockaddr__ = @ptrCast(&addr) }, @sizeOf(c.struct_sockaddr_un)) != 0) return error.FenceUnavailable;
        d.helper_fd = fd;
        errdefer d.helper_fd = -1;
        try d.helperCommand("fence\n");
        log.info("desk input fenced", .{});
    }

    fn unfenceDesk(d: *KdeDesktop) void {
        if (d.helper_fd < 0) return;
        d.helperCommand("unfence\n") catch {};
        _ = c.close(d.helper_fd);
        d.helper_fd = -1;
        d.helper_len = 0;
        log.info("desk input released", .{});
    }

    fn helperCommand(d: *KdeDesktop, cmd: []const u8) Error!void {
        if (d.helper_fd < 0) return error.FenceUnavailable;
        if (c.send(d.helper_fd, cmd.ptr, cmd.len, c.MSG_NOSIGNAL) != @as(isize, @intCast(cmd.len))) return error.FenceUnavailable;
        d.helper_refused = false;
        var waited: i32 = 0;
        while (waited < helper_timeout_ms) : (waited += 50) {
            var pfd: c.struct_pollfd = .{ .fd = d.helper_fd, .events = c.POLLIN, .revents = 0 };
            if (c.poll(&pfd, 1, 50) <= 0) continue;
            if (try d.readHelper()) return;
            if (d.helper_refused) return error.HelperRefused;
        }
        return error.FenceUnavailable;
    }

    fn helperDeviceCommand(d: *KdeDesktop, cmd: helper_proto.Command) Error!void {
        if (d.helper_fd < 0) return error.FenceUnavailable;
        var buf: [helper_proto.max_line + 1]u8 = undefined;
        const line = helper_proto.format(&buf, cmd) catch return error.BadLayout;
        d.helperCommand(line) catch |err| {
            if (err == error.FenceUnavailable) d.helperLost();
            return err;
        };
    }

    fn helperSend(d: *KdeDesktop, data: []const u8) void {
        if (d.helper_fd < 0 or data.len == 0) return;
        var off: usize = 0;
        var waited: i32 = 0;
        while (off < data.len) {
            const n = c.send(d.helper_fd, data[off..].ptr, data.len - off, c.MSG_NOSIGNAL | c.MSG_DONTWAIT);
            if (n > 0) {
                off += @intCast(n);
                continue;
            }
            if (n < 0 and c.__errno_location().* == c.EAGAIN and waited < 100) {
                var pfd: c.struct_pollfd = .{ .fd = d.helper_fd, .events = c.POLLOUT, .revents = 0 };
                _ = c.poll(&pfd, 1, 10);
                waited += 10;
                continue;
            }
            log.warn("touch frames to the helper failed ({d} of {d} bytes sent)", .{ off, data.len });
            return;
        }
    }

    pub fn helperLost(d: *KdeDesktop) void {
        if (d.helper_fd < 0) return;
        _ = c.close(d.helper_fd);
        d.helper_fd = -1;
        d.helper_len = 0;
        log.warn("desk helper connection lost: desk input is no longer fenced", .{});
        if (d.touch_ctl.touchMode() == .devices) {
            d.touch_ctl.onHelperLost(&d.plan);
            d.touch_lost = true;
        }
        if (d.entered and !d.desk_owns and d.contested_until_ms == null) {
            d.refence_at_ms = nowMs() + refence_retry_ms;
        }
    }

    pub fn helperFd(d: *const KdeDesktop) c_int {
        return d.helper_fd;
    }

    pub fn readHelper(d: *KdeDesktop) Error!bool {
        if (d.helper_fd < 0) return false;
        const n = c.recv(d.helper_fd, d.helper_buf[d.helper_len..].ptr, d.helper_buf.len - d.helper_len, c.MSG_DONTWAIT);
        if (n == 0) return error.FenceUnavailable;
        if (n < 0) return false;
        d.helper_len += @intCast(n);
        var got_ok = false;
        while (std.mem.indexOfScalar(u8, d.helper_buf[0..d.helper_len], '\n')) |nl| {
            const line = d.helper_buf[0..nl];
            switch (helper_proto.parseReply(line)) {
                .ok => got_ok = true,
                .activity => d.desk_activity = true,
                .err => {
                    log.warn("helper: {s}", .{line});
                    d.helper_refused = true;
                },
                else => {},
            }
            std.mem.copyForwards(u8, d.helper_buf[0 .. d.helper_len - nl - 1], d.helper_buf[nl + 1 .. d.helper_len]);
            d.helper_len -= nl + 1;
        }
        if (d.helper_len == d.helper_buf.len) d.helper_len = 0;
        return got_ok;
    }

    fn touchHelper(d: *KdeDesktop) TouchHelper {
        return .{ .d = d };
    }

    fn touchEis(d: *KdeDesktop) TouchEis {
        return .{ .client = if (d.eis_client) |*ec| ec else null };
    }

    fn runtimeDir(d: *const KdeDesktop) ?[]const u8 {
        if (d.cfg.runtime_dir) |rt| {
            if (rt.len > 0) return rt;
        }
        if (c.getenv("XDG_RUNTIME_DIR")) |rt| {
            const s = std.mem.span(rt);
            if (s.len > 0) return s;
        }
        return null;
    }

    fn wantedPointerMode(d: *const KdeDesktop) wl.proto.ZkdeScreencastUnstableV1.Pointer {
        return if (d.cursor.mode == .paint or d.cursor.fallback) .embedded else .metadata;
    }

    fn checkCursorStreamMode(d: *KdeDesktop) void {
        if (d.wantedPointerMode() != d.stream_pointer_mode) {
            d.captures_stale = true;
        }
    }

    fn refreshCursorStreams(d: *KdeDesktop) void {
        d.captures_stale = false;
        if (!d.entered) return;
        const want = d.wantedPointerMode();
        if (want == d.stream_pointer_mode) return;
        log.info("recreating KWin virtual streams for pointer mode {t}", .{want});
        for (0..d.plan.count) |i| {
            d.stopOutputAt(i);
            d.createStreamAndCapture(i, want) catch |err| {
                log.warn("failed to recreate virtual output {d}: {t}", .{ i, err });
            };
        }
        d.stream_pointer_mode = want;
        if (d.outputs_mgr) |mgr| {
            var tmp = std.heap.ArenaAllocator.init(d.gpa);
            defer tmp.deinit();
            const devs = mgr.activeDevices(tmp.allocator()) catch return;
            const changes = outputs_mod.planRelayoutConfig(tmp.allocator(), devs, &d.plan) catch return;
            _ = mgr.applyConfig(changes, outputs_mod.default_timeout_ms) catch {};
        }
    }

    fn onCursorUpdate(d: *KdeDesktop, i: usize, upd: *const pw_capture.CursorUpdate, now: i64) void {
        const o = d.plan.outputs[i];
        const inside = if (upd.has_position)
            upd.pos_x >= 0 and upd.pos_y >= 0 and upd.pos_x < @as(i32, @intCast(o.width)) and upd.pos_y < @as(i32, @intCast(o.height))
        else
            (d.plan.count <= 1 or d.cursor_inside[i]);
        d.cursor_inside[i] = inside;

        var other_inside = false;
        for (0..d.plan.count) |j| {
            if (j != i and d.cursor_inside[j]) {
                other_inside = true;
                break;
            }
        }

        if (upd.shape_changed) {
            if (!upd.visible and !inside and other_inside) {} else {
                const painting_changed = pw_capture.applyCursorShape(&d.cursor, upd, now) catch false;
                if (painting_changed) d.checkCursorStreamMode();
            }
        }

        if (upd.has_position and inside) {
            const cx: i32 = @as(i32, @intCast(o.origin_x)) + upd.pos_x;
            const cy: i32 = @as(i32, @intCast(o.origin_y)) + upd.pos_y;
            const s = scaleOfK(o.scale_k);
            const tol: i32 = @as(i32, @intFromFloat(@ceil(s))) + 1;
            d.cursor.onPosition(cx, cy, tol, now);
        }
    }

    fn onBellSignal(_: ?*c.sd_bus_message, userdata: ?*anyopaque, _: ?*c.sd_bus_error) callconv(.c) c_int {
        const d: *KdeDesktop = @ptrCast(@alignCast(userdata orelse return 0));
        d.bells +|= 1;
        return 1;
    }

    fn epollAdd(d: *KdeDesktop, fd: c_int) void {
        if (d.epoll_fd < 0 or fd < 0) return;
        var ev: c.struct_epoll_event = .{
            .events = c.EPOLLIN,
            .data = .{ .fd = fd },
        };
        _ = c.epoll_ctl(d.epoll_fd, c.EPOLL_CTL_ADD, fd, &ev);
    }

    fn epollDel(d: *KdeDesktop, fd: c_int) void {
        if (d.epoll_fd < 0 or fd < 0) return;
        _ = c.epoll_ctl(d.epoll_fd, c.EPOLL_CTL_DEL, fd, null);
    }

    fn syncEpollBus(d: *KdeDesktop) void {
        const new_fd = if (d.bus) |*b| b.fd() else -1;
        if (new_fd == d.epoll_dbus_fd) return;
        if (d.epoll_dbus_fd >= 0) d.epollDel(d.epoll_dbus_fd);
        d.epoll_dbus_fd = new_fd;
        if (new_fd >= 0) d.epollAdd(new_fd);
    }

    fn syncEpollEis(d: *KdeDesktop) void {
        const new_fd = if (d.eis_client) |*ec| ec.fd() else -1;
        if (new_fd == d.epoll_eis_fd) return;
        if (d.epoll_eis_fd >= 0) d.epollDel(d.epoll_eis_fd);
        d.epoll_eis_fd = new_fd;
        if (new_fd >= 0) d.epollAdd(new_fd);
    }

    fn syncEpollPw(d: *KdeDesktop, i: usize) void {
        const new_fd = if (d.captures[i]) |cap| cap.fd() else -1;
        if (new_fd == d.epoll_pw_fds[i]) return;
        if (d.epoll_pw_fds[i] >= 0) d.epollDel(d.epoll_pw_fds[i]);
        d.epoll_pw_fds[i] = new_fd;
        if (new_fd >= 0) d.epollAdd(new_fd);
    }

    fn closeEpoll(d: *KdeDesktop) void {
        if (d.epoll_fd >= 0) {
            _ = c.close(d.epoll_fd);
            d.epoll_fd = -1;
        }
        d.epoll_dbus_fd = -1;
        d.epoll_eis_fd = -1;
        d.epoll_pw_fds = @splat(-1);
    }

    fn closeBus(d: *KdeDesktop) void {
        if (d.epoll_dbus_fd >= 0) {
            d.epollDel(d.epoll_dbus_fd);
            d.epoll_dbus_fd = -1;
        }
        if (d.bus) |*b| {
            b.deinit();
            d.bus = null;
        }
    }

    fn closeEis(d: *KdeDesktop) void {
        if (d.epoll_eis_fd >= 0) {
            d.epollDel(d.epoll_eis_fd);
            d.epoll_eis_fd = -1;
        }
        if (d.eis_client) |*ec| {
            ec.deinit();
            if (d.bus) |*b| ec.disconnectDbus(b);
            d.eis_client = null;
        }
        d.eis_keymap_serial = 0;
        d.eis_modifiers_serial = 0;
    }

    fn closeBridge(d: *KdeDesktop) void {
        if (d.bridge) |br| {
            br.deinit();
            d.bridge = null;
        }
    }

    fn closeOutputsMgr(d: *KdeDesktop) void {
        if (d.outputs_mgr) |mgr| {
            mgr.deinit();
            d.outputs_mgr = null;
        }
    }

    fn closeWayland(d: *KdeDesktop) void {
        if (d.wl_client) |cl| {
            cl.deinit();
            d.wl_client = null;
        }
    }

    fn stopCaptureAt(d: *KdeDesktop, i: usize) void {
        if (d.epoll_pw_fds[i] >= 0) {
            d.epollDel(d.epoll_pw_fds[i]);
            d.epoll_pw_fds[i] = -1;
        }
        if (d.captures[i]) |cap| {
            cap.destroy();
            d.captures[i] = null;
        }
        d.cursor_inside[i] = false;
    }

    fn stopOutputAt(d: *KdeDesktop, i: usize) void {
        d.stopCaptureAt(i);
        if (d.streams[i]) |st| {
            if (d.outputs_mgr) |mgr| mgr.closeVirtualOutput(st);
            d.streams[i] = null;
        }
    }

    fn stopCapturesOnly(d: *KdeDesktop) void {
        for (0..multimon.max_monitors) |i| d.stopCaptureAt(i);
    }

    fn stopAllStreamsAndCaptures(d: *KdeDesktop) void {
        for (0..multimon.max_monitors) |i| d.stopOutputAt(i);
    }

    fn createStreamAndCapture(d: *KdeDesktop, i: usize, ptr_mode: wl.proto.ZkdeScreencastUnstableV1.Pointer) Error!void {
        const mgr = d.outputs_mgr orelse return error.EnterFailed;
        const o = &d.plan.outputs[i];
        const sc = scaleOfK(o.scale_k);
        const logical_w: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(o.width)) / sc))));
        const logical_h: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(o.height)) / sc))));
        const stream = mgr.createVirtualOutput(o.name(), logical_w, logical_h, sc, ptr_mode) catch |err| {
            log.err("createVirtualOutput({s}) failed: {t}", .{ o.name(), err });
            return error.EnterFailed;
        };
        d.streams[i] = stream;
        errdefer d.stopOutputAt(i);

        const dev = mgr.waitForOutputDevice(stream.outputName(), outputs_mod.default_timeout_ms) catch |err| {
            log.err("waitForOutputDevice({s}) failed: {t}", .{ stream.outputName(), err });
            return error.OutputMissing;
        };
        if (dev == null) {
            log.err("KWin virtual output {s} did not appear in kde_output_device_v2", .{stream.outputName()});
            return error.OutputMissing;
        }

        try d.startCaptureForStream(i, stream);
    }

    fn startCaptureForStream(d: *KdeDesktop, i: usize, stream: *const outputs_mod.VirtualStream) Error!void {
        const o = &d.plan.outputs[i];
        var label_buf: [64]u8 = undefined;
        const label = std.fmt.bufPrintSentinel(&label_buf, "omastation-{s}", .{o.name()}, 0) catch "omastation-screen";
        const cap = pw_capture.PwCapture.create(d.gpa, stream.node_id orelse 0, .{
            .gpu_capture = d.gpu_shared != null,
            .name = label,
            .initial_width = o.width,
            .initial_height = o.height,
            .target_serial = stream.object_serial,
            .max_fps = pw_capture.maxFpsForInterval(d.opts.frame_interval_ms),
        }) catch |err| {
            log.err("PipeWire capture create for {s} failed: {t}", .{ o.name(), err });
            return error.EnterFailed;
        };
        d.captures[i] = cap;
        d.syncEpollPw(i);
    }

    fn pumpEisUntilReady(d: *KdeDesktop, max_ms: i32) void {
        const ec = &(d.eis_client orelse return);
        const start = nowMs();
        while (true) {
            ec.dispatch();
            if (ec.hasKeyboard() and ec.hasPointerAbs()) break;
            if (ec.disconnected) break;
            const elapsed = nowMs() - start;
            if (elapsed >= max_ms) break;
            const efd = ec.fd();
            if (efd < 0) break;
            var pfd = c.struct_pollfd{ .fd = efd, .events = c.POLLIN, .revents = 0 };
            _ = c.poll(&pfd, 1, @intCast(@min(max_ms - elapsed, 25)));
        }
    }

    fn syncKeyInjectorFromEis(d: *KdeDesktop) void {
        const ec = &(d.eis_client orelse return);
        const ki = &(d.key_injector orelse return);
        if (ec.keymap_serial != d.eis_keymap_serial) {
            ki.syncKeymap(d.gpa, ec);
            d.eis_keymap_serial = ec.keymap_serial;
        }
        if (ec.modifiers_serial != d.eis_modifiers_serial) {
            ki.syncModifiersFromEis(ec.modifiers);
            d.eis_modifiers_serial = ec.modifiers_serial;
        }
    }

    fn setupKeyboardAndBinds(d: *KdeDesktop) void {
        const bus_ptr: ?*dbus.Bus = if (d.bus) |*b| b else null;

        if (kde_kbd.defaultKcminputrcPath(d.gpa)) |kcminput| {
            defer d.gpa.free(kcminput);
            const backup_alloc = if (d.opts.repeat_state_path == null)
                kde_kbd.defaultRepeatBackupPath(d.gpa) catch null
            else
                null;
            defer if (backup_alloc) |p| d.gpa.free(p);
            const backup: ?[]const u8 = if (d.opts.repeat_state_path) |p| p else backup_alloc;
            if (backup) |bp| {
                if (kde_kbd.RepeatConfig.init(d.gpa, kcminput, bp)) |rc| {
                    d.repeat_cfg = rc;
                    _ = d.repeat_cfg.?.suppressHostRepeat(bus_ptr) catch |err| {
                        log.warn("KDE host repeat suppression failed ({t})", .{err});
                    };
                } else |_| {}
            }
        } else |_| {}

        if (kde_kbd.defaultKxkbrcPath(d.gpa)) |kxkb| {
            defer d.gpa.free(kxkb);
            const backup_alloc = if (d.opts.kbd_state_path == null)
                kde_kbd.defaultKbdBackupPath(d.gpa) catch null
            else
                null;
            defer if (backup_alloc) |p| d.gpa.free(p);
            const backup: ?[]const u8 = if (d.opts.kbd_state_path) |p| p else backup_alloc;
            if (backup) |bp| {
                if (kde_kbd.LayoutManager.init(d.gpa, kxkb, bp)) |lm| {
                    d.layout_mgr = lm;
                    _ = d.layout_mgr.?.applyClientLayout(bus_ptr, d.opts.keyboard_layout) catch |err| {
                        log.warn("KDE client keyboard layout switch failed ({t})", .{err});
                    };
                    if (d.opts.keyboard_layout != 0) d.pumpEisUntilReady(150);
                } else |_| {}
            }
        } else |_| {}

        d.shortcut_filter = kde_kbd.ShortcutFilter.loadDefault(d.gpa) catch .{};

        if (d.eis_client) |*ec| {
            if (kde_kbd.KeyInjector.initFromEisOrNames(d.gpa, ec, .{})) |inj| {
                d.key_injector = inj;
                d.key_injector.?.state.keymap = &d.key_injector.?.keymap;
                d.eis_keymap_serial = ec.keymap_serial;
                if (ec.modifiers_serial > 0) {
                    d.key_injector.?.syncModifiersFromEis(ec.modifiers);
                    d.eis_modifiers_serial = ec.modifiers_serial;
                }
                if (d.repeat_cfg) |*rc| {
                    if (rc.numlockByDefault()) {
                        if (d.outputs_mgr) |mgr| {
                            if (mgr.keystate.known and !mgr.keystate.num) {
                                const cur: keyboard.Locks = .{
                                    .caps = mgr.keystate.caps,
                                    .num = mgr.keystate.num,
                                    .scroll = mgr.keystate.scroll,
                                };
                                d.key_injector.?.syncLocks(ec, .{ .caps = cur.caps, .num = true, .scroll = cur.scroll }, cur);
                            }
                        }
                    }
                }
            } else |err| {
                log.warn("KDE KeyInjector init failed ({t})", .{err});
            }
        }

        if (kde_altdrag.defaultKwinrcPath(d.gpa)) |kwinrc| {
            defer d.gpa.free(kwinrc);
            const backup_alloc = if (d.opts.binds_state_path == null)
                kde_altdrag.defaultBackupPath(d.gpa) catch null
            else
                null;
            defer if (backup_alloc) |p| d.gpa.free(p);
            const backup: ?[]const u8 = if (d.opts.binds_state_path) |p| p else backup_alloc;
            if (backup) |bp| {
                if (kde_altdrag.AltDrag.init(d.gpa, kwinrc, bp)) |ad| {
                    d.alt_drag_ctl = ad;
                    if (d.alt_drag) {
                        _ = d.alt_drag_ctl.?.enable(bus_ptr) catch |err| {
                            log.warn("KDE Alt-drag enable failed ({t})", .{err});
                        };
                    }
                } else |_| {}
            }
        } else |_| {}
    }

    fn moveWindowsToRdpOutputs(d: *KdeDesktop) void {
        const br = d.bridge orelse return;
        const mgr = d.outputs_mgr orelse return;
        var tmp = std.heap.ArenaAllocator.init(d.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        var phys: std.ArrayList(types.MonitorState) = .empty;
        if (d.restore_snapshot) |snap| {
            for (snap.outputs, 0..) |so, idx| {
                if (!so.enabled) continue;
                phys.append(a, .{
                    .name = so.name,
                    .width = @intCast(@max(0, so.width)),
                    .height = @intCast(@max(0, so.height)),
                    .refresh = if (so.refresh_mhz > 0) @as(f64, @floatFromInt(so.refresh_mhz)) / 1000.0 else 60.0,
                    .x = so.x,
                    .y = so.y,
                    .scale = so.scale,
                    .transform = @intCast(std.math.clamp(so.transform, 0, 7)),
                    .disabled = false,
                    .workspace = "",
                    .id = @intCast(idx + 1),
                }) catch return;
            }
        } else {
            const devs = mgr.activeDevices(a) catch return;
            for (devs, 0..) |dev, idx| {
                if (outputs_mod.isPhysicalOutput(dev.name())) {
                    phys.append(a, dev.toMonitorState(@intCast(idx + 1))) catch return;
                }
            }
        }
        br.moveWindowsToRdp(&d.plan, phys.items) catch |err| {
            log.warn("KWin moveWindowsToRdp failed ({t})", .{err});
        };
    }

    fn attachAllDpms(d: *KdeDesktop) void {
        const mgr = d.outputs_mgr orelse return;
        const cl = d.wl_client orelse return;
        for (cl.outputs()) |wl_out| {
            if (!wl_out.removed) _ = mgr.attachDpmsForOutput(wl_out) catch {};
        }
    }

    fn keepAwake(d: *KdeDesktop, now: i64) void {
        if (!d.entered or now < d.next_dpms_check_ms) return;
        d.next_dpms_check_ms = now + dpms_keepawake_ms;
        const mgr = d.outputs_mgr orelse return;
        mgr.keepAwake() catch |err| {
            log.debug("KDE DPMS keepAwake failed ({t})", .{err});
        };
    }

    fn onPhysicalHotplug(d: *KdeDesktop) void {
        if (!d.entered or d.desk_owns or d.contested_until_ms != null) return;
        const mgr = d.outputs_mgr orelse return;
        var tmp = std.heap.ArenaAllocator.init(d.gpa);
        defer tmp.deinit();
        const devs = mgr.activeDevices(tmp.allocator()) catch {
            d.deskWantsIn();
            return;
        };

        var next_arena = std.heap.ArenaAllocator.init(d.gpa);
        if (outputs_mod.RestoreSnapshot.captureMerged(next_arena.allocator(), d.restore_snapshot, devs)) |merged| {
            d.restore_arena.deinit();
            d.restore_arena = next_arena;
            d.restore_snapshot = merged;
            d.writeRestoreFile();
        } else |_| {
            next_arena.deinit();
        }

        if (!d.darkenPhysicalOutputs()) {
            log.err("physical output lit during KDE remote session could not be switched off: giving the desk a locked look", .{});
            d.deskWantsIn();
        } else {
            log.info("physical output plugged/re-enabled during KDE remote session: darkened until disconnect", .{});
        }
    }

    fn darkenPhysicalOutputs(d: *KdeDesktop) bool {
        const mgr = d.outputs_mgr orelse return false;
        var tmp = std.heap.ArenaAllocator.init(d.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        const devs = mgr.activeDevices(a) catch return false;
        const changes = blk: {
            if (d.plan.count > 0) {
                if (outputs_mod.planRelayoutConfig(a, devs, &d.plan)) |ch| {
                    break :blk ch;
                } else |_| {}
            }
            break :blk outputs_mod.planDarkenPhysical(a, devs) catch return false;
        };
        if (changes.len == 0) return true;
        const res = mgr.applyConfig(changes, outputs_mod.default_timeout_ms) catch return false;
        return res.applied;
    }

    fn applyPhysicalRestore(d: *KdeDesktop) bool {
        const mgr = d.outputs_mgr orelse return false;
        const snap = d.restore_snapshot orelse return true;
        var tmp = std.heap.ArenaAllocator.init(d.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        const devs = mgr.activeDevices(a) catch return false;
        const changes = outputs_mod.planRestoreConfig(a, devs, snap) catch return false;
        if (changes.len == 0) return true;
        const res = mgr.applyConfig(changes, outputs_mod.default_timeout_ms) catch |err| {
            log.err("KWin restore applyConfig failed: {t}", .{err});
            return false;
        };
        if (!res.applied) {
            log.err("KWin rejected physical restore config: {s} (timeout={})", .{ res.failureReason(), res.timed_out });
            return false;
        }
        return true;
    }

    fn writeRestoreFile(d: *const KdeDesktop) void {
        const path = d.opts.console_state_path orelse return;
        const snap = d.restore_snapshot orelse return;
        snap.writeFile(d.gpa, path) catch |err| {
            log.warn("cannot write KDE restore snapshot {s}: {t}", .{ path, err });
        };
    }

    fn snapshotPreResizeFloats(d: *KdeDesktop) void {
        if (d.pre_resize_count > 0) return;
        const br = d.bridge orelse return;
        br.refreshSnapshot(500) catch {};
        const snap = br.currentSnapshot();
        var n: usize = 0;
        for (snap.windows) |w| {
            if (n >= d.pre_resize_floats.len) break;
            if (!w.normal_window or w.minimized or !w.floating or w.full_screen or w.maximized) continue;
            if (!types.isRdpOutput(w.output_name)) continue;
            if (w.width <= 0 or w.height <= 0) continue;
            d.pre_resize_floats[n] = .{
                .address = w.address,
                .stable_id = w.stable_id,
                .rect = .{ .x = w.x, .y = w.y, .w = w.width, .h = w.height },
            };
            n += 1;
        }
        d.pre_resize_count = n;
    }

    fn findPreResizeFloat(d: *const KdeDesktop, addr: u64, stable_id: u64) ?window_fit.Rect {
        for (d.pre_resize_floats[0..d.pre_resize_count]) |p| {
            if (p.address == addr and p.stable_id == stable_id) return p.rect;
        }
        return null;
    }

    fn rectsNear(a: window_fit.Rect, b: window_fit.Rect) bool {
        return @abs(@as(i64, a.x) - b.x) <= 2 and @abs(@as(i64, a.y) - b.y) <= 2 and
            @abs(@as(i64, a.w) - b.w) <= 2 and @abs(@as(i64, a.h) - b.h) <= 2;
    }

    fn fitWindows(d: *KdeDesktop, now: i64) void {
        if (!d.entered or d.desk_owns) {
            d.pre_resize_count = 0;
            return d.fit_windows.cancel();
        }
        if (d.contested_until_ms != null) return;
        const br = d.bridge orelse return d.fit_windows.cancel();
        const pass = d.fit_windows.due(now) orelse return;
        if (pass == .size and d.pre_resize_count > 0) {
            d.fitWindowsWithPreResize(br, now);
            return;
        }
        window_fit.runWith(br.fitAdapter(), d.gpa, &d.plan, &d.fitted, pass) catch |err| {
            if (err == error.NotSettled) {
                if (!d.fit_windows.notSettled(now)) {
                    log.warn("KDE RDP outputs never reached their planned mode: floating windows left as they are", .{});
                }
            } else {
                log.warn("KDE floating window fit failed: {t}", .{err});
                d.fit_windows.cancel();
            }
            return;
        };
        d.fit_windows.ran(now);
    }

    fn fitWindowsWithPreResize(d: *KdeDesktop, br: *kwin_bridge.Bridge, now: i64) void {
        var arena = std.heap.ArenaAllocator.init(d.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const adapter = br.fitAdapter();

        const monitors = adapter.monitors(a) catch |err| {
            log.warn("KDE floating window fit failed: {t}", .{err});
            d.pre_resize_count = 0;
            d.fit_windows.cancel();
            return;
        };
        if (!window_fit.settled(&d.plan, monitors)) {
            if (!d.fit_windows.notSettled(now)) {
                log.warn("KDE RDP outputs never reached their planned mode: floating windows left as they are", .{});
                d.pre_resize_count = 0;
            }
            return;
        }
        const clients = adapter.clients(a) catch |err| {
            log.warn("KDE floating window fit failed: {t}", .{err});
            d.pre_resize_count = 0;
            d.fit_windows.cancel();
            return;
        };

        const actual = a.alloc(window_fit.Rect, clients.len) catch {
            d.pre_resize_count = 0;
            d.fit_windows.cancel();
            return;
        };
        const had_pre = a.alloc(bool, clients.len) catch {
            d.pre_resize_count = 0;
            d.fit_windows.cancel();
            return;
        };
        for (clients, 0..) |*cl, idx| {
            actual[idx] = window_fit.Rect.of(cl.*);
            had_pre[idx] = false;
            if (!cl.mapped or cl.hidden or !cl.floating or cl.fullscreen != 0) continue;
            if (d.findPreResizeFloat(cl.address, cl.stable_id)) |pre| {
                cl.x = pre.x;
                cl.y = pre.y;
                cl.width = pre.w;
                cl.height = pre.h;
                had_pre[idx] = true;
            }
        }

        const list = window_fit.changes(a, monitors, clients, &d.fitted, .size) catch |err| {
            log.warn("KDE floating window fit failed: {t}", .{err});
            d.pre_resize_count = 0;
            d.fit_windows.cancel();
            return;
        };

        var done: usize = 0;
        for (list) |ch| {
            const already_there = for (clients, actual) |cl, act| {
                if (cl.address == ch.address) break rectsNear(act, ch.to);
            } else false;
            if (already_there) continue;
            adapter.apply(d.gpa, ch) catch |err| {
                log.warn("window 0x{x} not fitted: {t}", .{ ch.address, err });
                continue;
            };
            done += 1;
        }
        for (clients, actual, had_pre) |cl, act, pre_ok| {
            if (!pre_ok) continue;
            const handled = for (list) |ch| {
                if (ch.address == cl.address) break true;
            } else false;
            if (handled) continue;
            const pre_rect = window_fit.Rect.of(cl);
            if (rectsNear(act, pre_rect)) continue;
            adapter.apply(d.gpa, .{
                .address = cl.address,
                .to = pre_rect,
                .resize = pre_rect.w != act.w or pre_rect.h != act.h,
            }) catch |err| {
                log.warn("window 0x{x} pre-resize restore failed: {t}", .{ cl.address, err });
                continue;
            };
            done += 1;
        }
        if (done != 0) log.info("size pass: {d} floating window(s) fitted to the RDP work area", .{done});
        d.pre_resize_count = 0;
        d.fit_windows.ran(now);
    }

    fn refenceIfLost(d: *KdeDesktop, now: i64) void {
        const at = d.refence_at_ms orelse return;
        if (!d.entered or d.desk_owns or d.contested_until_ms != null or d.helper_fd >= 0) {
            d.refence_at_ms = null;
            return;
        }
        if (now < at) return;
        d.fenceDesk() catch {
            d.refence_at_ms = now + refence_retry_ms;
            return;
        };
        d.refence_at_ms = null;
        log.info("desk helper is back: desk input fenced again", .{});
        if (d.touch_lost) {
            d.touch_lost = false;
            d.touch_ctl.mode = .devices;
            d.touch_ctl.relayout(
                d.gpa,
                &d.plan,
                if (d.layout) |*l| l else null,
                if (d.bus) |*b| b else null,
                d.touchHelper(),
                d.touchEis(),
            );
        }
    }

    fn stepUnlock(d: *KdeDesktop, now: i64) void {
        const u = &(d.unlocking orelse return);
        if (d.contested_until_ms != null or d.desk_owns) {
            d.cancelUnlock();
            return;
        }
        const b = &(d.bus orelse return);
        const ec = &(d.eis_client orelse return);
        const ki = &(d.key_injector orelse return);
        const locked = d.lock_monitor.lockedStateWithInterval(b, 200);
        const st = u.tick(now, locked, ec, ki);
        if (st == .typing or st == .submitting) d.noteKey();
        if (st == .done or st == .failed) {
            if (st == .done) log.info("KDE session unlocked with NLA credentials", .{});
            d.cancelUnlock();
        }
    }

    fn noteKey(d: *KdeDesktop) void {
        d.keys_ms = nowMs();
        d.keys_delivered = false;
    }

    fn releaseKeys(d: *KdeDesktop) void {
        const ec = &(d.eis_client orelse return);
        const ki = &(d.key_injector orelse return);
        ki.releaseAll(ec);
    }

    fn releaseButtons(d: *KdeDesktop) void {
        const ec = &(d.eis_client orelse return);
        for (held_button_codes) |code| {
            const bit = buttonBit(code);
            if (d.held_buttons & bit != 0) {
                ec.button(code, false);
                d.held_buttons &= ~bit;
            }
        }
    }

    fn sendPointerAbs(d: *KdeDesktop, ec: *kde_eis.Client, x: u16, y: u16) void {
        const idx = kde_eis.locateOutput(&d.plan, x, y);
        const o = &d.plan.outputs[idx];
        const scale = scaleOfK(o.scale_k);
        const max_px_x: f64 = if (o.width > 0) @floatFromInt(o.width - 1) else 0.0;
        const max_px_y: f64 = if (o.height > 0) @floatFromInt(o.height - 1) else 0.0;
        const rel_x = std.math.clamp(@as(f64, @floatFromInt(x)) - @as(f64, @floatFromInt(o.origin_x)), 0.0, max_px_x);
        const rel_y = std.math.clamp(@as(f64, @floatFromInt(y)) - @as(f64, @floatFromInt(o.origin_y)), 0.0, max_px_y);

        var kbuf: [80]u8 = undefined;
        const kwin_name = outputs_mod.kwinNameForPlan(&kbuf, o.name()) catch o.name();
        if (hasMappingId(&ec.devices, kwin_name)) {
            ec.pointerAbsOutput(kwin_name, rel_x / scale, rel_y / scale);
        } else {
            const pt = kde_eis.mapOutputToLogical(&d.plan, idx, x, y);
            ec.pointerAbs(pt[0], pt[1]);
        }
        d.cursor.onClientMotion(x, y, nowMs());
    }

    fn sendPointerButton(d: *KdeDesktop, ec: *kde_eis.Client, code: u32, pressed: bool) void {
        const bit = buttonBit(code);
        if (pressed) d.held_buttons |= bit else d.held_buttons &= ~bit;
        ec.button(code, pressed);
    }

    fn updateGpuOutputNames(d: *KdeDesktop) void {
        if (d.gpu_shared == null) return;
        for (0..d.plan.count) |i| {
            d.gpu_out[i].setName(d.plan.outputs[i].name());
        }
    }

    fn effectiveLayout(d: *KdeDesktop) multimon.Layout {
        var l = d.client_layout;
        const order = multimon.planOrder(&l);
        for (0..multimon.max_monitors) |i| {
            const us = d.user_scale[i] orelse continue;
            if (i >= l.count) {
                d.user_scale[i] = null;
                continue;
            }
            const m = &l.monitors[order[i]];
            if (scalePercent(m.*) != us.client_percent) {
                log.info("RDP-{d}: client asks for scale {d}% now (was {d}%): session scale ({d}%) cleared", .{
                    i + 1, scalePercent(m.*), us.client_percent, us.percent,
                });
                d.user_scale[i] = null;
                continue;
            }
            m.attributes.desktop_scale_factor = us.percent;
            m.attributes.device_scale_factor = 100;
        }
        return l;
    }

    fn onUserScaleEvent(d: *KdeDesktop, ev: outputs_mod.UserScaleEvent) void {
        if (!d.entered or d.desk_owns) return;
        const idx = parseRdpOutputIndex(ev.name) orelse return;
        if (idx >= d.plan.count or idx >= d.client_layout.count) return;
        if (!std.math.isFinite(ev.scale) or ev.scale <= 0) return;

        const pct: u32 = @intFromFloat(std.math.clamp(@round(ev.scale * 100.0), 1.0, 1000.0));
        const current = hypr.percentOfK(d.plan.outputs[idx].scale_k);
        if (pct == current) return;

        if (pct < 100 or pct > 500) {
            log.warn("Virtual-RDP-{d} set to scale {d}%: outside 100-500%, restoring {d}%", .{ idx + 1, pct, current });
            d.applyEffective();
            return;
        }

        const order = multimon.planOrder(&d.client_layout);
        const client_percent = scalePercent(d.client_layout.monitors[order[idx]]);
        d.user_scale[idx] = if (pct == client_percent) null else .{ .percent = pct, .client_percent = client_percent };
        log.info("Virtual-RDP-{d} set to scale {d}% in KDE session (client asked {d}%): kept while client scale unchanged", .{
            idx + 1, pct, client_percent,
        });
        d.applyEffective();
    }

    fn applyEffective(d: *KdeDesktop) void {
        const eff = d.effectiveLayout();
        d.relayoutTo(&eff) catch |err| {
            log.warn("applying KDE session scales failed: {t}", .{err});
        };
    }
};

fn scaleOfK(scale_k: u32) f64 {
    return if (scale_k > 0) @as(f64, @floatFromInt(scale_k)) / 120.0 else 1.0;
}

fn scalePercent(m: multimon.Monitor) u32 {
    const e = multimon.effectiveAttributes(m.attributes) catch return 100;
    return e.desktop_scale_factor orelse 100;
}

fn parseRdpOutputIndex(name: []const u8) ?usize {
    const suffix = if (std.mem.startsWith(u8, name, "Virtual-RDP-"))
        name["Virtual-RDP-".len..]
    else if (std.mem.startsWith(u8, name, "RDP-"))
        name["RDP-".len..]
    else
        return null;
    const n = std.fmt.parseInt(usize, suffix, 10) catch return null;
    if (n == 0 or n > multimon.max_monitors) return null;
    return n - 1;
}

fn hasMappingId(devices: *const kde_eis.DeviceTable, mapping_id: []const u8) bool {
    if (mapping_id.len == 0) return false;
    for (devices.entries[0..devices.count]) |*e| {
        if (!e.resumed or !e.emulating or !e.caps.pointer_abs) continue;
        for (e.regionSlice()) |*r| {
            if (r.width > 0 and r.height > 0 and std.mem.eql(u8, r.mappingId(), mapping_id)) return true;
        }
    }
    return false;
}

fn layoutsEqual(a: *const multimon.Layout, b: *const multimon.Layout) bool {
    if (a.count != b.count) return false;
    for (0..a.count) |i| {
        const ma = a.monitors[i];
        const mb = b.monitors[i];
        if (ma.left != mb.left or ma.top != mb.top or ma.width != mb.width or ma.height != mb.height or
            ma.primary != mb.primary or scalePercent(ma) != scalePercent(mb))
        {
            return false;
        }
    }
    return true;
}

fn mapPwError(err: pw_capture.Error) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Stopped => error.Stopped,
        else => error.CaptureFailed,
    };
}

fn nowMs() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(i64, ts.tv_sec) * 1000 + @divTrunc(@as(i64, ts.tv_nsec), 1_000_000);
}

const testing = std.testing;

test "KdeDesktop: create, single/multi-monitor planning, outputInfo, windowSource, and clean destroy" {
    testing.refAllDecls(KdeDesktop);

    const d1 = try KdeDesktop.create(testing.allocator, .{
        .wayland_display = "/nonexistent/wayland-test",
        .dbus_address = "unix:path=/nonexistent/dbus-test",
    }, .{ .width = 1920, .height = 1080, .scale_percent = 125 });
    defer d1.destroy();

    try testing.expectEqual(@as(u32, 1920), d1.width());
    try testing.expectEqual(@as(u32, 1080), d1.height());
    try testing.expectEqual(@as(usize, 1), d1.outputCount());
    try testing.expectEqualStrings("RDP-1", d1.outputInfo(0).name);
    try testing.expect(!d1.handable());
    try testing.expect(!d1.canLinger());
    try testing.expect(d1.windowSource() == null);
    try testing.expectEqual(@as(c_int, -1), d1.eventsFd());
    try testing.expectEqual(@as(c_int, -1), d1.waylandFd());
    try testing.expectEqual(wl.capture.State.stopped, d1.captureState());
    try testing.expectError(error.EnterFailed, d1.enter());

    var lay: multimon.Layout = .{ .count = 2 };
    lay.monitors[0] = .{ .left = 0, .top = 0, .width = 1920, .height = 1080, .primary = true };
    lay.monitors[1] = .{ .left = 1920, .top = 0, .width = 1280, .height = 720, .primary = false };
    const d2 = try KdeDesktop.create(testing.allocator, .{}, .{ .width = 3200, .height = 1080, .layout = lay });
    defer d2.destroy();
    try testing.expectEqual(@as(usize, 2), d2.outputCount());
    try testing.expectEqualStrings("RDP-1", d2.outputInfo(0).name);
    try testing.expectEqualStrings("RDP-2", d2.outputInfo(1).name);
}

test "KdeDesktop: user_scale persistence, clear on client scale change, and RDP index parsing" {
    try testing.expectEqual(@as(?usize, 0), parseRdpOutputIndex("Virtual-RDP-1"));
    try testing.expectEqual(@as(?usize, 2), parseRdpOutputIndex("Virtual-RDP-3"));
    try testing.expectEqual(@as(?usize, 0), parseRdpOutputIndex("RDP-1"));
    try testing.expectEqual(@as(?usize, null), parseRdpOutputIndex("Virtual-RDP-0"));
    try testing.expectEqual(@as(?usize, null), parseRdpOutputIndex("DP-1"));

    const d = try KdeDesktop.create(testing.allocator, .{}, .{ .width = 1920, .height = 1080, .scale_percent = 100 });
    defer d.destroy();

    d.user_scale[0] = .{ .percent = 150, .client_percent = 100 };
    const eff1 = d.effectiveLayout();
    try testing.expectEqual(@as(u32, 150), scalePercent(eff1.monitors[0]));

    d.client_layout = desktop.singleLayout(1920, 1080, 125);
    const eff2 = d.effectiveLayout();
    try testing.expectEqual(@as(u32, 125), scalePercent(eff2.monitors[0]));
    try testing.expect(d.user_scale[0] == null);
}

test "KdeDesktop: deskWantsIn refuses to light physical monitors when lock cannot be confirmed" {
    const d = try KdeDesktop.create(testing.allocator, .{}, .{ .width = 1920, .height = 1080 });
    defer d.destroy();

    d.entered = true;
    d.live = true;
    try testing.expect(d.handable());
    try testing.expect(!d.inputSuspended());

    try d.beginUnlock("secret-pw");
    try testing.expect(d.isUnlocking());

    d.deskWantsIn();
    try testing.expect(!d.isUnlocking());
    try testing.expect(d.contested_until_ms == null);
    try testing.expect(!d.desk_owns);

    d.entered = false;
}

test "KdeDesktop: multi-monitor cursor metadata routes shape/position and ignores off-output hides" {
    var lay: multimon.Layout = .{ .count = 2 };
    lay.monitors[0] = .{ .left = 0, .top = 0, .width = 1920, .height = 1080, .primary = true };
    lay.monitors[1] = .{ .left = 1920, .top = 0, .width = 1920, .height = 1080, .primary = false };

    const d = try KdeDesktop.create(testing.allocator, .{}, .{ .width = 3840, .height = 1080, .layout = lay, .cursor = .auto });
    defer d.destroy();

    try testing.expectEqual(wl.proto.ZkdeScreencastUnstableV1.Pointer.metadata, d.wantedPointerMode());

    const px: [16]u8 = @splat(0xFF);
    const upd_show: pw_capture.CursorUpdate = .{
        .pos_x = 100,
        .pos_y = 50,
        .has_position = true,
        .shape_changed = true,
        .visible = true,
        .width = 2,
        .height = 2,
        .stride = 8,
        .hot_x = 1,
        .hot_y = 1,
        .pixels = &px,
    };
    d.cursor.onClientMotion(0, 0, 1000);
    d.onCursorUpdate(1, &upd_show, 1010);
    try testing.expect(d.cursor.works);
    try testing.expect(!d.cursor.painting);
    try testing.expect(!d.cursor.hidden);
    try testing.expectEqual(@as(i32, 2020), d.cursor.warp_x);
    try testing.expectEqual(@as(i32, 50), d.cursor.warp_y);

    const upd_hide_other: pw_capture.CursorUpdate = .{
        .pos_x = -1,
        .pos_y = -1,
        .has_position = true,
        .shape_changed = true,
        .visible = false,
    };
    d.onCursorUpdate(0, &upd_hide_other, 1020);
    try testing.expect(!d.cursor.hidden);
}

test "KdeDesktop: epoll registration, bell signal callback, and input gating during unlock" {
    const d = try KdeDesktop.create(testing.allocator, .{}, .{ .width = 1280, .height = 720 });
    defer d.destroy();

    d.epoll_fd = c.epoll_create1(c.EPOLL_CLOEXEC);
    try testing.expect(d.epoll_fd >= 0);

    var wake = try pw_capture.EventWake.init();
    defer wake.deinit();
    d.epollAdd(wake.fd());
    wake.signal();

    var pfd = c.struct_pollfd{ .fd = d.eventsFd(), .events = c.POLLIN, .revents = 0 };
    try testing.expectEqual(@as(c_int, 1), c.poll(&pfd, 1, 100));
    try testing.expect(wake.drain());
    d.epollDel(wake.fd());

    _ = KdeDesktop.onBellSignal(null, d, null);
    _ = KdeDesktop.onBellSignal(null, d, null);
    try testing.expectEqual(@as(u32, 2), d.takeBells());
    try testing.expectEqual(@as(u32, 0), d.takeBells());

    try testing.expect(d.remoteKeysAllowed());
    try d.beginUnlock("pass");
    d.unlocking.?.state = .typing;
    try testing.expect(!d.remoteKeysAllowed());
    d.cancelUnlock();
    try testing.expect(d.remoteKeysAllowed());
}
